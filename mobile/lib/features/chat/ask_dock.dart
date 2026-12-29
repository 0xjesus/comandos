import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/models/ask_prompt.dart';
import '../../core/models/transcript.dart';
import '../../ui/palettes.dart';
import '../../ui/theme.dart';
import '../../ui/web_kit.dart';
import 'ask_card.dart';

/// What waits for the person, held over the composer and out of the feed's
/// scroll: the agent's open menu ([AskCard]), a pending hub approval, and the
/// note that another pane of the session asks. Wherever the reader is in the
/// conversation, the question is on screen.
///
/// It takes at most [maxHeight] and scrolls inside; with nothing to show it
/// takes no room. On a phone with the keyboard up it folds to one bar (tap to
/// open), unless the person is writing in the card itself.
class AskDock extends StatefulWidget {
  const AskDock({
    super.key,
    required this.ask,
    required this.hubApproval,
    required this.busy,
    required this.maxHeight,
    required this.onAnswer,
    required this.onDecideHub,
    this.onFill,
    this.onKey,
    this.onTabStep,
    this.onOpenTerminal,
    this.onActed,
    this.armed,
    this.onAltDigit,
    this.otherPaneLabel,
    this.otherPaneCount = 1,
    this.onOtherPane,
    this.maxWidth = 794,
    this.keyboardOpen = false,
    this.desktop = false,
  });

  final AskPrompt? ask;
  final HubApproval? hubApproval;
  final bool busy;

  /// The most it may take of the chat's height.
  final double maxHeight;
  final void Function(AskPrompt ask, AskOption option, String? text) onAnswer;
  final void Function(HubApproval approval, bool approve) onDecideHub;
  final Future<void> Function(AskPrompt ask, AskOption option, String text)? onFill;
  final void Function(String key)? onKey;
  final void Function(int step)? onTabStep;
  final VoidCallback? onOpenTerminal;

  /// A row, a key or ‹ › of the card was pressed while the caret was not in
  /// the card's own field: the composer takes the caret back.
  final VoidCallback? onActed;

  /// The digit the composer holds alone, when it names a row (Enter picks it).
  final ValueListenable<String?>? armed;

  /// Alt+digit while the focus is in the card: true when it picked a row.
  final bool Function(String digit)? onAltDigit;

  /// Another pane of this session waits for the person («2 · Claude»).
  final String? otherPaneLabel;
  final int otherPaneCount;
  final VoidCallback? onOtherPane;
  final double maxWidth;

  /// A phone with its keyboard up: the card folds to a bar.
  final bool keyboardOpen;
  final bool desktop;

  /// The digit of an Alt+digit key event, or null.
  static String? altDigit(KeyEvent ev) {
    if (ev is! KeyDownEvent || !HardwareKeyboard.instance.isAltPressed) return null;
    if (HardwareKeyboard.instance.isControlPressed || HardwareKeyboard.instance.isMetaPressed) return null;
    return _digits[ev.logicalKey];
  }

  static final Map<LogicalKeyboardKey, String> _digits = <LogicalKeyboardKey, String>{
    LogicalKeyboardKey.digit1: '1',
    LogicalKeyboardKey.digit2: '2',
    LogicalKeyboardKey.digit3: '3',
    LogicalKeyboardKey.digit4: '4',
    LogicalKeyboardKey.digit5: '5',
    LogicalKeyboardKey.digit6: '6',
    LogicalKeyboardKey.digit7: '7',
    LogicalKeyboardKey.digit8: '8',
    LogicalKeyboardKey.digit9: '9',
    LogicalKeyboardKey.numpad1: '1',
    LogicalKeyboardKey.numpad2: '2',
    LogicalKeyboardKey.numpad3: '3',
    LogicalKeyboardKey.numpad4: '4',
    LogicalKeyboardKey.numpad5: '5',
    LogicalKeyboardKey.numpad6: '6',
    LogicalKeyboardKey.numpad7: '7',
    LogicalKeyboardKey.numpad8: '8',
    LogicalKeyboardKey.numpad9: '9',
  };

  @override
  State<AskDock> createState() => _AskDockState();
}

class _AskDockState extends State<AskDock> {
  final ScrollController _scroll = ScrollController();

  /// The bar was opened by hand, for this menu, while the keyboard is up.
  String? _openedFor;

  /// The same for the pending approval (its id).
  String? _hubOpenedFor;
  bool _focusInside = false;

  @override
  void didUpdateWidget(AskDock old) {
    super.didUpdateWidget(old);
    // A new menu starts at its top, and folded again under the keyboard.
    if (old.ask?.signature != widget.ask?.signature) {
      if (_scroll.hasClients) _scroll.jumpTo(0);
      if (_openedFor != null && _openedFor != widget.ask?.signature) _openedFor = null;
    }
    if (!widget.keyboardOpen) {
      _openedFor = null;
      _hubOpenedFor = null;
    }
    if (_hubOpenedFor != null && _hubOpenedFor != widget.hubApproval?.id) _hubOpenedFor = null;
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  bool get _folded {
    final AskPrompt? a = widget.ask;
    if (a == null || widget.desktop || !widget.keyboardOpen) return false;
    return !_focusInside && _openedFor != a.signature;
  }

  /// The approval folds under a phone's keyboard too.
  bool get _hubFolded {
    final HubApproval? h = widget.hubApproval;
    if (h == null || widget.desktop || !widget.keyboardOpen) return false;
    return _hubOpenedFor != h.id;
  }

  @override
  Widget build(BuildContext context) {
    final AskPrompt? ask = widget.ask;
    final HubApproval? hub = widget.hubApproval;
    final String? other = widget.otherPaneLabel;
    if (ask == null && hub == null && other == null) return const SizedBox.shrink();

    final DesktopPalette? p = Theme.of(context).extension<DesktopPalette>();
    final List<Widget> parts = <Widget>[
      if (other != null)
        _OtherPane(label: other, count: widget.otherPaneCount, onTap: widget.onOtherPane, palette: p),
      if (ask != null)
        if (_folded)
          _foldedBar(ask, p)
        else
          _card(ask),
      if (hub != null && _hubFolded)
        _FoldedBar(
          key: const ValueKey<String>('hub-folded'),
          text: 'Aprobación pendiente · ${hub.server}/${hub.tool}',
          palette: p,
          onTap: () => setState(() => _hubOpenedFor = hub.id),
        )
      else if (hub != null)
        HubApprovalCard(
          key: ValueKey<String>('hub:${hub.id}'),
          approval: hub,
          busy: widget.busy,
          maxHeight: widget.ask == null
              ? math.max(0, widget.maxHeight - (widget.desktop ? 10 : 14) - (widget.otherPaneLabel != null ? 44 : 0))
              : _cardRoom,
          onDecide: (bool approve) => widget.onDecideHub(hub, approve),
        ),
    ];
    final Widget column = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        for (final (int i, Widget w) in parts.indexed) ...<Widget>[
          if (i > 0) const SizedBox(height: 8),
          w,
        ],
      ],
    );
    Widget body = LayoutBuilder(
      builder: (BuildContext _, BoxConstraints box) {
        final double side = widget.desktop ? (box.maxWidth < 520 ? 12.0 : 32.0) : 12.0;
        final EdgeInsets pad = widget.desktop
            ? EdgeInsets.fromLTRB(side, 8, side, 2)
            : const EdgeInsets.fromLTRB(12, 8, 12, 6);
        Widget inner = ConstrainedBox(
          constraints: BoxConstraints(maxHeight: widget.maxHeight < 0 ? 0 : widget.maxHeight),
          child: Scrollbar(
            controller: _scroll,
            child: SingleChildScrollView(
              key: const ValueKey<String>('ask-dock-scroll'),
              controller: _scroll,
              padding: pad,
              child: column,
            ),
          ),
        );
        if (widget.desktop) {
          inner = Center(child: ConstrainedBox(constraints: BoxConstraints(maxWidth: widget.maxWidth), child: inner));
        }
        return inner;
      },
    );
    // On a desktop a click here is not a click «outside» the composer's
    // field: the caret stays where the person was writing.
    if (widget.desktop) body = TextFieldTapRegion(child: body);
    return RepaintBoundary(
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onFocusChange: (bool has) {
          if (has != _focusInside && mounted) setState(() => _focusInside = has);
        },
        onKeyEvent: (FocusNode _, KeyEvent ev) {
          final String? digit = AskDock.altDigit(ev);
          if (digit != null && (widget.onAltDigit?.call(digit) ?? false)) return KeyEventResult.handled;
          if (ev is KeyDownEvent && ev.logicalKey == LogicalKeyboardKey.escape && !widget.busy) {
            if (widget.hubApproval != null) {
              widget.onDecideHub(widget.hubApproval!, false);
              return KeyEventResult.handled;
            }
            if (widget.ask != null && widget.onKey != null) {
              widget.onKey!('Escape');
              return KeyEventResult.handled;
            }
          }
          return KeyEventResult.ignored;
        },
        child: KeyedSubtree(key: const ValueKey<String>('ask-dock'), child: body),
      ),
    );
  }

  /// The folded bar; with a digit armed in the composer it names the row
  /// that the send arrow will pick (the rows themselves are folded away).
  Widget _foldedBar(AskPrompt ask, DesktopPalette? p) {
    Widget bar(String? armedKey) => _FoldedBar(
          key: const ValueKey<String>('ask-dock-folded'),
          text: _foldedText(ask, armedKey),
          palette: p,
          onTap: () => setState(() => _openedFor = ask.signature),
        );
    final ValueListenable<String?>? armed = widget.armed;
    if (armed == null) return bar(null);
    return ValueListenableBuilder<String?>(
      valueListenable: armed,
      builder: (BuildContext _, String? key, Widget? _) => bar(key),
    );
  }

  /// What the card may take of the dock: less the dock's own padding and
  /// what else it holds (an open approval is not counted: the dock scrolls).
  double get _cardRoom {
    double room = widget.maxHeight - (widget.desktop ? 10 : 14);
    if (widget.otherPaneLabel != null) room -= 44;
    if (widget.hubApproval != null) room -= 52;
    return math.max(0, room);
  }

  void _acted() {
    if (!_focusInside) widget.onActed?.call();
  }

  static String _foldedText(AskPrompt ask, String? armedKey) {
    final List<AskOption> rows = ask.choices;
    for (final AskOption o in rows) {
      if (o.key == armedKey) return '${o.key}. ${o.label} · Enviar para elegir';
    }
    return switch (rows.length) {
      0 => 'La IA espera una respuesta',
      1 => 'La IA pregunta · 1 opción',
      final int n => 'La IA pregunta · $n opciones',
    };
  }

  Widget _card(AskPrompt ask) {
    Widget card(String? armedKey) => AskCard(
          key: ValueKey<String>(ask.signature),
          ask: ask,
          busy: widget.busy,
          armedKey: armedKey,
          armedHint: widget.desktop ? 'Enter para elegir' : 'Enviar para elegir',
          maxHeight: _cardRoom,
          onAnswer: (AskOption o, String? text) {
            widget.onAnswer(ask, o, text);
            _acted();
          },
          onFill: widget.onFill == null ? null : (AskOption o, String text) => widget.onFill!(ask, o, text),
          onKey: widget.onKey == null
              ? null
              : (String key) {
                  widget.onKey!(key);
                  _acted();
                },
          onTabStep: widget.onTabStep == null
              ? null
              : (int step) {
                  widget.onTabStep!(step);
                  _acted();
                },
          onOpenTerminal: widget.onOpenTerminal,
        );
    final ValueListenable<String?>? armed = widget.armed;
    if (armed == null) return card(null);
    return ValueListenableBuilder<String?>(
      valueListenable: armed,
      builder: (BuildContext _, String? key, Widget? _) => card(key),
    );
  }
}

/// A card folded under a phone's keyboard: one line that opens it.
class _FoldedBar extends StatelessWidget {
  const _FoldedBar({super.key, required this.text, required this.onTap, this.palette});
  final String text;
  final VoidCallback onTap;
  final DesktopPalette? palette;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? p = palette;
    final Color waiting = p?.waiting ?? Orbita.waiting;
    final Color panel = p?.panel ?? Orbita.panel;
    final Color line = p?.line ?? Orbita.line;
    final Color textCol = p?.text ?? Orbita.text;
    return Semantics(
      button: true,
      liveRegion: true,
      label: '$text. Toca para ver',
      child: Material(
        color: webMix(waiting, .06, panel),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: webMix(waiting, .55, line)),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 44),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: Row(
              children: <Widget>[
                Container(width: 8, height: 8, decoration: BoxDecoration(color: waiting, shape: BoxShape.circle)),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 13.5, fontWeight: FontWeight.w600, color: textCol),
                  ),
                ),
                Icon(Icons.expand_less_rounded, size: 20, color: waiting),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// «Otro pane te pregunta · Ver»: the question is in another pane of this
/// session; the tap brings the chat there (supports `+N` when multiple wait).
class _OtherPane extends StatelessWidget {
  const _OtherPane({required this.label, this.count = 1, required this.onTap, this.palette});
  final String label;
  final int count;
  final VoidCallback? onTap;
  final DesktopPalette? palette;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? p = palette;
    final Color waiting = p?.waiting ?? Orbita.waiting;
    final Color panel = p?.panel ?? Orbita.panel;
    final Color line = p?.line ?? Orbita.line;
    final Color textCol = p?.text ?? Orbita.text;
    final Color brand = p?.brand ?? Orbita.brand;
    final String prefix = count > 1 ? '+$count panes esperando' : 'Otro pane te pregunta';
    return Semantics(
      button: true,
      liveRegion: true,
      label: '$prefix: $label. Ver',
      child: Material(
        color: webMix(waiting, .06, panel),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: webMix(waiting, .45, line)),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const ValueKey<String>('ask-other-pane'),
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 38),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Row(
              children: <Widget>[
                Container(width: 7, height: 7, decoration: BoxDecoration(color: waiting, shape: BoxShape.circle)),
                const SizedBox(width: 9),
                Expanded(
                  child: Text(
                    '$prefix · $label',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, fontWeight: FontWeight.w600, color: textCol),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  'Ver',
                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, fontWeight: FontWeight.w700, color: p?.isLight == true ? textCol : brand),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
