import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/api/api_client.dart';
import '../../core/connection.dart';
import '../../core/locator.dart';
import '../../core/models/session_feed.dart';
import '../../ui/palettes.dart';
import '../../ui/theme.dart';
import '../../ui/widgets/guard_health_pill.dart';
import '../chat/pane_extensions.dart';
import '../chat/pane_rows.dart';
import '../usage/usage_logos.dart';
import 'desktop_api.dart';
import 'pane_chip_popover.dart';

/// Per-pane chrome header bar (M5):
/// - Agent logo + colored motor badge
/// - Interactive model/effort switcher dropdown (`GET /model-tiers`, `/opencode/models`, `POST /model/switch`, `GET /model/status`)
/// - Unified 2B chip (`Guard | Cuenta | MCPs | Skills`) opening [PaneChipPopover]
/// - `Iniciar IA aquí` button on bare shell panes
/// - Split horizontal (`|`), Split vertical (`—`), Close split (`×`) buttons
class PaneHeaderBar extends StatefulWidget {
  const PaneHeaderBar({
    super.key,
    required this.session,
    required this.row,
    required this.guardHealth,
    this.extSummary,
    this.canCloseSplit = false,
    this.onSplitHorizontal,
    this.onSplitVertical,
    this.onCloseSplit,
    this.onStartAiHere,
    this.onOpenExtensions,
    this.onActionDone,
  });

  final String session;
  final PaneRow row;
  final GuardHealth guardHealth;
  final Map<String, Object?>? extSummary;
  final bool canCloseSplit;
  final VoidCallback? onSplitHorizontal;
  final VoidCallback? onSplitVertical;
  final VoidCallback? onCloseSplit;
  final VoidCallback? onStartAiHere;
  final VoidCallback? onOpenExtensions;
  final VoidCallback? onActionDone;

  @override
  State<PaneHeaderBar> createState() => _PaneHeaderBarState();
}

class _PaneHeaderBarState extends State<PaneHeaderBar> {
  bool _switchingModel = false;

  Color _motorColor(DesktopPalette pal, String agent) => switch (agent) {
        'claude' => const Color(0xFFD97757),
        'codex' => const Color(0xFF10A37F),
        'opencode' => const Color(0xFF7AA5FF),
        'agy' => const Color(0xFF8B7CFF),
        'grok' => const Color(0xFFE5C68F),
        'omp' || 'muse' => const Color(0xFF53F2A7),
        _ => pal.dim,
      };

  Future<void> _openModelSwitcher() async {
    final ComandosApi? raw = sl.maybe<Connection>()?.api;
    if (raw == null) return;
    final DesktopApi api = DesktopApi(raw);
    final List<String> candidates = <String>[];
    String currentEffort = '';
    try {
      final List<Object?> res = await Future.wait<Object?>(<Future<Object?>>[
        api.getProviders().catchError((Object _) => null),
        if (widget.row.agent == 'opencode')
          api.getOpencodeModels().then<Object?>((Object? v) => v).catchError((Object _) => null)
        else
          Future<Object?>.value(null),
        api
            .getModelStatus(session: widget.session, pane: widget.row.pane)
            .then<Object?>((ModelStatusInfo s) => s)
            .catchError((Object _) => null),
      ]);
      // Live `/providers` exposes canonical models under `motors[agent].models[]`.
      if (res[0] case final Map<dynamic, dynamic> provRaw) {
        final Object? motorsRaw = provRaw['motors'];
        if (motorsRaw is Map) {
          final Object? motorObj = motorsRaw[widget.row.agent] ?? motorsRaw['claude'];
          if (motorObj is Map && motorObj['models'] is List) {
            for (final Object? item in motorObj['models']! as List<Object?>) {
              if (item is String && item.isNotEmpty) candidates.add(item);
              if (item is Map && item['id'] is String && (item['id']! as String).isNotEmpty) {
                candidates.add(item['id']! as String);
              }
            }
          }
        }
      }
      // Live `/opencode/models` returns `{providers: [{provider, models: [{id, name}]}]}`.
      if (res[1] case final List<Object?> ocList) {
        for (final Object? item in ocList) {
          if (item is String && item.isNotEmpty) candidates.add(item);
          if (item is Map && item['id'] is String) candidates.add(item['id']! as String);
        }
      } else if (res[1] case final Map<dynamic, dynamic> ocMap) {
        if (ocMap['providers'] is List) {
          for (final Object? p in ocMap['providers']! as List<Object?>) {
            if (p is Map && p['models'] is List) {
              for (final Object? item in p['models']! as List<Object?>) {
                if (item is String && item.isNotEmpty) candidates.add(item);
                if (item is Map && item['id'] is String) candidates.add(item['id']! as String);
              }
            }
          }
        }
        if (ocMap['models'] is List) {
          for (final Object? item in ocMap['models']! as List<Object?>) {
            if (item is String && item.isNotEmpty) candidates.add(item);
            if (item is Map && item['id'] is String) candidates.add(item['id']! as String);
          }
        }
      }
      if (res[2] case final ModelStatusInfo st) {
        currentEffort = st.effort;
      }
    } catch (_) {
      // Fallback presets below.
    }
    if (candidates.isEmpty) {
      candidates.addAll(switch (widget.row.agent) {
        'codex' => const <String>['gpt-5.4', 'gpt-5.3-codex', 'o3'],
        'agy' => const <String>['gemini-2.5-pro', 'claude-opus-4-6', 'claude-sonnet-4-6'],
        _ => const <String>['claude-opus-4-6', 'claude-sonnet-4-6', 'claude-haiku-4-5'],
      });
    }
    final List<String> unique = candidates.toSet().toList();
    if (!mounted) return;

    final ({String model, String effort})? picked = await showDialog<({String model, String effort})>(
      context: context,
      builder: (BuildContext ctx) => _ModelPickerDialog(
        models: unique,
        currentModel: widget.row.model,
        currentEffort: currentEffort,
      ),
    );
    if (picked == null || !mounted) return;
    setState(() => _switchingModel = true);
    try {
      await api.switchModel(
        session: widget.session,
        pane: widget.row.pane,
        model: picked.model,
        effort: picked.effort.isEmpty ? null : picked.effort,
      );
      if (!mounted) return;
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text('Modelo cambiado a ${picked.model}')));
      widget.onActionDone?.call();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)
          ?..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text('No se pudo cambiar de modelo: $e')));
      }
    } finally {
      if (mounted) setState(() => _switchingModel = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final PaneRow r = widget.row;
    final bool isShell = r.agent.isEmpty;
    final Color motorColor = _motorColor(pal, r.agent);
    final Widget? logo = agentMark(r.agent);
    final GuardVisual gv = GuardVisual.of(widget.guardHealth);
    final (String mcpTxt, String skillTxt) = acctChipText(widget.extSummary);

    return Container(
      key: ValueKey<String>('pane-header-${widget.session}-${r.pane}'),
      height: 34,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: pal.panel,
        border: Border(bottom: BorderSide(color: pal.line, width: pal.isContrast ? 1.5 : 1)),
      ),
      child: Row(
        children: <Widget>[
          if (logo != null) ...<Widget>[
            SizedBox(width: 15, height: 15, child: FittedBox(child: logo)),
            const SizedBox(width: 6),
          ],
          // Colored motor badge
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            decoration: BoxDecoration(
              color: motorColor.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(5),
              border: Border.all(color: motorColor.withValues(alpha: 0.45)),
            ),
            child: Text(
              isShell ? 'shell' : r.agent,
              style: TextStyle(
                fontFamily: Orbita.mono,
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
                color: motorColor,
              ),
            ),
          ),
          const SizedBox(width: 7),
          if (isShell)
            InkWell(
              key: ValueKey<String>('pane-start-ai-${r.pane}'),
              onTap: widget.onStartAiHere,
              borderRadius: BorderRadius.circular(6),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: pal.brand.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: pal.brand.withValues(alpha: 0.55)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Icon(Icons.auto_awesome_rounded, size: 12, color: pal.brand),
                    const SizedBox(width: 4),
                    Text(
                      'Iniciar IA aquí',
                      style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, fontWeight: FontWeight.w700, color: pal.brand),
                    ),
                  ],
                ),
              ),
            )
          else
            // Model / Effort dropdown trigger
            InkWell(
              key: ValueKey<String>('pane-model-switcher-${r.pane}'),
              onTap: _switchingModel ? null : () => unawaited(_openModelSwitcher()),
              borderRadius: BorderRadius.circular(6),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                decoration: BoxDecoration(
                  color: pal.panel2,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: pal.line),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 160),
                      child: Text(
                        _switchingModel ? 'Cambiando…' : (r.model.isNotEmpty ? r.model : 'Modelo'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.text),
                      ),
                    ),
                    const SizedBox(width: 3),
                    Icon(Icons.keyboard_arrow_down_rounded, size: 14, color: pal.dim),
                  ],
                ),
              ),
            ),
          const Spacer(),
          // Unified 2B Chip: Guard | Cuenta | MCPs | Skills
          InkWell(
            key: ValueKey<String>('pane-2b-chip-${r.pane}'),
            onTap: () => unawaited(showPaneChipPopover(
              context,
              session: widget.session,
              row: r,
              guardHealth: widget.guardHealth,
              extSummary: widget.extSummary,
              onActionDone: widget.onActionDone,
              onOpenExtensions: widget.onOpenExtensions,
            )),
            borderRadius: BorderRadius.circular(999),
            child: Container(
              height: 24,
              decoration: BoxDecoration(
                color: pal.bg.withValues(alpha: 0.7),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: gv.color.withValues(alpha: 0.5)),
              ),
              clipBehavior: Clip.antiAlias,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    alignment: Alignment.center,
                    color: gv.color.withValues(alpha: 0.16),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(gv.icon, size: 11.5, color: gv.color),
                        const SizedBox(width: 3),
                        Text(
                          gv.label,
                          style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, color: gv.color),
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 7),
                    child: Text(
                      isShell
                          ? (r.account.isNotEmpty ? r.account : 'Guard')
                          : '${r.account.isNotEmpty ? '${r.account} · ' : ''}$mcpTxt · $skillTxt',
                      style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 6),
          if (widget.onSplitHorizontal != null)
            _PaneBtn(
              tooltip: 'Dividir horizontal',
              icon: Icons.vertical_split_outlined,
              onTap: widget.onSplitHorizontal!,
            ),
          if (widget.onSplitVertical != null)
            _PaneBtn(
              tooltip: 'Dividir vertical',
              icon: Icons.horizontal_split_outlined,
              onTap: widget.onSplitVertical!,
            ),
          if (widget.canCloseSplit && widget.onCloseSplit != null)
            _PaneBtn(
              tooltip: 'Cerrar split',
              icon: Icons.close_rounded,
              color: pal.err,
              onTap: widget.onCloseSplit!,
            ),
        ],
      ),
    );
  }
}

class _PaneBtn extends StatelessWidget {
  const _PaneBtn({required this.tooltip, required this.icon, required this.onTap, this.color});

  final String tooltip;
  final IconData icon;
  final VoidCallback onTap;
  final Color? color;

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
          child: Icon(icon, size: 14, color: color ?? pal.dim),
        ),
      ),
    );
  }
}

class _ModelPickerDialog extends StatefulWidget {
  const _ModelPickerDialog({
    required this.models,
    required this.currentModel,
    required this.currentEffort,
  });

  final List<String> models;
  final String currentModel;
  final String currentEffort;

  @override
  State<_ModelPickerDialog> createState() => _ModelPickerDialogState();
}

class _ModelPickerDialogState extends State<_ModelPickerDialog> {
  String _query = '';
  late String _effort = widget.currentEffort;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final List<String> filtered = _query.isEmpty
        ? widget.models
        : widget.models.where((String m) => m.toLowerCase().contains(_query)).toList();

    return AlertDialog(
      backgroundColor: pal.panel,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: BorderSide(color: pal.line2)),
      title: Text('Cambiar modelo / esfuerzo', style: TextStyle(fontFamily: Orbita.sans, fontSize: 14, color: pal.text)),
      content: SizedBox(
        width: 380,
        height: 320,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            TextField(
              autofocus: true,
              onChanged: (String v) => setState(() => _query = v.trim().toLowerCase()),
              style: TextStyle(fontFamily: Orbita.mono, fontSize: 12, color: pal.text),
              decoration: const InputDecoration(hintText: 'Filtrar modelo…', isDense: true),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              children: <Widget>[
                for (final String eff in const <String>['', 'low', 'medium', 'high', 'max'])
                  ChoiceChip(
                    label: Text(eff.isEmpty ? 'Auto' : eff, style: const TextStyle(fontFamily: Orbita.mono, fontSize: 11)),
                    selected: _effort == eff,
                    onSelected: (_) => setState(() => _effort = eff),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Expanded(
              child: ListView.builder(
                itemCount: filtered.length,
                itemBuilder: (BuildContext _, int i) {
                  final String m = filtered[i];
                  final bool cur = m == widget.currentModel;
                  return ListTile(
                    dense: true,
                    selected: cur,
                    title: Text(m, style: TextStyle(fontFamily: Orbita.mono, fontSize: 12, color: cur ? pal.brand : pal.text)),
                    trailing: cur ? Icon(Icons.check_rounded, size: 15, color: pal.brand) : null,
                    onTap: () => Navigator.of(context).pop((model: m, effort: _effort)),
                  );
                },
              ),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Cancelar')),
      ],
    );
  }
}
