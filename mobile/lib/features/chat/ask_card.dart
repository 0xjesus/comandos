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
import 'code_tokens.dart';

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
    this.availableWidth,
    this.desktop = false,
    this.expanded = false,
    this.onToggleExpand,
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

  /// Optional outer width budget from the enclosing dock (used to switch
  /// cleanly to a 2-column option grid on wide desktop panes without nesting a
  /// `LayoutBuilder` inside `_CardColumn`, preserving intrinsic sizing).
  final double? availableWidth;

  /// Whether this card is rendered in a desktop shell (enables keyboard hint
  /// strip and 2-column desktop option grid when wide enough).
  final bool desktop;

  /// Whether the enclosing dock is currently expanded to give options more room.
  final bool expanded;

  /// Toggles expanded/compact dock height when more vertical room is available.
  final VoidCallback? onToggleExpand;

  /// A long question (several at once, a whole plan) scrolls past this.
  static const double _questionMaxHeight = 144;

  /// Bilingual ES+EN permission verb matcher.
  static final RegExp _permissionWords = RegExp(
    r'proceed|permit|allow|want to|make this edit|run\b|approve|confirm|'
    r'permitir|ejecutar|editar|aprobar|borrar|eliminar|enviar|continuar|confirmar|sobrescribir',
    caseSensitive: false,
  );

  /// Irreversible / destructive / external-effect signals (command or prompt).
  static final RegExp _destructiveWords = RegExp(
    r'rm\s+-rf|rm\s+-r\b|git\s+push\s+[^\n]*--force|git\s+reset\s+--hard|'
    r'drop\s+table|drop\s+database|truncate\s+table|delete\s+from|'
    r'\bsudo\s+|kill\s+-9|mkfs|dd\s+if=|format\s+|'
    r'enviar\s+ahora|send_email|send_message|publish\b|deploy\b|production\b|\bprod\b|irreversible',
    caseSensitive: false,
  );

  bool get _permission => _permissionWords.hasMatch(ask.question);

  _DecisionRisk get _risk {
    final String probe = '${ask.question}\n${ask.detail.join('\n')}';
    if (_destructiveWords.hasMatch(probe)) return _DecisionRisk.destructive;
    if (_permission || ask.detail.isNotEmpty) return _DecisionRisk.write;
    return _DecisionRisk.question;
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? p = _pal(context);
    final Color textCol = p?.text ?? Orbita.text;
    // Help lines at 12 px: `dim`, not `faint` (too weak on tinted cards).
    final Color help = p?.dim ?? Orbita.dim;
    final bool isLight = p?.isLight == true;

    final List<String> detail = ask.detail.where((String l) => l.trim().isNotEmpty).toList();
    final _DecisionRisk risk = _risk;
    final String title = ask.opened
        ? 'Menú abierto'
        : switch (risk) {
            _DecisionRisk.destructive => 'Acción irreversible',
            _DecisionRisk.write => 'Pide permiso',
            _DecisionRisk.question => 'Te pregunta',
          };
    final String question = ask.questionShown;
    if (ask.onlyPanel || !ask.answerable) {
      final void Function(String key)? key = onKey;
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
      return Semantics(
        liveRegion: risk == _DecisionRisk.destructive,
        child: _Frame(budget: maxHeight, expanded: expanded, busy: busy, risk: risk, children: <Widget>[
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8,
            runSpacing: 6,
            children: <Widget>[
              _Title(title, risk: risk, badge: busy ? 'Enviando…' : null),
              if (onToggleExpand != null) _expandChip(),
            ],
          ),
          if (ask.tabs.length > 1 || (ask.tabs.isNotEmpty && ask.activeTab == ask.tabs.length)) _tabs(),
          if (whole) ...<Widget>[
            if (ask.question.isNotEmpty) Text(ask.question, style: questionStyle),
          ] else if (question.isNotEmpty && !ask.opened)
            _Bounded(maxHeight: _questionMaxHeight, child: Text(question, style: questionStyle)),
          if (key != null)
            AskKeyRow(onKey: busy ? null : key, trailing: terminal)
          else if (terminal != null)
            Align(alignment: Alignment.centerLeft, child: terminal),
          if (whole)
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
        ]),
      );
    }
    // Never auto-highlight primary approve lead on destructive actions.
    AskOption? lead;
    if (armedKey == null && risk != _DecisionRisk.destructive) {
      for (final AskOption o in ask.options) {
        if (o.kind == AskKind.free) continue;
        lead ??= o;
        if (o.highlighted) {
          lead = o;
          break;
        }
      }
    }
    final String detailJoined = detail.join('\n');
    final TextStyle detailMono = TextStyle(fontFamily: Orbita.mono, fontSize: 12.5, height: 1.4, color: textCol);
    // Cap syntax highlighting in AskCard previews at 16 KB (perf guardrail).
    final String detailLang = _looksLikeDiffPreview(detailJoined) ? 'diff' : 'sh';
    final List<InlineSpan> detailSpans = detailJoined.length <= 16384
        ? codeSpans(detailLang, detailJoined, detailMono, light: isLight, palette: p)
        : <InlineSpan>[TextSpan(text: detailJoined, style: detailMono)];

    final int choiceCount = ask.options
        .where((AskOption o) => o.kind != AskKind.free && o.kind != AskKind.chat && o.kind != AskKind.submit)
        .length;
    final String? headerBadge = busy
        ? 'Enviando…'
        : (choiceCount >= 3 ? '$choiceCount opciones' : null);

    return Semantics(
      liveRegion: risk == _DecisionRisk.destructive,
      child: _Frame(budget: maxHeight, expanded: expanded, busy: busy, risk: risk, children: <Widget>[
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 6,
          children: <Widget>[
            _Title(title, risk: risk, badge: headerBadge),
            if (onToggleExpand != null || onKey != null)
              Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  if (onToggleExpand != null) _expandChip(),
                  if (onKey != null)
                    _KeyChip(
                      key: const ValueKey<String>('ask-cancel-esc'),
                      label: 'Cancelar (Esc)',
                      tooltip: 'Cancelar o cerrar este aviso (Esc)',
                      dense: true,
                      onTap: busy ? null : () => onKey!('Escape'),
                    ),
                ],
              ),
          ],
        ),
        if (ask.tabs.length > 1 || (ask.tabs.isNotEmpty && ask.activeTab == ask.tabs.length)) _tabs(),
        if (detail.isNotEmpty)
          _Yield(
            child: _Boxed(
              key: const ValueKey<String>('ask-context'),
              child: Text.rich(TextSpan(style: detailMono, children: detailSpans)),
            ),
          ),
        _Bounded(
          maxHeight: _questionMaxHeight,
          child: Text(
            question.isEmpty ? 'El agente espera tu respuesta' : question,
            style: TextStyle(
              fontFamily: Orbita.sans,
              fontSize: 15.5,
              height: 1.4,
              color: textCol,
              fontWeight: FontWeight.w600,
              letterSpacing: -0.15,
            ),
          ),
        ),
        _buildOptions(context, lead: lead, desktop: desktop),
        if (ask.multi)
          Text(
              ask.freeInTerminal
                  ? 'Marca las que quieras y al final toca el botón azul.'
                  : 'Marca las que quieras; lo que escribas en «Otra respuesta» también se marca. Al final toca el botón azul.',
              style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: help)),
        if (desktop && maxHeight >= 240 && ask.options.isNotEmpty)
          _KeyboardHintBar(
            choiceCount: choiceCount,
            hasTabs: ask.tabs.length > 1,
          ),
      ]),
    );
  }

  Widget _buildOptionTile(AskOption o, {required AskOption? lead}) {
    if (o.kind == AskKind.free && ask.freeInTerminal) {
      return _FreeInTerminal(key: ValueKey<String>('ask-opt-${o.row}'), onOpenTerminal: onOpenTerminal);
    }
    if (o.kind == AskKind.free) {
      return _Free(
        key: ValueKey<String>('ask-opt-${o.row}'),
        option: o,
        multi: ask.multi,
        enabled: !busy,
        onSend: (String t) => onAnswer(o, t),
        onFill: onFill == null ? null : (String t) => onFill!(o, t),
      );
    }
    return _Option(
      key: ValueKey<String>('ask-opt-${o.row}'),
      option: o,
      armed: armedKey != null && armedKey == o.key,
      lead: identical(o, lead),
      armedHint: armedHint,
      onTap: busy ? null : () => onAnswer(o, null),
    );
  }

  Widget _buildOptions(BuildContext context, {required AskOption? lead, required bool desktop}) {
    final List<AskOption> choices = <AskOption>[];
    final List<AskOption> trailing = <AskOption>[];
    for (final AskOption o in ask.options) {
      if (o.kind == AskKind.free || o.kind == AskKind.chat || o.kind == AskKind.submit) {
        trailing.add(o);
      } else {
        choices.add(o);
      }
    }
    final double cardWidth = availableWidth ?? MediaQuery.sizeOf(context).width;
    final bool compactEnoughForGrid = choices.length >= 4 &&
        MediaQuery.textScalerOf(context).scale(14) <= 18 &&
        choices.every((AskOption o) => o.label.length <= 88 && o.desc.join(' ').length <= 150);
    final bool twoCol = desktop && compactEnoughForGrid && cardWidth >= 660;

    if (!twoCol) {
      final double gap = ask.options.length >= 4 ? 6 : 8;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          for (final (int i, AskOption o) in ask.options.indexed) ...<Widget>[
            if (i > 0) SizedBox(height: gap),
            _buildOptionTile(o, lead: lead),
          ],
        ],
      );
    }

    // Balanced 2-column grid for choices on wide desktop panes; an odd last
    // choice spans full width so there is never a dangling half-row.
    final List<Widget> rows = <Widget>[];
    for (int i = 0; i < choices.length; i += 2) {
      if (i + 1 < choices.length) {
        rows.add(
          IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Expanded(child: _buildOptionTile(choices[i], lead: lead)),
                const SizedBox(width: 8),
                Expanded(child: _buildOptionTile(choices[i + 1], lead: lead)),
              ],
            ),
          ),
        );
      } else {
        rows.add(_buildOptionTile(choices[i], lead: lead));
      }
    }
    return Column(
      key: const ValueKey<String>('ask-options-grid'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (final (int i, Widget r) in rows.indexed) ...<Widget>[
          if (i > 0) const SizedBox(height: 7),
          r,
        ],
        for (final AskOption o in trailing) ...<Widget>[
          const SizedBox(height: 7),
          _buildOptionTile(o, lead: lead),
        ],
      ],
    );
  }

  Widget _expandChip() => _KeyChip(
        key: const ValueKey<String>('ask-dock-expand'),
        label: expanded ? 'Compactar' : 'Más espacio',
        tooltip: expanded ? 'Volver al tamaño normal del cuadro' : 'Ampliar el cuadro para ver todas las opciones',
        dense: true,
        onTap: onToggleExpand,
      );

  static bool _looksLikeDiffPreview(String body) {
    final List<String> lines = body.split('\n').where((String l) => l.isNotEmpty).toList();
    return lines.any((String l) => l.startsWith('@@') || l.startsWith('+++ ') || l.startsWith('--- ')) ||
        (lines.any((String l) => l.startsWith('+')) && lines.any((String l) => l.startsWith('-')));
  }

  /// The question tabs, with ‹ › and directly clickable tab pills (including
  /// the final Submit review tab) so every tab of a multi-question menu can be
  /// traversed effortlessly in Markdown/Chat view.
  Widget _tabs() {
    final void Function(int step)? step = onTabStep;
    final int total = ask.tabs.length;
    final int? active = ask.activeTab;
    final bool onSubmit = active != null && active >= total;

    VoidCallback? onTapIndex(int target) {
      if (step == null || busy) return null;
      if (active != null) {
        final int delta = target - active;
        if (delta == 0) return null;
        return () => step(delta);
      }
      // Without an active index from the server, clicking the first tab steps
      // left and clicking later tabs (or Submit) steps right.
      return () => step(target == 0 ? -1 : 1);
    }

    return Wrap(
      spacing: 6,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: <Widget>[
        if (step != null)
          _KeyChip(
            key: const ValueKey<String>('ask-tab-prev'),
            label: '‹',
            tooltip: 'Pregunta anterior (Alt+←)',
            dense: true,
            onTap: busy ? null : () => step(-1),
          ),
        for (final (int i, (String label, bool done)) in ask.tabs.indexed)
          _Tab(
            key: ValueKey<String>('ask-tab-$i'),
            label: label,
            done: done,
            active: active == i,
            onTap: onTapIndex(i),
          ),
        if (total > 1)
          _Tab(
            key: const ValueKey<String>('ask-tab-submit'),
            label: 'Enviar',
            done: false,
            active: onSubmit,
            isSubmit: true,
            onTap: onTapIndex(total),
          ),
        if (step != null)
          _KeyChip(
            key: const ValueKey<String>('ask-tab-next'),
            label: '›',
            tooltip: 'Pregunta siguiente (Alt+→)',
            dense: true,
            onTap: busy ? null : () => step(1),
          ),
        if (active != null && total > 1)
          Builder(builder: (BuildContext ctx) {
            final DesktopPalette? p = _pal(ctx);
            final String badge = onSubmit ? 'Resumen' : '${active + 1}/$total';
            return Text(
              badge,
              key: const ValueKey<String>('ask-tab-counter'),
              style: TextStyle(
                fontFamily: Orbita.mono,
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: p?.dim ?? Orbita.dim,
                fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
              ),
            );
          }),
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

  static const List<(String label, String key, String tip)> navKeys = <(String, String, String)>[
    ('↑', 'Up', 'Flecha arriba'),
    ('↓', 'Down', 'Flecha abajo'),
    ('←', 'Left', 'Flecha izquierda'),
    ('→', 'Right', 'Flecha derecha'),
  ];

  static const List<(String label, String key, String tip)> actionKeys = <(String, String, String)>[
    ('Enter', 'Enter', 'Enter (confirmar)'),
    ('Esc', 'Escape', 'Esc (cancelar)'),
    ('Tab', 'Tab', 'Tab'),
    ('Espacio', 'Space', 'Espacio (marcar)'),
  ];

  static const List<(String label, String key, String tip)> quickKeys = <(String, String, String)>[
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

  static const List<(String label, String key, String tip)> keys = <(String, String, String)>[
    ...navKeys,
    ('Tab', 'Tab', 'Tab'),
    ('Espacio', 'Space', 'Espacio (marcar)'),
    ('Enter', 'Enter', 'Enter (confirmar)'),
    ('Esc', 'Escape', 'Esc (cancelar)'),
    ...quickKeys,
  ];

  static IconData? _navIcon(String key) => switch (key) {
        'Up' => Icons.arrow_upward_rounded,
        'Down' => Icons.arrow_downward_rounded,
        'Left' => Icons.arrow_back_rounded,
        'Right' => Icons.arrow_forward_rounded,
        _ => null,
      };

  @override
  Widget build(BuildContext context) {
    final void Function(String key)? press = onKey;
    final DesktopPalette? p = _pal(context);
    final bool isDesk = p != null;
    final Color line = p?.line ?? Orbita.line;
    final Color groupBg = p?.isLight == true
        ? p!.panel2.withValues(alpha: 0.55)
        : (p?.bg ?? Orbita.bg).withValues(alpha: 0.55);

    if (!isDesk) {
      return Wrap(
        key: const ValueKey<String>('ask-key-row'),
        spacing: 6,
        runSpacing: 6,
        children: <Widget>[
          for (final (String label, String key, String tip) k in keys)
            _KeyChip(
              key: ValueKey<String>('ask-key-${k.$2}'),
              label: k.$1,
              icon: _navIcon(k.$2),
              tooltip: k.$3,
              primary: k.$2 == 'Enter',
              onTap: press == null ? null : () => press(k.$2),
            ),
          ?trailing,
        ],
      );
    }

    // Desktop: two sleek, semantically grouped strips instead of 19 clunky squares:
    // Strip 1: joined arrow cluster + primary Enter + Esc/Tab/Espacio (+ Ver en Terminal).
    // Strip 2: quiet compact 1–9 · y · n micro-shortcuts neatly on one single line.
    return Column(
      key: const ValueKey<String>('ask-key-row'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Wrap(
          spacing: 6,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            Container(
              padding: const EdgeInsets.all(2),
              decoration: BoxDecoration(
                color: groupBg,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: line),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  for (final (String label, String key, String tip) k in navKeys)
                    _KeyChip(
                      key: ValueKey<String>('ask-key-${k.$2}'),
                      label: k.$1,
                      icon: _navIcon(k.$2),
                      tooltip: k.$3,
                      compact: true,
                      borderless: true,
                      onTap: press == null ? null : () => press(k.$2),
                    ),
                ],
              ),
            ),
            for (final (String label, String key, String tip) k in actionKeys)
              _KeyChip(
                key: ValueKey<String>('ask-key-${k.$2}'),
                label: k.$1,
                tooltip: k.$3,
                compact: true,
                primary: k.$2 == 'Enter',
                onTap: press == null ? null : () => press(k.$2),
              ),
            ?trailing,
          ],
        ),
        const SizedBox(height: 5),
        Wrap(
          spacing: 3,
          runSpacing: 3,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            for (final (int idx, (String label, String key, String tip) k) in quickKeys.indexed) ...<Widget>[
              if (idx == 9)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 3),
                  child: Container(width: 1, height: 14, color: line),
                ),
              _KeyChip(
                key: ValueKey<String>('ask-key-${k.$2}'),
                label: k.$1,
                tooltip: k.$3,
                micro: true,
                onTap: press == null ? null : () => press(k.$2),
              ),
            ],
          ],
        ),
      ],
    );
  }
}

/// One key of [AskKeyRow] (and «Ver en Terminal», ‹ ›): a flat chip, 36 high
/// (26 when [dense], 28 when [compact], 24 when [micro]).
class _KeyChip extends StatefulWidget {
  const _KeyChip({
    super.key,
    required this.label,
    required this.tooltip,
    required this.onTap,
    this.icon,
    this.dense = false,
    this.compact = false,
    this.micro = false,
    this.primary = false,
    this.borderless = false,
  });
  final String label;
  final String tooltip;
  final VoidCallback? onTap;
  final IconData? icon;
  final bool dense;
  final bool compact;
  final bool micro;
  final bool primary;
  final bool borderless;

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
    final Color line = p?.line ?? Orbita.line;
    final Color line2 = p?.line2 ?? Orbita.line2;
    final Color bg = p?.isLight == true ? p!.panel : (p?.bg ?? Orbita.bg);
    final Color panel2 = p?.panel2 ?? Orbita.panel2;
    final Color textCol = p?.text ?? Orbita.text;
    final Color dim = p?.dim ?? Orbita.dim;
    final bool enabled = widget.onTap != null;
    final bool dense = widget.dense;
    final double height = widget.micro ? 24 : (dense ? 26 : (widget.compact ? 28 : 36));
    // A phone's finger needs at least 44 dp; the chip keeps its visual pill inside it.
    final double touch = dense && p == null ? 44 : height;
    final BorderRadius radius = BorderRadius.circular(dense ? 999 : (widget.micro ? 6 : 7));
    final Color fill = !enabled
        ? (widget.borderless ? Colors.transparent : bg)
        : _down
            ? webMix(brand, .24, bg)
            : widget.primary
                ? brand.withValues(alpha: p?.isLight == true ? 0.16 : 0.24)
                : _hover
                    ? panel2
                    : (widget.borderless || widget.micro ? Colors.transparent : bg);
    final Color edge = !enabled
        ? (widget.borderless ? Colors.transparent : line)
        : (_down || _hover || _focused || widget.primary)
            ? brand.withValues(alpha: widget.primary ? 0.72 : 1.0)
            : (widget.borderless ? Colors.transparent : (widget.micro ? line.withValues(alpha: 0.65) : line2));
    final Color ink = widget.micro && !_hover && !_focused ? dim : textCol;
    final double hPad = widget.micro ? 7 : (dense ? 8 : (widget.compact ? 9 : 12));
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
                    constraints: BoxConstraints(minWidth: height, minHeight: height),
                    padding: EdgeInsets.symmetric(horizontal: hPad, vertical: widget.micro ? 3 : 4),
                    decoration: BoxDecoration(
                      color: fill,
                      borderRadius: radius,
                      border: widget.borderless && !_hover && !_focused && !_down
                          ? null
                          : Border.all(color: edge, width: _focused && enabled ? 1.5 : 1),
                    ),
                    child: Center(
                      widthFactor: 1,
                      heightFactor: 1,
                      child: widget.icon != null
                          ? Icon(
                              widget.icon,
                              size: widget.compact ? 14 : 16,
                              color: ink,
                              semanticLabel: widget.tooltip,
                            )
                          : Text(
                              widget.label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: Orbita.mono,
                                fontFamilyFallback: const <String>[Orbita.sans],
                                fontSize: widget.micro ? 11.5 : 12,
                                height: 1.1,
                                fontWeight: widget.primary ? FontWeight.w700 : FontWeight.w600,
                          color: ink,
                        ),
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
      child: MediaQuery.removePadding(
        context: context,
        removeTop: true,
        removeBottom: true,
        removeLeft: true,
        removeRight: true,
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
    this.expanded = false,
    this.onToggleExpand,
  });

  final HubApproval approval;
  final void Function(bool approve) onDecide;
  final bool busy;
  final double maxHeight;
  final bool expanded;
  final VoidCallback? onToggleExpand;

  @override
  State<HubApprovalCard> createState() => _HubApprovalCardState();
}

class _HubApprovalCardState extends State<HubApprovalCard> {
  bool _copied = false;
  Timer? _copyTimer;
  Timer? _countdownTimer;
  int? _secsLeft;
  final ScrollController _previewScroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _resetCountdown();
  }

  @override
  void didUpdateWidget(HubApprovalCard old) {
    super.didUpdateWidget(old);
    if (old.approval.id != widget.approval.id || old.approval.remainingSecs != widget.approval.remainingSecs) {
      _resetCountdown();
    }
  }

  void _resetCountdown() {
    _countdownTimer?.cancel();
    _secsLeft = widget.approval.remainingSecs;
    if (_secsLeft != null && _secsLeft! > 0) {
      _countdownTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        final int cur = _secsLeft ?? 0;
        if (cur <= 0) {
          _countdownTimer?.cancel();
          return;
        }
        setState(() => _secsLeft = cur - 1);
      });
    }
  }

  @override
  void dispose() {
    _copyTimer?.cancel();
    _countdownTimer?.cancel();
    _previewScroll.dispose();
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
    final bool isLight = p?.isLight == true;
    final Color bg = isLight ? p!.panel2 : (p?.bg ?? Orbita.bg);
    final Color line = p?.line ?? Orbita.line;
    final Color line2 = p?.line2 ?? Orbita.line2;
    final Color textCol = p?.text ?? Orbita.text;
    final Color dim = p?.dim ?? Orbita.dim;
    final Color brand = p?.brand ?? Orbita.brand;
    final Color onBrand = p?.onBrand ?? Orbita.onBrand;
    final Color done = p?.done ?? Orbita.done;
    final Color err = p?.err ?? Orbita.err;
    final Color waiting = p?.waiting ?? Orbita.waiting;

    final HubApproval approval = widget.approval;
    final String meta = approval.tool.isEmpty ? approval.server : '${approval.server}/${approval.tool}';
    final String preview = approval.preview.trim();
    final bool externalOrDestructive = approval.actionLabel == 'Enviar ahora' ||
        AskCard._destructiveWords.hasMatch('$meta\n${approval.actionLabel}\n$preview');
    final _DecisionRisk risk = externalOrDestructive ? _DecisionRisk.destructive : _DecisionRisk.write;
    final String heading = approval.actionLabel == 'Enviar ahora'
        ? 'Confirmar envío'
        : (externalOrDestructive ? 'Acción irreversible' : 'Confirmar acción');
    final bool expired = _secsLeft != null && _secsLeft! <= 0;
    final bool urgentTime = _secsLeft != null && _secsLeft! <= 15;
    final Color approveBg = externalOrDestructive ? err : brand;
    final Color approveFg = externalOrDestructive ? (isLight ? Colors.white : onBrand) : onBrand;

    return Semantics(
      liveRegion: true,
      child: _Frame(budget: widget.maxHeight, expanded: widget.expanded, busy: widget.busy, risk: risk, children: <Widget>[
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 6,
          children: <Widget>[
            _Title(heading, risk: risk),
            if (widget.onToggleExpand != null)
              _KeyChip(
                key: const ValueKey<String>('hub-dock-expand'),
                label: widget.expanded ? 'Compactar' : 'Más espacio',
                tooltip: widget.expanded
                    ? 'Volver al tamaño normal del cuadro'
                    : 'Ampliar el cuadro para ver todo el contenido',
                dense: true,
                onTap: widget.onToggleExpand,
              ),
            if (externalOrDestructive && approval.actionLabel == 'Enviar ahora')
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: err.withValues(alpha: isLight ? 0.14 : 0.18),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: err.withValues(alpha: 0.55)),
                ),
                child: Text(
                  'Irreversible',
                  style: TextStyle(
                    fontFamily: Orbita.sans,
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    color: isLight ? textCol : err,
                  ),
                ),
              ),
            if (_secsLeft != null)
              Container(
                key: const ValueKey<String>('hub-countdown'),
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
                decoration: BoxDecoration(
                  color: (urgentTime ? err : waiting).withValues(alpha: isLight ? 0.16 : 0.18),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: (urgentTime ? err : waiting).withValues(alpha: 0.6)),
                ),
                child: Text(
                  expired ? 'Expiró' : 'Expira en ${_secsLeft}s',
                  style: TextStyle(
                    fontFamily: Orbita.mono,
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    color: isLight ? textCol : (urgentTime ? err : waiting),
                    fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                  ),
                ),
              ),
            if (meta.isNotEmpty)
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 200),
                child: Text(
                  meta,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontFamily: Orbita.mono, fontSize: 11.5, color: dim, fontWeight: FontWeight.w600),
                ),
              ),
            if (preview.isNotEmpty)
              SelectionContainer.disabled(
                child: Tooltip(
                  message: 'Copiar texto completo',
                  child: Material(
                    color: _copied ? done.withValues(alpha: isLight ? 0.18 : 0.16) : bg,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(6),
                      side: BorderSide(color: _copied ? done : line2),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      key: const ValueKey<String>('hub-copy-btn'),
                      onTap: () => unawaited(_copyPreview()),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(minHeight: 28, minWidth: 66),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                          child: Center(
                            widthFactor: 1,
                            heightFactor: 1,
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: <Widget>[
                                Icon(
                                  _copied ? Icons.check_rounded : Icons.content_copy_rounded,
                                  size: 12.5,
                                  color: _copied ? (isLight ? textCol : done) : dim,
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  _copied ? 'Listo' : 'Copiar',
                                  style: TextStyle(
                                    fontFamily: Orbita.sans,
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: _copied ? (isLight ? textCol : done) : dim,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
        if (preview.isNotEmpty)
          _Yield(
            child: Container(
              clipBehavior: Clip.antiAlias,
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: line),
              ),
              child: MediaQuery.removePadding(
                context: context,
                removeTop: true,
                removeBottom: true,
                removeLeft: true,
                removeRight: true,
                child: Scrollbar(
                  controller: _previewScroll,
                  thumbVisibility: true,
                  child: SingleChildScrollView(
                    controller: _previewScroll,
                    child: SelectableText(
                      preview,
                      style: TextStyle(fontFamily: Orbita.mono, fontSize: 12.5, height: 1.45, color: textCol),
                    ),
                  ),
                ),
              ),
            ),
          ),
        Row(
          children: <Widget>[
            Expanded(
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 44),
                child: FilledButton(
                  key: const ValueKey<String>('hub-approve-btn'),
                  onPressed: (widget.busy || expired) ? null : () => widget.onDecide(true),
                  style: FilledButton.styleFrom(
                    backgroundColor: approveBg,
                    foregroundColor: approveFg,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                    textStyle: const TextStyle(fontFamily: Orbita.sans, fontSize: 14, fontWeight: FontWeight.w700),
                  ),
                  child: Text(expired ? 'Expirado' : approval.actionLabel),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 44),
                child: OutlinedButton(
                  key: const ValueKey<String>('hub-cancel-btn'),
                  onPressed: widget.busy ? null : () => widget.onDecide(false),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: textCol,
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
          'Confirmación de 1 uso para esta acción en tu sesión. Pulsa Esc para cancelar.',
          style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: p?.dim ?? Orbita.dim),
        ),
      ]),
    );
  }
}

enum _DecisionRisk { question, write, destructive }

Color _riskAccent(_DecisionRisk risk, DesktopPalette? p) => switch (risk) {
      _DecisionRisk.question => p?.working ?? Orbita.working,
      _DecisionRisk.write => p?.waiting ?? Orbita.waiting,
      _DecisionRisk.destructive => p?.err ?? Orbita.err,
    };

IconData _riskIcon(_DecisionRisk risk) => switch (risk) {
      _DecisionRisk.question => Icons.help_outline_rounded,
      _DecisionRisk.write => Icons.terminal_rounded,
      _DecisionRisk.destructive => Icons.warning_amber_rounded,
    };

/// `.cv-ask`: sculpted decision-deck surface with subtle tonal gradient,
/// crisp top risk accent rail (morphing into a progress bar when [busy]), and
/// soft elevation over the feed.
class _Frame extends StatelessWidget {
  const _Frame({
    required this.children,
    this.budget = double.infinity,
    this.expanded = false,
    this.busy = false,
    this.risk = _DecisionRisk.write,
  });
  final List<Widget> children;
  final double budget;
  final bool expanded;
  final bool busy;
  final _DecisionRisk risk;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? p = _pal(context);
    final Color accent = _riskAccent(risk, p);
    final Color panel = p?.panel ?? Orbita.panel;
    final Color line = p?.line ?? Orbita.line;
    final bool isLight = p?.isLight == true;
    final bool reduceMotion = MediaQuery.disableAnimationsOf(context);
    final double tint = risk == _DecisionRisk.destructive ? (isLight ? .10 : .09) : (isLight ? .08 : .06);
    final double borderW = switch (risk) {
      _DecisionRisk.destructive => 1.8,
      _DecisionRisk.write => 1.35,
      _DecisionRisk.question => 1.0,
    };
    final Color topTint = webMix(accent, tint + (isLight ? .035 : .045), panel);
    final Color bottomTint = webMix(accent, tint * .45, panel);
    final Color borderCol = webMix(accent, risk == _DecisionRisk.destructive ? .75 : .52, line);

    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(16),
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: (isLight ? Colors.black : Colors.black).withValues(alpha: isLight ? 0.08 : 0.28),
            blurRadius: isLight ? 16 : 22,
            offset: const Offset(0, -3),
            spreadRadius: -4,
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: Container(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: <Color>[topTint, bottomTint],
            ),
            border: Border.all(color: borderCol, width: borderW),
            borderRadius: BorderRadius.circular(16),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (busy && !reduceMotion)
                LinearProgressIndicator(
                  key: const ValueKey<String>('ask-busy-bar'),
                  minHeight: 2.5,
                  color: accent,
                  backgroundColor: accent.withValues(alpha: 0.18),
                )
              else
                Container(
                  height: 2.5,
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: <Color>[
                        accent.withValues(alpha: busy ? 0.95 : 0.85),
                        accent.withValues(alpha: 0.22),
                      ],
                    ),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                child: _CardColumn(budget: budget - 28, expanded: expanded, children: children),
              ),
            ],
          ),
        ),
      ),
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
  const _CardColumn({required this.budget, this.expanded = false, required super.children});
  final double budget;
  final bool expanded;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderCardColumn(budget, expanded: expanded);

  @override
  void updateRenderObject(BuildContext context, _RenderCardColumn renderObject) {
    renderObject
      ..budget = budget
      ..expanded = expanded;
  }
}

class _RenderCardColumn extends RenderBox
    with ContainerRenderObjectMixin<RenderBox, _CardParentData>, RenderBoxContainerDefaultsMixin<RenderBox, _CardParentData> {
  _RenderCardColumn(this._budget, {bool expanded = false}) : _expanded = expanded;

  static const double _gap = 10;
  static const double _yieldMin = 48;
  static const double _yieldMax = 240;
  static const double _yieldMaxExpanded = 420;
  static const double _yieldShare = .42;
  static const double _yieldShareExpanded = .58;

  double _budget;
  set budget(double v) {
    if (v == _budget) return;
    _budget = v;
    markNeedsLayout();
  }

  bool _expanded;
  set expanded(bool v) {
    if (v == _expanded) return;
    _expanded = v;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _CardParentData) child.parentData = _CardParentData();
  }

  /// The most the yielding part may take beside [fixed] (the others' sum,
  /// gaps included).
  double _yieldRoom(double fixed) {
    final double maxCap = _expanded ? _yieldMaxExpanded : _yieldMax;
    final double share = _expanded ? _yieldShareExpanded : _yieldShare;
    final double cap = math.max(_yieldMin, _budget * share);
    return math.min((_budget - fixed).clamp(_yieldMin, maxCap), cap);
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

/// `.cv-ask-title`: risk-aware icon medallion + title in capitals + optional
/// contextual count or status badge (never color-only).
class _Title extends StatelessWidget {
  const _Title(this.text, {this.risk = _DecisionRisk.write, this.badge});
  final String text;
  final _DecisionRisk risk;
  final String? badge;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? p = _pal(context);
    final Color accent = _riskAccent(risk, p);
    final Color textInk = p?.isLight == true && risk != _DecisionRisk.destructive ? p!.text : accent;
    final Color dim = p?.dim ?? Orbita.dim;
    final Color line2 = p?.line2 ?? Orbita.line2;
    return Wrap(
      spacing: 7,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: <Widget>[
        Container(
          width: 22,
          height: 22,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: accent.withValues(alpha: p?.isLight == true ? 0.14 : 0.18),
            shape: BoxShape.circle,
            border: Border.all(color: accent.withValues(alpha: 0.35)),
          ),
          child: Icon(_riskIcon(risk), size: 13.5, color: accent),
        ),
        Text(
          text.toUpperCase(),
          style: TextStyle(
              fontFamily: Orbita.sans,
              fontSize: 11.5,
              height: 1.1,
              fontWeight: FontWeight.w800,
              letterSpacing: .65,
              color: textInk),
        ),
        if (badge != null)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
            decoration: BoxDecoration(
              color: (p?.isLight == true ? p!.panel2 : (p?.bg ?? Orbita.bg)).withValues(alpha: 0.72),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: line2.withValues(alpha: 0.85)),
            ),
            child: Text(
              badge!,
              style: TextStyle(
                fontFamily: Orbita.mono,
                fontSize: 10.5,
                height: 1.1,
                fontWeight: FontWeight.w600,
                color: dim,
                fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
              ),
            ),
          ),
      ],
    );
  }
}

/// Quiet desktop keyboard shortcut bar along the bottom of [AskCard].
class _KeyboardHintBar extends StatelessWidget {
  const _KeyboardHintBar({required this.choiceCount, required this.hasTabs});
  final int choiceCount;
  final bool hasTabs;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? p = _pal(context);
    final Color faint = p?.dim ?? Orbita.dim;
    final Color line = p?.line ?? Orbita.line;
    final Color capBg = (p?.isLight == true ? p!.panel : (p?.bg ?? Orbita.bg)).withValues(alpha: 0.75);

    Widget item(String keyLabel, String desc) => Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
              decoration: BoxDecoration(
                color: capBg,
                borderRadius: BorderRadius.circular(5),
                border: Border.all(color: line),
              ),
              child: Text(
                keyLabel,
                style: TextStyle(
                  fontFamily: Orbita.mono,
                  fontSize: 10.5,
                  height: 1.15,
                  fontWeight: FontWeight.w700,
                  color: faint,
                ),
              ),
            ),
            const SizedBox(width: 4),
            Flexible(
              child: Text(
                desc,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, color: faint.withValues(alpha: 0.9)),
              ),
            ),
          ],
        );

    final String digitRange = choiceCount <= 1 ? 'Alt+1' : 'Alt+1–${math.min(choiceCount, 9)}';
    return ExcludeSemantics(
      child: Wrap(
        spacing: 12,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          if (choiceCount > 0) item(digitRange, 'elegir'),
          item('Enter', 'confirmar'),
          if (hasTabs) item('Alt+←/→', 'pestañas'),
          item('Esc', 'cerrar'),
        ],
      ),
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

/// A panel as the terminal shows it: monospace with subtle semantic styling
/// (active `>` / `❯` cursor line highlighted in brand tint, footer hints dimmed).
class _Panel extends StatelessWidget {
  const _Panel({super.key, required this.lines, this.end = false});
  final List<String> lines;

  /// It opens at its last lines (the screen: the prompt is at the bottom).
  final bool end;

  static bool _isCursorLine(String l) {
    final String t = l.trimLeft();
    return t.startsWith('> ') || t.startsWith('❯ ') || t.startsWith('› ') || t.startsWith('▶ ');
  }

  static bool _isFooterHint(String l) {
    final String t = l.trim().toLowerCase();
    return t.startsWith('↓ ') ||
        t.startsWith('↑ ') ||
        t.contains('↑/↓') ||
        t.contains('esc to cancel') ||
        t.contains('enter to select') ||
        t.contains('alt+[');
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? p = _pal(context);
    final Color textCol = p?.text ?? Orbita.text;
    final Color faintCol = p?.faint ?? Orbita.faint;
    final Color brandCol = p?.brand ?? Orbita.brand;
    final TextStyle base = TextStyle(
      fontFamily: Orbita.mono,
      fontFamilyFallback: const <String>[Orbita.sans],
      fontSize: 12.5,
      height: 1.48,
      color: textCol,
    );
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
          child: Text.rich(
            TextSpan(
              style: base,
              children: <InlineSpan>[
                for (int i = 0; i < lines.length; i++) ...<InlineSpan>[
                  if (i > 0) const TextSpan(text: '\n'),
                  TextSpan(
                    text: lines[i],
                    style: _isCursorLine(lines[i])
                        ? base.copyWith(
                            fontWeight: FontWeight.w700,
                            color: p?.isLight == true ? textCol : brandCol,
                          )
                        : _isFooterHint(lines[i])
                            ? base.copyWith(color: faintCol, fontSize: 11.5)
                            : base,
                  ),
                ],
              ],
            ),
            softWrap: false,
          ),
        ),
      ),
    );
  }
}

class _Tab extends StatelessWidget {
  const _Tab({
    super.key,
    required this.label,
    required this.done,
    this.active = false,
    this.isSubmit = false,
    this.onTap,
  });

  final String label;
  final bool done;
  final bool active;
  final bool isSubmit;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? p = _pal(context);
    final Color brand = p?.brand ?? Orbita.brand;
    final Color doneCol = p?.done ?? Orbita.done;
    final Color line2 = p?.line2 ?? Orbita.line2;
    final Color dim = p?.dim ?? Orbita.dim;
    final Color textCol = p?.text ?? Orbita.text;
    final Color fg = active
        ? (isSubmit ? brand : textCol)
        : (done ? doneCol : (isSubmit ? brand.withValues(alpha: 0.85) : dim));
    final Color borderCol = active
        ? brand
        : (done ? doneCol.withValues(alpha: 0.55) : (isSubmit ? brand.withValues(alpha: 0.45) : line2));
    final Color bg = active
        ? brand.withValues(alpha: p?.isLight == true ? 0.14 : 0.22)
        : (done ? doneCol.withValues(alpha: 0.08) : Colors.transparent);

    final Widget pill = Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: borderCol, width: active ? 1.4 : 1.0),
      ),
      child: Text(
        '${done ? '✓ ' : (isSubmit ? '✔ ' : '')}$label',
        style: TextStyle(
          fontFamily: Orbita.sans,
          fontSize: 12,
          fontWeight: active ? FontWeight.w700 : FontWeight.w600,
          color: fg,
        ),
      ),
    );
    if (onTap == null) return pill;
    return Tooltip(
      message: isSubmit ? 'Ir a la pestaña de envío' : 'Ir a «$label»',
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(999),
          hoverColor: brand.withValues(alpha: 0.12),
          child: pill,
        ),
      ),
    );
  }
}

/// `.cv-ask-opt b`: tactile keycap badge (☐/☑ in a multiple choice).
class _Badge extends StatelessWidget {
  const _Badge(this.mark, {this.active = false});
  final String mark;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? p = _pal(context);
    final Color brand = p?.brand ?? Orbita.brand;
    final Color onBrand = p?.onBrand ?? Orbita.onBrand;
    final Color panel = p?.panel ?? Orbita.panel;
    final Color line2 = p?.line2 ?? Orbita.line2;
    final Color dim = p?.dim ?? Orbita.dim;
    final bool isLight = p?.isLight == true;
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
          border: Border.all(color: on ? brand : (active ? brand.withValues(alpha: 0.7) : line2), width: 1.5),
        ),
        child: on ? Icon(Icons.check_rounded, size: 17, color: onBrand) : null,
      );
    }
    return Container(
      width: 25,
      height: 25,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: active ? brand.withValues(alpha: isLight ? 0.14 : 0.22) : panel,
        borderRadius: BorderRadius.circular(7),
        border: Border.all(color: active ? brand : line2, width: active ? 1.3 : 1.0),
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: (active ? brand : Colors.black).withValues(alpha: active ? 0.18 : (isLight ? 0.08 : 0.25)),
            offset: const Offset(0, 1),
            blurRadius: 0,
          ),
        ],
      ),
      child: Text(
        mark,
        maxLines: 1,
        style: TextStyle(
          fontFamily: Orbita.mono,
          fontSize: 12,
          height: 1,
          fontWeight: FontWeight.w700,
          color: active ? (isLight ? p!.text : brand) : dim,
        ),
      ),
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
    final bool isLight = p?.isLight == true;
    final bool reduceMotion = MediaQuery.disableAnimationsOf(context);
    final bool activeVisual = lit || o.highlighted;
    final Color border = submit || lit
        ? brand
        : o.highlighted
            ? webMix(brand, .62, line2)
            : line2;
    final Color face = submit
        ? brand
        : lit
            ? webMix(brand, isLight ? .09 : .14, panel2)
            : o.highlighted
                ? webMix(brand, isLight ? .05 : .08, bg)
                : bg;
    Widget box = AnimatedContainer(
      duration: reduceMotion ? Duration.zero : const Duration(milliseconds: 110),
      curve: Curves.easeOutCubic,
      constraints: BoxConstraints(minHeight: p != null ? 42 : 48),
      padding: EdgeInsets.symmetric(horizontal: p != null ? 12 : 14, vertical: p != null ? 8 : 10),
      decoration: BoxDecoration(
        color: face,
        borderRadius: BorderRadius.circular(12),
        // The chat row draws its border dashed (below); same box either way.
        border: Border.all(
          color: chat && !_focused ? Colors.transparent : border,
          width: _focused ? 2 : (lit || o.highlighted ? 1.3 : 1),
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
                if (!chat)
                  AnimatedContainer(
                    duration: reduceMotion ? Duration.zero : const Duration(milliseconds: 110),
                    width: 3,
                    height: o.desc.isEmpty ? 20 : 28,
                    margin: const EdgeInsets.only(right: 9, top: 2),
                    decoration: BoxDecoration(
                      color: activeVisual ? brand : Colors.transparent,
                      borderRadius: BorderRadius.circular(999),
                    ),
                  ),
                _Badge(mark, active: activeVisual),
                const SizedBox(width: 11),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        chat ? 'Hablar de esto en el chat' : o.label,
                        style: TextStyle(
                            fontFamily: Orbita.sans,
                            fontSize: 13.8,
                            height: 1.36,
                            fontWeight: activeVisual ? FontWeight.w700 : FontWeight.w600,
                            color: chat ? dim : textCol),
                      ),
                      for (final String d in o.desc)
                        Padding(
                          padding: const EdgeInsets.only(top: 2.5),
                          child: Text(d,
                              style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.2, height: 1.36, color: dim)),
                        ),
                    ],
                  ),
                ),
                if (widget.armed && enabled) ...<Widget>[
                  const SizedBox(width: 8),
                  Flexible(
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                      decoration: BoxDecoration(
                        color: brand.withValues(alpha: isLight ? 0.14 : 0.22),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(color: brand.withValues(alpha: 0.5)),
                      ),
                      child: Text(
                        widget.armedHint,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: Orbita.sans,
                          fontSize: 11.5,
                          height: 1.2,
                          fontWeight: FontWeight.w700,
                          color: isLight ? textCol : brand,
                        ),
                      ),
                    ),
                  ),
                ] else if (_hover && enabled && !chat) ...<Widget>[
                  const SizedBox(width: 6),
                  Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: Icon(Icons.arrow_forward_rounded, size: 15, color: brand),
                  ),
                ],
              ],
            ),
    );
    if (chat && !_focused) box = CustomPaint(foregroundPainter: _Dashed(border), child: box);
    Widget out = (enabled || widget.readOnly)
        ? Transform.translate(offset: Offset(0, _down && enabled ? 1 : 0), child: box)
        : Opacity(opacity: .55, child: box);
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
