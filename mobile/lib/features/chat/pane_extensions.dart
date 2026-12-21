// 2B · Fusionado en el Chip Derecho: unified Guard + Cuenta/MCPs/Skills chip
// in the chat header. Tapping opens the bottom sheet with Cuenta, Guard, MCPs,
// and Skills tabs, including emoji-free session actions with visible loading &
// result feedback.
import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/api/api_client.dart';
import '../../core/api/api_errors.dart';
import '../../core/connection.dart';
import '../../core/locator.dart';
import '../../core/models/session_feed.dart';
import '../../ui/theme.dart';
import '../../ui/web_kit.dart';
import '../../ui/widgets/guard_health_pill.dart';
import 'pane_rows.dart';

/// Tools whose pane header shows MCP/skills extensions (`ext_harness` on the web).
bool extHarness(String agent) =>
    const <String>{'claude', 'codex', 'grok', 'opencode', 'agy', 'omp', 'muse'}.contains(agent);

/// The chip's two parts: «34/40 MCP» and «136 skills»; «MCPs» and «Skills» before the summary.
(String, String) acctChipText(Map<String, Object?>? summary) {
  if (summary == null || summary['ok'] != true) return ('MCPs', 'Skills');
  final Map<String, Object?> mcps = _map(summary['mcps']);
  final Map<String, Object?> skills = _map(summary['skills']);
  return ('${_n(mcps['on'])}/${_n(mcps['total'])} MCP', '${_n(skills['on'])} skills');
}

/// MCPs that did not connect, from a summary.
int downCount(Map<String, Object?>? summary) => summary == null ? 0 : _list(_map(summary['mcps'])['down']).length;

Map<String, Object?> _map(Object? v) => v is Map ? v.cast<String, Object?>() : const <String, Object?>{};
List<Object?> _list(Object? v) => v is List ? v : const <Object?>[];
int _n(Object? v) => v is num ? v.toInt() : 0;
String _name(Object? v) => v is Map ? (v['name']?.toString() ?? '') : (v?.toString() ?? '');

/// Summaries per `session|pane`, refreshed at most every 10 minutes.
class PaneExtensions extends ChangeNotifier {
  PaneExtensions(this._connection);

  final Connection _connection;
  final Map<String, (DateTime, Map<String, Object?>)> _cache = <String, (DateTime, Map<String, Object?>)>{};
  final Set<String> _busy = <String>{};
  bool _disposed = false;

  Map<String, Object?>? summary(String session, String pane) => _cache['$session|$pane']?.$2;

  /// Fetches what is missing or older than [fresh] for the agent panes in [rows].
  void want(String session, List<PaneRow> rows, {Duration fresh = const Duration(minutes: 10)}) {
    for (final PaneRow r in rows) {
      if (!extHarness(r.agent)) continue;
      final String key = '$session|${r.pane}';
      final (DateTime, Map<String, Object?>)? have = _cache[key];
      if (have != null && DateTime.now().difference(have.$1) < fresh) continue;
      if (!_busy.add(key)) continue;
      unawaited(_fetch(key, session, r));
    }
  }

  Future<void> _fetch(String key, String session, PaneRow r) async {
    try {
      final api = _connection.api;
      if (api == null) return;
      final r0 = await api.request('GET', '/pane-extensions', query: <String, String>{
        'session': session,
        'pane': r.pane,
        'harness': r.agent,
        'account': r.account,
        'summary': '1',
      }, timeout: const Duration(seconds: 20));
      final Object? json = r0.json;
      if (r0.ok && json is Map && json['ok'] == true) {
        _cache[key] = (DateTime.now(), json.cast<String, Object?>());
        if (!_disposed) notifyListeners();
      }
    } catch (_) {
      // No summary: the chip keeps «MCPs · Skills».
    } finally {
      _busy.remove(key);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// 2B · Fusionado en el Chip Derecho: merges live guard status (subtle colored
/// left segment + border tint, crisp vector icon, zero emojis) directly into
/// the account / MCP / skills chip.
class AcctChip extends StatelessWidget {
  const AcctChip({
    super.key,
    required this.row,
    required this.summary,
    required this.onTap,
    this.guardHealth,
  });

  final PaneRow row;
  final Map<String, Object?>? summary;
  final VoidCallback onTap;

  /// Optional override (defaults to `row.guardHealth`).
  final GuardHealth? guardHealth;

  @override
  Widget build(BuildContext context) {
    final GuardHealth guard = guardHealth ?? row.guardHealth;
    final GuardVisual v = GuardVisual.of(guard);
    final bool hasExt = extHarness(row.agent);
    final int down = downCount(summary);
    final (String top, String sub) = acctChipText(summary);
    const TextStyle mono = TextStyle(
      fontFamily: Orbita.mono,
      fontSize: 10.5,
      height: 1.2,
      fontWeight: FontWeight.w600,
      color: Orbita.dim,
    );
    final Color borderColor = guard.isDanger
        ? Orbita.err.withValues(alpha: 0.72)
        : guard.isWarn
            ? Orbita.waiting.withValues(alpha: 0.65)
            : webMix(v.color, 0.38, Orbita.line2);

    return Tooltip(
      message: v.tooltip,
      child: Semantics(
        button: true,
        label: 'Guard, cuenta, MCPs y skills de este pane',
        child: GestureDetector(
          key: const ValueKey<String>('unified-guard-chip'),
          onTap: onTap,
          behavior: HitTestBehavior.opaque,
          child: Container(
            height: 24,
            decoration: BoxDecoration(
              color: Orbita.bg.withValues(alpha: 0.55),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: borderColor),
            ),
            clipBehavior: Clip.antiAlias,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                // Colored left guard segment (merged 2B).
                Container(
                  key: ValueKey<String>('guard-pill-${guard.status}'),
                  padding: const EdgeInsets.symmetric(horizontal: 7),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: v.color.withValues(alpha: 0.16),
                    border: Border(right: BorderSide(color: v.color.withValues(alpha: 0.35))),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Icon(v.icon, size: 12, color: v.color),
                      const SizedBox(width: 3),
                      Text(
                        v.label,
                        style: mono.copyWith(fontSize: 10, fontWeight: FontWeight.w700, color: v.color),
                      ),
                    ],
                  ),
                ),
                // Right segment: MCP/skills for agent harnesses, or account/Guard label for plain panes.
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: hasExt
                      ? Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            WebIcon(WebIcons.plug, size: 11.5, color: Orbita.dim),
                            const SizedBox(width: 4),
                            Text(top, style: mono.copyWith(color: Orbita.text)),
                            if (down > 0) ...<Widget>[
                              const SizedBox(width: 4),
                              const Icon(Icons.warning_amber_rounded, size: 11.5, color: Orbita.err),
                              const SizedBox(width: 1),
                              Text('$down', style: mono.copyWith(color: Orbita.err, fontWeight: FontWeight.w700)),
                            ],
                            const SizedBox(width: 7),
                            WebIcon(WebIcons.sparkles, size: 10.5, color: Orbita.dim),
                            const SizedBox(width: 3),
                            Text(sub, style: mono),
                          ],
                        )
                      : Text(
                          row.account.isNotEmpty ? row.account : 'Guard',
                          style: mono.copyWith(color: Orbita.text),
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Opens the unified Guard · Cuenta · MCPs · Skills bottom sheet for [row].
Future<void> showPaneExtensions(
  BuildContext context,
  PaneRow row,
  PaneExtensions ext,
  String session, {
  GuardHealth? guardHealth,
  VoidCallback? onActionDone,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Orbita.panel,
    barrierColor: Colors.black54,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
      side: BorderSide(color: Orbita.line2),
    ),
    builder: (BuildContext c) => SizedBox(
      height: MediaQuery.sizeOf(c).height * .66,
      child: ListenableBuilder(
        listenable: ext,
        builder: (BuildContext _, Widget? _) => PaneExtensionsSheet(
          row: row,
          summary: ext.summary(session, row.pane),
          session: session,
          guardHealth: guardHealth ?? row.guardHealth,
          onActionDone: onActionDone,
        ),
      ),
    ),
  );
}

class PaneExtensionsSheet extends StatefulWidget {
  const PaneExtensionsSheet({
    super.key,
    required this.row,
    required this.summary,
    this.session = '',
    this.guardHealth,
    this.api,
    this.onActionDone,
  });

  final PaneRow row;
  final Map<String, Object?>? summary;
  final String session;
  final GuardHealth? guardHealth;
  final ComandosApi? api;
  final VoidCallback? onActionDone;

  @override
  State<PaneExtensionsSheet> createState() => _PaneExtensionsSheetState();
}

class _PaneExtensionsSheetState extends State<PaneExtensionsSheet> {
  String? _busyAction; // 'handoff' | 'exit' | 'exit_close'
  bool _confirmCloseArmed = false;
  Timer? _confirmResetTimer;
  String? _feedbackText;
  bool _feedbackError = false;

  GuardHealth get _guard => widget.guardHealth ?? widget.row.guardHealth;

  @override
  void dispose() {
    _confirmResetTimer?.cancel();
    super.dispose();
  }

  void _disarmConfirm() {
    _confirmResetTimer?.cancel();
    _confirmResetTimer = null;
    if (_confirmCloseArmed) _confirmCloseArmed = false;
  }

  ComandosApi? _resolveApi() => widget.api ?? sl.maybe<Connection>()?.api;

  Future<void> _runGuardAction({
    required String actionKey,
    required String successMessage,
    required Future<Map<String, Object?>> Function(ComandosApi api) run,
  }) async {
    if (_busyAction != null) return;
    _disarmConfirm();
    final ComandosApi? api = _resolveApi();
    if (api == null || widget.session.isEmpty || widget.row.pane.isEmpty) {
      setState(() {
        _feedbackText = 'Sin conexión activa con el servidor para ejecutar esta acción.';
        _feedbackError = true;
      });
      if (mounted) showWebToast(context, _feedbackText!, error: true);
      return;
    }
    setState(() {
      _busyAction = actionKey;
      _feedbackText = null;
      _feedbackError = false;
    });
    try {
      final Map<String, Object?> res = await run(api);
      if (!mounted) return;
      if (res['ok'] == false) {
        final String err = (res['error'] as String?)?.trim().isNotEmpty == true
            ? res['error'] as String
            : 'No se pudo completar la acción.';
        setState(() {
          _feedbackText = err;
          _feedbackError = true;
        });
        showWebToast(context, err, error: true);
        return;
      }
      setState(() {
        _feedbackText = successMessage;
        _feedbackError = false;
      });
      showWebToast(context, successMessage);
      widget.onActionDone?.call();
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _feedbackText = e.userMessage;
        _feedbackError = true;
      });
      showWebToast(context, e.userMessage, error: true);
    } catch (_) {
      if (!mounted) return;
      const String msg = 'Error inesperado al ejecutar la acción del Guard.';
      setState(() {
        _feedbackText = msg;
        _feedbackError = true;
      });
      showWebToast(context, msg, error: true);
    } finally {
      if (mounted) setState(() => _busyAction = null);
    }
  }

  void _onTapExitClose() {
    if (_busyAction != null) return;
    if (_confirmCloseArmed) {
      unawaited(_runGuardAction(
        actionKey: 'exit_close',
        successMessage: 'Sesión terminada y terminal cerrada',
        run: (ComandosApi api) => api.exitPane(
          session: widget.session,
          pane: widget.row.pane,
          closeTerminal: true,
        ),
      ));
      return;
    }
    setState(() => _confirmCloseArmed = true);
    _confirmResetTimer?.cancel();
    _confirmResetTimer = Timer(const Duration(seconds: 5), () {
      if (mounted) setState(() => _confirmCloseArmed = false);
    });
  }

  Widget _buildGuardTab() {
    final GuardHealth g = _guard;
    final GuardVisual v = GuardVisual.of(g);
    final int tokK = g.tokens ~/ 1000;
    final double ratio = (g.tokens / 350000.0).clamp(0.0, 1.0);
    final bool busy = _busyAction != null;

    Widget metricRow({
      required IconData icon,
      required Color color,
      required String label,
      required String value,
    }) =>
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Row(
            children: <Widget>[
              Icon(icon, size: 16, color: color),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  label,
                  style: const TextStyle(fontFamily: Orbita.sans, fontSize: 13.5, color: Orbita.dim),
                ),
              ),
              Text(
                value,
                style: TextStyle(fontFamily: Orbita.mono, fontSize: 12.5, fontWeight: FontWeight.w700, color: color),
              ),
            ],
          ),
        );

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 22),
      children: <Widget>[
        // Status banner card
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: v.color.withValues(alpha: 0.10),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: v.color.withValues(alpha: 0.45)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Icon(v.icon, size: 18, color: v.color),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      v.statusLabel,
                      style: TextStyle(
                        fontFamily: Orbita.sans,
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        color: v.color,
                      ),
                    ),
                  ),
                  Text(
                    v.label,
                    style: TextStyle(
                      fontFamily: Orbita.mono,
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: v.color,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              ClipRRect(
                borderRadius: BorderRadius.circular(999),
                child: LinearProgressIndicator(
                  key: const ValueKey<String>('guard-sheet-progress'),
                  value: ratio,
                  minHeight: 7,
                  backgroundColor: Orbita.bg,
                  valueColor: AlwaysStoppedAnimation<Color>(v.color),
                ),
              ),
              const SizedBox(height: 6),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: <Widget>[
                  Text(
                    widget.row.pane.isNotEmpty ? 'Pane ${widget.row.pane}' : 'Sesión activa',
                    style: const TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: Orbita.dim),
                  ),
                  Text(
                    '${tokK}k / 350k',
                    key: const ValueKey<String>('guard-sheet-tokens'),
                    style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w700, color: v.color),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            color: Orbita.panel2,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: Orbita.line),
          ),
          child: Column(
            children: <Widget>[
              metricRow(
                icon: g.sleepActive ? Icons.error_outline_rounded : Icons.check_circle_outline,
                color: g.sleepActive ? Orbita.err : GuardVisual.okGreen,
                label: 'Proceso sleep',
                value: g.sleepActive ? 'Detectado' : 'Inactivo',
              ),
              const Divider(height: 1),
              metricRow(
                icon: Icons.data_usage_rounded,
                color: g.isDanger ? Orbita.err : (g.isWarn ? Orbita.waiting : Orbita.text),
                label: 'Contexto actual',
                value: '${tokK}k / 200k',
              ),
              const Divider(height: 1),
              metricRow(
                icon: g.hubActive ? Icons.hub_outlined : Icons.warning_amber_rounded,
                color: g.hubActive ? GuardVisual.okGreen : Orbita.waiting,
                label: 'Hook / Hub',
                value: g.hubActive ? 'Conectado' : 'Sin señal',
              ),
            ],
          ),
        ),
        if (_feedbackText != null) ...<Widget>[
          const SizedBox(height: 12),
          Container(
            key: const ValueKey<String>('guard-sheet-feedback'),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              color: (_feedbackError ? Orbita.err : Orbita.done).withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(9),
              border: Border.all(color: (_feedbackError ? Orbita.err : Orbita.done).withValues(alpha: 0.5)),
            ),
            child: Row(
              children: <Widget>[
                Icon(
                  _feedbackError ? Icons.error_outline_rounded : Icons.check_circle_outline,
                  size: 16,
                  color: _feedbackError ? Orbita.err : Orbita.done,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _feedbackText!,
                    style: TextStyle(
                      fontFamily: Orbita.sans,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: _feedbackError ? Orbita.err : Orbita.done,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 16),
        const Text(
          'ACCIONES DE SESIÓN',
          style: TextStyle(
            fontFamily: Orbita.sans,
            fontSize: 11.5,
            fontWeight: FontWeight.w700,
            letterSpacing: .6,
            color: Orbita.faint,
          ),
        ),
        const SizedBox(height: 8),
        if (extHarness(widget.row.agent)) ...<Widget>[
          WebButton(
            key: const ValueKey<String>('guard-sheet-handoff'),
            radius: 9,
            lip: 2,
            face: Orbita.brand,
            ink: Orbita.onBrand,
            onTap: busy
                ? null
                : () => unawaited(_runGuardAction(
                      actionKey: 'handoff',
                      successMessage: 'Handoff guardado y sesión reiniciada limpia',
                      run: (ComandosApi api) => api.handoffTerminate(
                        session: widget.session,
                        pane: widget.row.pane,
                        reopen: true,
                      ),
                    )),
            child: _actionButtonChild(
              busy: _busyAction == 'handoff',
              busyLabel: 'Ejecutando handoff…',
              label: 'Handoff y abrir sesión limpia',
              icon: Icons.restart_alt_rounded,
              color: Orbita.onBrand,
            ),
          ),
          const SizedBox(height: 8),
        ],
        WebButton(
          key: const ValueKey<String>('guard-sheet-exit'),
          radius: 9,
          lip: 2,
          face: Orbita.panel2,
          ink: Orbita.text,
          onTap: busy
              ? null
              : () => unawaited(_runGuardAction(
                    actionKey: 'exit',
                    successMessage: 'Sesión terminada · terminal libre',
                    run: (ComandosApi api) => api.exitPane(
                      session: widget.session,
                      pane: widget.row.pane,
                      closeTerminal: false,
                    ),
                  )),
          child: _actionButtonChild(
            busy: _busyAction == 'exit',
            busyLabel: 'Terminando sesión…',
            label: 'Terminar sesión',
            icon: Icons.power_settings_new_rounded,
            color: Orbita.text,
          ),
        ),
        const SizedBox(height: 8),
        WebButton(
          key: const ValueKey<String>('guard-sheet-exit-close'),
          radius: 9,
          lip: 2,
          face: _confirmCloseArmed ? Orbita.err : Orbita.panel2,
          ink: _confirmCloseArmed ? Orbita.bg : Orbita.err,
          onTap: busy ? null : _onTapExitClose,
          child: _actionButtonChild(
            busy: _busyAction == 'exit_close',
            busyLabel: 'Cerrando terminal…',
            label: _confirmCloseArmed ? '¿Cerrar terminal? Confirmar' : 'Terminar sesión y cerrar terminal',
            icon: Icons.close_rounded,
            color: _confirmCloseArmed ? Orbita.bg : Orbita.err,
          ),
        ),
      ],
    );
  }

  Widget _actionButtonChild({
    required bool busy,
    required String busyLabel,
    required String label,
    required IconData icon,
    required Color color,
  }) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      children: <Widget>[
        if (busy)
          SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(strokeWidth: 2, color: color),
          )
        else
          Icon(icon, size: 15, color: color),
        const SizedBox(width: 7),
        Flexible(
          child: Text(
            busy ? busyLabel : label,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontFamily: Orbita.mono,
              fontSize: 11.5,
              fontWeight: FontWeight.w700,
              color: color,
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final PaneRow row = widget.row;
    final Map<String, Object?>? summary = widget.summary;
    final bool hasExt = extHarness(row.agent);
    if (!hasExt) {
      return Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
            child: Text(
              '${paneLabel(row)}${row.title.isEmpty ? '' : ' · ${row.title}'}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontFamily: Orbita.sans, fontSize: 15, fontWeight: FontWeight.w700, color: Orbita.text),
            ),
          ),
          const Divider(height: 1),
          Expanded(child: _buildGuardTab()),
        ],
      );
    }

    final Map<String, Object?> mcps = _map(summary?['mcps']);
    final Map<String, Object?> skills = _map(summary?['skills']);
    final List<String> up = _list(mcps['up']).map(_name).where((String s) => s.isNotEmpty).toList();
    final List<String> down = _list(mcps['down']).map(_name).where((String s) => s.isNotEmpty).toList();
    final List<String> skillNames = _list(skills['list']).map(_name).where((String s) => s.isNotEmpty).toList();
    final String account = (summary?['account'] as String?)?.trim().isNotEmpty == true ? summary!['account'] as String : row.account;
    const TextStyle head = TextStyle(fontFamily: Orbita.sans, fontSize: 11.5, fontWeight: FontWeight.w700, letterSpacing: .6, color: Orbita.faint);
    const TextStyle item = TextStyle(fontFamily: Orbita.sans, fontSize: 14, color: Orbita.text);
    Widget list(List<Widget> children) => ListView(padding: const EdgeInsets.fromLTRB(16, 12, 16, 20), children: children);
    Widget line(String t, {Color? dot}) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: Row(children: <Widget>[
            if (dot != null) ...<Widget>[
              Container(width: 8, height: 8, decoration: BoxDecoration(color: dot, shape: BoxShape.circle)),
              const SizedBox(width: 10),
            ],
            Expanded(child: Text(t, style: item)),
          ]),
        );
    final bool loaded = summary != null && summary['ok'] == true;
    const Widget waiting = Padding(
      padding: EdgeInsets.all(16),
      child: Text('Leyendo los MCPs y skills de este pane…',
          style: TextStyle(fontFamily: Orbita.sans, fontSize: 14, color: Orbita.dim)),
    );
    final int initialIndex = (_guard.isWarn || _guard.isDanger || _guard.sleepActive) ? 1 : 0;

    return DefaultTabController(
      length: 4,
      initialIndex: initialIndex,
      child: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
            child: Text('${paneLabel(row)}${row.title.isEmpty ? '' : ' · ${row.title}'}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontFamily: Orbita.sans, fontSize: 15, fontWeight: FontWeight.w700, color: Orbita.text)),
          ),
          TabBar(
            isScrollable: true,
            tabAlignment: TabAlignment.center,
            labelColor: Orbita.text,
            unselectedLabelColor: Orbita.dim,
            indicatorColor: Orbita.brand,
            dividerColor: Orbita.line,
            labelStyle: const TextStyle(fontFamily: Orbita.sans, fontSize: 13.5, fontWeight: FontWeight.w600),
            tabs: <Widget>[
              const Tab(text: 'Cuenta'),
              const Tab(text: 'Guard'),
              Tab(text: loaded ? 'MCPs ${_n(mcps['on'])}/${_n(mcps['total'])}' : 'MCPs'),
              Tab(text: loaded ? 'Skills ${_n(skills['on'])}' : 'Skills'),
            ],
          ),
          Expanded(
            child: TabBarView(
              children: <Widget>[
                list(<Widget>[
                  const Text('CUENTA', style: head),
                  const SizedBox(height: 6),
                  Text(account.isEmpty ? 'Este CLI no tiene una cuenta que mostrar.' : account, style: item),
                  const SizedBox(height: 14),
                  const Text('Para cambiarla, usa el menú de la cuenta en el escritorio.',
                      style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, color: Orbita.dim)),
                ]),
                _buildGuardTab(),
                if (!loaded)
                  waiting
                else
                  list(<Widget>[
                    if (down.isNotEmpty) ...<Widget>[
                      Text('SIN CONECTAR (${down.length})', style: head),
                      for (final String n in down) line(n, dot: Orbita.err),
                      const SizedBox(height: 12),
                    ],
                    Text('CONECTADOS (${up.length})', style: head),
                    for (final String n in up) line(n, dot: Orbita.done),
                  ]),
                if (!loaded)
                  waiting
                else
                  list(<Widget>[
                    Text('ACTIVAS (${skillNames.length})', style: head),
                    for (final String n in skillNames) line(n),
                  ]),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
