import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/models/json_read.dart';
import '../../../ui/palettes.dart';
import '../../../ui/theme.dart';
import '../../../ui/widgets/async_view.dart';
import '../../../ui/widgets/busy_button.dart';
import '../../../ui/widgets/skeletons.dart';
import '../desktop_api.dart';
import 'settings_health_tab.dart';

/// Dedicated `Skills · Forja` tab inside Desktop Settings (`Ctrl+,`).
///
/// Surfaces full detail of:
/// 1. Pending skill candidates with repo, evidence, and 1-click Forge / Dismiss.
/// 2. Fleet health & per-provider header budget (`agy`, `claude`, `codex`).
/// 3. TF-IDF trigger collisions (sibling hijacking) with shared terms.
/// 4. Demotion candidates (manual / project-local) from 60d usage.
/// 5. Spec & sync findings + Upstream Best-Practices Radar.
class SettingsSkillsTab extends StatefulWidget {
  const SettingsSkillsTab({super.key, required this.api});

  final DesktopApi? api;

  @override
  State<SettingsSkillsTab> createState() => _SettingsSkillsTabState();
}

class _SettingsSkillsTabState extends State<SettingsSkillsTab> {
  Map<String, Object?>? _sa;
  bool _loading = true;
  bool _refreshing = false;
  String? _error;
  String? _busyId;
  ({String text, bool ok})? _notice;
  int _loadGen = 0;
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';

  @override
  void initState() {
    super.initState();
    _searchCtrl.addListener(() {
      final String q = _searchCtrl.text.trim().toLowerCase();
      if (q != _query) setState(() => _query = q);
    });
    unawaited(_load());
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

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
      if (_sa == null) _error = null;
    });
    try {
      final Map<String, Object?> data = await SettingsHealthTab.fetchSharedHealth(api, force: _sa != null);
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _sa = asMap(data['skillsAudit']) ?? const <String, Object?>{};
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

  Future<void> _refreshAudit() async {
    final DesktopApi? api = widget.api;
    if (_refreshing || api == null) return;
    setState(() {
      _refreshing = true;
      _notice = null;
    });
    try {
      final Map<String, Object?> data = await api.runSystemHealthDoctor();
      if (!mounted) return;
      _loadGen++;
      setState(() {
        _sa = asMap(data['skillsAudit']) ?? const <String, Object?>{};
        _error = null;
        _loading = false;
        _refreshing = false;
        _notice = (text: 'Auditoría de skills actualizada (0 tokens LLM).', ok: true);
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _refreshing = false;
        _notice = (text: 'No se pudo refrescar: ${asyncErrorText(e)}', ok: false);
      });
    }
  }

  Future<void> _forge(String id) async {
    final DesktopApi? api = widget.api;
    if (api == null || _busyId != null) return;
    setState(() {
      _busyId = id;
      _notice = null;
    });
    try {
      final Map<String, Object?> res = await api.forgeSkillCandidate(id);
      if (!mounted) return;
      final String sess = readString(res, 'session');
      final String model = readString(res, 'model', readString(res, 'agent'));
      setState(() {
        _busyId = null;
        _notice = (text: 'Forja lanzada ($model) en pestaña $sess.', ok: true);
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busyId = null;
        _notice = (text: 'Error al lanzar Forja: ${asyncErrorText(e)}', ok: false);
      });
    }
  }

  Future<void> _archive(String id) async {
    final DesktopApi? api = widget.api;
    if (api == null || _busyId != null) return;
    setState(() {
      _busyId = id;
      _notice = null;
    });
    try {
      final Map<String, Object?> res = await api.dismissSkillCandidate(id);
      if (!mounted) return;
      if (res.containsKey('skillsAudit')) {
        _loadGen++;
        setState(() {
          _sa = asMap(res['skillsAudit']) ?? const <String, Object?>{};
          _busyId = null;
          _notice = (text: 'Candidata $id archivada (puedes restaurarla desde Archivadas).', ok: true);
        });
      } else {
        setState(() => _busyId = null);
        await _load();
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busyId = null;
        _notice = (text: 'Error al archivar: ${asyncErrorText(e)}', ok: false);
      });
    }
  }

  Future<void> _restore(String id) async {
    final DesktopApi? api = widget.api;
    if (api == null || _busyId != null) return;
    setState(() {
      _busyId = id;
      _notice = null;
    });
    try {
      final Map<String, Object?> res = await api.restoreSkillCandidate(id);
      if (!mounted) return;
      if (res.containsKey('skillsAudit')) {
        _loadGen++;
        setState(() {
          _sa = asMap(res['skillsAudit']) ?? const <String, Object?>{};
          _busyId = null;
          _notice = (text: 'Candidata $id restaurada a propuestas pendientes.', ok: true);
        });
      } else {
        setState(() => _busyId = null);
        await _load();
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busyId = null;
        _notice = (text: 'Error al restaurar: ${asyncErrorText(e)}', ok: false);
      });
    }
  }

  String _shortTs(String iso) {
    if (iso.isEmpty) return '';
    return iso.replaceFirst('T', ' ').substring(0, iso.length >= 16 ? 16 : iso.length);
  }

  List<String> _strList(Object? raw) {
    if (raw is! List<Object?>) return const <String>[];
    return <String>[
      for (final Object? x in raw)
        if (x != null && x.toString().isNotEmpty) x.toString(),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    if (_sa == null) {
      if (_loading) {
        return ListView(
          key: const ValueKey<String>('settings-skills-skeleton'),
          children: const <Widget>[
            SkeletonBox(height: 140),
            SizedBox(height: 12),
            SkeletonBox(height: 160),
            SizedBox(height: 12),
            SkeletonBox(height: 140),
          ],
        );
      }
      return AsyncErrorView(
        key: const ValueKey<String>('settings-skills-error'),
        title: 'No se pudo cargar el Auditor de Skills',
        message: _error ?? 'Error desconocido.',
        onRetry: () => unawaited(_load()),
        padding: EdgeInsets.zero,
      );
    }

    final Map<String, Object?> sa = _sa ?? const <String, Object?>{};
    final Map<String, Object?> totals = asMap(sa['totals']) ?? const <String, Object?>{};
    final List<Map<String, Object?>> rawPending = readMapList(sa, 'pendingCandidates');
    final List<Map<String, Object?>> rawArchived = readMapList(sa, 'archivedCandidates');
    final List<Map<String, Object?>> providers = readMapList(sa, 'providers');
    final List<Map<String, Object?>> rawCollisions = readMapList(sa, 'topCollisions');
    final List<Map<String, Object?>> rawDemotions = readMapList(sa, 'demotionCandidates');
    final List<Map<String, Object?>> specIssues = readMapList(sa, 'specIssues');
    final List<Map<String, Object?>> syncIssues = readMapList(sa, 'syncIssues');
    final Map<String, Object?>? radar = asMap(sa['radar']);
    final String verdict = readString(sa, 'verdict', 'N/A');

    bool matches(Map<String, Object?> m, List<String> fields) {
      if (_query.isEmpty) return true;
      for (final String f in fields) {
        if (readString(m, f).toLowerCase().contains(_query)) return true;
      }
      return false;
    }

    final List<Map<String, Object?>> pending =
        rawPending.where((Map<String, Object?> m) => matches(m, const <String>['id', 'summary', 'repo'])).toList();
    final List<Map<String, Object?>> archived =
        rawArchived.where((Map<String, Object?> m) => matches(m, const <String>['id', 'summary', 'reason'])).toList();
    final List<Map<String, Object?>> collisions =
        rawCollisions.where((Map<String, Object?> m) => matches(m, const <String>['a', 'b'])).toList();
    final List<Map<String, Object?>> demotions =
        rawDemotions.where((Map<String, Object?> m) => matches(m, const <String>['skill'])).toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: TextField(
            key: const ValueKey<String>('skills-search-input'),
            controller: _searchCtrl,
            textInputAction: TextInputAction.search,
            style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.text),
            decoration: InputDecoration(
              hintText: 'Filtrar skills, propuestas o colisiones…',
              hintStyle: TextStyle(fontSize: 11.5, color: pal.faint),
              prefixIcon: Icon(Icons.search_rounded, size: 16, color: pal.dim),
              suffixIcon: _query.isEmpty
                  ? null
                  : IconButton(
                      tooltip: 'Limpiar filtro',
                      icon: Icon(Icons.close_rounded, size: 15, color: pal.dim),
                      onPressed: _searchCtrl.clear,
                    ),
              isDense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              filled: true,
              fillColor: pal.panel2,
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide(color: pal.line)),
              enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide(color: pal.line)),
            ),
          ),
        ),
        if (_error != null)
          AsyncErrorStrip(
            message: 'Error al refrescar: $_error',
            onRetry: _loading ? null : () => unawaited(_load()),
            margin: const EdgeInsets.only(bottom: 10),
          ),
        if (_notice != null)
          Semantics(
            liveRegion: true,
            child: Container(
              margin: const EdgeInsets.only(bottom: 10),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: (_notice!.ok ? pal.done : pal.err).withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: (_notice!.ok ? pal.done : pal.err).withValues(alpha: 0.4)),
              ),
              child: Text(
                _notice!.text,
                style: TextStyle(fontSize: 12, color: _notice!.ok ? pal.done : pal.err),
              ),
            ),
          ),
        Expanded(
          child: Stack(
            children: <Widget>[
              Scrollbar(
                child: ListView(
                  key: const ValueKey<String>('settings-tab-skills'),
                  keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                  children: <Widget>[
                    _buildProposalsCard(pal, pending, verdict),
                    if (archived.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 12),
                      _buildArchivedCard(pal, archived),
                    ],
                    const SizedBox(height: 12),
                    _buildFleetCard(pal, totals, providers, verdict),
                    const SizedBox(height: 12),
                    _buildCollisionsCard(pal, collisions),
                    const SizedBox(height: 12),
                    _buildDemotionsCard(pal, demotions, readInt(totals, 'claudeSessionsScanned')),
                    const SizedBox(height: 12),
                    _buildSpecSyncRadarCard(pal, specIssues, syncIssues, radar),
                  ],
                ),
              ),
              if (_loading) const Positioned(left: 0, right: 0, top: 0, child: SkeletonProgressLine()),
            ],
          ),
        ),
      ],
    );
  }

  Widget _card(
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
                    Text(
                      title,
                      style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, fontWeight: FontWeight.w700, color: pal.text),
                    ),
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

  Widget _kpi(DesktopPalette pal, String label, String value) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: pal.panel,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: pal.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(label, style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
          const SizedBox(height: 2),
          Text(value, style: TextStyle(fontFamily: Orbita.mono, fontSize: 12, fontWeight: FontWeight.w700, color: pal.text)),
        ],
      ),
    );
  }

  Widget _buildProposalsCard(
    DesktopPalette pal,
    List<Map<String, Object?>> pending,
    String verdict,
  ) {
    return _card(
      pal,
      key: const ValueKey<String>('skills-tab-proposals'),
      title: 'Propuestas de nuevas skills (${pending.length})',
      subtitle: 'Detectadas en caliente por tus agentes o por el minero nocturno. Al aprobar, Forja lanza tu IA más capaz con evals 2026.',
      trailing: Wrap(
        spacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          _badge(pal, verdict, ok: verdict == 'VERDE', warn: verdict == 'AMARILLO'),
          BusyButton(
            key: const ValueKey<String>('skills-tab-refresh-btn'),
            dense: true,
            enabled: !_refreshing,
            onPressed: _refreshAudit,
            icon: Icons.refresh_rounded,
            label: 'Auditar ahora (0 tok)',
          ),
        ],
      ),
      children: <Widget>[
        if (pending.isEmpty)
          Text(
            'Sin propuestas pendientes. Cualquier sesión puede registrar una con `comandos skill-candidate add "<resumen>"` y el minero nocturno corre diario a las 03:30.',
            style: TextStyle(fontSize: 11, color: pal.faint),
          )
        else
          for (final Map<String, Object?> c in pending)
            Builder(builder: (BuildContext _) {
              final String id = readString(c, 'id');
              final String summary = readString(c, 'summary');
              final String repo = readString(c, 'repo');
              final String evidence = readString(c, 'evidence');
              final String created = _shortTs(readString(c, 'createdAt'));
              final String source = readString(c, 'source', 'explicit');
              final bool busy = _busyId != null;
              return Container(
                key: ValueKey<String>('skills-proposal-$id'),
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: pal.panel,
                  borderRadius: BorderRadius.circular(9),
                  border: Border.all(color: pal.line),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        Text(id, style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w700, color: pal.text)),
                        _badge(pal, source, ok: source == 'explicit', warn: source != 'explicit'),
                        if (created.isNotEmpty)
                          Text(created, style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(summary, style: TextStyle(fontSize: 12, height: 1.35, color: pal.text)),
                    if (repo.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 6),
                      Text('Repo: $repo', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
                    ],
                    if (evidence.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 3),
                      Text('Evidencia: $evidence', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
                    ],
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: <Widget>[
                        BusyButton(
                          key: ValueKey<String>('skills-tab-forge-$id'),
                          dense: true,
                          enabled: !busy && id.isNotEmpty,
                          onPressed: () => _forge(id),
                          icon: Icons.auto_awesome_rounded,
                          label: 'Forjar con IA más capaz',
                        ),
                        BusyButton(
                          key: ValueKey<String>('skills-tab-archive-$id'),
                          dense: true,
                          enabled: !busy && id.isNotEmpty,
                          onPressed: () => _archive(id),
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
    );
  }

  Widget _buildArchivedCard(DesktopPalette pal, List<Map<String, Object?>> archived) {
    final bool busy = _busyId != null;
    return _card(
      pal,
      key: const ValueKey<String>('skills-tab-archived'),
      title: 'Archivadas (${archived.length})',
      subtitle: 'No vuelven a salir en popups ni en el minero, pero puedes restaurarlas cuando quieras.',
      children: <Widget>[
        for (final Map<String, Object?> c in archived)
          Builder(builder: (BuildContext _) {
            final String id = readString(c, 'id');
            final String summary = readString(c, 'summary');
            final String archivedAt = _shortTs(readString(c, 'archivedAt'));
            final String reason = readString(c, 'reason');
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          '$id${archivedAt.isNotEmpty ? ' · $archivedAt' : ''}${reason.isNotEmpty ? ' ($reason)' : ''}',
                          style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          summary,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11, color: pal.text),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  BusyButton(
                    key: ValueKey<String>('skills-tab-restore-$id'),
                    dense: true,
                    enabled: !busy && id.isNotEmpty,
                    onPressed: () => _restore(id),
                    icon: Icons.unarchive_outlined,
                    label: 'Restaurar',
                  ),
                ],
              ),
            );
          }),
      ],
    );
  }

  Widget _buildFleetCard(
    DesktopPalette pal,
    Map<String, Object?> totals,
    List<Map<String, Object?>> providers,
    String verdict,
  ) {
    return _card(
      pal,
      key: const ValueKey<String>('skills-tab-fleet'),
      title: 'Flota y presupuesto de header por agente',
      subtitle: 'Tope recomendado: 16,000 caracteres de nombre + descripción en Turno 1 para evitar degradación de contexto.',
      trailing: _badge(
        pal,
        '${readDouble(totals, 'budgetPct').toStringAsFixed(0)}% del tope',
        ok: readDouble(totals, 'budgetPct') <= 100,
        warn: readDouble(totals, 'budgetPct') > 90 && readDouble(totals, 'budgetPct') <= 100,
      ),
      children: <Widget>[
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            _kpi(pal, 'Canónicas', '${readInt(totals, 'canonical')}'),
            _kpi(
              pal,
              'Header máx',
              '${readInt(totals, 'maxProviderHeaderChars')} / ${readInt(totals, 'budgetChars', 16000)}',
            ),
            _kpi(pal, 'Tokens Turno 1', '~${readInt(totals, 'canonicalEstTokens')}'),
            _kpi(pal, 'Colisiones altas', '${readInt(totals, 'highCollisions')} / ${readInt(totals, 'collisions')}'),
            _kpi(pal, 'Rotos / Sync', '${readInt(totals, 'brokenSymlinks')} / ${readInt(totals, 'syncWarns')}'),
            _kpi(pal, '0 usos (60d)', '${readInt(totals, 'zeroUse60d')}'),
          ],
        ),
        if (providers.isNotEmpty) ...<Widget>[
          const SizedBox(height: 12),
          for (final Map<String, Object?> p in providers)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: LayoutBuilder(
                builder: (BuildContext ctx, BoxConstraints box) {
                  final double scale = MediaQuery.textScalerOf(ctx).scale(1.0);
                  final String prov = readString(p, 'provider');
                  final String dirLine = '${readString(p, 'dir')} · ${readInt(p, 'ambient')} ambiente / ${readInt(p, 'total')} total';
                  if (box.maxWidth < 460 || scale > 1.35) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Row(
                          children: <Widget>[
                            Expanded(
                              child: Text(
                                prov,
                                style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w700, color: pal.text),
                              ),
                            ),
                            Text(
                              '${readInt(p, 'headerChars')}c',
                              style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim),
                            ),
                          ],
                        ),
                        Text(
                          dirLine,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim),
                        ),
                      ],
                    );
                  }
                  return Row(
                    children: <Widget>[
                      SizedBox(
                        width: 72,
                        child: Text(
                          prov,
                          style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w700, color: pal.text),
                        ),
                      ),
                      Expanded(
                        child: Text(
                          dirLine,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim),
                        ),
                      ),
                      Text(
                    '${readInt(p, 'headerChars')}c (~${readInt(p, 'estTokens')} tok)',
                    style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.text),
                  ),
                  const SizedBox(width: 8),
                  _badge(
                    pal,
                    p['overBudget'] == true ? 'EXCEDIDO' : 'OK',
                    ok: p['overBudget'] != true && readInt(p, 'broken') == 0,
                  ),
                ],
              );
                },
              ),
            ),
        ],
      ],
    );
  }

  Widget _buildCollisionsCard(DesktopPalette pal, List<Map<String, Object?>> collisions) {
    return _card(
      pal,
      key: const ValueKey<String>('skills-tab-collisions'),
      title: 'Colisiones de trigger (TF-IDF · Sibling Hijacking)',
      subtitle: 'Pares de skills cuyas descripciones compiten entre sí (>= 0.50 alto riesgo de disparo equivocado).',
      trailing: _badge(
        pal,
        '${collisions.length} pares',
        ok: collisions.isEmpty,
        warn: collisions.every((Map<String, Object?> c) => readString(c, 'severity') != 'high'),
      ),
      children: <Widget>[
        if (collisions.isEmpty)
          Text('Sin colisiones léxicas relevantes entre tus skills.', style: TextStyle(fontSize: 11, color: pal.faint))
        else
          for (final Map<String, Object?> col in collisions)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          '${readString(col, 'a')}  ↔  ${readString(col, 'b')}',
                          style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w600, color: pal.text),
                        ),
                        if (_strList(col['sharedTerms']).isNotEmpty)
                          Text(
                            'Términos compartidos: ${_strList(col['sharedTerms']).join(', ')}',
                            style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim),
                          ),
                      ],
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
    );
  }

  Widget _buildDemotionsCard(
    DesktopPalette pal,
    List<Map<String, Object?>> demotions,
    int sessionsScanned,
  ) {
    return _card(
      pal,
      key: const ValueKey<String>('skills-tab-demotions'),
      title: 'Candidatas a manual / por proyecto (${demotions.length})',
      subtitle: 'Escaneadas $sessionsScanned sesiones de Claude (últimos 60 días). Bajarlas a manual o a su repo libera presupuesto Turno 1.',
      children: <Widget>[
        if (demotions.isEmpty)
          Text('Sin candidatas a degradar.', style: TextStyle(fontSize: 11, color: pal.faint))
        else
          for (final Map<String, Object?> d in demotions)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: LayoutBuilder(
                builder: (BuildContext ctx, BoxConstraints box) {
                  final double scale = MediaQuery.textScalerOf(ctx).scale(1.0);
                  final String sk = readString(d, 'skill');
                  final String why = _strList(d['reasons']).join(' · ');
                  final String uses = '${readInt(d, 'uses60d')} usos';
                  final String chars = '${readInt(d, 'headerChars')}c';
                  if (box.maxWidth < 480 || scale > 1.35) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Row(
                          children: <Widget>[
                            Expanded(child: Text(sk, style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w600, color: pal.text))),
                            const SizedBox(width: 8),
                            Text('$uses · $chars', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim, fontFeatures: const <FontFeature>[FontFeature.tabularFigures()])),
                          ],
                        ),
                        if (why.isNotEmpty)
                          Text(why, style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
                      ],
                    );
                  }
                  return Row(
                    children: <Widget>[
                      Expanded(
                        flex: 3,
                        child: Text(sk, style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.text)),
                      ),
                      Expanded(
                        flex: 4,
                        child: Text(why, style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
                      ),
                      SizedBox(
                        width: 64,
                        child: Text(
                          uses,
                          textAlign: TextAlign.right,
                          style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim, fontFeatures: const <FontFeature>[FontFeature.tabularFigures()]),
                        ),
                      ),
                      SizedBox(
                        width: 56,
                        child: Text(
                          chars,
                          textAlign: TextAlign.right,
                          style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.text, fontFeatures: const <FontFeature>[FontFeature.tabularFigures()]),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
      ],
    );
  }

  Widget _buildSpecSyncRadarCard(
    DesktopPalette pal,
    List<Map<String, Object?>> specIssues,
    List<Map<String, Object?>> syncIssues,
    Map<String, Object?>? radar,
  ) {
    final String rStatus = radar == null ? 'sin corrida' : readString(radar, 'status', 'unknown');
    final String rChecked = radar == null ? '' : _shortTs(readString(radar, 'checkedAt'));
    final String rProp = radar == null ? '' : readString(radar, 'proposal');
    final List<Map<String, Object?>> rSources = radar == null ? const <Map<String, Object?>>[] : readMapList(radar, 'sources');

    return _card(
      pal,
      key: const ValueKey<String>('skills-tab-spec-radar'),
      title: 'Spec AAIF, Sincronía y Radar de Best Practices',
      subtitle: 'Validación de frontmatter/longitudes/symlinks + monitoreo quincenal de estándares upstream (solo lectura).',
      trailing: _badge(
        pal,
        'Radar: $rStatus',
        ok: rStatus == 'up_to_date' || rStatus == 'baseline',
        warn: rStatus == 'update_available',
      ),
      children: <Widget>[
        if (rChecked.isNotEmpty)
          Text('Último chequeo del Radar: $rChecked', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
        if (rProp.isNotEmpty) ...<Widget>[
          const SizedBox(height: 4),
          Text(rProp, style: TextStyle(fontSize: 11, color: pal.waiting)),
        ],
        if (rSources.isNotEmpty) ...<Widget>[
          const SizedBox(height: 6),
          for (final Map<String, Object?> s in rSources)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Text(
                '• ${readString(s, 'id')} — ${readString(s, 'url')} (sha ${readString(s, 'sha256').substring(0, readString(s, 'sha256').length >= 10 ? 10 : readString(s, 'sha256').length)})',
                style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim),
              ),
            ),
        ],
        const SizedBox(height: 10),
        Text(
          'Hallazgos de spec (${specIssues.length}) y sincronía (${syncIssues.length})',
          style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim),
        ),
        const SizedBox(height: 4),
        if (specIssues.isEmpty && syncIssues.isEmpty)
          Text('0 problemas de spec ni de sincronía.', style: TextStyle(fontSize: 11, color: pal.done))
        else ...<Widget>[
          for (final Map<String, Object?> iss in syncIssues)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Text(
                '• [${readString(iss, 'severity')}] [${readString(iss, 'provider')}] ${readString(iss, 'skill')}: ${readString(iss, 'detail')}',
                style: TextStyle(fontSize: 11, color: pal.text),
              ),
            ),
          for (final Map<String, Object?> iss in specIssues)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Text(
                '• [${readString(iss, 'severity')}] ${readString(iss, 'skill')}: ${readString(iss, 'detail')}',
                style: TextStyle(fontSize: 11, color: pal.text),
              ),
            ),
        ],
      ],
    );
  }
}
