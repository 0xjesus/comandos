import 'package:flutter/material.dart';

import '../../ui/theme.dart';
import '../../ui/web_kit.dart';
import '../usage/usage_logos.dart';
import 'pane_extensions.dart';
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
            _ => null,
          },
          onTap: () => onKey(k),
        ),
      ...extra,
    ];
    return SizedBox(
      height: 50,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        itemCount: keys.length,
        separatorBuilder: (BuildContext context, int i) => const SizedBox(width: 6),
        itemBuilder: (BuildContext context, int i) => keys[i],
      ),
    );
  }
}

/// `.cv-panes`: one big chip per pane of a split (number, agent · model, state
/// dot); the one this phone targets is brand-filled. Hidden without a split.
class PaneChips extends StatelessWidget {
  const PaneChips({super.key, required this.rows, required this.pane, required this.onSelect, this.summaryOf, this.onAccount});

  final List<PaneRow> rows;
  final String pane;
  final void Function(String pane) onSelect;

  /// The MCP/skills summary of a pane, for its account chip.
  final Map<String, Object?>? Function(String pane)? summaryOf;

  /// Opens Cuenta · MCPs · Skills of a pane. Null: no account chips.
  final void Function(PaneRow row)? onAccount;

  @override
  Widget build(BuildContext context) {
    if (rows.isEmpty) return const SizedBox.shrink();
    final List<PaneRow> read = rows.where((PaneRow r) => r.pane == pane).toList();
    final PaneRow? current = read.isEmpty ? null : read.first;
    final bool acct = onAccount != null && current != null && extHarness(current.agent);
    // One slim line, always the same height: small pills with their whole text
    // (the line scrolls sideways when they don't fit), MCP/skills at the end.
    final Widget list = ListView.separated(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      cacheExtent: 2000,
      itemCount: rows.length,
      separatorBuilder: (BuildContext context, int i) => const SizedBox(width: 5),
      itemBuilder: (BuildContext context, int i) {
        final PaneRow r = rows[i];
        return Center(
          child: PaneChip(
            key: ValueKey<String>(r.pane),
            number: i + 1,
            label: paneDetail(r),
            title: r.title,
            agent: r.agent,
            status: r.status,
            on: r.pane == pane,
            onTap: () => onSelect(r.pane),
          ),
        );
      },
    );
    return SizedBox(
      height: 36,
      child: Row(
        children: <Widget>[
          Expanded(child: list),
          if (acct)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: AcctChip(row: current, summary: summaryOf?.call(current.pane), onTap: () => onAccount!(current)),
            ),
        ],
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

  @override
  Widget build(BuildContext context) {
    final Color dot = switch (status) {
      'waiting' => Orbita.waiting,
      'working' => Orbita.working,
      'done' => Orbita.done,
      _ => Orbita.line2,
    };
    final Widget? logo = agentMark(agent);
    return Semantics(
      selected: on,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Container(
          height: 28,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: on ? Orbita.brand : Orbita.panel2,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: on ? Orbita.brand : Orbita.line2),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Container(width: 7, height: 7, decoration: BoxDecoration(color: dot, shape: BoxShape.circle)),
              const SizedBox(width: 6),
              Text('$number',
                  style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w700, color: on ? Colors.white : Orbita.faint)),
              const SizedBox(width: 6),
              if (logo != null) ...<Widget>[
                SizedBox(width: 13, height: 13, child: FittedBox(child: logo)),
                const SizedBox(width: 5),
              ],
              // The title alone: agent, model and account are in the header.
              if (title.isNotEmpty)
                Text(title,
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, fontWeight: FontWeight.w600, color: on ? Colors.white : Orbita.text))
              else
                Text(label, style: TextStyle(fontFamily: Orbita.sans, fontSize: 11.5, color: on ? Colors.white : Orbita.dim)),
            ],
          ),
        ),
      ),
    );
  }
}
