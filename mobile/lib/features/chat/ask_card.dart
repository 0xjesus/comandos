import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../../core/models/ask_prompt.dart';
import '../../core/models/transcript.dart';
import '../../ui/palettes.dart';
import '../../ui/theme.dart';
import '../../ui/web_kit.dart';

/// Resolves palette tokens from [DesktopPalette] when present (desktop light/dark),
/// falling back 100% to [Orbita] on Android/iOS mobile.
DesktopPalette? _pal(BuildContext context) => Theme.of(context).extension<DesktopPalette>();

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
  const AskCard({
    super.key,
    required this.ask,
    required this.onAnswer,
    this.onFill,
    this.busy = false,
    this.onKey,
    this.onTabStep,
    this.onOpenTerminal,
    this.armedKey,
    this.armedHint = 'Enter para elegir',
    this.maxHeight = double.infinity,
  });

  final AskPrompt ask;

  /// A row chosen; [text] only for «Type something».
  final void Function(AskOption option, String? text) onAnswer;

  /// «Type something» as it is written: the terminal's row fills with it.
  final Future<void> Function(AskOption option, String text)? onFill;
  final bool busy;

  /// A key of [AskKeyRow] pressed (`1`…`9`, `y`, `n`, `Up`, `Down`, `Left`,
  /// `Right`, `Tab`, `Space`, `Enter`, `Escape`): it goes to the pane. With
  /// it, a card with nothing to tap shows the key row.
  final void Function(String key)? onKey;

  /// ‹ › beside the question tabs: −1 the question before, +1 the next.
  final void Function(int step)? onTabStep;

  /// «Ver en Terminal» on a card that cannot be answered here.
  final VoidCallback? onOpenTerminal;

  /// The row the composer holds as a lone digit: Enter picks it.
  final String? armedKey;

  /// What the armed row says: how the pick is confirmed here (Enter on a
  /// keyboard, the send arrow on a phone).
  final String armedHint;

  /// The room the card has (its dock's). The command, the plan or the
  /// screen takes what the title, the question and the rows or keys to answer
  /// with leave of it, and scrolls by itself: it is the part that gives way.
  final double maxHeight;

  /// A long question (several at once, a whole plan) scrolls past this.
  static const double _questionMaxHeight = 112;

  static final RegExp _permissionWords =
      RegExp(r'proceed|permit|allow|want to|make this edit|run', caseSensitive: false);

  bool get _permission => _permissionWords.hasMatch(ask.question);

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? p = _pal(context);
    final Color textCol = p?.text ?? Orbita.text;
    // Help lines at 12 px: `dim`, not `faint` (too weak on the amber card).
    final Color help = p?.dim ?? Orbita.dim;

    final List<String> detail = ask.detail.where((String l) => l.trim().isNotEmpty).toList();
    final String title = ask.opened
        ? 'Menú abierto'
        : _permission
            ? 'Pide permiso'
            : 'Te pregunta';
    final String question = ask.questionShown;
    // Nothing to tap here: the screen (or the question) as it is, and the keys
    // that work the terminal.
    if (ask.onlyPanel || !ask.answerable) {
      final void Function(String key)? key = onKey;
      // A plan (or several questions) read from the transcript: the short
      // line names it and the whole text scrolls in its own box.
      final bool whole = !ask.raw && ask.questionFull.trim().isNotEmpty && ask.panel.isNotEmpty;
      final TextStyle questionStyle =
          TextStyle(fontFamily: Orbita.sans, fontSize: 15.5, height: 1.4, color: textCol, fontWeight: FontWeight.w600);
      final Widget? terminal = onOpenTerminal != null && !ask.opened
          ? _KeyChip(
              key: const ValueKey<String>('ask-open-terminal'),
              label: 'Ver en Terminal',
              tooltip: 'Abrir la terminal de este pane',
              onTap: onOpenTerminal,
            )
          : null;
      return _Frame(budget: maxHeight, children: <Widget>[
        _Title(title),
        if (ask.tabs.length > 1) _tabs(),
        if (whole) ...<Widget>[
          if (ask.question.isNotEmpty) Text(ask.question, style: questionStyle),
        ] else if (question.isNotEmpty && !ask.opened)
          _Bounded(maxHeight: _questionMaxHeight, child: Text(question, style: questionStyle)),
        // What answers it comes before the screen: the keys and «Ver en
        // Terminal» are in view however short the dock is, and the screen
        // under them takes what is left.
        if (key != null)
          AskKeyRow(onKey: busy ? null : key, trailing: terminal)
        else if (terminal != null)
          Align(alignment: Alignment.centerLeft, child: terminal),
        if (whole)
          // A plan (or several questions) read from the transcript: the short
          // line names it and the whole text scrolls in its own box.
          _Yield(
            child: _Boxed(
              key: const ValueKey<String>('ask-context'),
              child: Text(
                ask.questionFull.trim(),
                style: TextStyle(fontFamily: Orbita.sans, fontSize: 13.5, height: 1.45, color: textCol),
              ),
            ),
          )
        else if (ask.panel.isNotEmpty)
          // The screen as it is: its last lines are where the prompt is.
          _Yield(child: _Panel(key: const ValueKey<String>('ask-context'), lines: ask.panel, end: ask.raw)),
        if (ask.options.isNotEmpty)
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              for (final (int i, AskOption o) in ask.options.indexed) ...<Widget>[
                if (i > 0) const SizedBox(height: 8),
                _Option(key: ValueKey<String>('ask-opt-${o.row}'), option: o, onTap: null, readOnly: true),
              ],
            ],
          ),
        Text(
          key == null
              ? 'Muévete con las flechas y Tab de la barra; Enviar vacío es Enter y Esc lo cierra.'
              : ask.opened
                  ? 'Muévete con las teclas de arriba; Esc lo cierra.'
                  : 'No se puede elegir tocando: respóndela con las teclas de arriba o en la terminal.',
          style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: help),
        ),
      ]);
    }
    // The row in view when the card opens short of room: the one the digit
    // names (it reveals itself), else the cursor's, else the first.
    AskOption? lead;
    if (armedKey == null) {
      for (final AskOption o in ask.options) {
        if (o.kind == AskKind.free) continue;
        lead ??= o;
        if (o.highlighted) {
          lead = o;
          break;
        }
      }
    }
    return _Frame(budget: maxHeight, children: <Widget>[
      _Title(title),
      if (ask.tabs.length > 1) _tabs(),
      if (detail.isNotEmpty)
        // A long command or diff scrolls here, in what the question and the
        // rows leave: the rows to answer with stay in view under it.
        _Yield(
          child: _Boxed(
            key: const ValueKey<String>('ask-context'),
            child: Text(
              detail.join('\n'),
              style: TextStyle(fontFamily: Orbita.mono, fontSize: 12.5, height: 1.4, color: textCol),
            ),
          ),
        ),
      _Bounded(
        maxHeight: _questionMaxHeight,
        child: Text(
          question.isEmpty ? 'El agente espera tu respuesta' : question,
          style:
              TextStyle(fontFamily: Orbita.sans, fontSize: 15.5, height: 1.4, color: textCol, fontWeight: FontWeight.w600),
        ),
      ),
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          for (final (int i, AskOption o) in ask.options.indexed) ...<Widget>[
            if (i > 0) const SizedBox(height: 8),
            if (o.kind == AskKind.free && ask.freeInTerminal)
              // Read from the transcript: a typed answer only goes in the
              // terminal (the desktop refuses it here), so no field.
              _FreeInTerminal(key: ValueKey<String>('ask-opt-${o.row}'), onOpenTerminal: onOpenTerminal)
            else if (o.kind == AskKind.free)
              _Free(
                key: ValueKey<String>('ask-opt-${o.row}'),
                option: o,
                multi: ask.multi,
                enabled: !busy,
                onSend: (String t) => onAnswer(o, t),
                onFill: onFill == null ? null : (String t) => onFill!(o, t),
              )
            else
              _Option(
                key: ValueKey<String>('ask-opt-${o.row}'),
                option: o,
                armed: armedKey != null && armedKey == o.key,
                lead: identical(o, lead),
                armedHint: armedHint,
                onTap: busy ? null : () => onAnswer(o, null),
              ),
          ],
        ],
      ),
      if (ask.multi)
        Text(
            ask.freeInTerminal
                ? 'Marca las que quieras y al final toca el botón azul.'
                : 'Marca las que quieras; lo que escribas en «Otra respuesta» también se marca. Al final toca el botón azul.',
            style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: help)),
    ]);
  }

  /// The question tabs, with ‹ › that move between them when the pane can be
  /// worked from here.
  Widget _tabs() {
    final void Function(int step)? step = onTabStep;
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: <Widget>[
        if (step != null)
          _KeyChip(
            key: const ValueKey<String>('ask-tab-prev'),
            label: '‹',
            tooltip: 'Pregunta anterior',
            dense: true,
            onTap: busy ? null : () => step(-1),
          ),
        for (final (String label, bool done) in ask.tabs) _Tab(label: label, done: done),
        if (step != null)
          _KeyChip(
            key: const ValueKey<String>('ask-tab-next'),
            label: '›',
            tooltip: 'Pregunta siguiente',
            dense: true,
            onTap: busy ? null : () => step(1),
          ),
      ],
    );
  }
}

/// The keys that work a menu from the card when its rows cannot be tapped
/// (the screen as it is, a several-question form): they wrap to as many
/// lines as the pane needs, every key reachable with a mouse.
class AskKeyRow extends StatelessWidget {
  const AskKeyRow({super.key, required this.onKey, this.trailing});

  /// Null: the keys are off (an answer is on its way).
  final void Function(String key)? onKey;

  /// «Ver en Terminal», after the last key in the same rows.
  final Widget? trailing;

  static const List<(String label, String key, String tip)> keys = <(String, String, String)>[
    ('↑', 'Up', 'Flecha arriba'),
    ('↓', 'Down', 'Flecha abajo'),
    ('←', 'Left', 'Flecha izquierda'),
    ('→', 'Right', 'Flecha derecha'),
    ('Tab', 'Tab', 'Tab'),
    ('Espacio', 'Space', 'Espacio (marcar)'),
    ('Enter', 'Enter', 'Enter (confirmar)'),
    ('Esc', 'Escape', 'Esc (cancelar)'),
    ('1', '1', 'Tecla 1'),
    ('2', '2', 'Tecla 2'),
    ('3', '3', 'Tecla 3'),
    ('4', '4', 'Tecla 4'),
    ('5', '5', 'Tecla 5'),
    ('6', '6', 'Tecla 6'),
    ('7', '7', 'Tecla 7'),
    ('8', '8', 'Tecla 8'),
    ('9', '9', 'Tecla 9'),
    ('y', 'y', 'Tecla y (sí)'),
    ('n', 'n', 'Tecla n (no)'),
  ];

  @override
  Widget build(BuildContext context) {
    final void Function(String key)? press = onKey;
    return Wrap(
      key: const ValueKey<String>('ask-key-row'),
      spacing: 6,
      runSpacing: 6,
      children: <Widget>[
        for (final (String label, String key, String tip) k in keys)
          _KeyChip(
            key: ValueKey<String>('ask-key-${k.$2}'),
            label: k.$1,
            tooltip: k.$3,
            onTap: press == null ? null : () => press(k.$2),
          ),
        ?trailing,
      ],
    );
  }
}

/// One key of [AskKeyRow] (and «Ver en Terminal», ‹ ›): a flat chip, 36 high
/// (26 when [dense], inside a 40 px touch area on a phone), as wide as its
/// label. Hover, pressed and keyboard focus each show.
class _KeyChip extends StatefulWidget {
  const _KeyChip({super.key, required this.label, required this.tooltip, required this.onTap, this.dense = false});
  final String label;
  final String tooltip;
  final VoidCallback? onTap;
  final bool dense;

  @override
  State<_KeyChip> createState() => _KeyChipState();
}

class _KeyChipState extends State<_KeyChip> {
  bool _hover = false;
  bool _down = false;
  bool _focused = false;

  void _set(void Function() change) {
    if (mounted) setState(change);
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? p = _pal(context);
    final Color brand = p?.brand ?? Orbita.brand;
    final Color line2 = p?.line2 ?? Orbita.line2;
    final Color bg = p?.isLight == true ? p!.panel : (p?.bg ?? Orbita.bg);
    final Color panel2 = p?.panel2 ?? Orbita.panel2;
    final Color textCol = p?.text ?? Orbita.text;
    final bool enabled = widget.onTap != null;
    final bool dense = widget.dense;
    final double height = dense ? 26 : 36;
    // A phone's finger needs 40 px; the chip keeps its size inside it.
    final double touch = dense && p == null ? 40 : height;
    final BorderRadius radius = BorderRadius.circular(dense ? 999 : 9);
    final Color fill = !enabled
        ? bg
        : _down
            ? webMix(brand, .22, bg)
            : _hover
                ? panel2
                : bg;
    final Color edge = enabled && (_down || _hover || _focused) ? brand : line2;
    return SelectionContainer.disabled(
      child: Tooltip(
        message: widget.tooltip,
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: widget.onTap,
            customBorder: RoundedRectangleBorder(borderRadius: radius),
            mouseCursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
            // The chip paints its own states with the theme's tokens.
            overlayColor: const WidgetStatePropertyAll<Color>(Colors.transparent),
            onHover: (bool v) => _set(() => _hover = v),
            onHighlightChanged: (bool v) => _set(() => _down = v),
            onFocusChange: (bool v) => _set(() => _focused = v),
            child: Opacity(
              opacity: enabled ? 1 : .55,
              child: ConstrainedBox(
                constraints: BoxConstraints(minWidth: touch, minHeight: touch),
                // As wide as the label: never stretched by the row it is in.
                child: Center(
                  widthFactor: 1,
                  heightFactor: 1,
                  child: Container(
                    height: height,
                    constraints: BoxConstraints(minWidth: height),
                    padding: EdgeInsets.symmetric(horizontal: dense ? 8 : 12),
                    decoration: BoxDecoration(
                      color: fill,
                      borderRadius: radius,
                      border: Border.all(color: edge, width: _focused && enabled ? 1.5 : 1),
                    ),
                    child: Center(
                      widthFactor: 1,
                      child: Text(
                        widget.label,
                        maxLines: 1,
                        style: TextStyle(
                            fontFamily: Orbita.mono, fontSize: 12.5, height: 1, fontWeight: FontWeight.w600, color: textCol),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// «Other» of a question read from the transcript: said, not offered as a
/// field (a typed answer only goes in the terminal).
class _FreeInTerminal extends StatelessWidget {
  const _FreeInTerminal({super.key, required this.onOpenTerminal});
  final VoidCallback? onOpenTerminal;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? p = _pal(context);
    return Wrap(
      spacing: 10,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: <Widget>[
        Text(
          'Otra respuesta: en la terminal',
          style: TextStyle(fontFamily: Orbita.sans, fontSize: 13.5, height: 1.4, color: p?.dim ?? Orbita.dim),
        ),
        if (onOpenTerminal != null)
          _KeyChip(
            key: const ValueKey<String>('ask-open-terminal'),
            label: 'Ver en Terminal',
            tooltip: 'Abrir la terminal de este pane',
            onTap: onOpenTerminal,
          ),
      ],
    );
  }
}

/// A part of the card that may be long (a command, a plan, the screen): at
/// most [maxHeight], scrolling by itself with its own bar. [end]: it opens
/// at its last lines.
class _Bounded extends StatefulWidget {
  const _Bounded({required this.maxHeight, required this.child, this.end = false, this.padding = EdgeInsets.zero});
  final double maxHeight;
  final Widget child;
  final bool end;
  final EdgeInsets padding;

  @override
  State<_Bounded> createState() => _BoundedState();
}

class _BoundedState extends State<_Bounded> {
  final ScrollController _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: widget.maxHeight),
      child: Scrollbar(
        controller: _scroll,
        child: SingleChildScrollView(
          controller: _scroll,
          primary: false,
          reverse: widget.end,
          padding: widget.padding,
          child: widget.child,
        ),
      ),
    );
  }
}

/// [_Bounded] in the card's inset box (the command, the plan): as tall as
/// the card's column lets it be (see [_Yield]).
class _Boxed extends StatelessWidget {
  const _Boxed({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? p = _pal(context);
    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: p?.isLight == true ? p!.panel : (p?.bg ?? Orbita.bg),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: p?.line ?? Orbita.line),
      ),
      child: _Bounded(
        maxHeight: double.infinity,
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
        child: SizedBox(width: double.infinity, child: child),
      ),
    );
  }
}

/// Inline confirmation card for a pending 1-use MCP hub approval (Camino B):
/// shows full untruncated scrollable text + Copy button + Approve/Deny right inside chat.
class HubApprovalCard extends StatefulWidget {
  const HubApprovalCard({
    super.key,
    required this.approval,
    required this.onDecide,
    this.busy = false,
    this.maxHeight = double.infinity,
  });

  final HubApproval approval;
  final void Function(bool approve) onDecide;
  final bool busy;
  final double maxHeight;

  @override
  State<HubApprovalCard> createState() => _HubApprovalCardState();
}

class _HubApprovalCardState extends State<HubApprovalCard> {
  bool _copied = false;
  Timer? _copyTimer;

  @override
  void dispose() {
    _copyTimer?.cancel();
    super.dispose();
  }

  Future<void> _copyPreview() async {
    final String text = widget.approval.preview.trim();
    if (text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    setState(() => _copied = true);
    _copyTimer?.cancel();
    _copyTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _copied = false);
    });
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(const SnackBar(
        content: Text('Copiado'),
        duration: Duration(milliseconds: 1400),
      ));
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? p = _pal(context);
    final Color bg = p?.isLight == true ? p!.panel : (p?.bg ?? Orbita.bg);
    final Color line = p?.line ?? Orbita.line;
    final Color line2 = p?.line2 ?? Orbita.line2;
    final Color textCol = p?.text ?? Orbita.text;
    final Color dim = p?.dim ?? Orbita.dim;
    final Color brand = p?.brand ?? Orbita.brand;
    final Color onBrand = p?.onBrand ?? Orbita.onBrand;
    final Color done = p?.done ?? Orbita.done;

    final HubApproval approval = widget.approval;
    final String heading = approval.actionLabel == 'Enviar ahora' ? 'Confirmar envío' : 'Confirmar acción';
    final String meta = approval.tool.isEmpty ? approval.server : '${approval.server}/${approval.tool}';
    final String preview = approval.preview.trim();

    return _Frame(budget: widget.maxHeight, children: <Widget>[
      Row(
        children: <Widget>[
          Expanded(child: _Title(heading)),
          if (meta.isNotEmpty)
            Flexible(
              child: Text(
                meta,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontFamily: Orbita.mono, fontSize: 11.5, color: dim, fontWeight: FontWeight.w600),
              ),
            ),
          if (preview.isNotEmpty) ...<Widget>[
            const SizedBox(width: 8),
            SelectionContainer.disabled(
              child: Tooltip(
                message: 'Copiar texto completo',
                child: InkWell(
                  key: const ValueKey<String>('hub-copy-btn'),
                  onTap: () => unawaited(_copyPreview()),
                  borderRadius: BorderRadius.circular(6),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: _copied ? done.withValues(alpha: 0.14) : bg,
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: _copied ? done : line2),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(
                          _copied ? Icons.check_rounded : Icons.content_copy_rounded,
                          size: 12.5,
                          color: _copied ? done : dim,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          _copied ? 'Copiado' : 'Copiar',
                          style: TextStyle(
                            fontFamily: Orbita.sans,
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: _copied ? done : dim,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
      if (preview.isNotEmpty)
        _Yield(
          child: Container(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: line),
            ),
            child: SingleChildScrollView(
              child: SelectableText(
                preview,
                style: TextStyle(fontFamily: Orbita.mono, fontSize: 12.5, height: 1.45, color: textCol),
              ),
            ),
          ),
        ),
      Row(
        children: <Widget>[
          Expanded(
            child: SizedBox(
              height: 44,
              child: FilledButton(
                key: const ValueKey<String>('hub-approve-btn'),
                onPressed: widget.busy ? null : () => widget.onDecide(true),
                style: FilledButton.styleFrom(
                  backgroundColor: brand,
                  foregroundColor: onBrand,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  textStyle: const TextStyle(fontFamily: Orbita.sans, fontSize: 14, fontWeight: FontWeight.w700),
                ),
                child: Text(approval.actionLabel),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: SizedBox(
              height: 44,
              child: OutlinedButton(
                key: const ValueKey<String>('hub-cancel-btn'),
                onPressed: widget.busy ? null : () => widget.onDecide(false),
                style: OutlinedButton.styleFrom(
                  foregroundColor: dim,
                  side: BorderSide(color: line2),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  textStyle: const TextStyle(fontFamily: Orbita.sans, fontSize: 14, fontWeight: FontWeight.w600),
                ),
                child: const Text('Cancelar'),
              ),
            ),
          ),
        ],
      ),
      Text(
        'Confirmación de 1 uso en esta sesión. No necesitas ejecutar cc-approve.',
        style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: p?.dim ?? Orbita.dim),
      ),
    ]);
  }
}

/// `.cv-ask`: 16×18 padding, radius 16, the waiting amber mixed into the line
/// and the panel; its parts 12 px apart.
class _Frame extends StatelessWidget {
  const _Frame({required this.children, this.budget = double.infinity});
  final List<Widget> children;

  /// The height the card may take, frame included (see [_CardColumn]).
  final double budget;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? p = _pal(context);
    final Color waiting = p?.waiting ?? Orbita.waiting;
    final Color panel = p?.panel ?? Orbita.panel;
    final Color line = p?.line ?? Orbita.line;
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 18),
      decoration: BoxDecoration(
        color: webMix(waiting, .06, panel),
        border: Border.all(color: webMix(waiting, .55, line)),
        borderRadius: BorderRadius.circular(16),
      ),
      // Less the padding and the border above.
      child: _CardColumn(budget: budget - 34, children: children),
    );
  }
}

/// The part of the card that gives way (the command, the plan, the screen):
/// see [_CardColumn].
class _Yield extends ParentDataWidget<_CardParentData> {
  const _Yield({required super.child});

  @override
  void applyParentData(RenderObject renderObject) {
    final _CardParentData data = renderObject.parentData! as _CardParentData;
    if (data.yields) return;
    data.yields = true;
    renderObject.parent?.markNeedsLayout();
  }

  @override
  Type get debugTypicalAncestorWidgetClass => _CardColumn;
}

class _CardParentData extends ContainerBoxParentData<RenderBox> {
  bool yields = false;
}

/// The card's parts one under another, 12 apart, each as tall as it is. The
/// one in a [_Yield] is laid out last, in what [budget] leaves after the
/// others: at least 48 (the card then is taller than its dock, which
/// scrolls), at most 240 and 42 % of the budget. So a long command never
/// pushes the rows to answer with out of a short dock.
class _CardColumn extends MultiChildRenderObjectWidget {
  const _CardColumn({required this.budget, required super.children});
  final double budget;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderCardColumn(budget);

  @override
  void updateRenderObject(BuildContext context, _RenderCardColumn renderObject) => renderObject.budget = budget;
}

class _RenderCardColumn extends RenderBox
    with ContainerRenderObjectMixin<RenderBox, _CardParentData>, RenderBoxContainerDefaultsMixin<RenderBox, _CardParentData> {
  _RenderCardColumn(this._budget);

  static const double _gap = 12;
  static const double _yieldMin = 48;
  static const double _yieldMax = 240;
  static const double _yieldShare = .42;

  double _budget;
  set budget(double v) {
    if (v == _budget) return;
    _budget = v;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _CardParentData) child.parentData = _CardParentData();
  }

  /// The most the yielding part may take beside [fixed] (the others' sum,
  /// gaps included).
  double _yieldRoom(double fixed) {
    final double cap = math.max(_yieldMin, _budget * _yieldShare);
    return math.min((_budget - fixed).clamp(_yieldMin, _yieldMax), cap);
  }

  /// The children's heights in order, by [layoutChild]; the yielding one last.
  List<double> _heights(BoxConstraints constraints, ChildLayouter layoutChild) {
    final BoxConstraints part = BoxConstraints(
      minWidth: constraints.hasBoundedWidth ? constraints.maxWidth : 0,
      maxWidth: constraints.maxWidth,
    );
    final List<double> heights = List<double>.filled(childCount, 0);
    double fixed = childCount > 1 ? _gap * (childCount - 1) : 0;
    RenderBox? yielding;
    int yieldingAt = -1;
    int i = 0;
    for (RenderBox? child = firstChild; child != null; child = childAfter(child), i++) {
      if (yielding == null && (child.parentData! as _CardParentData).yields) {
        yielding = child;
        yieldingAt = i;
        continue;
      }
      heights[i] = layoutChild(child, part).height;
      fixed += heights[i];
    }
    if (yielding != null) {
      heights[yieldingAt] = layoutChild(yielding, part.copyWith(maxHeight: _yieldRoom(fixed))).height;
    }
    return heights;
  }

  static double _sum(List<double> heights) {
    double total = heights.length > 1 ? _gap * (heights.length - 1) : 0;
    for (final double h in heights) {
      total += h;
    }
    return total;
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    final double height = _sum(_heights(constraints, ChildLayoutHelper.dryLayoutChild));
    return constraints.constrain(Size(constraints.hasBoundedWidth ? constraints.maxWidth : 0, height));
  }

  @override
  void performLayout() {
    final List<double> heights = _heights(constraints, ChildLayoutHelper.layoutChild);
    double y = 0;
    double width = constraints.hasBoundedWidth ? constraints.maxWidth : 0;
    int i = 0;
    for (RenderBox? child = firstChild; child != null; child = childAfter(child), i++) {
      (child.parentData! as _CardParentData).offset = Offset(0, y);
      y += heights[i] + _gap;
      if (!constraints.hasBoundedWidth) width = math.max(width, child.size.width);
    }
    size = constraints.constrain(Size(width, _sum(heights)));
  }

  double _widest(double Function(RenderBox child) of) {
    double w = 0;
    for (RenderBox? child = firstChild; child != null; child = childAfter(child)) {
      w = math.max(w, of(child));
    }
    return w;
  }

  double _tall(double width) {
    double total = childCount > 1 ? _gap * (childCount - 1) : 0;
    for (RenderBox? child = firstChild; child != null; child = childAfter(child)) {
      final double h = child.getMaxIntrinsicHeight(width);
      total += (child.parentData! as _CardParentData).yields ? math.min(h, _yieldMax) : h;
    }
    return total;
  }

  @override
  double computeMinIntrinsicWidth(double height) => _widest((RenderBox c) => c.getMinIntrinsicWidth(double.infinity));

  @override
  double computeMaxIntrinsicWidth(double height) => _widest((RenderBox c) => c.getMaxIntrinsicWidth(double.infinity));

  @override
  double computeMinIntrinsicHeight(double width) => _tall(width);

  @override
  double computeMaxIntrinsicHeight(double width) => _tall(width);

  @override
  double? computeDistanceToActualBaseline(TextBaseline baseline) => defaultComputeDistanceToFirstActualBaseline(baseline);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) => defaultPaint(context, offset);
}

/// `.cv-ask-title`: an amber dot with a soft ring, then the title in capitals.
class _Title extends StatelessWidget {
  const _Title(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    final Color waiting = _pal(context)?.waiting ?? Orbita.waiting;
    return Row(
      children: <Widget>[
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(color: waiting, shape: BoxShape.circle),
          foregroundDecoration: _Ring(waiting),
        ),
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            text.toUpperCase(),
            style: TextStyle(
                fontFamily: Orbita.sans,
                fontSize: 12,
                height: 1,
                fontWeight: FontWeight.w700,
                letterSpacing: .5,
                color: waiting),
          ),
        ),
      ],
    );
  }
}

/// The 4 px ring around the title's dot (`box-shadow: 0 0 0 4px` at 20 %),
/// painted outside the dot so it takes no room, as on the web.
class _Ring extends Decoration {
  const _Ring(this.color);
  final Color color;

  @override
  BoxPainter createBoxPainter([VoidCallback? onChanged]) => _RingPainter(color);
}

class _RingPainter extends BoxPainter {
  _RingPainter(this.color);
  final Color color;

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
        ..color = color.withValues(alpha: .2),
    );
  }
}

/// A panel as the terminal shows it: monospace, its columns kept (it scrolls
/// sideways on a narrow phone).
class _Panel extends StatelessWidget {
  const _Panel({super.key, required this.lines, this.end = false});
  final List<String> lines;

  /// It opens at its last lines (the screen: the prompt is at the bottom).
  final bool end;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? p = _pal(context);
    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: p?.isLight == true ? p!.panel : (p?.bg ?? Orbita.bg),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: p?.line ?? Orbita.line),
      ),
      child: _Bounded(
        maxHeight: double.infinity,
        end: end,
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Text(
            lines.join('\n'),
            softWrap: false,
            style: TextStyle(fontFamily: Orbita.mono, fontSize: 12.5, height: 1.45, color: p?.text ?? Orbita.text),
          ),
        ),
      ),
    );
  }
}

class _Tab extends StatelessWidget {
  const _Tab({required this.label, required this.done});
  final String label;
  final bool done;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? p = _pal(context);
    final Color doneCol = p?.done ?? Orbita.done;
    final Color line2 = p?.line2 ?? Orbita.line2;
    final Color dim = p?.dim ?? Orbita.dim;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: done ? doneCol.withValues(alpha: 0.5) : line2),
      ),
      child: Text(
        '${done ? '✓ ' : ''}$label',
        style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, fontWeight: FontWeight.w600, color: done ? doneCol : dim),
      ),
    );
  }
}

/// `.cv-ask-opt b`: the row's number (☐/☑ in a multiple choice).
class _Badge extends StatelessWidget {
  const _Badge(this.mark);
  final String mark;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? p = _pal(context);
    final Color brand = p?.brand ?? Orbita.brand;
    final Color onBrand = p?.onBrand ?? Orbita.onBrand;
    final Color panel = p?.panel ?? Orbita.panel;
    final Color line2 = p?.line2 ?? Orbita.line2;
    final Color dim = p?.dim ?? Orbita.dim;
    // A multiple choice: an empty box, or filled with a check when ticked.
    if (mark == '☑' || mark == '☐') {
      final bool on = mark == '☑';
      return Container(
        width: 24,
        height: 24,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: on ? brand : panel,
          borderRadius: BorderRadius.circular(7),
          border: Border.all(color: on ? brand : line2, width: 1.5),
        ),
        child: on ? Icon(Icons.check_rounded, size: 17, color: onBrand) : null,
      );
    }
    return Container(
      width: 24,
      height: 24,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: panel,
        borderRadius: BorderRadius.circular(7),
        border: Border.all(color: line2),
      ),
      child: Text(mark,
          maxLines: 1,
          style: TextStyle(fontFamily: Orbita.mono, fontSize: 12, height: 1, fontWeight: FontWeight.w600, color: dim)),
    );
  }
}

/// `.cv-ask-opt`: a flat row (no shadow, so rows never look stuck together),
/// 46 high, radius 12; brand border when it is the cursor's row or pressed.
class _Option extends StatefulWidget {
  const _Option({
    super.key,
    required this.option,
    required this.onTap,
    this.armed = false,
    this.lead = false,
    this.armedHint = 'Enter para elegir',
    this.readOnly = false,
  });
  final AskOption option;
  final VoidCallback? onTap;

  /// The row to show when the card opens (the cursor's, else the first).
  final bool lead;

  /// The composer holds this row's digit: Enter picks it.
  final bool armed;
  final String armedHint;

  /// Shown to be read, not tapped (it is answered with the keys): full ink.
  final bool readOnly;

  @override
  State<_Option> createState() => _OptionState();
}

class _OptionState extends State<_Option> {
  bool _down = false;
  bool _hover = false;
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    if (widget.armed || widget.lead) _reveal();
  }

  @override
  void didUpdateWidget(_Option old) {
    super.didUpdateWidget(old);
    // The row the digit names, or the one the cursor moved to: in view.
    if ((widget.armed && !old.armed) || (widget.option.highlighted && !old.option.highlighted)) _reveal();
  }

  /// Scrolls the card just enough to show this row whole (nothing when it
  /// already is).
  void _reveal() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      Scrollable.ensureVisible(context, alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd);
      Scrollable.ensureVisible(context, alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart);
    });
  }

  void _setDown(bool v) {
    if (_down != v && mounted) setState(() => _down = v);
  }

  void _setHover(bool v) {
    if (_hover != v && mounted) setState(() => _hover = v);
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? p = _pal(context);
    final Color brand = p?.brand ?? Orbita.brand;
    final Color onBrand = p?.onBrand ?? Orbita.onBrand;
    final Color line2 = p?.line2 ?? Orbita.line2;
    final Color bg = p?.isLight == true ? p!.panel : (p?.bg ?? Orbita.bg);
    final Color panel2 = p?.panel2 ?? Orbita.panel2;
    final Color textCol = p?.text ?? Orbita.text;
    final Color dim = p?.dim ?? Orbita.dim;

    final AskOption o = widget.option;
    final bool enabled = widget.onTap != null;
    final bool submit = o.kind == AskKind.submit;
    final bool chat = o.kind == AskKind.chat;
    final bool lit = enabled && (_down || _hover || _focused || widget.armed);
    final String mark = o.checked == true
        ? '☑'
        : o.checked == false
            ? '☐'
            : o.key;
    final Color border = submit || lit
        ? brand
        : o.highlighted
            ? webMix(brand, .55, line2)
            : line2;
    final Color face = submit ? brand : (lit ? panel2 : bg);
    Widget box = Container(
      constraints: const BoxConstraints(minHeight: 46),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      decoration: BoxDecoration(
        color: face,
        borderRadius: BorderRadius.circular(12),
        // The chat row draws its border dashed (below); same box either way.
        border: Border.all(
          color: chat && !_focused ? Colors.transparent : border,
          width: _focused ? 2 : 1,
        ),
      ),
      child: submit
          ? Center(
              widthFactor: 1,
              child: Text('Enviar',
                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 14.5, fontWeight: FontWeight.w700, color: onBrand)),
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
                            color: chat ? dim : textCol),
                      ),
                      for (final String d in o.desc)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(d,
                              style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, height: 1.35, color: dim)),
                        ),
                    ],
                  ),
                ),
                if (widget.armed && enabled) ...<Widget>[
                  const SizedBox(width: 12),
                  Text(
                    widget.armedHint,
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, height: 1.4, fontWeight: FontWeight.w600, color: brand),
                  ),
                ],
              ],
            ),
    );
    if (chat) box = CustomPaint(foregroundPainter: _Dashed(border), child: box);
    Widget out = Opacity(
      opacity: enabled || widget.readOnly ? 1 : .55,
      child: Transform.translate(offset: Offset(0, _down && enabled ? 1 : 0), child: box),
    );
    out = FocusableActionDetector(
      enabled: enabled,
      mouseCursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
      onShowHoverHighlight: _setHover,
      onShowFocusHighlight: (bool f) {
        if (_focused != f && mounted) setState(() => _focused = f);
      },
      actions: <Type, Action<Intent>>{
        ActivateIntent: CallbackAction<ActivateIntent>(
          onInvoke: (ActivateIntent _) {
            widget.onTap?.call();
            return null;
          },
        ),
      },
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

/// «Type something»: a field and Enviar; the text answers on that row. What is
/// written fills the terminal's row a moment after the last key, and the field
/// shows what that row already has.
class _Free extends StatefulWidget {
  const _Free({
    super.key,
    required this.option,
    required this.enabled,
    required this.onSend,
    this.multi = false,
    this.onFill,
  });
  final AskOption option;
  final bool enabled;
  final bool multi;
  final void Function(String text) onSend;
  final Future<void> Function(String text)? onFill;

  @override
  State<_Free> createState() => _FreeState();
}

class _FreeState extends State<_Free> {
  late final TextEditingController _text = TextEditingController(text: widget.option.value);
  final FocusNode _focus = FocusNode();
  Timer? _fillTimer;
  bool _filling = false;
  String? _fillNext;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_onFocus);
  }

  @override
  void didUpdateWidget(_Free old) {
    super.didUpdateWidget(old);
    // Typed in the terminal (or elsewhere): shown here unless the person writes.
    final String v = widget.option.value;
    if (!_focus.hasFocus && _fillTimer == null && !_filling && v != _text.text) {
      _text.value = TextEditingValue(text: v, selection: TextSelection.collapsed(offset: v.length));
    }
  }

  void _changed(String t) {
    if (widget.onFill == null) return;
    _fillTimer?.cancel();
    _fillTimer = Timer(const Duration(milliseconds: 450), () {
      _fillTimer = null;
      _fill(t);
    });
  }

  Future<void> _fill(String t) async {
    if (_filling) {
      _fillNext = t;
      return;
    }
    _filling = true;
    await widget.onFill?.call(t);
    _filling = false;
    final String? next = _fillNext;
    _fillNext = null;
    if (next != null && mounted) await _fill(next);
  }

  void _onFocus() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _fillTimer?.cancel();
    _focus.removeListener(_onFocus);
    _focus.dispose();
    _text.dispose();
    super.dispose();
  }

  void _send() {
    final String t = _text.text.trim();
    if (t.isEmpty || !widget.enabled) return;
    _fillTimer?.cancel();
    _fillTimer = null;
    _fillNext = null;
    widget.onSend(t);
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? p = _pal(context);
    final Color brand = p?.brand ?? Orbita.brand;
    final Color onBrand = p?.onBrand ?? Orbita.onBrand;
    final Color line2 = p?.line2 ?? Orbita.line2;
    final Color bg = p?.isLight == true ? p!.panel : (p?.bg ?? Orbita.bg);
    final Color textCol = p?.text ?? Orbita.text;
    final Color faint = p?.faint ?? Orbita.faint;

    return Container(
      constraints: const BoxConstraints(minHeight: 46),
      padding: const EdgeInsets.fromLTRB(14, 5, 5, 5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
            color: _focus.hasFocus
                ? brand
                : widget.option.highlighted
                    ? webMix(brand, .55, line2)
                    : line2),
      ),
      child: Row(
        children: <Widget>[
          _Badge(switch (widget.option.checked) {
            true => '☑',
            false => '☐',
            null => widget.option.key.isEmpty ? '✎' : widget.option.key,
          }),
          const SizedBox(width: 12),
          Expanded(
            child: TextField(
              controller: _text,
              focusNode: _focus,
              enabled: widget.enabled,
              minLines: 1,
              maxLines: 4,
              maxLength: 2000,
              textInputAction: widget.multi ? TextInputAction.done : TextInputAction.send,
              onChanged: _changed,
              onSubmitted: (_) => _send(),
              style: TextStyle(fontFamily: Orbita.sans, fontSize: 14, color: textCol),
              decoration: InputDecoration(
                hintText: 'Escribe otra respuesta…',
                hintStyle: TextStyle(fontFamily: Orbita.sans, fontSize: 14, color: faint),
                counterText: '',
                filled: false,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(vertical: 8),
              ),
            ),
          ),
          const SizedBox(width: 12),
          SelectionContainer.disabled(
            child: Opacity(
              opacity: widget.enabled ? 1 : .55,
              child: Material(
                color: brand,
                borderRadius: BorderRadius.circular(9),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: widget.enabled ? _send : null,
                  child: SizedBox(
                    height: 36,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      child: Center(
                        widthFactor: 1,
                        child: Text(widget.multi ? 'Listo' : 'Enviar',
                            style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, fontWeight: FontWeight.w600, color: onBrand)),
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
