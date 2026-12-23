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
    rows: rows.clamp(4, 240),
    columns: cols.clamp(20, 400),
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
  bool _connected = false;
  String? _statusNote;
  List<TmuxPaneGeometry> _tmuxPanes = const <TmuxPaneGeometry>[];
  Timer? _panePollTimer;
  Timer? _resizeGeomDebounce;
  bool _loadingPanes = false;

  static final RegExp _urlRe = RegExp(r'https?://[^\s<>"\x27\)\]]+');
  static final RegExp _pathRe = RegExp(r'(?:file://)?(/[A-Za-z0-9._/@+\-]+(?::\d+(?::\d+)?)?)');

  @override
  void initState() {
    super.initState();
    _initTerminal();
    _connect(fromInit: true);
    _syncPanePolling();
  }

  void _initTerminal() {
    _controller = TerminalController();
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
    _terminal.onResize = (int w, int h, int pw, int ph) {
      final DesktopPtyHandle? pty = _pty;
      if (pty != null && w > 0 && h > 0) {
        pty.resize(h, w);
      }
      if (widget.splitPaneCount > 1) {
        _resizeGeomDebounce?.cancel();
        _resizeGeomDebounce = Timer(const Duration(milliseconds: 140), () {
          if (mounted) unawaited(_refreshTmuxPanes());
        });
      }
    };
  }

  void _connect({bool fromInit = false}) {
    _disconnect();
    if (!mounted) return;
    if (!fromInit) {
      setState(() {
        _connected = false;
        _statusNote = null;
      });
    } else {
      _connected = false;
      _statusNote = null;
    }
    try {
      final DesktopPtyStarter starter = widget.ptyStarter ?? _defaultTmuxPtyStarter;
      final DesktopPtyHandle pty = starter(
        session: widget.session,
        rows: _terminal.viewHeight > 0 ? _terminal.viewHeight : 32,
        cols: _terminal.viewWidth > 0 ? _terminal.viewWidth : 120,
      );
      _pty = pty;
      _connected = true;
      final Utf8Decoder utf8Decoder = const Utf8Decoder(allowMalformed: true);
      _outSub = pty.output.listen(
        (Uint8List chunk) {
          _terminal.write(utf8Decoder.convert(chunk));
        },
        onError: (Object err) {
          if (!mounted) return;
          setState(() {
            _connected = false;
            _statusNote = 'Stream de terminal interrumpido ($err)';
          });
        },
        onDone: () {
          if (!mounted) return;
          setState(() {
            _connected = false;
            _statusNote ??= 'Cliente tmux desconectado';
          });
        },
      );
      unawaited(pty.exitCode.then((int code) {
        if (!mounted) return;
        if (identical(_pty, pty)) {
          setState(() {
            _connected = false;
            _statusNote = code == 0 ? 'Sesión desacoplada (exit 0)' : 'tmux terminó con código $code';
          });
        }
      }));
      if (widget.pane != null && widget.pane!.startsWith('%') && widget.canCloseSplit) {
        unawaited(_focusTmuxPane(widget.pane!));
      }
      if (mounted) {
        if (!fromInit) setState(() {});
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _focusNode.requestFocus();
        });
      }
    } catch (e) {
      if (mounted) {
        if (fromInit) {
          _connected = false;
          _statusNote = 'No pude abrir PTY para «${widget.session}»: $e';
        } else {
          setState(() {
            _connected = false;
            _statusNote = 'No pude abrir PTY para «${widget.session}»: $e';
          });
        }
      }
    }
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
    unawaited(_outSub?.cancel());
    _outSub = null;
    final DesktopPtyHandle? pty = _pty;
    _pty = null;
    pty?.kill();
  }

  void _syncPanePolling() {
    _panePollTimer?.cancel();
    _panePollTimer = null;
    if (widget.splitPaneCount > 1) {
      unawaited(_refreshTmuxPanes());
      _panePollTimer = Timer.periodic(const Duration(milliseconds: 2500), (_) {
        if (mounted && widget.splitPaneCount > 1) {
          unawaited(_refreshTmuxPanes());
        }
      });
    } else if (_tmuxPanes.isNotEmpty) {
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
  /// scaler), so the per-split bars land on the cells xterm really paints.
  Size _measureCellSize(DesktopTerminalPrefs prefs, TerminalVisualStyle vista, TextScaler scaler) {
    const int probe = 10;
    final TextPainter tp = TextPainter(
      text: TextSpan(
        text: 'mmmmmmmmmm',
        style: TextStyle(
          fontFamily: prefs.fontFamily,
          fontSize: prefs.fontSize,
          height: vista.lineHeight,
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
    return cell;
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
      _initTerminal();
      _connect();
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
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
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
                height: vista.lineHeight,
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

        final Widget view = (prefs.cursorBlink && !still)
            ? ListenableBuilder(
                listenable: SteppedPulseClock.instance,
                builder: (BuildContext _, Widget? _) {
                  final bool dimCursor = ((SteppedPulseClock.instance.tick ~/ 2) % 2) == 1;
                  final TerminalTheme blinked = _terminalTheme(pal, dimCursor: dimCursor);
                  return buildTerminalView(blinked);
                },
              )
            : buildTerminalView(baseTermTheme);

        final bool perSplitOverlayMode = widget.splitPaneCount > 1;

        Widget buildSplitGuardedView() {
          // Always LayoutBuilder > Stack with the terminal first, even with
          // no bars to draw: a per-split alert coming or going must not
          // remount the TerminalView (flicker, lost scroll position).
          final bool wantsBars = perSplitOverlayMode && widget.splitGuards.isNotEmpty && _tmuxPanes.isNotEmpty;
          final Size measuredCell =
              wantsBars ? _measureCellSize(prefs, vista, MediaQuery.textScalerOf(context)) : Size.zero;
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
                PaneHeaderBar(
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
              _TerminalVistaStrip(
                vista: vista,
                onVista: StylePrefs.instance.setTerminalStyle,
              ),
              if (_statusNote != null && !_connected)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                  decoration: BoxDecoration(
                    color: pal.waiting.withValues(alpha: 0.12),
                    border: Border(bottom: BorderSide(color: pal.line)),
                  ),
                  child: Row(
                    children: <Widget>[
                      Icon(Icons.terminal_rounded, size: 14, color: pal.waiting),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _statusNote!,
                          style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.text),
                        ),
                      ),
                      TextButton(
                        onPressed: _connect,
                        style: TextButton.styleFrom(
                          minimumSize: const Size(0, 28),
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          foregroundColor: pal.brand,
                        ),
                        child: const Text('Reconectar', style: TextStyle(fontFamily: Orbita.mono, fontSize: 11)),
                      ),
                    ],
                  ),
                ),
              Expanded(child: guardedBody),
            ],
          ),
        );
      },
    );
  }
}

/// Thin 26px `VISTA` bar directly below Zone C in Terminal mode:
/// `VISTA   Linear | Studio | Editorial | Bloques | Zen` — NO extra chrome bars!
class _TerminalVistaStrip extends StatelessWidget {
  const _TerminalVistaStrip({
    required this.vista,
    required this.onVista,
  });

  final TerminalVisualStyle vista;
  final ValueChanged<TerminalVisualStyle> onVista;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    return Container(
      key: const ValueKey<String>('desktop-term-vista'),
      height: 26,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      decoration: BoxDecoration(
        color: pal.bg,
        border: Border(bottom: BorderSide(color: pal.line, width: pal.isContrast ? 1.5 : 1)),
      ),
      child: Row(
        children: <Widget>[
          Text(
            'VISTA',
            style: TextStyle(
              fontFamily: Orbita.mono,
              fontSize: 10,
              fontWeight: FontWeight.w600,
              letterSpacing: 1.0,
              color: pal.faint,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: <Widget>[
                  for (final TerminalVisualStyle s in TerminalVisualStyle.values) ...<Widget>[
                    InkWell(
                      key: ValueKey<String>('desktop-vista-${s.id}'),
                      onTap: () => onVista(s),
                      borderRadius: BorderRadius.circular(5),
                      child: Container(
                        height: 20,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        margin: const EdgeInsets.only(right: 4),
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: s == vista ? pal.brand.withValues(alpha: 0.14) : Colors.transparent,
                          borderRadius: BorderRadius.circular(5),
                          border: Border.all(
                            color: s == vista ? pal.brand.withValues(alpha: 0.55) : Colors.transparent,
                          ),
                        ),
                        child: Text(
                          s.label,
                          style: TextStyle(
                            fontFamily: Orbita.sans,
                            fontSize: 11,
                            fontWeight: s == vista ? FontWeight.w600 : FontWeight.w500,
                            color: s == vista ? pal.text : pal.dim,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
