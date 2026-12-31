import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart' show kPrimaryButton;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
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
import '../notifications/handoff_progress_strip.dart';
import '../notifications/pane_guard.dart';
import 'context_guard_banner.dart';
import 'desktop_audio.dart';
import 'pane_header_bar.dart';
import 'terminal_links.dart';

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

String _resolveTmuxExecutable() {
  if (Platform.isMacOS) {
    for (final String candidate in const <String>[
      '/opt/homebrew/bin/tmux',
      '/usr/local/bin/tmux',
      '/usr/bin/tmux',
    ]) {
      if (File(candidate).existsSync()) return candidate;
    }
  }
  return 'tmux';
}

Map<String, String> _desktopPtyEnvironment() {
  final Map<String, String> env = Map<String, String>.from(Platform.environment);
  if (Platform.isMacOS) {
    final String home = env['HOME'] ?? '';
    final String base = env['PATH'] ?? '/usr/bin:/bin:/usr/sbin:/sbin';
    final List<String> extra = <String>[
      if (home.isNotEmpty) '$home/.local/bin',
      if (home.isNotEmpty) '$home/.cargo/bin',
      '/opt/homebrew/bin',
      '/usr/local/bin',
    ];
    final List<String> parts = base.split(':').where((String s) => s.isNotEmpty).toList();
    for (final String dir in extra.reversed) {
      if (!parts.contains(dir)) parts.insert(0, dir);
    }
    env['PATH'] = parts.join(':');
  }
  env['TERM'] = 'xterm-256color';
  env['COLORTERM'] = 'truecolor';
  env['LANG'] = env['LANG']?.isNotEmpty == true ? env['LANG']! : 'en_US.UTF-8';
  return env;
}

DesktopPtyHandle _defaultTmuxPtyStarter({
  required String session,
  required int rows,
  required int cols,
}) {
  // Attaches as a passive client (`tmux attach-session -t =<session>`).
  // Killing only this client on dispose detaches cleanly without ever closing
  // or altering the underlying tmux session.
  final Pty pty = Pty.start(
    _resolveTmuxExecutable(),
    arguments: <String>['attach-session', '-t', '=$session'],
    rows: rows.clamp(kPtyMinRows, kPtyMaxRows),
    columns: cols.clamp(kPtyMinCols, kPtyMaxCols),
    environment: _desktopPtyEnvironment(),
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
    this.showAllPanes = true,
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
    this.onTmuxActivePaneChanged,
    this.onPtyExit,
    this.openTarget,
  });

  final String session;
  final String? pane;
  final String? label;

  /// Optional test hook to avoid spawning real tmux processes in unit tests.
  final DesktopPtyStarter? ptyStarter;

  /// Optional test hook: what opens a link or a path, instead of handing it
  /// to the desktop (`xdg-open`).
  final Future<bool> Function(String target)? openTarget;

  /// Optional test hook overriding `POST /terminal-panes` geometry lookup.
  final TmuxPaneGeometryLoader? paneGeometryLoader;

  /// Optional M5 pane chrome metadata.
  final PaneRow? paneRow;
  final GuardHealth? guardHealth;
  final PaneGuardInfo? guardInfo;

  /// Total tmux split panes inside this terminal viewport. When `> 1` and
  /// [showAllPanes] is true, [ContextGuardBanner] renders independent per-split
  /// Handoff/Guard bars anchored to each tmux split-pane rectangle. When
  /// [showAllPanes] is false (focus mode), tmux zooms into the selected [pane]
  /// so only that pane fills the viewport.
  final int splitPaneCount;
  final bool showAllPanes;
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

  /// Fired when tmux's active pane inside a multi-pane session changes (e.g.
  /// the user clicked directly inside another split in the terminal or used
  /// tmux keys), keeping the host shell's sub-tabs and header actions locked
  /// to the exact pane the user is focused on.
  final ValueChanged<String>? onTmuxActivePaneChanged;

  /// Fired when the live tmux attach PTY exits on its own (not on widget
  /// dispose or manual reconnect). Lets the host refresh `/tabs` & `/session-feed`
  /// immediately so a terminated session does not stay stuck on `[exited]`.
  final VoidCallback? onPtyExit;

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
  Timer? _pointerPaneSyncTimer;
  Timer? _suppressSyncTimer;
  bool _suppressActiveSync = false;
  bool _loadingPanes = false;

  /// The view's state: where a pointer position falls on the cell grid.
  final GlobalKey<TerminalViewState> _viewKey = GlobalKey<TerminalViewState>(debugLabel: 'desktop-native-term-view');

  /// A web link is under the pointer and Ctrl is down: the click opens it.
  /// Drives the hand cursor; only its flips rebuild the view, never the pane.
  final ValueNotifier<bool> _linkHot = ValueNotifier<bool>(false);

  /// The link the pointer has rested on, for the «Ctrl+clic» note; [top]
  /// when the pointer is in the lower half and the note must not cover it.
  final ValueNotifier<({String url, bool top})?> _linkHint = ValueNotifier<({String url, bool top})?>(null);

  /// The pointer is over the terminal: the Ctrl key and the screen contents
  /// are watched only meanwhile.
  bool _pointerIn = false;
  Offset? _hoverAt;
  CellOffset? _hoverCell;
  bool _hoverLow = false;
  bool _linkCheckQueued = false;

  /// The link under the pointer: its tint and the two anchors that hold it.
  String? _hoverUrl;
  TerminalHighlight? _hoverMark;
  CellAnchor? _hoverA;
  CellAnchor? _hoverB;
  Timer? _linkHintTimer;

  /// Where the primary button went down, to tell a click from a drag.
  Offset? _clickFrom;
  String? _openedTarget;
  DateTime? _openedAt;

  /// Movement a click may have; beyond it the mouse is dragging a selection.
  static const double _clickSlop = 2.0;
  static const Duration _reopenAfter = Duration(milliseconds: 500);

  /// The pointer rests this long on a link before the note shows.
  static const Duration _linkHintDelay = Duration(milliseconds: 500);

  /// Rows read on each side of the pointer's when a line is soft-wrapped: a
  /// link of up to eight rows is always read whole.
  static const int _wrapReach = 7;

  static final RegExp _pathRe = RegExp(r'(?:file://)?(/[A-Za-z0-9._/@+\-]+(?::\d+(?::\d+)?)?)');

  /// False while the shell keeps this pane mounted but hidden (another tab or
  /// the chat is on screen): read from `TickerMode`. Hidden, the pane keeps its
  /// PTY and its screen up to date, but stops its cursor blink and its pane
  /// geometry poll, takes no focus and does not touch the clipboard.
  bool _shown = true;
  bool _blinkListening = false;
  final ValueNotifier<bool> _cursorDim = ValueNotifier<bool>(false);

  void _onBlinkClock() {
    final bool dim = ((SteppedPulseClock.instance.tick ~/ 2) % 2) == 1;
    if (dim != _cursorDim.value) _cursorDim.value = dim;
  }

  void _setBlinkListening(bool active) {
    if (active == _blinkListening) return;
    _blinkListening = active;
    if (active) {
      SteppedPulseClock.instance.addListener(_onBlinkClock);
      _onBlinkClock();
    } else {
      SteppedPulseClock.instance.removeListener(_onBlinkClock);
      if (_cursorDim.value) _cursorDim.value = false;
    }
  }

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
      if (widget.splitPaneCount > 1) {
        unawaited(_syncTmuxZoomState());
      }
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
        widget.onPtyExit?.call();
      }));
      if (widget.splitPaneCount > 1 || (widget.pane != null && widget.pane!.startsWith('%') && widget.canCloseSplit)) {
        unawaited(_syncTmuxZoomState());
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
  // for a frame with nothing to show for it, so hidden output is gathered and
  // written a couple of times a second; coming back on screen writes it at once.
  StringBuffer? _hiddenOut;
  Timer? _hiddenFlush;
  static const Duration _hiddenFlushEvery = Duration(milliseconds: 400);
  static const int _hiddenFlushChars = 256 * 1024;

  // Visible PTY burst coalescing: multiple rapid chunks arriving inside a single
  // display frame (e.g. `cat` / builds / streaming logs without DEC 2026) are
  // merged and flushed once on the next vsync frame instead of repainting 30×.
  StringBuffer? _liveOut;
  bool _liveFlushScheduled = false;
  static const int _liveFlushImmediateChars = 64 * 1024;

  void _safeWriteTerminal(String text) {
    if (text.isEmpty) return;
    try {
      _terminal.write(text);
    } on RangeError {
      // Transient xterm buffer index mismatch during rapid tmux resize/redraw.
    }
  }

  void _flushLiveOutput() {
    _liveFlushScheduled = false;
    final StringBuffer? held = _liveOut;
    _liveOut = null;
    if (held != null && held.isNotEmpty) _safeWriteTerminal(held.toString());
  }

  void _dropLiveOutput() {
    _liveFlushScheduled = false;
    _liveOut = null;
  }

  void _flushHiddenOutput() {
    _hiddenFlush?.cancel();
    _hiddenFlush = null;
    final StringBuffer? held = _hiddenOut;
    _hiddenOut = null;
    if (held != null && held.isNotEmpty) _safeWriteTerminal(held.toString());
  }

  void _dropHiddenOutput() {
    _hiddenFlush?.cancel();
    _hiddenFlush = null;
    _hiddenOut = null;
  }

  void _onPtyText(String text) {
    if (_shown || !_connected) {
      _flushHiddenOutput();
      if (!_connected) {
        // First connect frame: write immediately so initial prompt paints at once.
        _flushLiveOutput();
        _safeWriteTerminal(text);
      } else {
        final StringBuffer buf = _liveOut ??= StringBuffer();
        buf.write(text);
        if (buf.length >= _liveFlushImmediateChars) {
          _flushLiveOutput();
        } else if (!_liveFlushScheduled) {
          _liveFlushScheduled = true;
          SchedulerBinding.instance.scheduleFrameCallback((_) {
            if (!mounted) return;
            _flushLiveOutput();
          });
        }
      }
    } else {
      _flushLiveOutput();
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

  /// Synchronizes tmux focus & zoom with [widget.pane] and [widget.showAllPanes]:
  /// - In focus mode (`!showAllPanes`), selects [widget.pane] and zooms tmux so
  ///   ONLY that pane is shown (never exploding all splits at once).
  /// - In «Ver todos» mode (`showAllPanes`), ensures tmux is unzoomed so all
  ///   native splits render side by side.
  Future<void> _syncTmuxZoomState() async {
    final String? pane = widget.pane;
    final bool wantZoom = !widget.showAllPanes && widget.splitPaneCount > 1;
    if (pane != null && pane.startsWith('%')) {
      await _focusTmuxPane(pane, zoom: wantZoom);
      return;
    }
    final ComandosApi? api = sl.maybe<Connection>()?.api;
    if (api == null || _pty == null || widget.splitPaneCount <= 1) return;
    try {
      await api.request(
        'POST',
        '/terminal-panes',
        body: <String, Object?>{
          'session': widget.session,
          'action': wantZoom ? 'zoom' : 'unzoom',
        },
      );
      if (mounted && widget.showAllPanes) {
        unawaited(_refreshTmuxPanes());
      }
    } catch (_) {
      // Best-effort zoom sync.
    }
  }

  /// Focuses [pane] directly in tmux (`select-pane -t <pane>` via
  /// `POST /terminal-panes`) and applies idempotent [zoom] when provided.
  Future<void> _focusTmuxPane(String pane, {bool? zoom}) async {
    final ComandosApi? api = sl.maybe<Connection>()?.api;
    final DesktopPtyHandle? pty = _pty;
    if (api == null || pty == null || pane.isEmpty) return;
    _suppressActiveSync = true;
    _suppressSyncTimer?.cancel();
    _suppressSyncTimer = Timer(const Duration(milliseconds: 1200), () {
      _suppressActiveSync = false;
      _suppressSyncTimer = null;
    });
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
      await api.request(
        'POST',
        '/terminal-panes',
        body: <String, Object?>{
          'session': widget.session,
          'action': 'select',
          'pane': matched['id'],
          'identity': matched['identity'],
          'zoom': ?zoom,
        },
      );
      if (mounted && identical(_pty, pty) && widget.showAllPanes) {
        unawaited(_refreshTmuxPanes());
      }
    } catch (_) {
      // Best-effort pane focus.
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
    _dropLiveOutput();
    unawaited(_outSub?.cancel());
    _outSub = null;
    final DesktopPtyHandle? pty = _pty;
    _pty = null;
    pty?.kill();
  }

  void _syncPanePolling() {
    _panePollTimer?.cancel();
    _panePollTimer = null;
    final bool multiVisible = widget.splitPaneCount > 1 && widget.showAllPanes;
    if (multiVisible && _shown) {
      unawaited(_refreshTmuxPanes());
      _panePollTimer = Timer.periodic(const Duration(milliseconds: 2500), (_) {
        if (mounted && _shown && widget.splitPaneCount > 1 && widget.showAllPanes) {
          unawaited(_refreshTmuxPanes());
        }
      });
    } else if (!multiVisible && _tmuxPanes.isNotEmpty) {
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
      if (!_suppressActiveSync && loaded.length > 1) {
        final TmuxPaneGeometry? activeTmux = loaded.where((TmuxPaneGeometry p) => p.active).firstOrNull;
        if (activeTmux != null && activeTmux.id.startsWith('%') && activeTmux.id != widget.pane) {
          widget.onTmuxActivePaneChanged?.call(activeTmux.id);
        }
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
  /// Effective font size combining user preference and the active terminal view
  /// preset delta (e.g., `+1.5px` in Lectura, `-1.0px` in Compacto).
  static double _effectiveFontSize(DesktopTerminalPrefs prefs, TerminalVisualStyle vista) =>
      (prefs.fontSize + vista.nativeFontDelta).clamp(9.0, 28.0);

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
          fontSize: _effectiveFontSize(prefs, vista),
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

  Size? _cell;
  Object? _cellFor;

  /// [_measureCellSize], laid out once per font, zoom and pixel ratio: with
  /// splits it is asked on every build.
  Size _cellSize(
    DesktopTerminalPrefs prefs,
    TerminalVisualStyle vista,
    TextScaler scaler,
    double devicePixelRatio,
  ) {
    final Object key = (
      prefs.fontFamily,
      _effectiveFontSize(prefs, vista),
      vista.nativeLineHeight,
      scaler,
      devicePixelRatio,
    );
    final Size? cached = _cell;
    if (cached != null && _cellFor == key) return cached;
    _cellFor = key;
    return _cell = _measureCellSize(prefs, vista, scaler, devicePixelRatio);
  }

  DesktopPalette? _themePalette;
  TerminalVisualStyle? _themeVista;
  TerminalTheme? _baseTheme;
  TerminalTheme? _dimCursorTheme;

  /// Builds a cached [TerminalTheme] tailored to both [pal] and [vista].
  /// xterm drops its whole glyph cache when it gets an unseen theme instance,
  /// so both steady and dim-cursor themes are built once per `(pal, vista)`
  /// pair — zero per-frame allocation and zero PTY slowdown.
  TerminalTheme _terminalTheme(DesktopPalette pal, TerminalVisualStyle vista, {bool dimCursor = false}) {
    if (_baseTheme == null || _themePalette != pal || _themeVista != vista) {
      _themePalette = pal;
      _themeVista = vista;
      final TerminalTheme raw = pal.toTerminalTheme();
      if (vista == TerminalVisualStyle.linear) {
        _baseTheme = raw;
      } else {
        final bool light = pal.isLight;
        final Color targetBg = vista.contrastBoost
            ? (light ? const Color(0xFFFFFFFF) : const Color(0xFF06080C))
            : vista.warmTone
                ? (light ? const Color(0xFFFAF7F2) : const Color(0xFF13161E))
                : Color.lerp(raw.background, light ? vista.lightSurface : vista.surface, 0.55) ?? raw.background;
        final Color targetFg = vista.contrastBoost
            ? (light ? const Color(0xFF090C12) : const Color(0xFFF6F8FC))
            : vista.warmTone
                ? (light ? const Color(0xFF1F232B) : const Color(0xFFE7E3D8))
                : raw.foreground;
        final Color targetCursor = vista.contrastBoost ? pal.brand : raw.cursor;
        final Color targetSelection = vista.contrastBoost
            ? pal.brand.withValues(alpha: light ? 0.28 : 0.38)
            : raw.selection;
        _baseTheme = TerminalTheme(
          cursor: targetCursor,
          selection: targetSelection,
          foreground: targetFg,
          background: targetBg,
          black: raw.black,
          red: raw.red,
          green: raw.green,
          yellow: raw.yellow,
          blue: raw.blue,
          magenta: raw.magenta,
          cyan: raw.cyan,
          white: raw.white,
          brightBlack: vista.contrastBoost ? (light ? const Color(0xFF475569) : const Color(0xFF94A3B8)) : raw.brightBlack,
          brightRed: raw.brightRed,
          brightGreen: raw.brightGreen,
          brightYellow: raw.brightYellow,
          brightBlue: raw.brightBlue,
          brightMagenta: raw.brightMagenta,
          brightCyan: raw.brightCyan,
          brightWhite: vista.contrastBoost ? (light ? const Color(0xFF0F172A) : const Color(0xFFFFFFFF)) : raw.brightWhite,
          searchHitBackground: raw.searchHitBackground,
          searchHitBackgroundCurrent: raw.searchHitBackgroundCurrent,
          searchHitForeground: raw.searchHitForeground,
        );
      }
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
      // The tint and its anchors belong to the controller and the buffer
      // that go away here.
      _forgetLinkHover();
      if (_pointerIn) _terminal.removeListener(_queueLinkCheck);
      _controller.dispose();
      _retireTerminal();
      _initTerminal();
      if (_pointerIn) _terminal.addListener(_queueLinkCheck);
      // The new terminal is laid out in the build that follows; the attach
      // starts once its size is known.
      _connect(silent: true);
      _syncPanePolling();
    } else {
      final bool paneChanged = old.pane != widget.pane && widget.pane != null && widget.pane!.startsWith('%');
      final bool allChanged = old.showAllPanes != widget.showAllPanes;
      final bool countBecameMulti = old.splitPaneCount <= 1 && widget.splitPaneCount > 1;
      if (_shown && (paneChanged || allChanged || countBecameMulti)) {
        unawaited(_syncTmuxZoomState());
      }
      if (old.splitPaneCount != widget.splitPaneCount || allChanged) {
        _syncPanePolling();
      } else if (widget.splitPaneCount > 1 && widget.showAllPanes && old.splitGuards.length != widget.splitGuards.length) {
        unawaited(_refreshTmuxPanes());
      }
    }
  }

  @override
  void dispose() {
    _panePollTimer?.cancel();
    _resizeGeomDebounce?.cancel();
    _pointerPaneSyncTimer?.cancel();
    _suppressSyncTimer?.cancel();
    _disconnect();
    // No exit event reaches a pane unmounted under the pointer.
    _leaveLinks();
    _retireTerminal();
    _controller.dispose();
    _linkHot.dispose();
    _linkHint.dispose();
    _setBlinkListening(false);
    _cursorDim.dispose();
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

  static const ({String? url, String? path}) _noTarget = (url: null, path: null);

  TerminalRowText _rowText(BufferLine line) => TerminalRowText.fromCells(line.length, line.getCodePoint, line.getWidth);

  // How a row carries on the line of the one above it.
  static const int _wrapNone = 0;

  /// The terminal wrapped it: certain.
  static const int _wrapFlag = 1;

  /// No wrap flag, but the row above is written up to the last column and
  /// this one starts at the first with something a link can hold.
  static const int _wrapGuess = 2;

  /// How [lower] carries on the line of [upper].
  ///
  /// tmux places every row with cursor moves, so a line it wrapped carries
  /// no wrap flag and can only be guessed from the edge. The guess is made
  /// only while the window is a single pane as wide as the view: with panes
  /// side by side the last column belongs to the right one and the first to
  /// the left one, so a link of the right pane would get text of the left
  /// one glued to it, and opening another address is worse than not joining
  /// (there only the wrap flag counts). The pane count is the shell's
  /// ([NativeTerminalPane.splitPaneCount]) and the rectangles are tmux's
  /// ([_tmuxPanes]): a split made from the keyboard is known a moment later,
  /// and a zoomed pane still counts as several.
  ///
  /// [terminalLinkRun] then keeps a guess only where a link is cut by the
  /// edge. What is left: one pane, a link that ends exactly on the last
  /// column and text right under it at the first column read as one link
  /// (`https://x.dev/abc` over `Done.`). The tint shows, before the click,
  /// exactly the cells of what will open.
  int _carries(BufferLine upper, BufferLine lower) {
    if (lower.isWrapped) return _wrapFlag;
    if (widget.splitPaneCount > 1 || _tmuxPanes.length > 1) return _wrapNone;
    final int last = _terminal.viewWidth - 1;
    if (last < 1 || upper.length <= last || lower.length == 0) return _wrapNone;
    return terminalLinkInk(upper.getCodePoint(last)) && terminalLinkGoesOn(lower.getCodePoint(0))
        ? _wrapGuess
        : _wrapNone;
  }

  /// What is written at [cell]: the rows of its soft-wrapped line (from
  /// buffer row [first]), the position of the cell in them, and the web link
  /// there if any.
  ({List<TerminalRowText> rows, int first, int row, int col, TerminalLink? link})? _scanCell(CellOffset cell) {
    final lines = _terminal.buffer.lines;
    final int y = cell.y;
    if (y < 0 || y >= lines.length) return null;
    bool guess = false;
    int first = y;
    while (first > 0 && y - first < _wrapReach) {
      final int how = _carries(lines[first - 1], lines[first]);
      if (how == _wrapNone) break;
      guess = guess || how == _wrapGuess;
      first--;
    }
    int last = y;
    while (last + 1 < lines.length && last - y < _wrapReach) {
      final int how = _carries(lines[last], lines[last + 1]);
      if (how == _wrapNone) break;
      guess = guess || how == _wrapGuess;
      last++;
    }
    List<TerminalRowText> rows = <TerminalRowText>[for (int i = first; i <= last; i++) _rowText(lines[i])];
    List<String> texts = <String>[for (final TerminalRowText r in rows) r.text];
    // More of the line lies below what was read: a link that runs to the
    // end of it is cut, and half a link is not opened.
    bool moreBelow = last + 1 < lines.length && _carries(lines[last], lines[last + 1]) != _wrapNone;
    if (guess) {
      // Rows joined by a guess stay joined only where a link crosses them.
      final ({int first, int last}) run = terminalLinkRun(
        texts,
        <bool>[for (int i = first; i < last; i++) !lines[i + 1].isWrapped],
        y - first,
      );
      if (run.last < rows.length - 1) moreBelow = false;
      if (run.first > 0 || run.last < rows.length - 1) {
        rows = rows.sublist(run.first, run.last + 1);
        texts = texts.sublist(run.first, run.last + 1);
        first += run.first;
      }
    }
    final int row = y - first;
    if (row < 0 || row >= rows.length) return null;
    final int col = rows[row].indexOfCell(cell.x);
    final TerminalLink? link = terminalLinkAt(texts, row, col, moreBelow: moreBelow);
    return (rows: rows, first: first, row: row, col: col, link: link);
  }

  ({String? url, String? path}) _detectTargetAtCell(CellOffset? cell) {
    if (cell == null) return _noTarget;
    final ({List<TerminalRowText> rows, int first, int row, int col, TerminalLink? link})? scan = _scanCell(cell);
    if (scan == null) return _noTarget;
    final TerminalLink? link = scan.link;
    if (link != null) return (url: link.url, path: null);
    final List<String> texts = <String>[for (final TerminalRowText r in scan.rows) r.text];
    // On the punctuation after a link, or on a link too long to read whole:
    // its `//host/path` must not pass for a file path.
    if (terminalUrlCovers(texts, scan.row, scan.col)) return _noTarget;
    final String line = texts[scan.row];
    for (final RegExpMatch m in _pathRe.allMatches(line)) {
      if (scan.col >= m.start && scan.col <= m.end) {
        return (url: null, path: m.group(1));
      }
    }
    return _noTarget;
  }

  Future<bool> _open(String target) => (widget.openTarget ?? DesktopAudio.openExternal)(target);

  /// Opens [target]. When the desktop cannot, a click that does nothing
  /// would leave the person with no link: it is copied and they are told,
  /// with the whole of it, as the chat does.
  Future<void> _openOrCopy(String target, {required bool isFile}) async {
    bool ok;
    try {
      ok = await _open(target);
    } catch (_) {
      ok = false;
    }
    if (ok || !mounted) return;
    bool copied = true;
    try {
      await Clipboard.setData(ClipboardData(text: target));
    } catch (_) {
      copied = false;
    }
    if (!mounted) return;
    final String what = isFile ? 'ruta copiada' : 'enlace copiado';
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(copied ? 'No se pudo abrir · $what: $target' : 'No se pudo abrir: $target')));
  }

  // Ctrl+click is read from the raw pointer, not from the view's tap
  // callback: the vendored xterm never calls `TerminalView.onTapUp`, and a
  // program that takes the mouse (tmux with `mouse on`) would get the tap
  // first anyway.
  void _onLinkPointerDown(PointerDownEvent event) {
    _clickFrom = event.buttons == kPrimaryButton ? event.position : null;
    if (event.buttons == kPrimaryButton && widget.splitPaneCount > 1) {
      // Clicking directly inside another tmux split switches tmux's active
      // pane: sync our host shell's activePane right after tmux processes it.
      _suppressActiveSync = false;
      _suppressSyncTimer?.cancel();
      _suppressSyncTimer = null;
      final CellOffset? cell = _cellAt(event.position);
      if (cell != null && _tmuxPanes.length > 1) {
        final int relY = cell.y - (_terminal.buffer.height - _terminal.viewHeight).clamp(0, _terminal.buffer.height);
        for (final TmuxPaneGeometry p in _tmuxPanes) {
          if (cell.x >= p.left && cell.x < p.left + p.width && relY >= p.top && relY < p.top + p.height) {
            if (p.id.startsWith('%') && p.id != widget.pane) {
              widget.onTmuxActivePaneChanged?.call(p.id);
            }
            break;
          }
        }
      }
      _pointerPaneSyncTimer?.cancel();
      _pointerPaneSyncTimer = Timer(const Duration(milliseconds: 140), () {
        if (mounted && _shown && widget.splitPaneCount > 1) {
          unawaited(_refreshTmuxPanes());
        }
      });
    }
  }

  void _onLinkPointerUp(PointerUpEvent event) {
    final Offset? from = _clickFrom;
    _clickFrom = null;
    // A press that travelled is a selection drag, not a click.
    if (from == null || (event.position - from).distance > _clickSlop) return;
    final bool linkMod = Platform.isMacOS
        ? (HardwareKeyboard.instance.isMetaPressed || HardwareKeyboard.instance.isControlPressed)
        : HardwareKeyboard.instance.isControlPressed;
    if (!linkMod) return;
    final ({String? url, String? path}) hit = _detectTargetAtCell(_cellAt(event.position));
    final String? target = hit.url ?? hit.path;
    if (target == null || target.isEmpty) return;
    // The second click of a double click does not open it twice.
    final DateTime now = DateTime.now();
    final DateTime? last = _openedAt;
    if (target == _openedTarget && last != null && now.difference(last) < _reopenAfter) return;
    _openedTarget = target;
    _openedAt = now;
    unawaited(_openOrCopy(target, isFile: hit.url == null));
  }

  CellOffset? _cellAt(Offset global) {
    final TerminalViewState? view = _viewKey.currentState;
    if (view == null || !view.mounted) return null;
    return view.renderTerminal.getCellOffset(view.renderTerminal.globalToLocal(global));
  }

  void _onLinkEnter(PointerEnterEvent event) {
    if (_pointerIn) return;
    _pointerIn = true;
    // Ctrl pressed or released without moving the mouse flips the cursor;
    // the screen changing under a still pointer moves or drops the tint.
    HardwareKeyboard.instance.addHandler(_onLinkKey);
    _terminal.addListener(_queueLinkCheck);
  }

  void _onLinkHover(PointerHoverEvent event) {
    _hoverAt = event.position;
    final TerminalViewState? view = _viewKey.currentState;
    if (view == null || !view.mounted) return;
    final Offset local = view.renderTerminal.globalToLocal(event.position);
    final CellOffset cell = view.renderTerminal.getCellOffset(local);
    if (cell != _hoverCell) {
      _hoverCell = cell;
      _hoverLow = local.dy > view.renderTerminal.size.height / 2;
      _syncLinkMark();
    }
    _syncLinkHot();
  }

  void _onLinkExit(PointerExitEvent event) => _leaveLinks();

  bool _onLinkKey(KeyEvent event) {
    _syncLinkHot();
    return false;
  }

  /// The pointer left (or the pane is going away): nothing stays tinted and
  /// nothing stays listening.
  void _leaveLinks() {
    if (_pointerIn) {
      _pointerIn = false;
      HardwareKeyboard.instance.removeHandler(_onLinkKey);
      _terminal.removeListener(_queueLinkCheck);
    }
    _hoverAt = null;
    _forgetLinkHover();
  }

  void _forgetLinkHover() {
    _hoverCell = null;
    _dropLinkMark();
    _syncLinkHot();
  }

  /// The screen scrolled or was redrawn under a pointer that did not move:
  /// what it rests on is read again, once, after the frame that shows it.
  void _queueLinkCheck() {
    if (_linkCheckQueued) return;
    _linkCheckQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _linkCheckQueued = false;
      final Offset? at = _hoverAt;
      if (!mounted || !_pointerIn || at == null) return;
      _hoverCell = _cellAt(at);
      _syncLinkMark();
      _syncLinkHot();
    });
  }

  /// Tints the link under [_hoverCell]; the tint is rebuilt only when the
  /// link or its place changes, not while the pointer moves along it.
  void _syncLinkMark() {
    final CellOffset? cell = _hoverCell;
    final ({List<TerminalRowText> rows, int first, int row, int col, TerminalLink? link})? scan =
        cell == null ? null : _scanCell(cell);
    final TerminalLink? link = scan?.link;
    if (scan == null || link == null) {
      _dropLinkMark();
      return;
    }
    final lines = _terminal.buffer.lines;
    final int fromIdx = scan.first + link.startRow;
    final int toIdx = scan.first + link.endRow;
    if (fromIdx < 0 ||
        fromIdx >= lines.length ||
        toIdx < 0 ||
        toIdx >= lines.length ||
        link.startRow < 0 ||
        link.startRow >= scan.rows.length ||
        link.endRow < 0 ||
        link.endRow >= scan.rows.length) {
      _dropLinkMark();
      return;
    }
    final BufferLine from = lines[fromIdx];
    final BufferLine to = lines[toIdx];
    final int fromX = scan.rows[link.startRow].cellOfIndex(link.startCol);
    final int toX = scan.rows[link.endRow].cellOfIndex(link.endCol);
    final CellAnchor? a = _hoverA;
    final CellAnchor? b = _hoverB;
    if (_hoverMark != null &&
        _hoverUrl == link.url &&
        a != null &&
        b != null &&
        identical(a.line, from) &&
        a.x == fromX &&
        identical(b.line, to) &&
        b.x == toX) {
      return;
    }
    _dropLinkMark();
    final CellAnchor p1 = from.createAnchor(fromX);
    final CellAnchor p2 = to.createAnchor(toX);
    _hoverUrl = link.url;
    _hoverA = p1;
    _hoverB = p2;
    _hoverMark = _controller.highlight(
      p1: p1,
      p2: p2,
      color: DesktopPalette.of(context).brand.withValues(alpha: 0.22),
    );
    _linkHintTimer = Timer(_linkHintDelay, () {
      _linkHintTimer = null;
      final String? url = _hoverUrl;
      if (mounted && url != null) _linkHint.value = (url: url, top: _hoverLow);
    });
  }

  void _dropLinkMark() {
    _linkHintTimer?.cancel();
    _linkHintTimer = null;
    _linkHint.value = null;
    final TerminalHighlight? mark = _hoverMark;
    if (mark == null) return;
    _hoverMark = null;
    _hoverUrl = null;
    mark.dispose();
    _hoverA?.dispose();
    _hoverB?.dispose();
    _hoverA = null;
    _hoverB = null;
  }

  /// Hand cursor only with a link under the pointer and Ctrl down. Meanwhile
  /// the click is kept from the program in the terminal: under tmux with the
  /// mouse on it would take it and the link would never open.
  void _syncLinkHot() {
    final bool linkMod = Platform.isMacOS
        ? (HardwareKeyboard.instance.isMetaPressed || HardwareKeyboard.instance.isControlPressed)
        : HardwareKeyboard.instance.isControlPressed;
    final bool hot = _hoverMark != null && linkMod;
    if (hot == _linkHot.value) return;
    _linkHot.value = hot;
    _controller.setSuspendPointerInput(hot);
  }

  bool _contextMenuOpen = false;

  Future<void> _showContextMenu(Offset pos, [CellOffset? cellOffset]) async {
    if (!mounted || _contextMenuOpen) return;
    _contextMenuOpen = true;
    try {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      final DesktopPalette pal = DesktopPalette.of(context);
      final RenderBox? overlay = Overlay.maybeOf(context)?.context.findRenderObject() as RenderBox?;
      final Size screen = overlay?.size ?? MediaQuery.sizeOf(context);
      final String sel = _selectedText().trim();
      final ({String? url, String? path}) atCell = sel.isEmpty ? _detectTargetAtCell(cellOffset) : (url: null, path: null);
      final String? detectedUrl = firstTerminalUrl(sel) ?? atCell.url;
      final String? detectedPath = detectedUrl == null ? (_pathRe.firstMatch(sel)?.group(1) ?? atCell.path) : null;
      final double dx = pos.dx.clamp(12.0, (screen.width - 12.0).clamp(12.0, double.infinity));
      final double dy = pos.dy.clamp(12.0, (screen.height - 12.0).clamp(12.0, double.infinity));

      final String? action = await showMenu<String>(
        context: context,
        color: pal.panel2,
        position: RelativeRect.fromLTRB(
          dx,
          dy,
          (screen.width - dx).clamp(0.0, screen.width),
          (screen.height - dy).clamp(0.0, screen.height),
        ),
        items: <PopupMenuEntry<String>>[
          if (sel.isNotEmpty)
            PopupMenuItem<String>(
              value: 'copy',
              child: Text(Platform.isMacOS ? 'Copiar selección (⌘C)' : 'Copiar selección (Ctrl+Shift+C)'),
            ),
          PopupMenuItem<String>(
            value: 'paste',
            child: Text(Platform.isMacOS ? 'Pegar (⌘V)' : 'Pegar (Ctrl+Shift+V)'),
          ),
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
          if (detectedUrl != null) await _openOrCopy(detectedUrl, isFile: false);
        case 'copy_link':
          if (detectedUrl != null) await Clipboard.setData(ClipboardData(text: detectedUrl));
        case 'open_path':
          if (detectedPath != null) await _openOrCopy(detectedPath, isFile: true);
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
    } finally {
      _contextMenuOpen = false;
    }
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final bool ctrl = HardwareKeyboard.instance.isControlPressed;
    final bool meta = HardwareKeyboard.instance.isMetaPressed;
    final bool shift = HardwareKeyboard.instance.isShiftPressed;
    final bool alt = HardwareKeyboard.instance.isAltPressed;
    final bool macCmd = Platform.isMacOS && meta && !ctrl && !alt;
    if (macCmd) {
      if (event.logicalKey == LogicalKeyboardKey.keyC && _selectedText().isNotEmpty) {
        unawaited(_copySelection());
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.keyV) {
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
    }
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
        final TerminalTheme baseTermTheme = _terminalTheme(pal, vista);
        final TerminalTheme dimTermTheme = _terminalTheme(pal, vista, dimCursor: true);
        final TerminalCursorType cursorType = switch (prefs.cursorStyle) {
          DesktopCursorStyle.block => TerminalCursorType.block,
          DesktopCursorStyle.ibeam => TerminalCursorType.verticalBar,
          DesktopCursorStyle.underline => TerminalCursorType.underline,
        };
        final bool still = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
        final TerminalStyle termStyle = TerminalStyle(
          fontFamily: prefs.fontFamily,
          fontSize: _effectiveFontSize(prefs, vista),
          height: vista.nativeLineHeight,
          fontFeatures: <FontFeature>[
            FontFeature('liga', prefs.ligatures ? 1 : 0),
            FontFeature('calt', prefs.ligatures ? 1 : 0),
          ],
          fontFamilyFallback: const <String>[
            'JetBrainsMono Nerd Font Mono',
            'JetBrains Mono',
            'Ubuntu Mono',
            'DejaVu Sans Mono',
            'monospace',
          ],
        );

        Widget buildTerminalView(TerminalTheme activeTheme) => TerminalView(
              _terminal,
              key: _viewKey,
              controller: _controller,
              mouseCursor: _linkHot.value ? SystemMouseCursors.click : SystemMouseCursors.text,
              focusNode: _focusNode,
              autofocus: true,
              theme: activeTheme,
              backgroundOpacity: prefs.opacity,
              cursorType: cursorType,
              hardwareKeyboardOnly: true,
              keyboardAppearance: pal.brightness,
              textStyle: termStyle,
              onKeyEvent: _handleKeyEvent,
              onSecondaryTapUp: (TapUpDetails d, CellOffset cell) => unawaited(_showContextMenu(d.globalPosition, cell)),
            );

        // Same tree shape with or without blink (a kept-alive pane going
        // hidden must not remount the view). Hidden, still or with blink off
        // it listens to nothing, so the shared clock can stop.
        final bool blinking = prefs.cursorBlink && !still && _shown;
        _setBlinkListening(blinking);
        // [_linkHot] flips the mouse cursor, a property of the view itself.
        final Widget view = MouseRegion(
          onEnter: _onLinkEnter,
          onHover: _onLinkHover,
          onExit: _onLinkExit,
          child: Listener(
            onPointerDown: _onLinkPointerDown,
            onPointerUp: _onLinkPointerUp,
            onPointerCancel: (_) => _clickFrom = null,
            // The wheel moves the text under a pointer that stays put.
            onPointerSignal: (_) => _queueLinkCheck(),
            child: ListenableBuilder(
              listenable: blinking ? Listenable.merge(<Listenable>[_cursorDim, _linkHot]) : _linkHot,
              builder: (BuildContext _, Widget? _) {
                return buildTerminalView(blinking && _cursorDim.value ? dimTermTheme : baseTermTheme);
              },
            ),
          ),
        );

        final bool perSplitOverlayMode = widget.splitPaneCount > 1 && widget.showAllPanes;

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
          // Every split gets its own overlay, alert or not: while a handoff
          // runs the server withdraws the pane's alert, and the job's strip
          // (phase, cause, «Reintentar») must stay inside that pane. Each
          // overlay listens to its own pane's job and draws nothing without
          // one.
          final bool wantsBars = perSplitOverlayMode && _tmuxPanes.isNotEmpty;
          final Size measuredCell = wantsBars
              ? _cellSize(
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
                      // How a link under the pointer opens. Never takes the
                      // pointer and never resizes the terminal. After the
                      // per-split bars: one of them must not cover it.
                      Positioned.fill(
                        child: IgnorePointer(
                          child: ValueListenableBuilder<({String url, bool top})?>(
                            valueListenable: _linkHint,
                            builder: (BuildContext _, ({String url, bool top})? hint, Widget? _) => hint == null
                                ? const SizedBox.shrink()
                                : Align(
                                    alignment: hint.top ? Alignment.topLeft : Alignment.bottomLeft,
                                    child: _TerminalLinkHint(url: hint.url, palette: pal),
                                  ),
                          ),
                        ),
                      ),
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
              // The active pane's job when its strip cannot be anchored to
              // its own rectangle (no geometry yet, a sliver of a pane): it
              // spans the top and names its pane, so it cannot be read as
              // the neighbour's.
              Widget unanchored() => Positioned(
                    key: const ValueKey<String>('desktop-split-handoff-unanchored'),
                    top: 0,
                    left: 0,
                    right: 0,
                    child: HandoffPaneStrip(
                      session: widget.session,
                      pane: widget.pane ?? '',
                      palette: pal,
                      dense: true,
                      paneLabel: widget.pane,
                      maxHeight: (maxH * 0.7).clamp(0.0, 240.0),
                    ),
                  );
              if (!perSplitOverlayMode || maxW <= 0 || maxH <= 0) return frame(const <Widget>[]);
              if (!wantsBars) return frame(<Widget>[unanchored()]);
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
              bool activeAnchored = false;
              for (final TmuxPaneGeometry p in _tmuxPanes) {
                final bool firstRow = p.top == 0;
                // First row: the bar lives in the reserved strip. Lower rows:
                // it sits on the tmux separator line above the pane, one cell
                // high, so it covers no terminal text. With no room to
                // reserve, the alert bar is left out; the overlay stays for
                // the pane's handoff strip alone.
                final PaneGuardInfo? info = firstRow && reserve == 0 ? null : widget.splitGuards[p.id];
                final double barH = firstRow ? barMax : cellH.clamp(14.0, barMax);
                final double x = (p.left * cellW).clamp(0.0, maxW);
                final double y = firstRow ? 0.0 : (reserve + (p.top - 1) * cellH).clamp(0.0, maxH);
                final double w = (p.width * cellW).clamp(0.0, maxW - x);
                final double paneH = firstRow ? reserve + p.height * cellH : (p.height + 1) * cellH;
                final double h = paneH.clamp(0.0, maxH - y);
                if (w < 48.0 || h < barH) continue;
                if (p.id == widget.pane) activeAnchored = true;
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
                        // With no alert it still stands for this pane: its
                        // handoff strip is drawn inside this rectangle.
                        session: widget.session,
                        pane: p.id,
                        overlayOnly: true,
                        barHeight: barH,
                        onActionDone: widget.onActionDone,
                      ),
                    ),
                  ),
                );
              }
              if (!activeAnchored) overlays.add(unanchored());
              return frame(overlays);
            },
          );
        }

        // Combine preset inner comfort padding with user prefs padding offset
        // cleanly (8 px is the default in DesktopTerminalPrefs).
        final double userPadDelta = prefs.padding - 8.0;
        final EdgeInsets innerPad = EdgeInsets.symmetric(
          horizontal: (vista.nativeInnerPadding.horizontal / 2 + userPadDelta).clamp(2.0, 44.0),
          vertical: (vista.nativeInnerPadding.vertical / 2 + userPadDelta * 0.5).clamp(2.0, 36.0),
        );
        final Color frameBorderCol = vista.contrastBoost
            ? pal.line2
            : (vista.leftAccent > 0 ? pal.brand.withValues(alpha: 0.45) : pal.line);

        final Widget terminalSurface = Container(
          padding: vista.padding,
          color: pal.bg,
          child: Container(
            padding: innerPad,
            decoration: BoxDecoration(
              color: baseTermTheme.background.withValues(alpha: prefs.opacity),
              borderRadius: BorderRadius.circular(vista.radius),
              border: vista.border == Colors.transparent
                  ? null
                  : Border(
                      top: BorderSide(color: frameBorderCol),
                      right: BorderSide(color: frameBorderCol),
                      bottom: BorderSide(color: frameBorderCol),
                      left: BorderSide(
                        color: vista.leftAccent > 0 ? pal.brand : frameBorderCol,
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
          // With no alert the banner still shows the pane's handoff job.
          // With splits each pane has its own overlay inside the terminal
          // (anchored to its rectangle, or naming its pane when it cannot
          // be), so this one stands for no pane.
          session: widget.session,
          pane: perSplitOverlayMode ? null : widget.pane,
          // Painted over the terminal: a handoff never resizes it.
          pinBody: true,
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
                        onRenameTab: widget.onRenameTab,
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

/// «Ctrl+clic para abrir · enlace», shown after the pointer rests on a link.
class _TerminalLinkHint extends StatelessWidget {
  const _TerminalLinkHint({required this.url, required this.palette});

  final String url;
  final DesktopPalette palette;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = palette;
    return Padding(
      padding: const EdgeInsets.all(6),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: DecoratedBox(
          key: const ValueKey<String>('desktop-term-link-hint'),
          decoration: BoxDecoration(
            color: pal.panel2,
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: pal.line2, width: pal.isContrast ? 1.5 : 1),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  Platform.isMacOS ? '⌘+clic para abrir' : 'Ctrl+clic para abrir',
                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, fontWeight: FontWeight.w600, color: pal.text),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    url,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.dim),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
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

  /// Width the labeled vista pill takes at the end of the pane header row.
  static const double slotWidth = 98;

  final TerminalVisualStyle vista;
  final ValueChanged<TerminalVisualStyle> onVista;

  static IconData _iconFor(TerminalVisualStyle s) => switch (s) {
        TerminalVisualStyle.linear => Icons.terminal_rounded,
        TerminalVisualStyle.editorial => Icons.menu_book_rounded,
        TerminalVisualStyle.studio => Icons.contrast_rounded,
        TerminalVisualStyle.bloques => Icons.view_sidebar_rounded,
        TerminalVisualStyle.zen => Icons.density_small_rounded,
      };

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
            height: 52,
            child: Row(
              children: <Widget>[
                Container(
                  width: 24,
                  height: 22,
                  decoration: BoxDecoration(
                    color: pal.isLight ? s.lightSurface : s.surface,
                    borderRadius: BorderRadius.circular(s.radius == 0 ? 2 : 5),
                    border: Border.all(
                      color: s == vista ? pal.brand : (s.border == Colors.transparent ? pal.line : s.border),
                      width: s == vista ? 1.5 : 1,
                    ),
                  ),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: s.leftAccent > 0
                        ? Container(
                            width: 3,
                            height: 16,
                            margin: const EdgeInsets.only(left: 1),
                            decoration: BoxDecoration(color: pal.brand, borderRadius: BorderRadius.circular(2)),
                          )
                        : Center(
                            child: Icon(_iconFor(s), size: 12, color: s == vista ? pal.brand : s.accent),
                          ),
                  ),
                ),
                const SizedBox(width: 10),
                Flexible(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 230),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Flexible(
                              child: Text(
                                s.label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontFamily: Orbita.sans,
                                  fontSize: 12.5,
                                  fontWeight: s == vista ? FontWeight.w700 : FontWeight.w600,
                                  color: pal.text,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                              decoration: BoxDecoration(
                                color: (s == vista ? pal.brand : pal.line).withValues(alpha: s == vista ? 0.16 : 0.45),
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(
                                s.specTag,
                                style: TextStyle(
                                  fontFamily: Orbita.mono,
                                  fontSize: 9.5,
                                  fontWeight: FontWeight.w700,
                                  color: s == vista ? (pal.isLight ? pal.text : pal.brand) : pal.dim,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 1),
                        Text(
                          s.subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontFamily: Orbita.sans, fontSize: 10.5, color: pal.dim),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Icon(Icons.check_rounded, size: 14, color: s == vista ? pal.brand : Colors.transparent),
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
    final bool custom = vista != TerminalVisualStyle.linear;
    return Material(
      type: MaterialType.transparency,
      child: Tooltip(
        message: 'Vista del terminal: ${vista.label} (${vista.specTag}) · clic para cambiar',
        child: InkWell(
          key: const ValueKey<String>('desktop-term-vista'),
          onTap: () => unawaited(_open(context)),
          borderRadius: BorderRadius.circular(6),
          hoverColor: pal.text.withValues(alpha: 0.10),
          focusColor: pal.brand.withValues(alpha: 0.18),
          child: Container(
            height: 24,
            padding: const EdgeInsets.symmetric(horizontal: 7),
            decoration: BoxDecoration(
              color: custom ? pal.brand.withValues(alpha: pal.isLight ? 0.12 : 0.18) : pal.panel2,
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: custom ? pal.brand.withValues(alpha: 0.6) : pal.line2),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(_iconFor(vista), size: 12, color: custom ? pal.brand : pal.dim),
                const SizedBox(width: 4),
                Flexible(
                  child: Text(
                    vista.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: Orbita.sans,
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      color: custom ? pal.text : pal.dim,
                    ),
                  ),
                ),
                const SizedBox(width: 2),
                Icon(Icons.arrow_drop_down_rounded, size: 14, color: custom ? pal.brand : pal.faint),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
