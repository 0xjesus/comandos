import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../core/models/ask_prompt.dart';
import '../../ui/theme.dart';
import '../../ui/web_kit.dart';

/// The menu open in the pane (a permission, a plan, a question), at the end of
/// the feed, drawn as the terminal draws it and as the web and desktop cards do
/// (`#chat-view .cv-ask` in `index_page.css`): an amber card titled «TE
/// PREGUNTA», its question tabs, the command or context, the question, and
/// every row 8 px apart: the number (or a box when it is a multiple choice) in
/// a badge, the label and the lines under it; a field for «Type something»,
/// «Chat about this» and «Submit».
/// A tap answers that row (`ChatController.answerPrompt`: the desktop checks
/// it is still this menu and moves the cursor to the row with ↑/↓).
class AskCard extends StatelessWidget {
  const AskCard({super.key, required this.ask, required this.onAnswer, this.busy = false});

  final AskPrompt ask;

  /// A row chosen; [text] only for «Type something».
  final void Function(AskOption option, String? text) onAnswer;
  final bool busy;

  bool get _permission =>
      RegExp(r'proceed|permit|allow|want to|make this edit|run', caseSensitive: false).hasMatch(ask.question);

  @override
  Widget build(BuildContext context) {
    final List<String> detail = ask.detail.where((String l) => l.trim().isNotEmpty).toList();
    final String title = ask.opened
        ? 'Menú abierto'
        : _permission
            ? 'Pide permiso'
            : 'Te pregunta';
    if (ask.onlyPanel) {
      return _Frame(children: <Widget>[
        _Title(title),
        _Panel(lines: ask.panel),
        const Text('Muévete con las flechas y Tab de la barra; Enviar vacío es Enter y Esc lo cierra.',
            style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: Orbita.faint)),
      ]);
    }
    return _Frame(children: <Widget>[
      _Title(title),
      if (ask.tabs.length > 1)
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: <Widget>[for (final (String label, bool done) in ask.tabs) _Tab(label: label, done: done)],
        ),
      if (detail.isNotEmpty)
        Container(
          padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
          decoration: BoxDecoration(
            color: Orbita.bg,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: Orbita.line),
          ),
          child: Text(
            detail.join('\n'),
            maxLines: 10,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontFamily: Orbita.mono, fontSize: 12.5, height: 1.4, color: Orbita.text),
          ),
        ),
      Text(
        ask.question.isEmpty ? 'El agente espera tu respuesta' : ask.question,
        style: const TextStyle(fontFamily: Orbita.sans, fontSize: 15.5, height: 1.4, color: Orbita.text, fontWeight: FontWeight.w600),
      ),
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          for (final (int i, AskOption o) in ask.options.indexed) ...<Widget>[
            if (i > 0) const SizedBox(height: 8),
            if (o.kind == AskKind.free)
              _Free(key: ValueKey<String>('ask-opt-${o.row}'), option: o, enabled: !busy, onSend: (String t) => onAnswer(o, t))
            else
              _Option(key: ValueKey<String>('ask-opt-${o.row}'), option: o, onTap: busy ? null : () => onAnswer(o, null)),
          ],
        ],
      ),
      if (ask.multi)
        const Text('Marca las que quieras y toca Enviar.',
            style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: Orbita.faint)),
    ]);
  }
}

/// `.cv-ask`: 16×18 padding, radius 16, the waiting amber mixed into the line
/// and the panel; its parts 12 px apart.
class _Frame extends StatelessWidget {
  const _Frame({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 18),
        decoration: BoxDecoration(
          color: webMix(Orbita.waiting, .06, Orbita.panel),
          border: Border.all(color: webMix(Orbita.waiting, .55, Orbita.line)),
          borderRadius: BorderRadius.circular(16),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            for (final (int i, Widget c) in children.indexed) ...<Widget>[
              if (i > 0) const SizedBox(height: 12),
              c,
            ],
          ],
        ),
      );
}

/// `.cv-ask-title`: an amber dot with a soft ring, then the title in capitals.
class _Title extends StatelessWidget {
  const _Title(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Row(
        children: <Widget>[
          Container(
            width: 8,
            height: 8,
            decoration: const BoxDecoration(color: Orbita.waiting, shape: BoxShape.circle),
            foregroundDecoration: const _Ring(),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              text.toUpperCase(),
              style: const TextStyle(
                  fontFamily: Orbita.sans,
                  fontSize: 12,
                  height: 1,
                  fontWeight: FontWeight.w700,
                  letterSpacing: .5,
                  color: Orbita.waiting),
            ),
          ),
        ],
      );
}

/// The 4 px ring around the title's dot (`box-shadow: 0 0 0 4px` at 20 %),
/// painted outside the dot so it takes no room, as on the web.
class _Ring extends Decoration {
  const _Ring();

  @override
  BoxPainter createBoxPainter([VoidCallback? onChanged]) => _RingPainter();
}

class _RingPainter extends BoxPainter {
  @override
  void paint(Canvas canvas, Offset offset, ImageConfiguration configuration) {
    final Size size = configuration.size ?? Size.zero;
    final Offset c = offset + size.center(Offset.zero);
    canvas.drawCircle(
      c,
      size.shortestSide / 2 + 2,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 4
        ..color = Orbita.waiting.withValues(alpha: .2),
    );
  }
}

/// A panel as the terminal shows it: monospace, its columns kept (it scrolls
/// sideways on a narrow phone).
class _Panel extends StatelessWidget {
  const _Panel({required this.lines});
  final List<String> lines;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
        decoration: BoxDecoration(
          color: Orbita.bg,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: Orbita.line),
        ),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Text(
            lines.join('\n'),
            softWrap: false,
            style: const TextStyle(fontFamily: Orbita.mono, fontSize: 12.5, height: 1.45, color: Orbita.text),
          ),
        ),
      );
}

class _Tab extends StatelessWidget {
  const _Tab({required this.label, required this.done});
  final String label;
  final bool done;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: done ? Orbita.done.withValues(alpha: 0.5) : Orbita.line2),
        ),
        child: Text(
          '${done ? '✓ ' : ''}$label',
          style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, fontWeight: FontWeight.w600, color: done ? Orbita.done : Orbita.dim),
        ),
      );
}

/// `.cv-ask-opt b`: the row's number (☐/☑ in a multiple choice).
class _Badge extends StatelessWidget {
  const _Badge(this.mark);
  final String mark;

  @override
  Widget build(BuildContext context) => Container(
        width: 24,
        height: 24,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: Orbita.panel,
          borderRadius: BorderRadius.circular(7),
          border: Border.all(color: Orbita.line2),
        ),
        child: Text(mark,
            maxLines: 1,
            style: const TextStyle(fontFamily: Orbita.mono, fontSize: 12, height: 1, fontWeight: FontWeight.w600, color: Orbita.dim)),
      );
}

/// `.cv-ask-opt`: a flat row (no shadow, so rows never look stuck together),
/// 46 high, radius 12; brand border when it is the cursor's row or pressed.
class _Option extends StatefulWidget {
  const _Option({super.key, required this.option, required this.onTap});
  final AskOption option;
  final VoidCallback? onTap;

  @override
  State<_Option> createState() => _OptionState();
}

class _OptionState extends State<_Option> {
  bool _down = false;
  bool _hover = false;

  void _setDown(bool v) {
    if (_down != v && mounted) setState(() => _down = v);
  }

  void _setHover(bool v) {
    if (_hover != v && mounted) setState(() => _hover = v);
  }

  @override
  Widget build(BuildContext context) {
    final AskOption o = widget.option;
    final bool enabled = widget.onTap != null;
    final bool submit = o.kind == AskKind.submit;
    final bool chat = o.kind == AskKind.chat;
    final bool lit = enabled && (_down || _hover);
    final String mark = o.checked == true
        ? '☑'
        : o.checked == false
            ? '☐'
            : o.key;
    final Color border = submit || lit
        ? Orbita.brand
        : o.highlighted
            ? webMix(Orbita.brand, .55, Orbita.line2)
            : Orbita.line2;
    final Color face = submit ? Orbita.brand : (lit ? Orbita.panel2 : Orbita.bg);
    Widget box = Container(
      constraints: const BoxConstraints(minHeight: 46),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      decoration: BoxDecoration(
        color: face,
        borderRadius: BorderRadius.circular(12),
        // The chat row draws its border dashed (below); same box either way.
        border: Border.all(color: chat ? Colors.transparent : border),
      ),
      child: submit
          ? const Center(
              widthFactor: 1,
              child: Text('Enviar',
                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 14.5, fontWeight: FontWeight.w700, color: Orbita.onBrand)),
            )
          : Row(
              crossAxisAlignment: o.desc.isEmpty ? CrossAxisAlignment.center : CrossAxisAlignment.start,
              children: <Widget>[
                _Badge(mark),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        chat ? 'Hablar de esto en el chat' : o.label,
                        style: TextStyle(
                            fontFamily: Orbita.sans,
                            fontSize: 14,
                            height: 1.4,
                            fontWeight: FontWeight.w600,
                            color: chat ? Orbita.dim : Orbita.text),
                      ),
                      for (final String d in o.desc)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(d,
                              style: const TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, height: 1.35, color: Orbita.dim)),
                        ),
                    ],
                  ),
                ),
              ],
            ),
    );
    if (chat) box = CustomPaint(foregroundPainter: _Dashed(border), child: box);
    Widget out = Opacity(
      opacity: enabled ? 1 : .55,
      child: Transform.translate(offset: Offset(0, _down && enabled ? 1 : 0), child: box),
    );
    out = MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
      onEnter: (_) => _setHover(true),
      onExit: (_) => _setHover(false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: enabled ? (_) => _setDown(true) : null,
        onTapUp: enabled ? (_) => _setDown(false) : null,
        onTapCancel: enabled ? () => _setDown(false) : null,
        onTap: widget.onTap,
        child: out,
      ),
    );
    final String tip = o.key.isEmpty ? o.label : '${o.key}. ${o.label}';
    out = Semantics(button: true, enabled: enabled, selected: o.highlighted, label: tip, child: out);
    return SelectionContainer.disabled(
      child: Tooltip(message: tip, excludeFromSemantics: true, child: out),
    );
  }
}

/// `border-style: dashed` for «Chat about this».
class _Dashed extends CustomPainter {
  const _Dashed(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final Paint p = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    final Path path = Path()..addRRect(RRect.fromRectAndRadius((Offset.zero & size).deflate(.5), const Radius.circular(12)));
    for (final ui.PathMetric m in path.computeMetrics()) {
      for (double d = 0; d < m.length; d += 7) {
        canvas.drawPath(m.extractPath(d, d + 4), p);
      }
    }
  }

  @override
  bool shouldRepaint(_Dashed old) => old.color != color;
}

/// «Type something»: a field and Enviar; the text answers on that row.
class _Free extends StatefulWidget {
  const _Free({super.key, required this.option, required this.enabled, required this.onSend});
  final AskOption option;
  final bool enabled;
  final void Function(String text) onSend;

  @override
  State<_Free> createState() => _FreeState();
}

class _FreeState extends State<_Free> {
  final TextEditingController _text = TextEditingController();
  final FocusNode _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _focus.addListener(_onFocus);
  }

  void _onFocus() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _focus.removeListener(_onFocus);
    _focus.dispose();
    _text.dispose();
    super.dispose();
  }

  void _send() {
    final String t = _text.text.trim();
    if (t.isNotEmpty && widget.enabled) widget.onSend(t);
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      constraints: const BoxConstraints(minHeight: 46),
      padding: const EdgeInsets.fromLTRB(14, 5, 5, 5),
      decoration: BoxDecoration(
        color: Orbita.bg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: _focus.hasFocus ? Orbita.brand : Orbita.line2),
      ),
      child: Row(
        children: <Widget>[
          _Badge(widget.option.key.isEmpty ? '✎' : widget.option.key),
          const SizedBox(width: 12),
          Expanded(
            child: TextField(
              controller: _text,
              focusNode: _focus,
              enabled: widget.enabled,
              minLines: 1,
              maxLines: 4,
              maxLength: 2000,
              textInputAction: TextInputAction.send,
              onSubmitted: (_) => _send(),
              style: const TextStyle(fontFamily: Orbita.sans, fontSize: 14, color: Orbita.text),
              decoration: const InputDecoration(
                hintText: 'Escribe tu respuesta…',
                hintStyle: TextStyle(fontFamily: Orbita.sans, fontSize: 14, color: Orbita.faint),
                counterText: '',
                border: InputBorder.none,
                isDense: true,
                contentPadding: EdgeInsets.symmetric(vertical: 8),
              ),
            ),
          ),
          const SizedBox(width: 12),
          SelectionContainer.disabled(
            child: Opacity(
              opacity: widget.enabled ? 1 : .55,
              child: Material(
                color: Orbita.brand,
                borderRadius: BorderRadius.circular(9),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: widget.enabled ? _send : null,
                  child: const SizedBox(
                    height: 36,
                    child: Padding(
                      padding: EdgeInsets.symmetric(horizontal: 14),
                      child: Center(
                        widthFactor: 1,
                        child: Text('Enviar',
                            style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, fontWeight: FontWeight.w600, color: Orbita.onBrand)),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
