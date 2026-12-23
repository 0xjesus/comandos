import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_pty/flutter_pty.dart';
import 'package:xterm/xterm.dart';

import '../../core/models/session_feed.dart';
import '../../ui/palettes.dart';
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
    this.paneRow,
    this.guardHealth,
    this.guardInfo,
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

  /// Optional M5 pane chrome metadata.
  final PaneRow? paneRow;
  final GuardHealth? guardHealth;
  final PaneGuardInfo? guardInfo;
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

  static final RegExp _urlRe = RegExp(r'https?://[^\s<>"\x27\)\]]+');
  static final RegExp _pathRe = RegExp(r'(?:file://)?(/[A-Za-z0-9._/@+\-]+(?::\d+(?::\d+)?)?)');

  @override
  void initState() {
    super.initState();
    _initTerminal();
    _connect();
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
    };
  }

  void _connect() {
    _disconnect();
    if (!mounted) return;
    setState(() {
      _connected = false;
      _statusNote = null;
    });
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
      if (mounted) {
        setState(() {});
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _focusNode.requestFocus();
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _connected = false;
          _statusNote = 'No pude abrir PTY para «${widget.session}»: $e';
        });
      }
    }
  }

  void _disconnect() {
    unawaited(_outSub?.cancel());
    _outSub = null;
    final DesktopPtyHandle? pty = _pty;
    _pty = null;
    pty?.kill();
  }

  @override
  void didUpdateWidget(NativeTerminalPane old) {
    super.didUpdateWidget(old);
    if (old.session != widget.session) {
      _disconnect();
      _controller.dispose();
      _initTerminal();
      _connect();
    }
  }

  @override
  void dispose() {
    _disconnect();
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _sendRaw(String bytes) {
    final DesktopPtyHandle? pty = _pty;
    if (pty == null) return;
    pty.write(Uint8List.fromList(utf8.encode(bytes)));
    _focusNode.requestFocus();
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

  Future<void> _showContextMenu(TapDownDetails details) async {
    final DesktopPalette pal = DesktopPalette.of(context);
    final String sel = _selectedText().trim();
    final String? detectedUrl = _urlRe.firstMatch(sel)?.group(0);
    final String? detectedPath = detectedUrl == null ? _pathRe.firstMatch(sel)?.group(1) : null;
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
    if (ctrl && shift && event.logicalKey == LogicalKeyboardKey.keyC) {
      unawaited(_copySelection());
      return KeyEventResult.handled;
    }
    if (ctrl && shift && event.logicalKey == LogicalKeyboardKey.keyV) {
      unawaited(_pasteClipboard());
      return KeyEventResult.handled;
    }
    if (ctrl &&
        (event.logicalKey == LogicalKeyboardKey.equal || event.logicalKey == LogicalKeyboardKey.numpadAdd)) {
      _adjustFont(1.0);
      return KeyEventResult.handled;
    }
    if (ctrl &&
        (event.logicalKey == LogicalKeyboardKey.minus || event.logicalKey == LogicalKeyboardKey.numpadSubtract)) {
      _adjustFont(-1.0);
      return KeyEventResult.handled;
    }
    if (ctrl && event.logicalKey == LogicalKeyboardKey.digit0) {
      _resetFont();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final TerminalTheme termTheme = pal.toTerminalTheme();

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        DesktopPaletteController.instance.terminalPrefs,
        StylePrefs.instance.terminalStyle,
      ]),
      builder: (BuildContext context, Widget? _) {
        final DesktopTerminalPrefs prefs = DesktopPaletteController.instance.terminalPrefs.value;
        final TerminalVisualStyle vista = StylePrefs.instance.terminalStyle.value;
        final TerminalCursorType cursorType = switch (prefs.cursorStyle) {
          DesktopCursorStyle.block => TerminalCursorType.block,
          DesktopCursorStyle.ibeam => TerminalCursorType.verticalBar,
          DesktopCursorStyle.underline => TerminalCursorType.underline,
        };

        final Widget terminalSurface = Container(
          padding: vista.padding,
          color: pal.bg,
          child: Container(
            padding: EdgeInsets.all(prefs.padding),
            decoration: BoxDecoration(
              color: termTheme.background.withValues(alpha: prefs.opacity),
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
            child: TerminalView(
              _terminal,
              controller: _controller,
              focusNode: _focusNode,
              autofocus: true,
              theme: termTheme,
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
              onSecondaryTapDown: (TapDownDetails d, _) => unawaited(_showContextMenu(d)),
            ),
          ),
        );

        final Widget guardedBody = widget.guardInfo != null
            ? ContextGuardBanner(
                info: widget.guardInfo,
                onActionDone: widget.onActionDone,
                child: terminalSurface,
              )
            : terminalSurface;

        return ColoredBox(
          key: ValueKey<String>('native-terminal-${widget.session}'),
          color: termTheme.background,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (widget.paneRow != null)
                PaneHeaderBar(
                  session: widget.session,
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
              _TerminalTopStrip(
                session: widget.session,
                label: widget.label ?? widget.session,
                pane: widget.pane,
                connected: _connected,
                fontSize: prefs.fontSize,
                vista: vista,
                onVista: StylePrefs.instance.setTerminalStyle,
                onKey: _sendRaw,
                onCopy: () => unawaited(_copySelection()),
                onPaste: () => unawaited(_pasteClipboard()),
                onZoomIn: () => _adjustFont(1.0),
                onZoomOut: () => _adjustFont(-1.0),
                onReconnect: _connect,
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
                          style: TextStyle(fontFamily: Orbita.mono, fontSize: 11.5, color: pal.text),
                        ),
                      ),
                      TextButton(
                        onPressed: _connect,
                        style: TextButton.styleFrom(
                          minimumSize: const Size(0, 28),
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          foregroundColor: pal.brand,
                        ),
                        child: const Text('Reconectar', style: TextStyle(fontFamily: Orbita.mono, fontSize: 11.5)),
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

class _TerminalTopStrip extends StatelessWidget {
  const _TerminalTopStrip({
    required this.session,
    required this.label,
    this.pane,
    required this.connected,
    required this.fontSize,
    required this.vista,
    required this.onVista,
    required this.onKey,
    required this.onCopy,
    required this.onPaste,
    required this.onZoomIn,
    required this.onZoomOut,
    required this.onReconnect,
  });

  final String session;
  final String label;
  final String? pane;
  final bool connected;
  final double fontSize;
  final TerminalVisualStyle vista;
  final ValueChanged<TerminalVisualStyle> onVista;
  final ValueChanged<String> onKey;
  final VoidCallback onCopy;
  final VoidCallback onPaste;
  final VoidCallback onZoomIn;
  final VoidCallback onZoomOut;
  final VoidCallback onReconnect;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    return Container(
      height: 32,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: pal.panel,
        border: Border(bottom: BorderSide(color: pal.line, width: pal.isContrast ? 1.5 : 1)),
      ),
      child: Row(
        children: <Widget>[
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              color: connected ? pal.done : pal.waiting,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 7),
          Text(
            'PTY · $session',
            style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w600, color: pal.dim),
          ),
          if (pane != null && pane!.isNotEmpty) ...<Widget>[
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
              decoration: BoxDecoration(
                color: pal.panel2,
                borderRadius: BorderRadius.circular(4),
                border: Border.all(color: pal.line),
              ),
              child: Text(pane!, style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint)),
            ),
          ],
          const SizedBox(width: 10),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: <Widget>[
                  _MiniKey(label: 'Esc', onTap: () => onKey('\x1b')),
                  _MiniKey(label: 'Ctrl+C', onTap: () => onKey('\x03')),
                  _MiniKey(label: 'Tab', onTap: () => onKey('\t')),
                  _MiniKey(label: '↑', onTap: () => onKey('\x1b[A')),
                  _MiniKey(label: '↓', onTap: () => onKey('\x1b[B')),
                  _MiniKey(label: '↵', onTap: () => onKey('\r')),
                ],
              ),
            ),
          ),
          // 5 VISTA styles dropdown (Linear, Studio, Editorial, Bloques, Zen)
          PopupMenuButton<TerminalVisualStyle>(
            key: const ValueKey<String>('desktop-term-vista'),
            tooltip: 'Estilo VISTA (${vista.label})',
            color: pal.panel2,
            onSelected: onVista,
            itemBuilder: (BuildContext _) => <PopupMenuEntry<TerminalVisualStyle>>[
              for (final TerminalVisualStyle s in TerminalVisualStyle.values)
                PopupMenuItem<TerminalVisualStyle>(
                  value: s,
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          s.label,
                          style: TextStyle(
                            fontFamily: Orbita.mono,
                            fontSize: 12,
                            fontWeight: s == vista ? FontWeight.w700 : FontWeight.w500,
                            color: s == vista ? pal.brand : pal.text,
                          ),
                        ),
                      ),
                      if (s == vista) Icon(Icons.check_rounded, size: 14, color: pal.brand),
                    ],
                  ),
                ),
            ],
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              margin: const EdgeInsets.only(right: 6),
              decoration: BoxDecoration(
                color: pal.panel2,
                borderRadius: BorderRadius.circular(5),
                border: Border.all(color: pal.line),
              ),
              child: Text(
                'VISTA: ${vista.label}',
                style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w600, color: pal.dim),
              ),
            ),
          ),
          _IconAction(icon: Icons.content_copy_rounded, tooltip: 'Copiar selección (Ctrl+Shift+C)', onTap: onCopy),
          _IconAction(icon: Icons.content_paste_rounded, tooltip: 'Pegar (Ctrl+Shift+V)', onTap: onPaste),
          _IconAction(icon: Icons.text_decrease_rounded, tooltip: 'Reducir fuente (Ctrl+-)', onTap: onZoomOut),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2),
            child: Text(
              fontSize.toStringAsFixed(0),
              style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.faint),
            ),
          ),
          _IconAction(icon: Icons.text_increase_rounded, tooltip: 'Aumentar fuente (Ctrl++)', onTap: onZoomIn),
          _IconAction(icon: Icons.refresh_rounded, tooltip: 'Reconectar PTY', onTap: onReconnect),
        ],
      ),
    );
  }
}

class _MiniKey extends StatelessWidget {
  const _MiniKey({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    return Padding(
      padding: const EdgeInsets.only(right: 5),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(5),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
          decoration: BoxDecoration(
            color: pal.panel2,
            borderRadius: BorderRadius.circular(5),
            border: Border.all(color: pal.line),
          ),
          child: Text(label, style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.dim)),
        ),
      ),
    );
  }
}

class _IconAction extends StatelessWidget {
  const _IconAction({required this.icon, required this.tooltip, required this.onTap});

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(5),
        child: Padding(
          padding: const EdgeInsets.all(4),
          child: Icon(icon, size: 14, color: pal.dim),
        ),
      ),
    );
  }
}
