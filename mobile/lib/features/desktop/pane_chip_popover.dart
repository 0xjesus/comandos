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
import '../notifications/handoff_controller.dart';
import '../notifications/handoff_job.dart';
import '../notifications/handoff_progress_strip.dart';
import 'desktop_api.dart';

/// Opens the desktop 4-tab unified 2B popover (`Guard | Cuenta | MCPs | Skills`)
/// including full account CRUD (`GET /accounts`, `POST /account/{switch,add,rename,remove}`).
Future<void> showPaneChipPopover(
  BuildContext context, {
  required String session,
  required PaneRow row,
  required GuardHealth guardHealth,
  Map<String, Object?>? extSummary,
  int? initialTab,
  VoidCallback? onActionDone,
  VoidCallback? onOpenExtensions,
}) {
  return showDialog<void>(
    context: context,
    builder: (BuildContext ctx) => Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 540, maxHeight: 560),
        child: PaneChipPopover(
          session: session,
          row: row,
          guardHealth: guardHealth,
          initialSummary: extSummary,
          initialTab: initialTab,
          onActionDone: onActionDone,
          onOpenExtensions: onOpenExtensions,
        ),
      ),
    ),
  );
}

class PaneChipPopover extends StatefulWidget {
  const PaneChipPopover({
    super.key,
    required this.session,
    required this.row,
    required this.guardHealth,
    this.initialSummary,
    this.initialTab,
    this.onActionDone,
    this.onOpenExtensions,
  });

  final String session;
  final PaneRow row;
  final GuardHealth guardHealth;
  final Map<String, Object?>? initialSummary;
  final int? initialTab;
  final VoidCallback? onActionDone;
  final VoidCallback? onOpenExtensions;

  /// Derives `{mcps: {on, total, up, down}, skills: {on, list}}` from a full
  /// `/pane-extensions` inventory payload when `&summary=1` returns 409.
  static Map<String, Object?> deriveSummaryFromFull(Map<String, Object?> full) {
    if (full['mcps'] is Map && full['skills'] is Map) return full;
    final Map<String, Object?> inv =
        full['inventory'] is Map ? (full['inventory']! as Map).cast<String, Object?>() : const <String, Object?>{};
    final Map<String, Object?> desired =
        full['desired'] is Map ? (full['desired']! as Map).cast<String, Object?>() : const <String, Object?>{};
    final Map<String, Object?> dMcps =
        desired['mcps'] is Map ? (desired['mcps']! as Map).cast<String, Object?>() : const <String, Object?>{};
    final Map<String, Object?> dSkills =
        desired['skills'] is Map ? (desired['skills']! as Map).cast<String, Object?>() : const <String, Object?>{};
    final List<String> mcpUp = <String>[];
    final List<String> mcpDown = <String>[];
    if (inv['mcps'] is List) {
      for (final Object? x in inv['mcps']! as List<Object?>) {
        if (x is! Map) continue;
        final String id = '${x['id'] ?? x['name'] ?? ''}';
        final String name = '${x['name'] ?? id}';
        if (name.isEmpty) continue;
        final bool on = dMcps.containsKey(id) ? dMcps[id] == true : x['enabled'] != false;
        if (on) {
          mcpUp.add(name);
        } else {
          mcpDown.add(name);
        }
      }
    }
    final List<String> skillOn = <String>[];
    if (inv['skills'] is List) {
      for (final Object? x in inv['skills']! as List<Object?>) {
        if (x is! Map) continue;
        final String id = '${x['id'] ?? x['name'] ?? ''}';
        final String name = '${x['name'] ?? id}';
        if (name.isEmpty) continue;
        final bool on = dSkills.containsKey(id) ? dSkills[id] == true : x['enabled'] != false;
        if (on) skillOn.add(name);
      }
    }
    return <String, Object?>{
      'mcps': <String, Object?>{'on': mcpUp.length, 'total': mcpUp.length + mcpDown.length, 'up': mcpUp, 'down': mcpDown},
      'skills': <String, Object?>{'on': skillOn.length, 'list': skillOn},
    };
  }

  @override
  State<PaneChipPopover> createState() => _PaneChipPopoverState();
}

class _PaneChipPopoverState extends State<PaneChipPopover> with SingleTickerProviderStateMixin {
  late final TabController _tabs = TabController(
    length: 4,
    vsync: this,
    initialIndex: widget.initialTab ??
        ((widget.guardHealth.isWarn || widget.guardHealth.isDanger || widget.guardHealth.sleepActive) ? 0 : 1),
  );

  late String _activeAccount;
  Map<String, Object?>? _summary;
  List<AccountEntry> _accounts = const <AccountEntry>[];
  bool _loadingAccounts = false;
  bool _loadingExt = false;
  String? _busy;
  bool _confirmCloseArmed = false;
  String? _confirmDeleteAlias;
  String? _feedback;
  bool _feedbackErr = false;
  String _skillQuery = '';

  final TextEditingController _addAliasCtrl = TextEditingController();

  String get _harness => widget.row.agent.isNotEmpty ? widget.row.agent : 'claude';

  DesktopApi? get _api {
    final ComandosApi? raw = sl.maybe<Connection>()?.api;
    return raw == null ? null : DesktopApi(raw);
  }

  @override
  void initState() {
    super.initState();
    _activeAccount = widget.row.account;
    _summary = widget.initialSummary;
    unawaited(_loadAccounts());
    if (_summary == null && extHarness(_harness)) {
      unawaited(_loadSummary());
    }
  }

  @override
  void didUpdateWidget(PaneChipPopover oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.row.account != widget.row.account && widget.row.account.isNotEmpty) {
      _activeAccount = widget.row.account;
    }
  }

  @override
  void dispose() {
    _tabs.dispose();
    _addAliasCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadAccounts() async {
    final DesktopApi? api = _api;
    if (api == null) return;
    setState(() => _loadingAccounts = true);
    try {
      final List<AccountEntry> list = await api.getAccounts(_harness);
      if (mounted) setState(() => _accounts = list);
    } catch (_) {
      // Non-fatal.
    } finally {
      if (mounted) setState(() => _loadingAccounts = false);
    }
  }

  Future<void> _loadSummary() async {
    final DesktopApi? api = _api;
    if (api == null || widget.row.pane.isEmpty) return;
    setState(() => _loadingExt = true);
    try {
      Map<String, Object?> m;
      try {
        m = await api.getPaneExtensions(
          session: widget.session,
          pane: widget.row.pane,
          harness: _harness,
          account: widget.row.account,
          summaryOnly: true,
        );
      } catch (_) {
        // Fallback when `&summary=1` returns 409 (e.g. agy panes) -> fetch full inventory and derive summary.
        final Map<String, Object?> full = await api.getPaneExtensions(
          session: widget.session,
          pane: widget.row.pane,
          harness: _harness,
          account: widget.row.account,
          summaryOnly: false,
        );
        m = PaneChipPopover.deriveSummaryFromFull(full);
      }
      if (mounted) setState(() => _summary = m);
    } catch (_) {
      // Non-fatal.
    } finally {
      if (mounted) setState(() => _loadingExt = false);
    }
  }

  void _setFeedback(String msg, {bool error = false}) {
    if (!mounted) return;
    setState(() {
      _feedback = msg;
      _feedbackErr = error;
    });
  }

  // Handoff and exit go through the handoff controller, keyed by this pane:
  // the request and its answer outlive this popover, and the banner of the
  // pane shows the same job. Nothing of it is kept here.
  HandoffController get _handoff => HandoffController.shared;

  Future<void> _runHandoff(HandoffJob? job) async {
    if (_busy != null || (job?.isActive ?? false)) return;
    if (_confirmCloseArmed) setState(() => _confirmCloseArmed = false);
    final HandoffStartResult r = await _handoff.start(
      widget.session,
      widget.row.pane,
      reopen: true,
      force: job?.forceOffered ?? false,
    );
    if (mounted && r.accepted) widget.onActionDone?.call();
  }

  Future<void> _runExit(HandoffJob? job, {required bool closeTerminal}) async {
    if (_busy != null || (job?.isActive ?? false)) return;
    // The same reading the key shows: «Forzar» on offer hides this arming.
    final bool armed = _confirmCloseArmed && !(job?.forceOffered ?? false);
    if (closeTerminal && !armed) {
      // One confirmation at a time: arming this one withdraws «Forzar».
      _handoff.disarmForce(widget.session, widget.row.pane);
      setState(() => _confirmCloseArmed = true);
      return;
    }
    if (_confirmCloseArmed) setState(() => _confirmCloseArmed = false);
    final HandoffExitResult r = await _handoff.exitPane(
      widget.session,
      widget.row.pane,
      closeTerminal: closeTerminal,
    );
    if (mounted && r.ok) widget.onActionDone?.call();
  }

  Future<void> _switchAccount(String alias) async {
    final DesktopApi? api = _api;
    if (api == null || _busy != null) return;
    setState(() => _busy = 'switch:$alias');
    try {
      final Map<String, Object?> init = await api.switchAccount(
        session: widget.session,
        pane: widget.row.pane,
        alias: alias,
        interrupt: true,
      );
      await api.waitForOperation(
        session: widget.session,
        pane: widget.row.pane,
        initialResponse: init,
        timeout: const Duration(seconds: 60),
      );
      if (mounted) {
        setState(() => _activeAccount = alias);
      }
      _setFeedback('Cuenta cambiada a «$alias».');
      widget.onActionDone?.call();
      await _loadAccounts();
      if (extHarness(_harness)) {
        unawaited(_loadSummary());
      }
    } catch (e) {
      _setFeedback('Error cambiando cuenta: $e', error: true);
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  Future<void> _addAccount() async {
    final DesktopApi? api = _api;
    final String alias = _addAliasCtrl.text.trim();
    if (api == null || alias.isEmpty || _busy != null) return;
    setState(() => _busy = 'add');
    try {
      await api.addAccount(harness: _harness, alias: alias);
      _addAliasCtrl.clear();
      _setFeedback('Cuenta «$alias» añadida.');
      await _loadAccounts();
    } catch (e) {
      _setFeedback('No se pudo añadir «$alias»: $e', error: true);
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  Future<void> _renameAccount(String oldAlias) async {
    final DesktopApi? api = _api;
    if (api == null || _busy != null) return;
    final TextEditingController ctrl = TextEditingController(text: oldAlias);
    final String? next = await showDialog<String>(
      context: context,
      builder: (BuildContext ctx) {
        final DesktopPalette pal = DesktopPalette.of(ctx);
        return AlertDialog(
          backgroundColor: pal.panel2,
          title: Text('Renombrar cuenta «$oldAlias»', style: TextStyle(fontSize: 14.5, color: pal.text)),
          content: TextField(
            controller: ctrl,
            autofocus: true,
            onSubmitted: (String v) => Navigator.of(ctx).pop(v.trim()),
            style: TextStyle(fontFamily: Orbita.mono, fontSize: 13, color: pal.text),
            decoration: const InputDecoration(hintText: 'Nuevo alias'),
          ),
          actions: <Widget>[
            TextButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('Cancelar')),
            FilledButton(onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()), child: const Text('Guardar')),
          ],
        );
      },
    );
    ctrl.dispose();
    if (next == null || next.isEmpty || next == oldAlias || !mounted) return;
    setState(() => _busy = 'rename:$oldAlias');
    try {
      await api.renameAccount(harness: _harness, oldAlias: oldAlias, newAlias: next);
      _setFeedback('Renombrada «$oldAlias» → «$next».');
      await _loadAccounts();
    } catch (e) {
      _setFeedback('Error renombrando cuenta: $e', error: true);
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  Future<void> _removeAccount(String alias) async {
    final DesktopApi? api = _api;
    if (api == null || _busy != null) return;
    if (_confirmDeleteAlias != alias) {
      setState(() => _confirmDeleteAlias = alias);
      return;
    }
    setState(() {
      _busy = 'rm:$alias';
      _confirmDeleteAlias = null;
    });
    try {
      await api.removeAccount(harness: _harness, alias: alias);
      _setFeedback('Cuenta «$alias» eliminada.');
      await _loadAccounts();
    } catch (e) {
      _setFeedback('Error eliminando cuenta: $e', error: true);
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final Map<String, Object?> mcps = (_summary?['mcps'] is Map)
        ? (_summary!['mcps']! as Map).cast<String, Object?>()
        : const <String, Object?>{};
    final Map<String, Object?> skills = (_summary?['skills'] is Map)
        ? (_summary!['skills']! as Map).cast<String, Object?>()
        : const <String, Object?>{};
    final int mcpOn = mcps['on'] is num ? (mcps['on']! as num).toInt() : 0;
    final int mcpTotal = mcps['total'] is num ? (mcps['total']! as num).toInt() : 0;
    final int skillOn = skills['on'] is num ? (skills['on']! as num).toInt() : 0;

    return Container(
      key: const ValueKey<String>('desktop-pane-chip-popover'),
      decoration: BoxDecoration(
        color: pal.panel,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: pal.line2),
        boxShadow: pal.isContrast
            ? null
            : <BoxShadow>[
                BoxShadow(
                  color: Colors.black.withValues(alpha: pal.isLight ? 0.18 : 0.45),
                  blurRadius: pal.isLight ? 24 : 32,
                ),
              ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 10, 6),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    '${paneLabel(widget.row)} · ${widget.row.pane}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 14.5, fontWeight: FontWeight.w700, color: pal.text),
                  ),
                ),
                IconButton(
                  onPressed: () => Navigator.of(context).pop(),
                  icon: Icon(Icons.close_rounded, size: 18, color: pal.dim),
                  splashRadius: 16,
                ),
              ],
            ),
          ),
          TabBar(
            controller: _tabs,
            labelColor: pal.brand,
            unselectedLabelColor: pal.dim,
            indicatorColor: pal.brand,
            dividerColor: pal.line,
            labelStyle: const TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w700),
            tabs: <Widget>[
              const Tab(text: 'Guard'),
              const Tab(text: 'Cuenta'),
              Tab(text: mcpTotal > 0 ? 'MCPs $mcpOn/$mcpTotal' : 'MCPs'),
              Tab(text: skillOn > 0 ? 'Skills $skillOn' : 'Skills'),
            ],
          ),
          if (_feedback != null)
            Container(
              margin: const EdgeInsets.fromLTRB(14, 10, 14, 0),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: (_feedbackErr ? pal.err : pal.done).withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: (_feedbackErr ? pal.err : pal.done).withValues(alpha: 0.5)),
              ),
              child: Text(
                _feedback!,
                style: TextStyle(
                  fontFamily: Orbita.sans,
                  fontSize: 12,
                  color: _feedbackErr ? pal.err : pal.done,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          Expanded(
            child: TabBarView(
              controller: _tabs,
              children: <Widget>[
                _buildGuardTab(pal),
                _buildAccountsTab(pal),
                _buildMcpsTab(pal, mcps),
                _buildSkillsTab(pal, skills),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildGuardTab(DesktopPalette pal) {
    final GuardHealth g = widget.guardHealth;
    final GuardVisual v = GuardVisual.of(g);
    final Color statusColor = (g.sleepActive || g.isDanger)
        ? pal.err
        : g.isWarn
            ? pal.waiting
            : pal.done;
    final int tokK = g.tokens ~/ 1000;
    final double ratio = (g.tokens / 350000.0).clamp(0.0, 1.0);
    return ListView(
      padding: const EdgeInsets.all(14),
      children: <Widget>[
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: statusColor.withValues(alpha: 0.1),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: statusColor.withValues(alpha: 0.45)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Icon(v.icon, size: 17, color: statusColor),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      v.statusLabel,
                      style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, fontWeight: FontWeight.w700, color: statusColor),
                    ),
                  ),
                  Text('${tokK}k / 350k', style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: statusColor)),
                ],
              ),
              const SizedBox(height: 8),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  value: ratio,
                  minHeight: 6,
                  backgroundColor: pal.bg,
                  color: statusColor,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        // Only this part follows the pane's job: its progress strip, and the
        // three keys off while the job runs.
        ValueListenableBuilder<HandoffJob?>(
          valueListenable: _handoff.listenableFor(widget.session, widget.row.pane),
          builder: (BuildContext _, HandoffJob? job, Widget? _) {
            final bool locked = _busy != null || (job?.isActive ?? false);
            final bool force = job?.forceOffered ?? false;
            // «Forzar» on offer and «cerrar» armed never show together.
            final bool closeArmed = _confirmCloseArmed && !force;
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                if (job != null) ...<Widget>[
                  ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: HandoffProgressStrip.of(
                      _handoff,
                      job,
                      key: ValueKey<String>('handoff-strip:${job.key}'),
                      palette: pal,
                      dense: true,
                      forceHint: true,
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
                FilledButton.icon(
                  key: const ValueKey<String>('popover-handoff-btn'),
                  onPressed: locked ? null : () => unawaited(_runHandoff(job)),
                  style: FilledButton.styleFrom(
                    backgroundColor: force ? pal.err : pal.brand,
                    foregroundColor: pal.onBrand,
                  ),
                  icon: const Icon(Icons.restart_alt_rounded, size: 16),
                  label: Text(
                    (job?.isActive ?? false) && !job!.isExit
                        ? 'Ejecutando Handoff v2…'
                        : (force ? 'Forzar Handoff ahora (clic de nuevo)' : 'Handoff v2 y abrir sesión limpia'),
                  ),
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  key: const ValueKey<String>('popover-exit-btn'),
                  onPressed: locked ? null : () => unawaited(_runExit(job, closeTerminal: false)),
                  icon: Icon(Icons.power_settings_new_rounded, size: 16, color: pal.text),
                  label: Text('Terminar (/exit) · ${widget.row.pane}', style: TextStyle(color: pal.text)),
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  key: const ValueKey<String>('popover-exit-close-btn'),
                  onPressed: locked ? null : () => unawaited(_runExit(job, closeTerminal: true)),
                  style: OutlinedButton.styleFrom(
                    side: BorderSide(color: pal.err),
                    backgroundColor: closeArmed ? pal.err : Colors.transparent,
                  ),
                  icon: Icon(Icons.close_rounded, size: 16, color: closeArmed ? pal.onBrand : pal.err),
                  label: Text(
                    closeArmed
                        ? '¿Confirmar cerrar ${widget.row.pane}?'
                        : 'Terminar y cerrar terminal (${widget.row.pane})',
                    style: TextStyle(color: closeArmed ? pal.onBrand : pal.err),
                  ),
                ),
              ],
            );
          },
        ),
      ],
    );
  }

  Widget _buildAccountsTab(DesktopPalette pal) {
    return ListView(
      padding: const EdgeInsets.all(14),
      children: <Widget>[
        Row(
          children: <Widget>[
            Text(
              'CUENTAS · ${_harness.toUpperCase()}',
              style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, color: pal.faint),
            ),
            const Spacer(),
            if (_loadingAccounts)
              Text('Cargando…', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
          ],
        ),
        const SizedBox(height: 8),
        if (_accounts.isEmpty && !_loadingAccounts)
          Text(
            _activeAccount.isNotEmpty
                ? 'Cuenta activa: $_activeAccount'
                : 'Sin cuentas configuradas para $_harness.',
            style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.dim),
          )
        else
          for (final AccountEntry acc in _accounts)
            Container(
              margin: const EdgeInsets.only(bottom: 7),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: pal.panel2,
                borderRadius: BorderRadius.circular(9),
                border: Border.all(
                  color: (acc.active || acc.alias == _activeAccount) ? pal.done : pal.line,
                ),
              ),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Row(
                          children: <Widget>[
                            Flexible(
                              child: Text(
                                acc.alias,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontFamily: Orbita.mono, fontSize: 12, fontWeight: FontWeight.w700, color: pal.text),
                              ),
                            ),
                            if (acc.active || acc.alias == _activeAccount) ...<Widget>[
                              const SizedBox(width: 6),
                              Text('activa', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.done)),
                            ],
                          ],
                        ),
                        if (acc.identity.isNotEmpty)
                          Text(
                            acc.identity,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, color: pal.dim),
                          ),
                      ],
                    ),
                  ),
                  if (acc.selectable && acc.alias != _activeAccount)
                    TextButton(
                      onPressed: _busy != null ? null : () => unawaited(_switchAccount(acc.alias)),
                      child: const Text('Usar'),
                    ),
                  IconButton(
                    tooltip: 'Renombrar',
                    icon: Icon(Icons.edit_outlined, size: 15, color: pal.dim),
                    onPressed: _busy != null ? null : () => unawaited(_renameAccount(acc.alias)),
                  ),
                  IconButton(
                    tooltip: _confirmDeleteAlias == acc.alias ? 'Confirmar eliminar' : 'Eliminar',
                    icon: Icon(
                      Icons.delete_outline_rounded,
                      size: 15,
                      color: _confirmDeleteAlias == acc.alias ? pal.err : pal.dim,
                    ),
                    onPressed: _busy != null ? null : () => unawaited(_removeAccount(acc.alias)),
                  ),
                ],
              ),
            ),
        const SizedBox(height: 10),
        Row(
          children: <Widget>[
            Expanded(
              child: SizedBox(
                height: 34,
                child: TextField(
                  key: const ValueKey<String>('popover-add-account-input'),
                  controller: _addAliasCtrl,
                  onSubmitted: (_) => unawaited(_addAccount()),
                  style: TextStyle(fontFamily: Orbita.mono, fontSize: 12, color: pal.text),
                  decoration: const InputDecoration(
                    hintText: 'Nuevo alias de cuenta…',
                    isDense: true,
                    contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            FilledButton(
              key: const ValueKey<String>('popover-add-account-btn'),
              onPressed: _busy != null ? null : () => unawaited(_addAccount()),
              child: const Text('Añadir'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildMcpsTab(DesktopPalette pal, Map<String, Object?> mcps) {
    final List<String> up = _extractNames(mcps['up']);
    final List<String> down = _extractNames(mcps['down']);
    return ListView(
      padding: const EdgeInsets.all(14),
      children: <Widget>[
        if (widget.onOpenExtensions != null)
          Align(
            alignment: Alignment.centerRight,
            child: OutlinedButton.icon(
              onPressed: () {
                Navigator.of(context).pop();
                widget.onOpenExtensions!();
              },
              icon: Icon(Icons.extension_outlined, size: 14, color: pal.brand),
              label: const Text('Abrir repisa de Extensiones'),
            ),
          ),
        if (_loadingExt)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text('Cargando MCPs…', style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.dim)),
          ),
        if (down.isNotEmpty) ...<Widget>[
          Text('SIN CONECTAR (${down.length})', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.err)),
          const SizedBox(height: 6),
          for (final String n in down) _dotRow(pal, n, pal.err),
          const SizedBox(height: 12),
        ],
        Text('CONECTADOS (${up.length})', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint)),
        const SizedBox(height: 6),
        if (up.isEmpty && down.isEmpty && !_loadingExt)
          Text('Sin MCPs reportados para este pane.', style: TextStyle(fontSize: 12, color: pal.dim))
        else
          for (final String n in up) _dotRow(pal, n, pal.done),
      ],
    );
  }

  Widget _buildSkillsTab(DesktopPalette pal, Map<String, Object?> skills) {
    final List<String> all = _extractNames(skills['list']);
    final List<String> filtered = _skillQuery.isEmpty
        ? all
        : all.where((String s) => s.toLowerCase().contains(_skillQuery)).toList();
    return Column(
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 6),
          child: SizedBox(
            height: 32,
            child: TextField(
              onChanged: (String v) => setState(() => _skillQuery = v.trim().toLowerCase()),
              style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.text),
              decoration: const InputDecoration(
                hintText: 'Filtrar skills…',
                prefixIcon: Icon(Icons.search_rounded, size: 15),
                isDense: true,
                contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              ),
            ),
          ),
        ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(14, 6, 14, 14),
            children: <Widget>[
              if (filtered.isEmpty)
                Text('Sin skills activas.', style: TextStyle(fontSize: 12, color: pal.dim))
              else
                for (final String s in filtered) _dotRow(pal, s, pal.brand),
            ],
          ),
        ),
      ],
    );
  }

  Widget _dotRow(DesktopPalette pal, String text, Color dot) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          children: <Widget>[
            Container(width: 7, height: 7, decoration: BoxDecoration(color: dot, shape: BoxShape.circle)),
            const SizedBox(width: 8),
            Expanded(child: Text(text, style: TextStyle(fontFamily: Orbita.mono, fontSize: 12, color: pal.text))),
          ],
        ),
      );

  static List<String> _extractNames(Object? raw) {
    if (raw is! List) return const <String>[];
    return <String>[
      for (final Object? item in raw)
        if (item is Map && item['name'] is String && (item['name']! as String).isNotEmpty)
          item['name']! as String
        else if (item is String && item.isNotEmpty)
          item,
    ];
  }
}
