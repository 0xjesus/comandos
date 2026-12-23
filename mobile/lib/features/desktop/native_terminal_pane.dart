import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_pty/flutter_pty.dart';
import 'package:xterm/xterm.dart';

import '../../core/api/api_client.dart';
import '../../core/connection.dart';
import '../../core/locator.dart';
import '../../core/models/session_feed.dart';
import '../../ui/palettes.dart';
import '../../ui/stepped_ticker.dart';
import '../../ui/style_prefs.dart';
import '../../ui/theme.dart';
import '../chat/pane_rows.dart';
import '../notifications/pane_guard.dart';
import 'context_guard_banner.dart';
import 'desktop_audio.dart';
import 'pane_header_bar.dart';

/// Minimal interface over a PTY handle so unit tests can drive
/// [NativeTerminalPane] without spawning `tmux`.
abstract class DesktopPtyHandle {
  Stream<Uint8List> get output;
  Future<int> get exitCode;
  void write(Uint8List data);
  void resize(int rows, int cols);
  void kill();
}

typedef DesktopPtyStarter = DesktopPtyHandle Function({
  required String session,
  required int rows,
  required int cols,
});

/// Cell-space bounding box of one tmux split pane returned by
/// `POST /terminal-panes` (`action: 'list'`).
@immutable
class TmuxPaneGeometry {
  const TmuxPaneGeometry({
    required this.id,
    required this.left,
    required this.top,
    required this.width,
    required this.height,
    this.active = false,
  });

  final String id;
  final int left;
  final int top;
  final int width;
  final int height;
  final bool active;

  @override
  bool operator ==(Object other) =>
      other is TmuxPaneGeometry &&
      other.id == id &&
      other.left == left &&
      other.top == top &&
      other.width == width &&
      other.height == height &&
      other.active == active;

  @override
  int get hashCode => Object.hash(id, left, top, width, height, active);
}

typedef TmuxPaneGeometryLoader = Future<List<TmuxPaneGeometry>> Function(String session);

class _FlutterPtyHandle implements DesktopPtyHandle {
  _FlutterPtyHandle(this._pty);

  final Pty _pty;

  @override
  Stream<Uint8List> get output => _pty.output;

  @override
  Future<int> get exitCode => _pty.exitCode;

  @override
  void write(Uint8List data) => _pty.write(data);

  @override
  void resize(int rows, int cols) => _pty.resize(rows, cols);

  @override
  void kill() {
    try {
      _pty.kill();
    } catch (_) {
      // Process already exited.
    }
  }
}

/// Bounds the tmux client is spawned within. A view outside them (a sliver of
/// a split, a 4K window with a tiny font) is corrected by a resize right
/// after the start.
const int kPtyMinRows = 4;
const int kPtyMaxRows = 240;
const int kPtyMinCols = 20;
const int kPtyMaxCols = 400;

DesktopPtyHandle _defaultTmuxPtyStarter({
  required String session,
  required int rows,
  required int cols,
}) {
  // Attaches as a passive client (`tmux attach-session -t =<session>`).
  // Killing only this client on dispose detaches cleanly without ever closing
  // or altering the underlying tmux session.
  final Pty pty = Pty.start(
    'tmux',
    arguments: <String>['attach-session', '-t', '=$session'],
    rows: rows.clamp(kPtyMinRows, kPtyMaxRows),
    columns: cols.clamp(kPtyMinCols, kPtyMaxCols),
    environment: const <String, String>{
      'TERM': 'xterm-256color',
      'COLORTERM': 'truecolor',
      'LANG': 'en_US.UTF-8',
    },
  );
  return _FlutterPtyHandle(pty);
}

/// 100% pure Flutter/GPU native terminal for desktop Linux/macOS/Windows.
/// Zero WebView/WebKit — powered by `xterm` + `flutter_pty`.
///
/// Supports:
/// - 5 `VISTA` styles (`Linear`, `Studio`, `Editorial`, `Bloques`, `Zen`)
/// - Live [DesktopTerminalPrefs] (font, size 8-28, cursor shape, blink, ligatures, padding, opacity)
/// - Clickable URLs & local file paths + full right-click context menu
/// - Optional M5 [PaneHeaderBar] and [ContextGuardBanner]
class NativeTerminalPane extends StatefulWidget {
  const NativeTerminalPane({
    super.key,
    required this.session,
    this.pane,
    this.label,
    this.ptyStarter,
    this.paneGeometryLoader,
    this.paneRow,
    this.guardHealth,
    this.guardInfo,
    this.splitPaneCount = 1,
    this.splitGuards = const <String, PaneGuardInfo>{},
    this.extSummary,
    this.canCloseSplit = false,
    this.onSplitHorizontal,
    this.onSplitVertical,
    this.onCloseSplit,
    this.onRenameTab,
    this.onStartAiHere,
    this.onOpenExtensions,
    this.onActionDone,
  });

  final String session;
  final String? pane;
  final String? label;

  /// Optional test hook to avoid spawning real tmux processes in unit tests.
  final DesktopPtyStarter? ptyStarter;

  /// Optional test hook overriding `POST /terminal-panes` geometry lookup.
  final TmuxPaneGeometryLoader? paneGeometryLoader;

  /// Optional M5 pane chrome metadata.
  final PaneRow? paneRow;
  final GuardHealth? guardHealth;
  final PaneGuardInfo? guardInfo;

  /// Total tmux split panes inside this terminal viewport. When `> 1`,
  /// [ContextGuardBanner] is NEVER shown as a single full-width bar across all
  /// splits; instead each pane in [splitGuards] renders its own independent
  /// Handoff/Guard bar anchored to its exact tmux split-pane rectangle.
  final int splitPaneCount;
  final Map<String, PaneGuardInfo> splitGuards;
  final Map<String, Object?>? extSummary;
  final bool canCloseSplit;
  final VoidCallback? onSplitHorizontal;
  final VoidCallback? onSplitVertical;
  final VoidCallback? onCloseSplit;
  final VoidCallback? onRenameTab;
  final VoidCallback? onStartAiHere;
  final VoidCallback? onOpenExtensions;
  final VoidCallback? onActionDone;

  @override
  State<NativeTerminalPane> createState() => _NativeTerminalPaneState();
}

class _NativeTerminalPaneState extends State<NativeTerminalPane> {
  late Terminal _terminal;
  late TerminalController _controller;
  final FocusNode _focusNode = FocusNode(debugLabel: 'desktop-native-term');

  DesktopPtyHandle? _pty;
  StreamSubscription<Uint8List>? _outSub;

  /// True once the attached client has sent its first byte. Spawning the PTY
  /// proves nothing: a hung tmux server leaves a live process and no output.
  bool _connected = false;

  /// True when an attach has produced nothing for [_connectStallAfter].
  bool _stalled = false;
  String? _statusNote;

  /// Columns and rows of the view as last laid out; null until the current
  /// terminal has had its first layout.
  int? _viewCols;
  int? _viewRows;

  /// The size the PTY was last given.
  int _ptyCols = 0;
  int _ptyRows = 0;

  /// A connect is waiting for the first layout, so the PTY is born with the
  /// real size instead of 80x24 followed by a resize (two SIGWINCH, and tmux
  /// shrinking then growing the whole window under `window-size latest`).
  bool _startPending = false;

  /// Bumped on every disconnect; callbacks of an older attach compare it and
  /// drop out.
  int _attachGen = 0;
  Timer? _ptyResizeDebounce;
  Timer? _connectWatchdog;

  /// Resizes are coalesced: dragging a divider or opening a bar relayouts on
  /// every frame, and each `pty.resize` is a SIGWINCH and a full tmux redraw.
  static const Duration _ptyResizeDelay = Duration(milliseconds: 80);

  /// An attach with no output for this long offers «Reconectar».
  static const Duration _connectStallAfter = Duration(seconds: 6);

  /// Largest base64 payload of an OSC 52 clipboard write that is honoured
  /// (about 190 KiB of text).
  static const int _osc52MaxBase64 = 256 * 1024;
  List<TmuxPaneGeometry> _tmuxPanes = const <TmuxPaneGeometry>[];
  Timer? _panePollTimer;
  Timer? _resizeGeomDebounce;
  bool _loadingPanes = false;

  static final RegExp _urlRe = RegExp(r'https?://[^\s<>"\x27\)\]]+');
  static final RegExp _pathRe = RegExp(r'(?:file://)?(/[A-Za-z0-9._/@+\-]+(?::\d+(?::\d+)?)?)');

  /// False while the shell keeps this pane mounted but hidden (another tab or
  /// the chat is on screen): read from `TickerMode`. Hidden, the pane keeps its
  /// PTY and its screen up to date, but stops its cursor blink and its pane
  /// geometry poll, takes no focus and does not touch the clipboard.
  bool _shown = true;

  @override
  void initState() {
    super.initState();
    _initTerminal();
    _connect(silent: true);
    _syncPanePolling();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final bool shown = TickerMode.of(context);
    if (shown == _shown) return;
    _shown = shown;
    _syncPanePolling();
    if (shown) {
      _flushPtyResize();
      _flushHiddenOutput();
      // Back on screen: typing goes here again.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _shown) _focusNode.requestFocus();
      });
    }
  }

  void _initTerminal() {
    _controller = TerminalController();
    _viewCols = null;
    _viewRows = null;
    _terminal = Terminal(
      maxLines: 8000,
      platform: Platform.isMacOS
          ? TerminalTargetPlatform.macos
          : Platform.isWindows
              ? TerminalTargetPlatform.windows
              : TerminalTargetPlatform.linux,
    );
    _terminal.onOutput = (String data) {
      final DesktopPtyHandle? pty = _pty;
      if (pty != null) {
        pty.write(Uint8List.fromList(utf8.encode(data)));
      }
    };
    _terminal.onPrivateOSC = _handlePrivateOsc;
    _terminal.onResize = _onViewResize;
  }

  /// Called by xterm from layout whenever the view's size in cells changes.
  void _onViewResize(int cols, int rows, int _, int _) {
    if (cols <= 0 || rows <= 0) return;
    final bool changed = cols != _viewCols || rows != _viewRows;
    _viewCols = cols;
    _viewRows = rows;
    if (_startPending) {
      _startPending = false;
      final int gen = _attachGen;
      // Layout is running: start right after this frame, which is already
      // on its way to the screen.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && gen == _attachGen && _pty == null) _startPty();
      });
    } else if (_pty != null && changed) {
      _ptyResizeDebounce?.cancel();
      _ptyResizeDebounce = Timer(_ptyResizeDelay, _flushPtyResize);
    }
    if (widget.splitPaneCount > 1) {
      _resizeGeomDebounce?.cancel();
      _resizeGeomDebounce = Timer(const Duration(milliseconds: 140), () {
        if (mounted) unawaited(_refreshTmuxPanes());
      });
    }
  }

  /// Tells the PTY the size the view settled on; the last value wins.
  void _flushPtyResize() {
    _ptyResizeDebounce = null;
    // Hidden, the size waits: the mosaic, a dock or a window resize would
    // otherwise send a SIGWINCH to every pane kept alive. Coming back on
    // screen calls this again with the size of that moment.
    if (!_shown) return;
    final DesktopPtyHandle? pty = _pty;
    final int? cols = _viewCols;
    final int? rows = _viewRows;
    if (pty == null || cols == null || rows == null) return;
    if (cols == _ptyCols && rows == _ptyRows) return;
    _ptyCols = cols;
    _ptyRows = rows;
    pty.resize(rows, cols);
  }

  /// OSC 52: a program (tmux with `set-clipboard on`, vim, an SSH session)
  /// puts text on the system clipboard. Write only: a read request (`?`) is
  /// never answered, so nothing on screen can pull the clipboard out.
  void _handlePrivateOsc(String code, List<String> args) {
    if (code != '52' || args.length < 2) return;
    // A pane kept alive off screen never writes the clipboard: what the person
    // copies must come from what they are looking at.
    if (!_shown) return;
    final String payload = args.last;
    if (payload.isEmpty || payload == '?' || payload.length > _osc52MaxBase64) return;
    final String text;
    try {
      text = utf8.decode(base64.decode(base64.normalize(payload)), allowMalformed: true);
    } on FormatException {
      return;
    }
    if (text.isEmpty) return;
    unawaited(Clipboard.setData(ClipboardData(text: text)).catchError((Object _) {}));
  }

  /// Starts (or restarts) the attach. [silent] is for the calls made while
  /// the widget is being built: no `setState`, and the PTY waits for the
  /// first layout.
  void _connect({bool silent = false}) {
    _disconnect();
    if (!mounted) return;
    void reset() {
      _connected = false;
      _stalled = false;
      _statusNote = null;
    }

    if (silent) {
      reset();
    } else {
      setState(reset);
    }
    final int gen = _attachGen;
    _connectWatchdog = Timer(_connectStallAfter, () {
      _connectWatchdog = null;
      if (!mounted || gen != _attachGen || _connected || _statusNote != null) return;
      setState(() => _stalled = true);
    });
    if (_viewCols != null || !silent) {
      // «Reconectar» always attaches, even if the view never got a size.
      _startPty();
    } else {
      _startPending = true;
    }
  }

  void _startPty() {
    final int gen = _attachGen;
    final int cols = _viewCols ?? _terminal.viewWidth;
    final int rows = _viewRows ?? _terminal.viewHeight;
    try {
      final DesktopPtyStarter starter = widget.ptyStarter ?? _defaultTmuxPtyStarter;
      final DesktopPtyHandle pty = starter(session: widget.session, rows: rows, cols: cols);
      _pty = pty;
      // What the starter really asked for; a view outside the spawn bounds
      // gets its true size from the resize below.
      _ptyCols = cols.clamp(kPtyMinCols, kPtyMaxCols);
      _ptyRows = rows.clamp(kPtyMinRows, kPtyMaxRows);
      // The PTY is read in 1 KiB chunks that cut multi-byte characters in
      // two. One decoder per attach keeps the pending bytes between chunks;
      // decoding each chunk on its own printed two U+FFFD per cut.
      final ByteConversionSink decoder = const Utf8Decoder(allowMalformed: true).startChunkedConversion(
        _TerminalTextSink((String text) {
          if (gen == _attachGen) _onPtyText(text);
        }),
      );
      _outSub = pty.output.listen(
        decoder.add,
        onError: (Object err) {
          if (gen != _attachGen) return;
          _markLost('Stream de terminal interrumpido ($err)');
        },
        onDone: () {
          if (gen != _attachGen) return;
          _markLost(_statusNote ?? 'Cliente tmux desconectado');
        },
      );
      unawaited(pty.exitCode.then((int code) {
        if (gen != _attachGen) return;
        _markLost(code == 0 ? 'Sesión desacoplada (exit 0)' : 'tmux terminó con código $code');
      }));
      if (widget.pane != null && widget.pane!.startsWith('%') && widget.canCloseSplit) {
        unawaited(_focusTmuxPane(widget.pane!));
      }
      _flushPtyResize();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focusNode.requestFocus();
      });
    } catch (e) {
      _markLost('No pude abrir PTY para «${widget.session}»: $e');
    }
  }

  // Output of a pane that is mounted but hidden. Writing each burst would ask
  // for a frame (xterm relayouts on every write, and Offstage still lays out)
  // with nothing to show for it, so hidden output is gathered and written a
  // couple of times a second; coming back on screen writes it at once.
  StringBuffer? _hiddenOut;
  Timer? _hiddenFlush;
  static const Duration _hiddenFlushEvery = Duration(milliseconds: 400);
  static const int _hiddenFlushChars = 256 * 1024;

  void _flushHiddenOutput() {
    _hiddenFlush?.cancel();
    _hiddenFlush = null;
    final StringBuffer? held = _hiddenOut;
    _hiddenOut = null;
    if (held != null && held.isNotEmpty) _terminal.write(held.toString());
  }

  void _dropHiddenOutput() {
    _hiddenFlush?.cancel();
    _hiddenFlush = null;
    _hiddenOut = null;
  }

  void _onPtyText(String text) {
    if (_shown || !_connected) {
      _flushHiddenOutput();
      _terminal.write(text);
    } else {
      final StringBuffer held = _hiddenOut ??= StringBuffer();
      held.write(text);
      if (held.length >= _hiddenFlushChars) {
        _flushHiddenOutput();
      } else {
        _hiddenFlush ??= Timer(_hiddenFlushEvery, _flushHiddenOutput);
      }
    }
    if (_connected) return;
    _connectWatchdog?.cancel();
    _connectWatchdog = null;
    if (!mounted) return;
    setState(() {
      _connected = true;
      _stalled = false;
      _statusNote = null;
    });
  }

  void _markLost(String note) {
    _connectWatchdog?.cancel();
    _connectWatchdog = null;
    if (!mounted) return;
    setState(() {
      _connected = false;
      _stalled = false;
      _statusNote = note;
    });
  }

  /// Focuses [pane] for this attached tmux client only (`scope: 'client'`) via
  /// `POST /terminal-panes`, writing the returned `clientKeys` into our PTY.
  Future<void> _focusTmuxPane(String pane) async {
    final ComandosApi? api = sl.maybe<Connection>()?.api;
    final DesktopPtyHandle? pty = _pty;
    if (api == null || pty == null || pane.isEmpty) return;
    try {
      final ApiResponse list = await api.request(
        'POST',
        '/terminal-panes',
        body: <String, Object?>{'session': widget.session, 'action': 'list'},
      );
      final Object? panes = list.map['panes'];
      if (!list.ok || panes is! List) return;
      Object? matched;
      for (final Object? item in panes) {
        if (item is Map && item['id'] == pane) {
          matched = item;
          break;
        }
      }
      if (matched is! Map) return;
      final ApiResponse sel = await api.request(
        'POST',
        '/terminal-panes',
        body: <String, Object?>{
          'session': widget.session,
          'action': 'select',
          'pane': matched['id'],
          'identity': matched['identity'],
          'scope': 'client',
        },
      );
      final Object? keys = sel.map['clientKeys'];
      if (mounted && identical(_pty, pty) && sel.ok && keys is String && keys.isNotEmpty) {
        pty.write(Uint8List.fromList(utf8.encode(keys)));
      }
    } catch (_) {
      // Best-effort client pane focus.
    }
  }

  void _disconnect() {
    _attachGen++;
    _startPending = false;
    _ptyResizeDebounce?.cancel();
    _ptyResizeDebounce = null;
    _connectWatchdog?.cancel();
    _connectWatchdog = null;
    _dropHiddenOutput();
    unawaited(_outSub?.cancel());
    _outSub = null;
    final DesktopPtyHandle? pty = _pty;
    _pty = null;
    pty?.kill();
  }

  void _syncPanePolling() {
    _panePollTimer?.cancel();
    _panePollTimer = null;
    if (widget.splitPaneCount > 1 && _shown) {
      unawaited(_refreshTmuxPanes());
      _panePollTimer = Timer.periodic(const Duration(milliseconds: 2500), (_) {
        if (mounted && _shown && widget.splitPaneCount > 1) {
          unawaited(_refreshTmuxPanes());
        }
      });
    } else if (widget.splitPaneCount <= 1 && _tmuxPanes.isNotEmpty) {
      _tmuxPanes = const <TmuxPaneGeometry>[];
    }
  }

  Future<void> _refreshTmuxPanes() async {
    if (_loadingPanes || !mounted) return;
    _loadingPanes = true;
    final String sess = widget.session;
    try {
      List<TmuxPaneGeometry> loaded;
      if (widget.paneGeometryLoader != null) {
        loaded = await widget.paneGeometryLoader!(sess);
      } else {
        final ComandosApi? api = sl.maybe<Connection>()?.api;
        if (api == null) return;
        final ApiResponse list = await api.request(
          'POST',
          '/terminal-panes',
          body: <String, Object?>{'session': sess, 'action': 'list'},
        );
        final Object? raw = list.map['panes'];
        if (!list.ok || raw is! List) return;
        loaded = <TmuxPaneGeometry>[];
        for (final Object? item in raw) {
          if (item is! Map) continue;
          final String id = (item['id'] as String?) ?? '';
          final int? left = (item['left'] as num?)?.toInt();
          final int? top = (item['top'] as num?)?.toInt();
          final int? width = (item['width'] as num?)?.toInt();
          final int? height = (item['height'] as num?)?.toInt();
          if (id.isEmpty || left == null || top == null || width == null || height == null || width <= 0 || height <= 0) {
            continue;
          }
          loaded.add(TmuxPaneGeometry(
            id: id,
            left: left,
            top: top,
            width: width,
            height: height,
            active: item['active'] == true,
          ));
        }
      }
      if (!mounted || widget.session != sess) return;
      if (!_samePaneList(_tmuxPanes, loaded)) {
        setState(() => _tmuxPanes = loaded);
      }
    } catch (_) {
      // Best-effort tmux geometry refresh.
    } finally {
      _loadingPanes = false;
    }
  }

  static bool _samePaneList(List<TmuxPaneGeometry> a, List<TmuxPaneGeometry> b) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Same recipe as xterm's own painter (ten glyphs, the ambient text
  /// scaler, the cell snapped to whole device pixels), so the per-split bars
  /// land on the cells xterm really paints.
  Size _measureCellSize(
    DesktopTerminalPrefs prefs,
    TerminalVisualStyle vista,
    TextScaler scaler,
    double devicePixelRatio,
  ) {
    const int probe = 10;
    final TextPainter tp = TextPainter(
      text: TextSpan(
        text: 'mmmmmmmmmm',
        style: TextStyle(
          fontFamily: prefs.fontFamily,
          fontSize: prefs.fontSize,
          height: vista.nativeLineHeight,
          fontFamilyFallback: const <String>[
            'JetBrainsMono Nerd Font Mono',
            'JetBrains Mono',
            'Ubuntu Mono',
            'DejaVu Sans Mono',
            'monospace',
          ],
        ),
      ),
      textDirection: TextDirection.ltr,
      textScaler: scaler,
      maxLines: 1,
    )..layout();
    final Size cell = Size(tp.width > 0 ? tp.width / probe : 8.0, tp.height > 0 ? tp.height : 16.0);
    tp.dispose();
    return snapCellSizeToDevicePixels(cell, devicePixelRatio);
  }

  DesktopPalette? _themePalette;
  TerminalTheme? _baseTheme;
  TerminalTheme? _dimCursorTheme;

  /// The two themes the terminal alternates between while the cursor blinks.
  /// xterm drops its whole glyph cache when it gets a theme instance it has
  /// not seen, so both are built once per palette instead of on every tick.
  TerminalTheme _terminalTheme(DesktopPalette pal, {bool dimCursor = false}) {
    if (_baseTheme == null || _themePalette != pal) {
      _themePalette = pal;
      _baseTheme = pal.toTerminalTheme();
      _dimCursorTheme = null;
    }
    final TerminalTheme base = _baseTheme!;
    if (!dimCursor) return base;
    return _dimCursorTheme ??= TerminalTheme(
      cursor: base.cursor.withValues(alpha: 0.25),
      selection: base.selection,
      foreground: base.foreground,
      background: base.background,
      black: base.black,
      red: base.red,
      green: base.green,
      yellow: base.yellow,
      blue: base.blue,
      magenta: base.magenta,
      cyan: base.cyan,
      white: base.white,
      brightBlack: base.brightBlack,
      brightRed: base.brightRed,
      brightGreen: base.brightGreen,
      brightYellow: base.brightYellow,
      brightBlue: base.brightBlue,
      brightMagenta: base.brightMagenta,
      brightCyan: base.brightCyan,
      brightWhite: base.brightWhite,
      searchHitBackground: base.searchHitBackground,
      searchHitBackgroundCurrent: base.searchHitBackgroundCurrent,
      searchHitForeground: base.searchHitForeground,
    );
  }

  @override
  void didUpdateWidget(NativeTerminalPane old) {
    super.didUpdateWidget(old);
    if (old.session != widget.session) {
      _tmuxPanes = const <TmuxPaneGeometry>[];
      _disconnect();
      _controller.dispose();
      _retireTerminal();
      _initTerminal();
      // The new terminal is laid out in the build that follows; the attach
      // starts once its size is known.
      _connect(silent: true);
      _syncPanePolling();
    } else {
      if (old.pane != widget.pane && widget.pane != null && widget.pane!.startsWith('%')) {
        unawaited(_focusTmuxPane(widget.pane!));
      }
      if (old.splitPaneCount != widget.splitPaneCount) {
        _syncPanePolling();
      } else if (widget.splitPaneCount > 1 && old.splitGuards.length != widget.splitGuards.length) {
        unawaited(_refreshTmuxPanes());
      }
    }
  }

  @override
  void dispose() {
    _panePollTimer?.cancel();
    _resizeGeomDebounce?.cancel();
    _disconnect();
    _retireTerminal();
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  /// Unhooks the terminal that is being dropped and cancels its timer.
  void _retireTerminal() {
    _terminal.onOutput = null;
    _terminal.onResize = null;
    _terminal.onPrivateOSC = null;
    _terminal.dispose();
  }

  String _selectedText() {
    final BufferRange? sel = _controller.selection;
    if (sel == null) return '';
    return _terminal.buffer.getText(sel);
  }

  Future<void> _copySelection() async {
    final String text = _selectedText();
    if (text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
    _controller.clearSelection();
  }

  Future<void> _pasteClipboard() async {
    final ClipboardData? data = await Clipboard.getData(Clipboard.kTextPlain);
    final String text = data?.text ?? '';
    if (text.isEmpty) return;
    _terminal.paste(text);
    _focusNode.requestFocus();
  }

  void _adjustFont(double delta) {
    final DesktopTerminalPrefs cur = DesktopPaletteController.instance.terminalPrefs.value;
    DesktopPaletteController.instance.setTerminalPrefs(cur.copyWith(fontSize: (cur.fontSize + delta).clamp(8.0, 28.0)));
  }

  void _resetFont() {
    final DesktopTerminalPrefs cur = DesktopPaletteController.instance.terminalPrefs.value;
    DesktopPaletteController.instance.setTerminalPrefs(cur.copyWith(fontSize: 13.5));
  }

  ({String? url, String? path}) _detectTargetAtCell(CellOffset? cell) {
    if (cell == null) return (url: null, path: null);
    if (cell.y < 0 || cell.y >= _terminal.buffer.lines.length) return (url: null, path: null);
    final String line = _terminal.buffer.lines[cell.y].getText();
    if (line.isEmpty) return (url: null, path: null);
    final int col = cell.x.clamp(0, line.length);
    for (final RegExpMatch m in _urlRe.allMatches(line)) {
      if (col >= m.start && col <= m.end) {
        return (url: m.group(0), path: null);
      }
    }
    for (final RegExpMatch m in _pathRe.allMatches(line)) {
      if (col >= m.start && col <= m.end) {
        return (url: null, path: m.group(1));
      }
    }
    return (url: null, path: null);
  }

  void _handleTapUp(TapUpDetails details, CellOffset cellOffset) {
    if (!HardwareKeyboard.instance.isControlPressed) return;
    final ({String? url, String? path}) hit = _detectTargetAtCell(cellOffset);
    final String? target = hit.url ?? hit.path;
    if (target != null && target.isNotEmpty) {
      unawaited(DesktopAudio.openExternal(target));
    }
  }

  Future<void> _showContextMenu(TapDownDetails details, [CellOffset? cellOffset]) async {
    final DesktopPalette pal = DesktopPalette.of(context);
    final String sel = _selectedText().trim();
    final ({String? url, String? path}) atCell = sel.isEmpty ? _detectTargetAtCell(cellOffset) : (url: null, path: null);
    final String? detectedUrl = _urlRe.firstMatch(sel)?.group(0) ?? atCell.url;
    final String? detectedPath = detectedUrl == null ? (_pathRe.firstMatch(sel)?.group(1) ?? atCell.path) : null;
    final Offset pos = details.globalPosition;

    final String? action = await showMenu<String>(
      context: context,
      color: pal.panel2,
      position: RelativeRect.fromLTRB(pos.dx, pos.dy, pos.dx + 1, pos.dy + 1),
      items: <PopupMenuEntry<String>>[
        if (sel.isNotEmpty)
          const PopupMenuItem<String>(value: 'copy', child: Text('Copiar selección (Ctrl+Shift+C)')),
        const PopupMenuItem<String>(value: 'paste', child: Text('Pegar (Ctrl+Shift+V)')),
        if (detectedUrl != null) ...<PopupMenuEntry<String>>[
          const PopupMenuDivider(),
          const PopupMenuItem<String>(value: 'open_url', child: Text('Abrir enlace en navegador')),
          const PopupMenuItem<String>(value: 'copy_link', child: Text('Copiar enlace')),
        ],
        if (detectedPath != null) ...<PopupMenuEntry<String>>[
          const PopupMenuDivider(),
          const PopupMenuItem<String>(value: 'open_path', child: Text('Abrir en Archivos')),
          const PopupMenuItem<String>(value: 'copy_path', child: Text('Copiar ruta')),
        ],
        const PopupMenuDivider(),
        if (widget.onSplitHorizontal != null)
          const PopupMenuItem<String>(value: 'split_h', child: Text('Dividir horizontal')),
        if (widget.onSplitVertical != null)
          const PopupMenuItem<String>(value: 'split_v', child: Text('Dividir vertical')),
        if (widget.onRenameTab != null)
          const PopupMenuItem<String>(value: 'rename', child: Text('Renombrar pestaña')),
        if (widget.onCloseSplit != null)
          const PopupMenuItem<String>(value: 'close', child: Text('Cerrar pane / pestaña')),
      ],
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'copy':
        await _copySelection();
      case 'paste':
        await _pasteClipboard();
      case 'open_url':
        if (detectedUrl != null) await DesktopAudio.openExternal(detectedUrl);
      case 'copy_link':
        if (detectedUrl != null) await Clipboard.setData(ClipboardData(text: detectedUrl));
      case 'open_path':
        if (detectedPath != null) await DesktopAudio.openExternal(detectedPath);
      case 'copy_path':
        if (detectedPath != null) await Clipboard.setData(ClipboardData(text: detectedPath));
      case 'split_h':
        widget.onSplitHorizontal?.call();
      case 'split_v':
        widget.onSplitVertical?.call();
      case 'rename':
        widget.onRenameTab?.call();
      case 'close':
        widget.onCloseSplit?.call();
    }
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final bool ctrl = HardwareKeyboard.instance.isControlPressed;
    final bool shift = HardwareKeyboard.instance.isShiftPressed;
    final bool alt = HardwareKeyboard.instance.isAltPressed;
    if (ctrl && !alt) {
      if (shift && event.logicalKey == LogicalKeyboardKey.keyC) {
        unawaited(_copySelection());
        return KeyEventResult.handled;
      }
      if (shift && event.logicalKey == LogicalKeyboardKey.keyV) {
        unawaited(_pasteClipboard());
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.equal ||
          event.logicalKey == LogicalKeyboardKey.add ||
          event.logicalKey == LogicalKeyboardKey.numpadAdd) {
        _adjustFont(1.0);
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.minus || event.logicalKey == LogicalKeyboardKey.numpadSubtract) {
        _adjustFont(-1.0);
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.digit0 || event.logicalKey == LogicalKeyboardKey.numpad0) {
        _resetFont();
        return KeyEventResult.handled;
      }
      // Let explicit DesktopShell navigation/chrome shortcuts bubble past xterm
      // without interfering with normal terminal/tmux/readline Ctrl+letters.
      final LogicalKeyboardKey k = event.logicalKey;
      final bool isTabDigit =
          k.keyId >= LogicalKeyboardKey.digit1.keyId && k.keyId <= LogicalKeyboardKey.digit9.keyId;
      final bool isShellShiftChord = shift &&
          (k == LogicalKeyboardKey.keyT ||
              k == LogicalKeyboardKey.keyK ||
              k == LogicalKeyboardKey.keyA ||
              k == LogicalKeyboardKey.keyW ||
              k == LogicalKeyboardKey.keyM ||
              k == LogicalKeyboardKey.keyN ||
              k == LogicalKeyboardKey.keyP ||
              k == LogicalKeyboardKey.keyB ||
              k == LogicalKeyboardKey.keyG);
      if (isShellShiftChord || k == LogicalKeyboardKey.tab || k == LogicalKeyboardKey.comma || isTabDigit) {
        return KeyEventResult.skipRemainingHandlers;
      }
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        DesktopPaletteController.instance,
        DesktopPaletteController.instance.terminalPrefs,
        StylePrefs.instance.terminalStyle,
      ]),
      builder: (BuildContext context, Widget? _) {
        final DesktopPalette pal = DesktopPalette.of(context);
        final DesktopTerminalPrefs prefs = DesktopPaletteController.instance.terminalPrefs.value;
        final TerminalVisualStyle vista = StylePrefs.instance.terminalStyle.value;
        final TerminalTheme baseTermTheme = _terminalTheme(pal);
        final TerminalCursorType cursorType = switch (prefs.cursorStyle) {
          DesktopCursorStyle.block => TerminalCursorType.block,
          DesktopCursorStyle.ibeam => TerminalCursorType.verticalBar,
          DesktopCursorStyle.underline => TerminalCursorType.underline,
        };
        final bool still = MediaQuery.maybeDisableAnimationsOf(context) ?? false;

        Widget buildTerminalView(TerminalTheme activeTheme) => TerminalView(
              _terminal,
              controller: _controller,
              focusNode: _focusNode,
              autofocus: true,
              theme: activeTheme,
              backgroundOpacity: prefs.opacity,
              cursorType: cursorType,
              hardwareKeyboardOnly: true,
              keyboardAppearance: pal.brightness,
              textStyle: TerminalStyle(
                fontFamily: prefs.fontFamily,
                fontSize: prefs.fontSize,
                height: vista.nativeLineHeight,
                fontFamilyFallback: const <String>[
                  'JetBrainsMono Nerd Font Mono',
                  'JetBrains Mono',
                  'Ubuntu Mono',
                  'DejaVu Sans Mono',
                  'monospace',
                ],
              ),
              onKeyEvent: _handleKeyEvent,
              onTapUp: _handleTapUp,
              onSecondaryTapDown: (TapDownDetails d, CellOffset cell) => unawaited(_showContextMenu(d, cell)),
            );

        // Same tree shape with or without blink (a kept-alive pane going
        // hidden must not remount the view). Hidden, still or with blink off
        // it listens to nothing, so the shared clock can stop.
        final bool blinking = prefs.cursorBlink && !still && _shown;
        final Widget view = ListenableBuilder(
          listenable: blinking ? SteppedPulseClock.instance : const AlwaysStoppedAnimation<double>(0),
          builder: (BuildContext _, Widget? _) {
            if (!blinking) return buildTerminalView(baseTermTheme);
            final bool dimCursor = ((SteppedPulseClock.instance.tick ~/ 2) % 2) == 1;
            return buildTerminalView(_terminalTheme(pal, dimCursor: dimCursor));
          },
        );

        final bool perSplitOverlayMode = widget.splitPaneCount > 1;

        final String target = (widget.label != null && widget.label!.isNotEmpty) ? widget.label! : widget.session;
        final Widget? status = _connected
            ? null
            : _TerminalStatusOverlay(
                message: _statusNote ??
                    (_stalled
                        ? 'Sin respuesta de «$target» tras ${_connectStallAfter.inSeconds} s.'
                        : 'Conectando a «$target»…'),
                lost: _statusNote != null,
                onReconnect: (_statusNote != null || _stalled) ? _connect : null,
              );
        // One control for the VISTA preset. It rides in the pane header row
        // (or in a corner when there is no header) instead of a row of its own.
        final Widget vistaMenu = _TerminalVistaMenu(
          vista: vista,
          onVista: StylePrefs.instance.setTerminalStyle,
        );

        Widget buildSplitGuardedView() {
          // Always LayoutBuilder > Stack with the terminal first, even with
          // no bars to draw: a per-split alert coming or going must not
          // remount the TerminalView (flicker, lost scroll position).
          final bool wantsBars = perSplitOverlayMode && widget.splitGuards.isNotEmpty && _tmuxPanes.isNotEmpty;
          final Size measuredCell = wantsBars
              ? _measureCellSize(
                  prefs,
                  vista,
                  MediaQuery.textScalerOf(context),
                  MediaQuery.devicePixelRatioOf(context),
                )
              : Size.zero;
          return LayoutBuilder(
            builder: (BuildContext _, BoxConstraints box) {
              final bool bounded = box.maxWidth.isFinite && box.maxHeight.isFinite;
              // A pane on the first row has no separator row above it to
              // hold its bar, so the terminal gives up one bar of height
              // instead of having its first lines covered.
              const double barMax = 28.0;
              final bool reserveTop = wantsBars &&
                  _tmuxPanes.any((TmuxPaneGeometry p) => p.top == 0 && widget.splitGuards[p.id] != null);
              final double reserve = reserveTop && box.maxHeight.isFinite && box.maxHeight > barMax * 3 ? barMax : 0.0;
              Widget frame(List<Widget> bars) => Stack(
                    fit: bounded ? StackFit.expand : StackFit.loose,
                    children: <Widget>[
                      Padding(padding: EdgeInsets.only(top: reserve), child: view),
                      ...bars,
                      // Painted over the terminal: connecting, stalling or
                      // losing the client never moves or resizes it.
                      if (status != null) Positioned.fill(child: status),
                      if (widget.paneRow == null)
                        Positioned(
                          right: 2,
                          bottom: 2,
                          child: vistaMenu,
                        ),
                    ],
                  );
              final double maxW = box.maxWidth.isFinite ? box.maxWidth : 0.0;
              final double maxH = box.maxHeight.isFinite ? box.maxHeight : 0.0;
              if (!wantsBars || maxW <= 0 || maxH <= 0) return frame(const <Widget>[]);
              final double termH = maxH - reserve;

              int maxRight = _terminal.viewWidth;
              int maxBottom = _terminal.viewHeight;
              for (final TmuxPaneGeometry p in _tmuxPanes) {
                if (p.left + p.width > maxRight) maxRight = p.left + p.width;
                if (p.top + p.height > maxBottom) maxBottom = p.top + p.height;
              }
              double cellW = measuredCell.width;
              double cellH = measuredCell.height;
              if (maxRight > 0 && cellW * maxRight > maxW + 2.0) {
                cellW = maxW / maxRight;
              }
              if (maxBottom > 0 && cellH * maxBottom > termH + 2.0) {
                cellH = termH / maxBottom;
              }

              final List<Widget> overlays = <Widget>[];
              for (final TmuxPaneGeometry p in _tmuxPanes) {
                final PaneGuardInfo? info = widget.splitGuards[p.id];
                if (info == null) continue;
                final bool firstRow = p.top == 0;
                // First row: the bar lives in the reserved strip. Lower rows:
                // it sits on the tmux separator line above the pane, one cell
                // high, so it covers no terminal text.
                if (firstRow && reserve == 0) continue;
                final double barH = firstRow ? barMax : cellH.clamp(14.0, barMax);
                final double x = (p.left * cellW).clamp(0.0, maxW);
                final double y = firstRow ? 0.0 : (reserve + (p.top - 1) * cellH).clamp(0.0, maxH);
                final double w = (p.width * cellW).clamp(0.0, maxW - x);
                final double paneH = firstRow ? reserve + p.height * cellH : (p.height + 1) * cellH;
                final double h = paneH.clamp(0.0, maxH - y);
                if (w < 48.0 || h < barH) continue;
                overlays.add(
                  Positioned(
                    key: ValueKey<String>('desktop-split-guard-pos:${p.id}'),
                    left: x,
                    top: y,
                    width: w,
                    height: h,
                    child: ClipRect(
                      child: ContextGuardBanner(
                        key: ValueKey<String>('desktop-guard:${widget.session}:${p.id}'),
                        info: info,
                        overlayOnly: true,
                        barHeight: barH,
                        onActionDone: widget.onActionDone,
                      ),
                    ),
                  ),
                );
              }
              return frame(overlays);
            },
          );
        }

        final Widget terminalSurface = Container(
          padding: vista.padding,
          color: pal.bg,
          child: Container(
            padding: EdgeInsets.all(prefs.padding),
            decoration: BoxDecoration(
              color: baseTermTheme.background.withValues(alpha: prefs.opacity),
              borderRadius: BorderRadius.circular(vista.radius),
              border: vista.border == Colors.transparent
                  ? null
                  : Border(
                      top: BorderSide(color: pal.line),
                      right: BorderSide(color: pal.line),
                      bottom: BorderSide(color: pal.line),
                      left: BorderSide(
                        color: vista.leftAccent > 0 ? pal.brand : pal.line,
                        width: vista.leftAccent > 0 ? vista.leftAccent : 1,
                      ),
                    ),
            ),
            child: buildSplitGuardedView(),
          ),
        );

        // Always wrapped (a null info draws nothing) and keyed by session
        // only, so the terminal below is never remounted by an alert.
        final Widget guardedBody = ContextGuardBanner(
          key: ValueKey<String>('desktop-guard:${widget.session}'),
          info: perSplitOverlayMode ? null : widget.guardInfo,
          onActionDone: widget.onActionDone,
          child: terminalSurface,
        );

        return ColoredBox(
          key: ValueKey<String>('native-terminal-${widget.session}'),
          color: baseTermTheme.background,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (widget.paneRow != null)
                Stack(
                  fit: StackFit.passthrough,
                  children: <Widget>[
                    Padding(
                      padding: const EdgeInsets.only(right: _TerminalVistaMenu.slotWidth),
                      child: PaneHeaderBar(
                        session: widget.session,
                        sessionTitle: widget.label,
                        row: widget.paneRow!,
                        guardHealth: widget.guardHealth ?? widget.paneRow!.guardHealth,
                        extSummary: widget.extSummary,
                        canCloseSplit: widget.canCloseSplit,
                        onSplitHorizontal: widget.onSplitHorizontal,
                        onSplitVertical: widget.onSplitVertical,
                        onCloseSplit: widget.onCloseSplit,
                        onStartAiHere: widget.onStartAiHere,
                        onOpenExtensions: widget.onOpenExtensions,
                        onActionDone: widget.onActionDone,
                      ),
                    ),
                    // Same surface and bottom rule as the header, so the
                    // slot reads as its last control.
                    Positioned(
                      top: 0,
                      right: 0,
                      bottom: 0,
                      width: _TerminalVistaMenu.slotWidth,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: pal.panel,
                          border: Border(bottom: BorderSide(color: pal.line, width: pal.isContrast ? 1.5 : 1)),
                        ),
                        child: Center(child: vistaMenu),
                      ),
                    ),
                  ],
                ),
              Expanded(child: guardedBody),
            ],
          ),
        );
      },
    );
  }
}

/// Hands decoded PTY text to the terminal. The UTF-8 decoder in front of it
/// keeps the bytes of a character cut by a chunk boundary.
class _TerminalTextSink implements Sink<String> {
  _TerminalTextSink(this._onText);

  final void Function(String text) _onText;

  @override
  void add(String data) {
    if (data.isNotEmpty) _onText(data);
  }

  @override
  void close() {}
}

/// Connection state shown over the terminal: «Conectando a …» while the
/// attach has not answered, and one «Reconectar» action when it stalls or the
/// client is lost. Static on purpose: no spinner, no ticker.
class _TerminalStatusOverlay extends StatelessWidget {
  const _TerminalStatusOverlay({
    required this.message,
    required this.lost,
    required this.onReconnect,
  });

  final String message;

  /// The client was lost after it had drawn: the terminal may hold text, so
  /// the notice docks at the bottom instead of the middle.
  final bool lost;

  /// Null while there is nothing to do but wait.
  final VoidCallback? onReconnect;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final bool actionable = onReconnect != null;
    final Widget row = Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Icon(
          lost ? Icons.link_off_rounded : Icons.terminal_rounded,
          size: 14,
          color: actionable ? pal.waiting : pal.faint,
        ),
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            message,
            style: TextStyle(fontFamily: Orbita.mono, fontSize: 11.5, color: actionable ? pal.text : pal.dim),
          ),
        ),
        if (actionable) ...<Widget>[
          const SizedBox(width: 6),
          TextButton(
            key: const ValueKey<String>('desktop-term-reconnect'),
            onPressed: onReconnect,
            style: TextButton.styleFrom(
              minimumSize: const Size(0, 28),
              padding: const EdgeInsets.symmetric(horizontal: 10),
              foregroundColor: pal.brand,
            ),
            child: const Text('Reconectar', style: TextStyle(fontFamily: Orbita.mono, fontSize: 11.5)),
          ),
        ],
      ],
    );
    return Align(
      key: const ValueKey<String>('desktop-term-status'),
      alignment: lost ? Alignment.bottomCenter : Alignment.center,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Semantics(
          liveRegion: true,
          container: true,
          child: actionable
              ? Material(
                  color: pal.panel2,
                  shape: RoundedRectangleBorder(
                    side: BorderSide(color: pal.line),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 3, 4, 3),
                    child: row,
                  ),
                )
              // Nothing to press: clicks go through to the terminal.
              : IgnorePointer(child: row),
        ),
      ),
    );
  }
}

/// The `VISTA` preset (`Linear`, `Studio`, `Editorial`, `Bloques`, `Zen`) as
/// one compact button that opens a menu. It used to be a 26 px bar of its
/// own between the pane header and the terminal.
class _TerminalVistaMenu extends StatelessWidget {
  const _TerminalVistaMenu({
    required this.vista,
    required this.onVista,
  });

  /// Width the button takes at the end of the pane header row.
  static const double slotWidth = 30;

  final TerminalVisualStyle vista;
  final ValueChanged<TerminalVisualStyle> onVista;

  Future<void> _open(BuildContext context) async {
    final DesktopPalette pal = DesktopPalette.of(context);
    final RenderBox box = context.findRenderObject()! as RenderBox;
    final RenderBox overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
    final Offset origin = box.localToGlobal(Offset.zero, ancestor: overlay);
    final TerminalVisualStyle? picked = await showMenu<TerminalVisualStyle>(
      context: context,
      color: pal.panel2,
      position: RelativeRect.fromRect(
        Rect.fromLTWH(origin.dx, origin.dy + box.size.height, box.size.width, 0),
        Offset.zero & overlay.size,
      ),
      items: <PopupMenuEntry<TerminalVisualStyle>>[
        for (final TerminalVisualStyle s in TerminalVisualStyle.values)
          PopupMenuItem<TerminalVisualStyle>(
            key: ValueKey<String>('desktop-vista-${s.id}'),
            value: s,
            height: 42,
            child: Row(
              children: <Widget>[
                Icon(Icons.check_rounded, size: 14, color: s == vista ? pal.brand : Colors.transparent),
                const SizedBox(width: 8),
                Flexible(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        s.label,
                        style: TextStyle(
                          fontFamily: Orbita.sans,
                          fontSize: 12.5,
                          fontWeight: s == vista ? FontWeight.w600 : FontWeight.w500,
                          color: pal.text,
                        ),
                      ),
                      Text(
                        s.subtitle,
                        style: TextStyle(fontFamily: Orbita.sans, fontSize: 10.5, color: pal.dim),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
      ],
    );
    if (picked != null) onVista(picked);
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    return Material(
      type: MaterialType.transparency,
      child: Tooltip(
        message: 'Vista del terminal: ${vista.label}',
        child: InkWell(
          key: const ValueKey<String>('desktop-term-vista'),
          onTap: () => unawaited(_open(context)),
          borderRadius: BorderRadius.circular(5),
          hoverColor: pal.text.withValues(alpha: 0.10),
          focusColor: pal.text.withValues(alpha: 0.16),
          child: Padding(
            padding: const EdgeInsets.all(4),
            child: Icon(Icons.tune_rounded, size: 14, color: pal.dim),
          ),
        ),
      ),
    );
  }
}
