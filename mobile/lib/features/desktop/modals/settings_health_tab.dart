import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/models/json_read.dart';
import '../../../ui/palettes.dart';
import '../../../ui/theme.dart';
import '../../../ui/widgets/async_view.dart';
import '../../../ui/widgets/busy_button.dart';
import '../../../ui/widgets/skeletons.dart';
import '../desktop_api.dart';

/// Settings Tab 5 — Salud · Auditores (`GET /api/system-health`,
/// `POST /api/system-health/run-doctor`).
///
/// Renders ALL 5 full cards matching `crates/comandos-web-view/src/system_health.rs`:
/// 1. Eficiencia Turno 1 & Recursos + button «Correr doctor ahora (0 tok)»
/// 2. Rendimiento · Runtime (`Cliente activo: Flutter Nativo (0 WebKit)` + live host runtime metrics)
/// 3. Guards & Handoff v2 (thresholds, cold cache, sleep guard, spill MCP, handoffs)
/// 4. Guarda 1-Clic MCP (protected rules + full untruncated scrollable pending approvals with Aprobar 1 vez / Rechazar)
/// 5. Auditores Dual-IA & Timers (7d/30d KPIs, systemd timers, audit history)
class SettingsHealthTab extends StatefulWidget {
  const SettingsHealthTab({super.key, required this.api});

  final DesktopApi? api;

  @override
  State<SettingsHealthTab> createState() => _SettingsHealthTabState();
}

class _SettingsHealthTabState extends State<SettingsHealthTab> {
  Map<String, Object?>? _data;
  bool _loading = true;
  bool _runningDoctor = false;
  final Set<String> _decidingIds = <String>{};

  /// Fallo de la última lectura (con datos en pantalla se muestra en una franja
  /// fija sobre la lista, con «Reintentar», sin borrar el contenido).
  String? _error;

  /// Fallo de «Correr doctor», junto a su botón.
  String? _doctorError;

  /// Resultado de aprobar/rechazar una solicitud MCP, junto a la lista.
  ({String text, bool ok})? _approvalNotice;
  String? _skillActionBusyId;
  String? _skillActionNotice;

  /// Generación de la lectura vigente: una respuesta anterior se descarta.
  int _loadGen = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  /// Lee `/api/system-health`. Con datos en pantalla es un refresco silencioso:
  /// el contenido se queda y solo aparece una línea de progreso.
  Future<void> _load() async {
    if (!mounted) return;
    final DesktopApi? api = widget.api;
    final int gen = ++_loadGen;
    if (api == null) {
      setState(() {
        _loading = false;
        _error = 'Sin conexión con tu equipo.';
      });
      return;
    }
    setState(() {
      _loading = true;
      if (_data == null) _error = null;
    });
    try {
      final Map<String, Object?> data = await api.getSystemHealth();
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _data = data;
        _error = null;
        _loading = false;
      });
    } catch (e) {
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _error = asyncErrorText(e);
        _loading = false;
      });
    }
  }

  Future<void> _runDoctor() async {
    final DesktopApi? api = widget.api;
    if (_runningDoctor) return;
    if (api == null) {
      setState(() => _doctorError = 'Sin conexión con tu equipo.');
      return;
    }
    setState(() {
      _runningDoctor = true;
      _doctorError = null;
    });
    try {
      final Map<String, Object?> res = await api.runSystemHealthDoctor();
      if (!mounted) return;
      if (res.containsKey('doctor') || res.containsKey('guards')) {
        // Respuesta completa: invalida cualquier lectura en vuelo más antigua.
        _loadGen++;
        setState(() {
          _data = res;
          _error = null;
          _loading = false;
        });
      } else {
        await _load();
      }
    } catch (e) {
      if (mounted) setState(() => _doctorError = asyncErrorText(e));
    } finally {
      if (mounted) setState(() => _runningDoctor = false);
    }
  }

  Future<void> _decideApproval(String id, {required bool approve}) async {
    final DesktopApi? api = widget.api;
    if (id.isEmpty || _decidingIds.contains(id)) return;
    if (api == null) {
      setState(() => _approvalNotice = (text: 'No se pudo decidir la solicitud: sin conexión con tu equipo.', ok: false));
      return;
    }
    setState(() {
      _decidingIds.add(id);
      _approvalNotice = null;
    });
    String? failure;
    try {
      failure = await api.decideHubApproval(id: id, approve: approve);
    } catch (e) {
      failure = asyncErrorText(e);
    }
    if (!mounted) return;
    setState(() {
      _decidingIds.remove(id);
      _approvalNotice = failure == null
          ? (text: approve ? 'Solicitud aprobada 1 vez.' : 'Solicitud rechazada.', ok: true)
          : (text: 'No se pudo ${approve ? 'aprobar' : 'rechazar'} la solicitud: $failure', ok: false);
    });
    if (failure == null) await _load();
  }

  static String _fmtEpoch(int secs) {
    if (secs <= 0) return '';
    final DateTime dt = DateTime.fromMillisecondsSinceEpoch(secs * 1000).toLocal();
    final String hh = dt.hour.toString().padLeft(2, '0');
    final String mm = dt.minute.toString().padLeft(2, '0');
    return '${dt.month.toString().padLeft(2, '0')}/${dt.day.toString().padLeft(2, '0')} $hh:$mm';
  }

  static Map<String, Object?> _pathMap(Map<String, Object?> root, List<String> path) {
    Map<String, Object?> cur = root;
    for (final String k in path) {
      final Map<String, Object?>? next = asMap(cur[k]);
      if (next == null) return const <String, Object?>{};
      cur = next;
    }
    return cur;
  }

  static String _fmtK(int n) {
    if (n >= 1000000) return '${(n / 1000000).toStringAsFixed(1)}M';
    if (n >= 1000) return '${(n / 1000).toStringAsFixed(1)}k';
    return '$n';
  }

  static String _fmtBytes(int bytes) {
    if (bytes >= 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '$bytes B';
  }

  static String _shortTs(String ts) => ts.length > 16 ? ts.substring(0, 16).replaceAll('T', ' ') : ts;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    if (_data == null) {
      if (_loading) {
        // Primera carga: la forma de las tarjetas, no un texto suelto.
        return AsyncLoadingView(
          key: const ValueKey<String>('settings-health-loading'),
          label: 'Consultando salud del sistema…',
          padding: EdgeInsets.zero,
          // Sin scroll propio: en una ventana baja las tarjetas que no caben
          // se recortan en vez de desbordar.
          skeleton: const SingleChildScrollView(
            physics: NeverScrollableScrollPhysics(),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                SkeletonCard(lines: 3),
                SizedBox(height: 12),
                SkeletonCard(lines: 3),
                SizedBox(height: 12),
                SkeletonCard(lines: 2),
              ],
            ),
          ),
        );
      }
      return AsyncErrorView(
        key: const ValueKey<String>('settings-health-error'),
        title: 'No se pudo consultar la salud del sistema',
        message: _error ?? 'Error desconocido.',
        onRetry: () => unawaited(_load()),
        padding: EdgeInsets.zero,
      );
    }

    final Map<String, Object?> data = _data ?? const <String, Object?>{};
    final Map<String, Object?> doctor = asMap(data['doctor']) ?? const <String, Object?>{};
    final Map<String, Object?> guards = asMap(data['guards']) ?? const <String, Object?>{};
    final Map<String, Object?> hub = asMap(data['hubApproval']) ?? const <String, Object?>{};
    final Map<String, Object?> auditors = asMap(data['auditors']) ?? const <String, Object?>{};
    final Map<String, Object?> skillsAudit = asMap(data['skillsAudit']) ?? const <String, Object?>{};

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        // Refresco fallido: los datos anteriores siguen visibles debajo.
        if (_error != null)
          AsyncErrorStrip(
            key: const ValueKey<String>('settings-health-refresh-error'),
            message: 'No se pudo actualizar la salud del sistema (se muestran los últimos datos): $_error',
            onRetry: _loading ? null : () => unawaited(_load()),
            margin: const EdgeInsets.only(bottom: 12),
          ),
        Expanded(
          child: Stack(
            children: <Widget>[
              ListView(
                key: const ValueKey<String>('settings-tab-health'),
                children: <Widget>[
                  _buildCard1Efficiency(pal, doctor),
                  const SizedBox(height: 12),
                  _buildCard2Performance(pal, doctor),
                  const SizedBox(height: 12),
                  _buildCard3Guards(pal, guards),
                  const SizedBox(height: 12),
                  _buildCard4McpGuard(pal, hub),
                  const SizedBox(height: 12),
                  _buildCard5Auditors(pal, auditors),
                  const SizedBox(height: 12),
                  _buildCard6SkillsAudit(pal, skillsAudit),
                ],
              ),
              // Línea superpuesta: refrescar no mueve ni borra el contenido.
              if (_loading) const Positioned(left: 0, right: 0, top: 0, child: SkeletonProgressLine()),
            ],
          ),
        ),
      ],
    );
  }

  Widget _cardShell(
    DesktopPalette pal, {
    required Key key,
    required String title,
    required String subtitle,
    Widget? trailing,
    required List<Widget> children,
  }) {
    return Container(
      key: key,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: pal.panel2,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: pal.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Wrap(
            spacing: 10,
            runSpacing: 8,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              ConstrainedBox(
                constraints: const BoxConstraints(minWidth: 220),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(title, style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, fontWeight: FontWeight.w700, color: pal.text)),
                    const SizedBox(height: 2),
                    Text(subtitle, style: TextStyle(fontSize: 11, color: pal.dim)),
                  ],
                ),
              ),
              ?trailing,
            ],
          ),
          const SizedBox(height: 10),
          ...children,
        ],
      ),
    );
  }

  Widget _badge(DesktopPalette pal, String text, {required bool ok, bool warn = false}) {
    final Color c = ok ? pal.done : (warn ? pal.waiting : pal.err);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: c.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: c.withValues(alpha: 0.45)),
      ),
      child: Text(text, style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, color: c)),
    );
  }

  Widget _kpiBox(DesktopPalette pal, String label, String value) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: pal.panel,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: pal.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(label, style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint)),
          const SizedBox(height: 3),
          Text(value, style: TextStyle(fontFamily: Orbita.mono, fontSize: 12, fontWeight: FontWeight.w700, color: pal.text)),
        ],
      ),
    );
  }

  // Card 1: Eficiencia Turno 1 & Recursos
  Widget _buildCard1Efficiency(DesktopPalette pal, Map<String, Object?> doctor) {
    final Map<String, Object?> startup = _pathMap(doctor, <String>['startup', 'summary']);
    final Map<String, Object?> skills = _pathMap(doctor, <String>['skills', 'summary']);
    final Map<String, Object?> runtime = _pathMap(doctor, <String>['runtime', 'summary']);
    final int claudeMed = readInt(startup, 'claude_24h_median');
    final int claudeN = readInt(startup, 'claude_24h_n');
    final int agyMed = readInt(startup, 'agy_24h_median');
    final int agyN = readInt(startup, 'agy_24h_n');
    final int skillsCnt = readInt(skills, 'count');
    final int skillsTok = readInt(skills, 'est_tokens');
    final double sqliteMb = readDouble(runtime, 'sqlite_mb');
    final int staleSessions = readInt(runtime, 'stale_ai_sessions');
    final int shellTabs = readInt(runtime, 'shell_only_tabs');
    final int stagedReleases = readInt(runtime, 'staged_releases');
    final String docTs = _shortTs(readString(doctor, 'timestamp'));
    final List<Object?> issues = doctor['issues'] is List ? doctor['issues']! as List<Object?> : const <Object?>[];
    final List<Map<String, Object?>> topProcs = readMapList(runtime, 'top_procs');
    final List<Object?> mcpIssues = asMap(doctor['mcps'])?['issues'] is List
        ? asMap(doctor['mcps'])!['issues']! as List<Object?>
        : const <Object?>[];

    return _cardShell(
      pal,
      key: const ValueKey<String>('health-card-efficiency'),
      title: 'Eficiencia Turno 1 & Recursos',
      subtitle: docTs.isNotEmpty
          ? 'Mediana de contexto inicial (24h), skills, SQLite y procesos top · último doctor: $docTs'
          : 'Mediana de contexto inicial (24h), peso de skills, SQLite y procesos top',
      trailing: Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          _badge(pal, issues.isEmpty ? 'OK' : '${issues.length} alertas', ok: issues.isEmpty, warn: issues.isNotEmpty),
          BusyButton(
            key: const ValueKey<String>('health-run-doctor-btn'),
            onPressed: _runDoctor,
            icon: Icons.medical_services_outlined,
            label: 'Correr doctor ahora (0 tok)',
          ),
        ],
      ),
      children: <Widget>[
        if (_doctorError != null)
          AsyncErrorStrip(
            key: const ValueKey<String>('health-doctor-error'),
            message: 'No se pudo correr el doctor: $_doctorError',
            margin: const EdgeInsets.only(bottom: 12),
          ),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            _kpiBox(pal, 'Claude 24h (n=$claudeN)', claudeMed > 0 ? '${_fmtK(claudeMed)} tok' : '—'),
            _kpiBox(pal, 'AGY 24h (n=$agyN)', agyMed > 0 ? '${_fmtK(agyMed)} tok' : '—'),
            _kpiBox(pal, 'Skills cargadas', '$skillsCnt · ~${_fmtK(skillsTok)} tok'),
            _kpiBox(pal, 'SQLite & MCPs', '${sqliteMb.toStringAsFixed(1)} MB · ${mcpIssues.length} alert'),
            if (staleSessions > 0 || shellTabs > 0 || stagedReleases > 0)
              _kpiBox(pal, 'Runtime host', '$staleSessions stale · $shellTabs shell · $stagedReleases rel'),
          ],
        ),
        if (topProcs.isNotEmpty) ...<Widget>[
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: <Widget>[
              for (final Map<String, Object?> p in topProcs.take(6))
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                  decoration: BoxDecoration(
                    color: pal.panel,
                    borderRadius: BorderRadius.circular(5),
                    border: Border.all(color: pal.line),
                  ),
                  child: Text(
                    '${readString(p, 'comm')} · ${readDouble(p, 'mb').toStringAsFixed(0)} MB',
                    style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim),
                  ),
                ),
            ],
          ),
        ],
        if (issues.isNotEmpty) ...<Widget>[
          const SizedBox(height: 8),
          for (final Object? iss in issues.take(6))
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Text('• $iss', style: TextStyle(fontSize: 11, color: pal.waiting)),
            ),
        ],
      ],
    );
  }

  // Card 2: Rendimiento · Runtime
  Widget _buildCard2Performance(DesktopPalette pal, Map<String, Object?> doctor) {
    final Map<String, Object?> perf = asMap(doctor['performance']) ?? const <String, Object?>{};
    final Map<String, Object?> sum = asMap(perf['summary']) ?? const <String, Object?>{};
    final bool perfOk = perf['ok'] != false;
    final List<Object?> perfIssues = perf['issues'] is List ? perf['issues']! as List<Object?> : const <Object?>[];
    final int webN = readInt(sum, 'webkit_web_count');
    final int netN = readInt(sum, 'webkit_net_count');
    final double appRss = readDouble(sum, 'cc_app_rss_mb');
    final double appPss = readDouble(sum, 'cc_app_pss_mb', readDouble(sum, 'webkit_total_pss_mb'));
    final double dashRss = readDouble(sum, 'dash_rss_mb');
    final double webCpu = readDouble(sum, 'webkit_cpu');
    final double appCpu = readDouble(sum, 'cc_app_cpu');
    final double dashCpu = readDouble(sum, 'dash_cpu');
    final double cacheMb = readDouble(sum, 'cache_total_mb');
    final double lagMb = readDouble(sum, 'lag_log_mb');

    return _cardShell(
      pal,
      key: const ValueKey<String>('health-card-performance'),
      title: 'Rendimiento · Runtime',
      subtitle: 'Cliente activo, memoria PSS/RSS del host, CPU en reposo, caché y lag.log',
      trailing: Wrap(
        spacing: 8,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          _badge(pal, 'Cliente activo: Flutter Nativo (0 WebKit)', ok: true),
          _badge(pal, perfOk ? 'OK' : '${perfIssues.length} alertas', ok: perfOk, warn: !perfOk),
        ],
      ),
      children: <Widget>[
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            _kpiBox(pal, 'Cliente activo', 'Flutter Nativo (0 WebKit)'),
            _kpiBox(pal, 'App PSS / RSS', '${appPss.toStringAsFixed(0)} MB · ${appRss.toStringAsFixed(0)} MB'),
            _kpiBox(pal, 'Daemon cc-dash', '${dashRss.toStringAsFixed(0)} MB · CPU ${dashCpu.toStringAsFixed(1)}%'),
            _kpiBox(pal, 'CPU App / Host WebKit', '${appCpu.toStringAsFixed(1)}% / ${webCpu.toStringAsFixed(1)}% ($webN web · $netN net)'),
            _kpiBox(pal, 'Caché & lag.log', '${cacheMb.toStringAsFixed(1)} MB · lag ${lagMb.toStringAsFixed(1)} MB'),
          ],
        ),
        if (perfIssues.isNotEmpty) ...<Widget>[
          const SizedBox(height: 8),
          for (final Object? iss in perfIssues.take(6))
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Text('• $iss', style: TextStyle(fontSize: 11, color: pal.waiting)),
            ),
        ],
      ],
    );
  }

  // Card 3: Guards & Handoff v2
  Widget _buildCard3Guards(DesktopPalette pal, Map<String, Object?> guards) {
    final int warnTok = readInt(guards, 'warnTokens');
    final int popupTok = readInt(guards, 'popupTokens');
    final int critTok = readInt(guards, 'criticalTokens');
    final int coldTok = readInt(guards, 'coldCacheMinTokens');
    final int coldMin = readInt(guards, 'coldCacheIdleSecs') ~/ 60;
    final bool sleepOn = guards['sleepGuardEnabled'] == true;
    final Map<String, Object?> spill = asMap(guards['spill']) ?? const <String, Object?>{};
    final bool spillOn = spill['enabled'] == true;
    final int spillThr = readInt(spill, 'thresholdBytes');
    final int spillCnt = readInt(spill, 'fileCount');
    final int spillBytes = readInt(spill, 'totalBytes');
    final List<Map<String, Object?>> handoffs = readMapList(guards, 'handoffs');

    return _cardShell(
      pal,
      key: const ValueKey<String>('health-card-guards'),
      title: 'Guards & Handoff v2',
      subtitle: 'Umbrales de contexto, caché fría, sleep guard, Spill MCP e historial de handoffs',
      trailing: _badge(pal, sleepOn ? 'Sleep ON' : 'Sleep OFF', ok: sleepOn, warn: !sleepOn),
      children: <Widget>[
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            _kpiBox(pal, 'Aviso / Velo / Crítico', '${_fmtK(warnTok)} / ${_fmtK(popupTok)} / ${_fmtK(critTok)}'),
            _kpiBox(pal, 'Caché fría', '${_fmtK(coldTok)} · ${coldMin}m'),
            _kpiBox(
              pal,
              'Spill MCP',
              spillOn ? 'ON (> ${_fmtBytes(spillThr)}) · $spillCnt arch (${_fmtBytes(spillBytes)})' : 'OFF',
            ),
          ],
        ),
        if (handoffs.isNotEmpty) ...<Widget>[
          const SizedBox(height: 10),
          Text('Handoffs recientes', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
          const SizedBox(height: 4),
          for (final Map<String, Object?> h in handoffs.take(6))
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2.5),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(readString(h, 'name'), style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.text)),
                  ),
                  Text(_fmtBytes(readInt(h, 'bytes')), style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.dim)),
                ],
              ),
            ),
        ],
      ],
    );
  }

  // Card 4: Guarda 1-Clic MCP
  Widget _buildCard4McpGuard(DesktopPalette pal, Map<String, Object?> hub) {
    final List<Map<String, Object?>> rules = readMapList(hub, 'protectedRules');
    final bool customPolicy = hub['hasCustomPolicy'] == true;
    final Map<String, Object?> live = asMap(hub['live']) ?? const <String, Object?>{};
    final List<Map<String, Object?>> pending = readMapList(live, 'pending');
    final List<Map<String, Object?>> history = readMapList(live, 'history');

    return _cardShell(
      pal,
      key: const ValueKey<String>('health-card-mcp-guard'),
      title: 'Guarda 1-Clic MCP',
      subtitle: 'Servidores protegidos, solicitudes pendientes con aprobación 1-clic e historial',
      trailing: Wrap(
        spacing: 6,
        runSpacing: 6,
        children: <Widget>[
          if (pending.isNotEmpty)
            _badge(pal, '${pending.length} pendientes', ok: false, warn: true),
          if (customPolicy)
            _badge(pal, 'Política propia', ok: true),
          _badge(pal, '${rules.length} reglas', ok: true),
        ],
      ),
      children: <Widget>[
        if (rules.isNotEmpty)
          for (final Map<String, Object?> r in rules)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2.5),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  SizedBox(
                    width: 150,
                    child: Text(readString(r, 'scope'), style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: pal.text)),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      readString(r, 'patterns'),
                      style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.dim),
                    ),
                  ),
                ],
              ),
            )
        else
          Text('Sin reglas protegidas configuradas.', style: TextStyle(fontSize: 11, color: pal.faint)),
        const SizedBox(height: 10),
        Text(
          'Solicitudes MCP pendientes (${pending.length})',
          style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, color: pending.isNotEmpty ? pal.waiting : pal.dim),
        ),
        const SizedBox(height: 8),
        if (_approvalNotice != null)
          AsyncErrorStrip(
            key: const ValueKey<String>('health-mcp-notice'),
            message: _approvalNotice!.text,
            tone: _approvalNotice!.ok ? pal.done : pal.err,
            icon: _approvalNotice!.ok ? Icons.check_circle_outline_rounded : Icons.error_outline_rounded,
            margin: const EdgeInsets.only(bottom: 8),
          ),
        if (pending.isEmpty)
          Text('Sin solicitudes pendientes por aprobar.', style: TextStyle(fontSize: 11, color: pal.faint))
        else
          ConstrainedBox(
            key: const ValueKey<String>('health-mcp-pending-list'),
            constraints: const BoxConstraints(maxHeight: 280),
            child: ListView.separated(
              primary: false,
              shrinkWrap: true,
              itemCount: pending.length,
              separatorBuilder: (_, _) => const SizedBox(height: 6),
              itemBuilder: (BuildContext _, int i) {
                final Map<String, Object?> item = pending[i];
                final String id = readString(item, 'id');
                final String server = readString(item, 'server');
                final String tool = readString(item, 'tool');
                final String preview = readString(item, 'argsPreview', readString(item, 'preview', readString(item, 'reason')));
                final bool busy = _decidingIds.contains(id);
                return Container(
                  key: ValueKey<String>('health-mcp-pending-$id'),
                  padding: const EdgeInsets.all(9),
                  decoration: BoxDecoration(
                    color: pal.panel,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: pal.waiting.withValues(alpha: 0.55)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Expanded(
                            child: Text(
                              '$server/$tool',
                              style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w700, color: pal.text),
                            ),
                          ),
                          _badge(pal, 'pending', ok: false, warn: true),
                        ],
                      ),
                      if (preview.isNotEmpty) ...<Widget>[
                        const SizedBox(height: 4),
                        SelectableText(
                          preview,
                          style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim),
                        ),
                      ],
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: <Widget>[
                          // El botón pulsado muestra el progreso; el otro queda
                          // bloqueado hasta que la decisión termine.
                          BusyButton(
                            key: ValueKey<String>('health-mcp-approve-$id'),
                            dense: true,
                            enabled: !busy && id.isNotEmpty,
                            onPressed: () => _decideApproval(id, approve: true),
                            icon: Icons.check_rounded,
                            label: 'Aprobar 1 vez',
                          ),
                          BusyButton(
                            key: ValueKey<String>('health-mcp-deny-$id'),
                            dense: true,
                            variant: BusyButtonVariant.danger,
                            enabled: !busy && id.isNotEmpty,
                            onPressed: () => _decideApproval(id, approve: false),
                            icon: Icons.close_rounded,
                            label: 'Rechazar',
                          ),
                        ],
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        const SizedBox(height: 10),
        Text('Decisiones 1-Clic recientes', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
        const SizedBox(height: 4),
        if (history.isEmpty)
          Text('Sin decisiones recientes en esta sesión.', style: TextStyle(fontSize: 11, color: pal.faint))
        else
          for (final Map<String, Object?> item in history.take(12))
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2.5),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      '${readString(item, 'server')}/${readString(item, 'tool')}',
                      style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.text),
                    ),
                  ),
                  if (readInt(item, 'decidedAtSecs') > 0) ...<Widget>[
                    Text(
                      _fmtEpoch(readInt(item, 'decidedAtSecs')),
                      style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint),
                    ),
                    const SizedBox(width: 8),
                  ],
                  _badge(
                    pal,
                    readString(item, 'status', 'pending'),
                    ok: readString(item, 'status') == 'approved',
                    warn: readString(item, 'status') != 'denied' && readString(item, 'status') != 'approved',
                  ),
                ],
              ),
            ),
      ],
    );
  }

  // Card 5: Auditores Dual-IA & Timers
  Widget _buildCard5Auditors(DesktopPalette pal, Map<String, Object?> auditors) {
    final Map<String, Object?> d7 = asMap(auditors['last7d']) ?? const <String, Object?>{};
    final Map<String, Object?> d30 = asMap(auditors['last30d']) ?? const <String, Object?>{};
    final Map<String, Object?> lastRun = asMap(auditors['lastRun']) ?? const <String, Object?>{};
    final List<Map<String, Object?>> timers = readMapList(auditors, 'timers');
    final List<Map<String, Object?>> history = readMapList(auditors, 'history');

    return _cardShell(
      pal,
      key: const ValueKey<String>('health-card-auditors'),
      title: 'Auditores Dual-IA & Timers',
      subtitle: 'Timers systemd activos, tasa de salud 7d/30d, gasto en tokens y veredictos',
      trailing: lastRun.isNotEmpty
          ? _badge(
              pal,
              'Última: ${readString(lastRun, 'kind', 'doctor')} · ${readInt(lastRun, 'duration_ms')}ms',
              ok: lastRun['ok'] == true,
              warn: lastRun['ok'] != true,
            )
          : null,
      children: <Widget>[
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            _kpiBox(pal, '7d corridas · salud', '${readInt(d7, 'runs')} · ${readDouble(d7, 'ok_pct').toStringAsFixed(0)}%'),
            _kpiBox(pal, 'Tokens 7d', _fmtK(readInt(d7, 'tokens_total'))),
            _kpiBox(pal, '30d corridas · salud', '${readInt(d30, 'runs')} · ${readDouble(d30, 'ok_pct').toStringAsFixed(0)}%'),
            _kpiBox(pal, 'Tokens 30d', _fmtK(readInt(d30, 'tokens_total'))),
          ],
        ),
        if (timers.isNotEmpty) ...<Widget>[
          const SizedBox(height: 10),
          Text('Timers systemd', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
          const SizedBox(height: 4),
          for (final Map<String, Object?> t in timers)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2.5),
              child: Row(
                children: <Widget>[
                  Expanded(
                    flex: 4,
                    child: Text(readString(t, 'unit'), style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.text)),
                  ),
                  _badge(pal, readString(t, 'active', 'inactive'), ok: readString(t, 'active') == 'active'),
                  const SizedBox(width: 10),
                  Expanded(
                    flex: 3,
                    child: Text(readString(t, 'next'), textAlign: TextAlign.right, style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
                  ),
                ],
              ),
            ),
        ],
        const SizedBox(height: 10),
        Text('Historial de revisiones', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
        const SizedBox(height: 4),
        if (history.isEmpty)
          Text('Aún no hay corridas registradas.', style: TextStyle(fontSize: 11, color: pal.faint))
        else
          for (final Map<String, Object?> row in history.take(12))
            Builder(builder: (BuildContext _) {
              final bool ok = row['ok'] == true;
              final String verdict = readString(row, 'verdict', ok ? 'VERDE' : 'ROJO');
              final int toks = readInt(row, 'tokens_in') + readInt(row, 'tokens_out');
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: LayoutBuilder(
                  builder: (BuildContext _, BoxConstraints box) {
                    final String ts = _shortTs(readString(row, 'ts'));
                    final String summary = readString(row, 'kind', readString(row, 'models', readString(row, 'summary')));
                    if (box.maxWidth < 420) {
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Row(
                            children: <Widget>[
                              Expanded(
                                child: Text(
                                  '$ts · ${_fmtK(toks)}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim),
                                ),
                              ),
                              const SizedBox(width: 8),
                              _badge(pal, verdict, ok: ok || verdict == 'VERDE'),
                            ],
                          ),
                          const SizedBox(height: 2),
                          Text(
                            summary,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 11, color: pal.text),
                          ),
                        ],
                      );
                    }
                    return Row(
                      children: <Widget>[
                        SizedBox(
                          width: 120,
                          child: Text(ts, style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
                        ),
                        Expanded(
                          child: Text(
                            summary,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 11, color: pal.text),
                          ),
                        ),
                        SizedBox(
                          width: 68,
                          child: Text(_fmtK(toks), textAlign: TextAlign.right, style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
                        ),
                        const SizedBox(width: 8),
                        _badge(pal, verdict, ok: ok || verdict == 'VERDE'),
                      ],
                    );
                  },
                ),
              );
            }),
      ],
    );
  }

  Future<void> _forgeCandidate(String id) async {
    final DesktopApi? api = widget.api;
    if (api == null || _skillActionBusyId != null) return;
    setState(() {
      _skillActionBusyId = id;
      _skillActionNotice = null;
    });
    try {
      final Map<String, Object?> res = await api.forgeSkillCandidate(id);
      if (!mounted) return;
      final String sess = readString(res, 'session');
      final String model = readString(res, 'model', readString(res, 'agent'));
      setState(() {
        _skillActionBusyId = null;
        _skillActionNotice = 'Forja lanzada ($model) en sesión $sess.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _skillActionBusyId = null;
        _skillActionNotice = 'Error lanzando Forja: ${asyncErrorText(e)}';
      });
    }
  }

  Future<void> _dismissCandidate(String id) async {
    final DesktopApi? api = widget.api;
    if (api == null || _skillActionBusyId != null) return;
    setState(() {
      _skillActionBusyId = id;
      _skillActionNotice = null;
    });
    try {
      final Map<String, Object?> res = await api.dismissSkillCandidate(id);
      if (!mounted) return;
      if (res.containsKey('skillsAudit')) {
        _loadGen++;
        setState(() {
          _data = res;
          _skillActionBusyId = null;
          _skillActionNotice = 'Candidata $id archivada.';
        });
      } else {
        setState(() => _skillActionBusyId = null);
        await _load();
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _skillActionBusyId = null;
        _skillActionNotice = 'Error descartando: ${asyncErrorText(e)}';
      });
    }
  }

  Widget _buildCard6SkillsAudit(DesktopPalette pal, Map<String, Object?> sa) {
    final Map<String, Object?> totals = asMap(sa['totals']) ?? const <String, Object?>{};
    final String verdict = readString(sa, 'verdict', 'N/A');
    final bool isOk = verdict == 'VERDE';
    final bool isWarn = verdict == 'AMARILLO';
    final List<Map<String, Object?>> collisions = readMapList(sa, 'topCollisions');
    final List<Map<String, Object?>> syncIssues = readMapList(sa, 'syncIssues');
    final List<Map<String, Object?>> specIssues = readMapList(sa, 'specIssues');
    final List<Map<String, Object?>> demotions = readMapList(sa, 'demotionCandidates');
    final List<Map<String, Object?>> pending = readMapList(sa, 'pendingCandidates');

    return _cardShell(
      pal,
      key: const ValueKey<String>('health-card-skills-audit'),
      title: 'Auditor de Skills',
      subtitle: 'Presupuesto de header, colisiones TF-IDF, sincronía agy/claude/codex, uso 60d y candidatas',
      trailing: _badge(pal, verdict, ok: isOk, warn: isWarn),
      children: <Widget>[
        if (sa.isEmpty)
          Text(
            'Sin snapshot aún. Ejecuta el doctor o `comandos skills-audit --write`.',
            style: TextStyle(fontSize: 11, color: pal.faint),
          )
        else ...<Widget>[
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              _kpiBox(pal, 'Canónicas', '${readInt(totals, 'canonical')}'),
              _kpiBox(
                pal,
                'Header / 16k',
                '${readInt(totals, 'maxProviderHeaderChars')}/${readInt(totals, 'budgetChars', 16000)} (${readDouble(totals, 'budgetPct').toStringAsFixed(0)}%)',
              ),
              _kpiBox(
                pal,
                'Colisiones',
                '${readInt(totals, 'highCollisions')} hi / ${readInt(totals, 'collisions')}',
              ),
              _kpiBox(
                pal,
                'Rotos / Sync',
                '${readInt(totals, 'brokenSymlinks')} / ${readInt(totals, 'syncWarns')}',
              ),
              _kpiBox(pal, 'A manual', '${readInt(totals, 'demotionCandidates')}'),
              _kpiBox(pal, 'Propuestas', '${readInt(totals, 'pendingCandidates')}'),
            ],
          ),
          if (_skillActionNotice != null) ...<Widget>[
            const SizedBox(height: 8),
            Text(_skillActionNotice!, style: TextStyle(fontSize: 11, color: pal.done)),
          ],
          if (pending.isNotEmpty) ...<Widget>[
            const SizedBox(height: 10),
            Text('Propuestas de nuevas skills', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
            const SizedBox(height: 4),
            for (final Map<String, Object?> c in pending.take(6))
              Builder(builder: (BuildContext _) {
                final String cid = readString(c, 'id');
                final bool busy = _skillActionBusyId != null;
                return Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        '• $cid — ${readString(c, 'summary')}',
                        style: TextStyle(fontSize: 11, color: pal.text),
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: <Widget>[
                          BusyButton(
                            key: ValueKey<String>('health-skill-forge-$cid'),
                            dense: true,
                            enabled: !busy && cid.isNotEmpty,
                            onPressed: () => _forgeCandidate(cid),
                            icon: Icons.auto_awesome_rounded,
                            label: 'Forjar',
                          ),
                          BusyButton(
                            key: ValueKey<String>('health-skill-dismiss-$cid'),
                            dense: true,
                            enabled: !busy && cid.isNotEmpty,
                            onPressed: () => _dismissCandidate(cid),
                            icon: Icons.archive_outlined,
                            label: 'Archivar',
                          ),
                        ],
                      ),
                    ],
                  ),
                );
              }),
          ],
          if (asMap(sa['radar']) != null) ...<Widget>[
            const SizedBox(height: 10),
            Builder(builder: (BuildContext _) {
              final Map<String, Object?> radar = asMap(sa['radar'])!;
              final String rStatus = readString(radar, 'status', 'unknown');
              final String rChecked = _shortTs(readString(radar, 'checkedAt'));
              final String rProp = readString(radar, 'proposal');
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      Text(
                        'Radar Best Practices ($rChecked)',
                        style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim),
                      ),
                      _badge(
                        pal,
                        rStatus,
                        ok: rStatus == 'up_to_date' || rStatus == 'baseline',
                        warn: rStatus == 'update_available',
                      ),
                    ],
                  ),
                  if (rProp.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 4),
                    Text(rProp, style: TextStyle(fontSize: 11, color: pal.text)),
                  ],
                ],
              );
            }),
          ],
          if (collisions.isNotEmpty) ...<Widget>[
            const SizedBox(height: 10),
            Text('Colisiones de trigger (TF-IDF)', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
            const SizedBox(height: 4),
            for (final Map<String, Object?> col in collisions.take(6))
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        '${readString(col, 'a')} ↔ ${readString(col, 'b')}',
                        style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.text),
                      ),
                    ),
                    _badge(
                      pal,
                      readDouble(col, 'score').toStringAsFixed(2),
                      ok: false,
                      warn: readString(col, 'severity') != 'high',
                    ),
                  ],
                ),
              ),
          ],
          if (syncIssues.isNotEmpty || specIssues.isNotEmpty) ...<Widget>[
            const SizedBox(height: 10),
            Text('Hallazgos de spec y sincronía', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
            const SizedBox(height: 4),
            for (final Map<String, Object?> iss in syncIssues.take(5))
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Text(
                  '• [${readString(iss, 'provider')}] ${readString(iss, 'skill')}: ${readString(iss, 'detail')}',
                  style: TextStyle(fontSize: 11, color: pal.text),
                ),
              ),
            for (final Map<String, Object?> iss in specIssues.take(5))
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Text(
                  '• ${readString(iss, 'skill')}: ${readString(iss, 'detail')}',
                  style: TextStyle(fontSize: 11, color: pal.text),
                ),
              ),
          ],
          if (demotions.isNotEmpty) ...<Widget>[
            const SizedBox(height: 10),
            Text('Candidatas a manual / por proyecto (uso 60d = 0)', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
            const SizedBox(height: 4),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: <Widget>[
                for (final Map<String, Object?> d in demotions.take(10))
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: pal.panel,
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(color: pal.line),
                    ),
                    child: Text(
                      '${readString(d, 'skill')} (${readInt(d, 'headerChars')}c)',
                      style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim),
                    ),
                  ),
              ],
            ),
          ],
        ],
      ],
    );
  }
}
