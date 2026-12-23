import 'package:flutter/material.dart';

import '../../ui/theme.dart';
import '../../ui/web_kit.dart';
import '../usage/usage_logos.dart';
import 'pane_rows.dart';

/// The keys of `#cv-dock .cv-keys`, in the web's order (`chat_view.rs` `BARS`).
enum DockKey {
  escape,
  ctrlc,
  select,
  panes,
  backspace,
  history,
  copy,
  paste,
  keyboard,
  ctrl,
  tab,
  left,
  up,
  down,
  right,
  space,
  enter,
  one,
  two,
}

/// Label of each key as the web writes it (arrows are icons).
String dockKeyLabel(DockKey k) => switch (k) {
      DockKey.escape => 'Esc',
      DockKey.ctrlc => 'Ctrl+C',
      DockKey.select => 'Seleccionar',
      DockKey.panes => 'Paneles',
      DockKey.backspace => '⌫',
      DockKey.history => 'Historial',
      DockKey.copy => 'Copiar',
      DockKey.paste => 'Pegar',
      DockKey.keyboard => 'Teclado directo',
      DockKey.ctrl => 'Ctrl',
      DockKey.tab => 'Tab',
      DockKey.left => 'Izquierda',
      DockKey.up => 'Arriba',
      DockKey.down => 'Abajo',
      DockKey.right => 'Derecha',
      DockKey.space => 'Espacio',
      DockKey.enter => '↵',
      DockKey.one => '1',
      DockKey.two => '2',
    };

const Map<DockKey, WebIconData> _arrows = <DockKey, WebIconData>{
  DockKey.left: WebIcons.chevronLeft,
  DockKey.up: WebIcons.chevronUp,
  DockKey.down: WebIcons.chevronDown,
  DockKey.right: WebIcons.chevronRight,
};

/// One `.cv-keys button`: 36 px high, ≥44 px wide, `--bg` face, radius 10,
/// 600 13 px mono. [on]: a toggle that is active (Ctrl armed, Teclado directo).
class DockKeyButton extends StatelessWidget {
  const DockKeyButton({super.key, required this.label, required this.onTap, this.icon, this.on = false, this.tooltip});

  final String label;
  final VoidCallback onTap;
  final WebIconData? icon;
  final bool on;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final Color ink = on ? Colors.white : Orbita.text;
    return WebButton(
      onTap: onTap,
      tooltip: tooltip ?? (icon != null ? label : null),
      on: on,
      face: on ? Orbita.brand : Orbita.bg,
      ink: ink,
      radius: 10,
      lip: 2,
      minHeight: 36,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 20, minHeight: 36),
        child: Center(
          widthFactor: 1,
          child: icon != null
              ? WebIcon(icon!, size: 18, color: ink, semanticLabel: label)
              : Text(
                  label,
                  maxLines: 1,
                  softWrap: false,
                  style: TextStyle(fontFamily: Orbita.mono, fontSize: 13, fontWeight: FontWeight.w600, color: ink),
                ),
        ),
      ),
    );
  }
}

/// The horizontally scrolling key row. [extra]: the phone's own keys, after
/// the web's (read new answers aloud, Modo auto).
class DockKeys extends StatelessWidget {
  const DockKeys({super.key, required this.onKey, this.ctrlArmed = false, this.direct = false, this.extra = const <Widget>[]});

  final void Function(DockKey key) onKey;
  final bool ctrlArmed;
  final bool direct;
  final List<Widget> extra;

  @override
  Widget build(BuildContext context) {
    final List<Widget> keys = <Widget>[
      for (final DockKey k in DockKey.values)
        DockKeyButton(
          key: ValueKey<DockKey>(k),
          label: dockKeyLabel(k),
          icon: _arrows[k],
          on: (k == DockKey.ctrl && ctrlArmed) || (k == DockKey.keyboard && direct),
          tooltip: switch (k) {
            DockKey.ctrlc => 'Interrumpir (Ctrl+C)',
            DockKey.backspace => 'Borrar un carácter (Backspace)',
            DockKey.keyboard => 'Escribir directo en la terminal',
            DockKey.space => 'Marcar / desmarcar opción (Space)',
            DockKey.enter => 'Confirmar / Enviar (Enter)',
            _ => null,
          },
          onTap: () => onKey(k),
        ),
      ...extra,
    ];
    return SizedBox(
      height: 44,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        itemCount: keys.length,
        separatorBuilder: (BuildContext context, int i) => const SizedBox(width: 6),
        itemBuilder: (BuildContext context, int i) => keys[i],
      ),
    );
  }
}

/// Layout variant of [PaneChips]: `tabs` for `C · Pestañas` in the chat header,
/// `pills` for the terminal dock.
enum PaneChipsVariant { pills, tabs }

/// `.cv-panes`: one tab/pill per pane of a split (state dot, number, tool mark,
/// one word); the one this phone targets is highlighted.
class PaneChips extends StatelessWidget {
  const PaneChips({
    super.key,
    required this.rows,
    required this.pane,
    required this.onSelect,
    this.summaryOf,
    this.onAccount,
    this.onClosePane,
    this.variant = PaneChipsVariant.pills,
  });

  final List<PaneRow> rows;
  final String pane;
  final void Function(String pane) onSelect;

  /// The MCP/skills summary of a pane, for its account chip.
  final Map<String, Object?>? Function(String pane)? summaryOf;

  /// Opens Cuenta · MCPs · Skills of a pane. Null: no account chips.
  final void Function(PaneRow row)? onAccount;

  /// Closes a split pane (with confirmation in the caller). Null: hides × button.
  final void Function(PaneRow row)? onClosePane;

  final PaneChipsVariant variant;

  @override
  Widget build(BuildContext context) {
    // Only in a split: a lone pane is the session itself, named in the header.
    if (rows.length < 2) return const SizedBox.shrink();
    final List<Widget> chips = <Widget>[
      for (final (int i, PaneRow r) in rows.indexed)
        PaneChip(
          key: ValueKey<String>(r.pane),
          number: i + 1,
          label: paneDetail(r),
          title: paneWord(r),
          agent: r.agent,
          status: r.status,
          on: r.pane == pane,
          tabStyle: variant == PaneChipsVariant.tabs,
          onTap: () => onSelect(r.pane),
          onClose: onClosePane == null ? null : () => onClosePane!(r),
        ),
    ];
    if (variant == PaneChipsVariant.tabs) {
      return Container(
        key: const ValueKey<String>('chat-split-tabs'),
        decoration: const BoxDecoration(
          color: Orbita.bar,
          border: Border(bottom: BorderSide(color: Orbita.line)),
        ),
        padding: const EdgeInsets.fromLTRB(6, 4, 6, 0),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: <Widget>[
              for (final (int i, Widget chip) in chips.indexed) ...<Widget>[
                if (i > 0) const SizedBox(width: 4),
                chip,
              ],
            ],
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 0),
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints box) {
          const double gap = 5;
          final int fit = box.maxWidth.isFinite ? ((box.maxWidth + gap) / (96 + gap)).floor() : chips.length;
          final int cols = fit.clamp(1, chips.length);
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              for (int at = 0; at < chips.length; at += cols)
                Padding(
                  padding: EdgeInsets.only(top: at == 0 ? 0 : gap),
                  child: IntrinsicHeight(
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        for (int k = 0; k < cols; k++) ...<Widget>[
                          if (k > 0) const SizedBox(width: gap),
                          Expanded(child: at + k < chips.length ? chips[at + k] : const SizedBox.shrink()),
                        ],
                      ],
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

class PaneChip extends StatelessWidget {
  const PaneChip({
    super.key,
    required this.number,
    required this.label,
    this.title = '',
    this.agent = '',
    required this.status,
    required this.on,
    required this.onTap,
    this.onClose,
    this.tabStyle = false,
  });

  final int number;
  final String label;

  /// The conversation's short title, over [label]. Empty: [label] alone.
  final String title;

  /// The pane's tool: its discreet mark leads [label]. Empty: a terminal, none.
  final String agent;
  final String status;
  final bool on;
  final VoidCallback onTap;
  final VoidCallback? onClose;
  final bool tabStyle;

  @override
  Widget build(BuildContext context) {
    final Color dot = switch (status) {
      'waiting' => Orbita.waiting,
      'working' => Orbita.working,
      'done' => Orbita.done,
      _ => Orbita.line2,
    };
    final Widget? logo = agentMark(agent);
    if (tabStyle) {
      return Semantics(
        selected: on,
        child: GestureDetector(
          onTap: onTap,
          behavior: HitTestBehavior.opaque,
          child: ClipRRect(
            borderRadius: const BorderRadius.vertical(top: Radius.circular(8)),
            child: Container(
              constraints: const BoxConstraints(minHeight: 34, maxWidth: 168),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: on ? Orbita.panel : Colors.transparent,
                border: Border(
                  top: BorderSide(color: on ? Orbita.line2 : Colors.transparent),
                  left: BorderSide(color: on ? Orbita.line2 : Colors.transparent),
                  right: BorderSide(color: on ? Orbita.line2 : Colors.transparent),
                  bottom: BorderSide(color: on ? Orbita.brand : Colors.transparent, width: 2),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Container(width: 6.5, height: 6.5, decoration: BoxDecoration(color: dot, shape: BoxShape.circle)),
                  const SizedBox(width: 6),
                  Container(
                    constraints: const BoxConstraints(minWidth: 16),
                    height: 16,
                    padding: const EdgeInsets.symmetric(horizontal: 3),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: on ? Orbita.brand.withValues(alpha: 0.22) : Orbita.line,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      '$number',
                      style: TextStyle(
                        fontFamily: Orbita.mono,
                        fontSize: 9.5,
                        height: 1,
                        fontWeight: FontWeight.w700,
                        color: on ? Orbita.brand : Orbita.dim,
                      ),
                    ),
                  ),
                  if (logo != null) ...<Widget>[
                    const SizedBox(width: 6),
                    SizedBox(width: 13, height: 13, child: FittedBox(child: logo)),
                  ],
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      title.isNotEmpty ? title : label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      softWrap: false,
                      style: TextStyle(
                        fontFamily: Orbita.sans,
                        fontSize: 12.5,
                        fontWeight: on ? FontWeight.w700 : FontWeight.w500,
                        color: on ? Orbita.text : Orbita.dim,
                      ),
                    ),
                  ),
                  if (onClose != null) ...<Widget>[
                    const SizedBox(width: 4),
                    Semantics(
                      button: true,
                      label: 'Cerrar split',
                      child: GestureDetector(
                        onTap: onClose,
                        behavior: HitTestBehavior.opaque,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                          child: Text(
                            '×',
                            style: TextStyle(
                              fontFamily: Orbita.sans,
                              fontSize: 15,
                              height: 1,
                              fontWeight: FontWeight.w700,
                              color: on ? Orbita.dim : Orbita.faint,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      );
    }
    return Semantics(
      selected: on,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Container(
          constraints: const BoxConstraints(minHeight: 34),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(
            color: on ? Orbita.brand : Orbita.panel2,
            borderRadius: BorderRadius.circular(11),
            border: Border.all(color: on ? Orbita.brand : Orbita.line2),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Container(width: 7, height: 7, decoration: BoxDecoration(color: dot, shape: BoxShape.circle)),
              const SizedBox(width: 7),
              // The number in a small square badge.
              Container(
                constraints: const BoxConstraints(minWidth: 17),
                height: 17,
                padding: const EdgeInsets.symmetric(horizontal: 3),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: on ? Colors.white.withValues(alpha: .22) : Orbita.line,
                  borderRadius: BorderRadius.circular(5),
                ),
                child: Text('$number',
                    style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, height: 1, fontWeight: FontWeight.w700, color: on ? Colors.white : Orbita.dim)),
              ),
              const SizedBox(width: 7),
              if (logo != null) ...<Widget>[
                SizedBox(
                  width: 14,
                  height: 14,
                  child: on ? ColorFiltered(colorFilter: const ColorFilter.mode(Colors.white, BlendMode.srcIn), child: FittedBox(child: logo)) : FittedBox(child: logo),
                ),
                const SizedBox(width: 7),
              ],
              // One word; the whole title, agent, model and account are in the header.
              Flexible(
                child: Text(title.isNotEmpty ? title : label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    softWrap: false,
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, fontWeight: FontWeight.w600, color: on ? Colors.white : Orbita.text)),
              ),
              if (onClose != null) ...<Widget>[
                const SizedBox(width: 4),
                Semantics(
                  button: true,
                  label: 'Cerrar split',
                  child: GestureDetector(
                    onTap: onClose,
                    behavior: HitTestBehavior.opaque,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                      child: Text(
                        '×',
                        style: TextStyle(
                          fontFamily: Orbita.sans,
                          fontSize: 15,
                          height: 1,
                          fontWeight: FontWeight.w700,
                          color: on ? Colors.white.withValues(alpha: .85) : Orbita.dim,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
