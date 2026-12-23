import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/models/json_read.dart';
import '../../../ui/palettes.dart';
import '../../../ui/theme.dart';
import '../desktop_api.dart';

/// Settings Tab 5 — Salud · Auditores (`GET /api/system-health`,
/// `POST /api/system-health/run-doctor`).
///
/// Renders ALL 5 full cards matching `crates/comandos-web-view/src/system_health.rs`:
/// 1. Eficiencia Turno 1 & Recursos + button «Correr doctor ahora (0 tok)»
/// 2. Rendimiento · WebKit & Runtime (processes, PSS/RAM, CPU, cache, lag.log)
/// 3. Guards & Handoff v2 (thresholds, cold cache, sleep guard, spill MCP, handoffs)
/// 4. Guarda 1-Clic MCP (protected rules + live pending & recent 1-click decisions)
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
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final DesktopApi? api = widget.api;
    if (api == null) {
      setState(() {
        _loading = false;
        _error = 'Sin conexión al servidor.';
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final Map<String, Object?> data = await api.getSystemHealth();
      if (!mounted) return;
      setState(() {
        _data = data;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = 'Error cargando salud del sistema: $e';
        _loading = false;
      });
    }
  }

  Future<void> _runDoctor() async {
    final DesktopApi? api = widget.api;
    if (api == null || _runningDoctor) return;
    setState(() => _runningDoctor = true);
    try {
      final Map<String, Object?> res = await api.runSystemHealthDoctor();
      if (res.containsKey('doctor') || res.containsKey('guards')) {
        if (mounted) setState(() => _data = res);
      } else {
        await _load();
      }
    } catch (e) {
      if (mounted) setState(() => _error = 'Error ejecutando doctor: $e');
    } finally {
      if (mounted) setState(() => _runningDoctor = false);
    }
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
    if (_loading && _data == null) {
      return Center(
        key: const ValueKey<String>('settings-health-loading'),
        child: Text('Consultando salud del sistema…', style: TextStyle(fontFamily: Orbita.mono, fontSize: 12, color: pal.dim)),
      );
    }
    if (_error != null && _data == null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(_error!, style: TextStyle(color: pal.err, fontSize: 12.5)),
            const SizedBox(height: 8),
            OutlinedButton(onPressed: () => unawaited(_load()), child: const Text('Reintentar')),
          ],
        ),
      );
    }

    final Map<String, Object?> data = _data ?? const <String, Object?>{};
    final Map<String, Object?> doctor = asMap(data['doctor']) ?? const <String, Object?>{};
    final Map<String, Object?> guards = asMap(data['guards']) ?? const <String, Object?>{};
    final Map<String, Object?> hub = asMap(data['hubApproval']) ?? const <String, Object?>{};
    final Map<String, Object?> auditors = asMap(data['auditors']) ?? const <String, Object?>{};

    return ListView(
      key: const ValueKey<String>('settings-tab-health'),
      children: <Widget>[
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Text(_error!, style: TextStyle(color: pal.err, fontSize: 12)),
          ),
        _buildCard1Efficiency(pal, doctor),
        const SizedBox(height: 12),
        _buildCard2Performance(pal, doctor),
        const SizedBox(height: 12),
        _buildCard3Guards(pal, guards),
        const SizedBox(height: 12),
        _buildCard4McpGuard(pal, hub),
        const SizedBox(height: 12),
        _buildCard5Auditors(pal, auditors),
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
          Row(
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(title, style: TextStyle(fontFamily: Orbita.sans, fontSize: 13.5, fontWeight: FontWeight.w700, color: pal.text)),
                    const SizedBox(height: 2),
                    Text(subtitle, style: TextStyle(fontSize: 11.5, color: pal.dim)),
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
      child: Text(text, style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, fontWeight: FontWeight.w700, color: c)),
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
          Text(value, style: TextStyle(fontFamily: Orbita.mono, fontSize: 12.5, fontWeight: FontWeight.w700, color: pal.text)),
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
    final List<Object?> issues = doctor['issues'] is List ? doctor['issues']! as List<Object?> : const <Object?>[];
    final List<Map<String, Object?>> topProcs = readMapList(runtime, 'top_procs');
    final List<Object?> mcpIssues = asMap(doctor['mcps'])?['issues'] is List
        ? asMap(doctor['mcps'])!['issues']! as List<Object?>
        : const <Object?>[];

    return _cardShell(
      pal,
      key: const ValueKey<String>('health-card-efficiency'),
      title: 'Eficiencia Turno 1 & Recursos',
      subtitle: 'Mediana de contexto inicial (24h), peso de skills, SQLite y procesos top',
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          _badge(pal, issues.isEmpty ? 'OK' : '${issues.length} alertas', ok: issues.isEmpty, warn: issues.isNotEmpty),
          const SizedBox(width: 8),
          FilledButton.icon(
            key: const ValueKey<String>('health-run-doctor-btn'),
            onPressed: _runningDoctor ? null : () => unawaited(_runDoctor()),
            icon: const Icon(Icons.medical_services_outlined, size: 14),
            label: Text(_runningDoctor ? 'Corriendo…' : 'Correr doctor ahora (0 tok)', style: const TextStyle(fontSize: 11.5)),
          ),
        ],
      ),
      children: <Widget>[
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            _kpiBox(pal, 'Claude 24h (n=$claudeN)', claudeMed > 0 ? '${_fmtK(claudeMed)} tok' : '—'),
            _kpiBox(pal, 'AGY 24h (n=$agyN)', agyMed > 0 ? '${_fmtK(agyMed)} tok' : '—'),
            _kpiBox(pal, 'Skills cargadas', '$skillsCnt · ~${_fmtK(skillsTok)} tok'),
            _kpiBox(pal, 'SQLite & MCPs', '${sqliteMb.toStringAsFixed(0)} MB · ${mcpIssues.length} alert'),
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
                    style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.dim),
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
              child: Text('• $iss', style: TextStyle(fontSize: 11.5, color: pal.waiting)),
            ),
        ],
      ],
    );
  }

  // Card 2: Rendimiento · WebKit & Runtime
  Widget _buildCard2Performance(DesktopPalette pal, Map<String, Object?> doctor) {
    final Map<String, Object?> perf = asMap(doctor['performance']) ?? const <String, Object?>{};
    final Map<String, Object?> sum = asMap(perf['summary']) ?? const <String, Object?>{};
    final bool perfOk = perf['ok'] != false;
    final List<Object?> perfIssues = perf['issues'] is List ? perf['issues']! as List<Object?> : const <Object?>[];
    final int webN = readInt(sum, 'webkit_web_count');
    final int netN = readInt(sum, 'webkit_net_count');
    final double pssMb = readDouble(sum, 'webkit_total_pss_mb');
    final double maxRss = readDouble(sum, 'webkit_max_rss_mb');
    final double webCpu = readDouble(sum, 'webkit_cpu');
    final double appCpu = readDouble(sum, 'cc_app_cpu');
    final double dashCpu = readDouble(sum, 'dash_cpu');
    final double cacheMb = readDouble(sum, 'cache_total_mb');
    final double lagMb = readDouble(sum, 'lag_log_mb');

    return _cardShell(
      pal,
      key: const ValueKey<String>('health-card-performance'),
      title: 'Rendimiento · WebKit & Runtime',
      subtitle: 'Procesos activos, memoria PSS/RSS, CPU en reposo, caché WebKit y lag.log',
      trailing: _badge(pal, perfOk ? 'OK' : '${perfIssues.length} alertas', ok: perfOk, warn: !perfOk),
      children: <Widget>[
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            _kpiBox(pal, 'Procesos WebKit', '$webN web · $netN net'),
            _kpiBox(pal, 'RAM PSS / Max RSS', '${pssMb.toStringAsFixed(0)} MB · ${maxRss.toStringAsFixed(0)} MB'),
            _kpiBox(pal, 'CPU Web / App / Dash', '${webCpu.toStringAsFixed(1)}% / ${appCpu.toStringAsFixed(1)}% / ${dashCpu.toStringAsFixed(1)}%'),
            _kpiBox(pal, 'Caché & lag.log', '${cacheMb.toStringAsFixed(0)} MB · lag ${lagMb.toStringAsFixed(1)} MB'),
          ],
        ),
        if (perfIssues.isNotEmpty) ...<Widget>[
          const SizedBox(height: 8),
          for (final Object? iss in perfIssues.take(6))
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Text('• $iss', style: TextStyle(fontSize: 11.5, color: pal.waiting)),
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
          Text('Handoffs recientes', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.dim)),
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
    final Map<String, Object?> live = asMap(hub['live']) ?? const <String, Object?>{};
    final List<Map<String, Object?>> pending = readMapList(live, 'pending');
    final List<Map<String, Object?>> history = readMapList(live, 'history');
    final List<Map<String, Object?>> decisions = <Map<String, Object?>>[...pending, ...history];

    return _cardShell(
      pal,
      key: const ValueKey<String>('health-card-mcp-guard'),
      title: 'Guarda 1-Clic MCP',
      subtitle: 'Servidores protegidos e historial de aprobaciones/rechazos 1-clic',
      trailing: _badge(pal, '${rules.length} reglas', ok: true),
      children: <Widget>[
        if (rules.isNotEmpty)
          for (final Map<String, Object?> r in rules.take(8))
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2.5),
              child: Row(
                children: <Widget>[
                  SizedBox(
                    width: 120,
                    child: Text(readString(r, 'scope'), style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: pal.text)),
                  ),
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
          Text('Sin reglas protegidas configuradas.', style: TextStyle(fontSize: 11.5, color: pal.faint)),
        const SizedBox(height: 8),
        Text('Decisiones 1-Clic recientes', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.dim)),
        const SizedBox(height: 4),
        if (decisions.isEmpty)
          Text('Sin solicitudes 1-clic pendientes o recientes en esta sesión.', style: TextStyle(fontSize: 11.5, color: pal.faint))
        else
          for (final Map<String, Object?> item in decisions.take(8))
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
    final List<Map<String, Object?>> timers = readMapList(auditors, 'timers');
    final List<Map<String, Object?>> history = readMapList(auditors, 'history');

    return _cardShell(
      pal,
      key: const ValueKey<String>('health-card-auditors'),
      title: 'Auditores Dual-IA & Timers',
      subtitle: 'Timers systemd activos, tasa de salud 7d/30d, gasto en tokens y veredictos',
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
          Text('Timers systemd', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.dim)),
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
                    child: Text(readString(t, 'next'), textAlign: TextAlign.right, style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.dim)),
                  ),
                ],
              ),
            ),
        ],
        const SizedBox(height: 10),
        Text('Historial de revisiones', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.dim)),
        const SizedBox(height: 4),
        if (history.isEmpty)
          Text('Aún no hay corridas registradas.', style: TextStyle(fontSize: 11.5, color: pal.faint))
        else
          for (final Map<String, Object?> row in history.take(12))
            Builder(builder: (BuildContext _) {
              final bool ok = row['ok'] == true;
              final String verdict = readString(row, 'verdict', ok ? 'VERDE' : 'ROJO');
              final int toks = readInt(row, 'tokens_in') + readInt(row, 'tokens_out');
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: Row(
                  children: <Widget>[
                    SizedBox(
                      width: 120,
                      child: Text(_shortTs(readString(row, 'ts')), style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.dim)),
                    ),
                    Expanded(
                      child: Text(
                        readString(row, 'kind', readString(row, 'models', readString(row, 'summary'))),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, color: pal.text),
                      ),
                    ),
                    SizedBox(
                      width: 68,
                      child: Text(_fmtK(toks), textAlign: TextAlign.right, style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.dim)),
                    ),
                    const SizedBox(width: 8),
                    _badge(pal, verdict, ok: ok || verdict == 'VERDE'),
                  ],
                ),
              );
            }),
      ],
    );
  }
}
