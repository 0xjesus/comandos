import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/models/json_read.dart';
import '../../../core/models/usage_limits.dart';
import '../../../ui/palettes.dart';
import '../../../ui/theme.dart';
import '../../../ui/widgets/async_view.dart';
import '../../../ui/widgets/busy_button.dart';
import '../../../ui/widgets/skeletons.dart';
import '../../usage/segmented_quota_bar.dart';
import '../../usage/usage_logos.dart';
import '../desktop_api.dart';

/// Settings Tab 1 — Consumos (`GET /usage/board`).
///
/// Renders:
/// - Insight cards (strictly ZERO `$USD` totals — only tokens / % / hours)
/// - Recommendation box «Dónde hay cupo» with unified severity thresholds
/// - 48h hourly rhythm strip (parsed from `[epochSec, count]` tuples or flat arrays)
/// - Virtualized expandable project → session table with search, tooltips,
///   account legend, and CustomPaint sparklines
/// - Account quota curves (weekly + 30d monthly + honest metered cards)
class SettingsUsageTab extends StatefulWidget {
  const SettingsUsageTab({super.key, required this.api, this.lang = 'es'});

  final DesktopApi? api;
  final String lang;

  /// Extracts a 48-bucket hourly token/activity series from either top-level
  /// `board['byHour']` or per-row `rows[*].byHour` (`[timestampSec, value]`
  /// tuples or flat numeric arrays). Exposed for unit tests.
  @visibleForTesting
  static List<double> extractByHour(
    Map<String, Object?> board,
    List<Map<String, Object?>> projects, {
    int? nowEpochSec,
  }) {
    final int refNow = nowEpochSec ??
        readInt(
          board,
          'now',
          readInt(board, 'generatedAt', DateTime.now().millisecondsSinceEpoch ~/ 1000),
        );
    final int latestHour = (refNow ~/ 3600) * 3600;
    final int oldestHour = latestHour - 47 * 3600;

    List<double>? parseSeries(Object? raw) {
      if (raw is! List || raw.isEmpty) return null;
      final List<double> buckets = List<double>.filled(48, 0);
      bool any = false;
      bool sawTuple = false;
      for (int i = 0; i < raw.length; i++) {
        final Object? item = raw[i];
        if (item is List && item.length >= 2 && item[0] is num && item[1] is num) {
          sawTuple = true;
          final int ts = (item[0]! as num).round();
          final double val = (item[1]! as num).toDouble();
          if (val <= 0) continue;
          final int hourTs = (ts ~/ 3600) * 3600;
          final int idx = (hourTs - oldestHour) ~/ 3600;
          if (idx >= 0 && idx < 48) {
            buckets[idx] += val;
            any = true;
          }
        }
      }
      if (sawTuple) return any ? buckets : null;
      final List<double> flat = <double>[
        for (final Object? v in raw)
          if (v is num) math.max(0.0, v.toDouble()) else 0.0,
      ];
      return flat.any((double v) => v > 0) ? flat : null;
    }

    final List<double>? direct = parseSeries(board['byHour']);
    if (direct != null) return direct;

    final List<double> sum = List<double>.filled(48, 0);
    bool any = false;
    for (final Map<String, Object?> p in projects) {
      for (final Map<String, Object?> r in readMapList(p, 'rows')) {
        final Object? raw = r['byHour'];
        if (raw is! List || raw.isEmpty) continue;
        bool rowHasTuples = false;
        for (final Object? item in raw) {
          if (item is List && item.length >= 2 && item[0] is num && item[1] is num) {
            rowHasTuples = true;
            final int ts = (item[0]! as num).round();
            final double val = (item[1]! as num).toDouble();
            if (val <= 0) continue;
            final int hourTs = (ts ~/ 3600) * 3600;
            final int idx = (hourTs - oldestHour) ~/ 3600;
            if (idx >= 0 && idx < 48) {
              sum[idx] += val;
              any = true;
            }
          }
        }
        if (!rowHasTuples) {
          for (int i = 0; i < raw.length && i < 48; i++) {
            final Object? v = raw[i];
            if (v is num && v > 0) {
              sum[i] += v.toDouble();
              any = true;
            }
          }
        }
      }
    }
    return any ? sum : const <double>[];
  }

  @override
  State<SettingsUsageTab> createState() => _SettingsUsageTabState();
}

class _ParsedAccountCurve {
  const _ParsedAccountCurve({
    required this.raw,
    required this.id,
    required this.label,
    required this.periodLabel,
    required this.hasQuota,
    required this.pct,
    required this.h5Pct,
    required this.atReset,
    required this.reset,
    required this.outLabel,
    required this.stale,
    required this.estimated,
    required this.points,
    required this.meteredTokens,
    required this.meteredSessions,
  });

  final Map<String, Object?> raw;
  final String id;
  final String label;
  final String periodLabel;
  final bool hasQuota;
  final int pct;
  final int h5Pct;
  final double? atReset;
  final String reset;
  final String outLabel;
  final bool stale;
  final bool estimated;
  final List<double> points;
  final double meteredTokens;
  final int meteredSessions;
}

class _ParsedProject {
  const _ParsedProject({
    required this.raw,
    required this.key,
    required this.name,
    required this.searchKey,
    required this.tokens,
    required this.turns,
    required this.sessions,
    required this.hours,
    required this.lastLabel,
    required this.rows,
    required this.spark,
    required this.share,
  });

  final Map<String, Object?> raw;
  final String key;
  final String name;
  final String searchKey;
  final double tokens;
  final int turns;
  final int sessions;
  final double hours;
  final String lastLabel;
  final List<Map<String, Object?>> rows;
  final List<double> spark;
  final Map<String, Object?> share;
}

class _SettingsUsageTabState extends State<SettingsUsageTab> {
  Map<String, Object?>? _board;
  bool _loading = true;
  String? _error;
  String? _boardLimitsError;
  bool _showAllCapacity = false;
  int? _selectedHour;
  final Set<String> _expandedProjects = <String>{};
  final TextEditingController _searchCtrl = TextEditingController();
  String _searchQuery = '';
  int _days = 14;
  int _loadGen = 0;

  // Pre-extracted board views (computed once per payload, never per build).
  List<Map<String, Object?>> _insights = const <Map<String, Object?>>[];
  List<Map<String, Object?>> _accounts = const <Map<String, Object?>>[];
  List<_ParsedAccountCurve> _curves = const <_ParsedAccountCurve>[];
  List<_ParsedProject> _projects = const <_ParsedProject>[];
  List<Map<String, Object?>> _free = const <Map<String, Object?>>[];
  List<double> _byHour = const <double>[];
  double _maxProjectTokens = 1;

  static const List<FontFeature> _tabular = <FontFeature>[FontFeature.tabularFigures()];

  @override
  void initState() {
    super.initState();
    _searchCtrl.addListener(() {
      final String q = _searchCtrl.text.trim().toLowerCase();
      if (q != _searchQuery) setState(() => _searchQuery = q);
    });
    unawaited(_load());
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  void _setBoard(Map<String, Object?> board) {
    _board = board;
    final String rawLimErr = readString(board, 'limitsError').trim();
    _boardLimitsError = rawLimErr.isEmpty ? null : rawLimErr;
    _insights = readMapList(board, 'insights');
    _accounts = readMapList(board, 'accounts');
    final List<Map<String, Object?>> rawProjects = readMapList(board, 'projects');
    _free = readMapList(board, 'free');
    _byHour = SettingsUsageTab.extractByHour(board, rawProjects);

    _projects = <_ParsedProject>[
      for (final Map<String, Object?> p in rawProjects)
        _parseProject(p),
    ];
    _maxProjectTokens = _projects.fold<double>(1, (double m, _ParsedProject p) => math.max(m, p.tokens));
    _curves = <_ParsedAccountCurve>[
      for (final Map<String, Object?> a in _accounts) _parseCurve(a),
    ]..sort((_ParsedAccountCurve a, _ParsedAccountCurve b) {
        if (a.hasQuota != b.hasQuota) return a.hasQuota ? -1 : 1;
        final int aUrgent = a.h5Pct >= 90 ? 2 : (a.pct >= 90 ? 1 : 0);
        final int bUrgent = b.h5Pct >= 90 ? 2 : (b.pct >= 90 ? 1 : 0);
        if (aUrgent != bUrgent) return bUrgent.compareTo(aUrgent);
        final int aPressure = math.max(a.pct, a.h5Pct);
        final int bPressure = math.max(b.pct, b.h5Pct);
        if (aPressure != bPressure) return bPressure.compareTo(aPressure);
        return a.label.compareTo(b.label);
      });
  }

  _ParsedProject _parseProject(Map<String, Object?> p) {
    final String key = readString(p, 'id', readString(p, 'name', readString(p, 'project')));
    final String name = readString(p, 'name', readString(p, 'project', key));
    final List<Map<String, Object?>> rows = readMapList(p, 'rows');
    final StringBuffer sb = StringBuffer(name.toLowerCase());
    for (final Map<String, Object?> r in rows) {
      final String lbl = readString(r, 'label', readString(r, 'session', readString(r, 'model')));
      if (lbl.isNotEmpty) {
        sb
          ..write(' ')
          ..write(lbl.toLowerCase());
      }
    }
    return _ParsedProject(
      raw: p,
      key: key,
      name: name,
      searchKey: sb.toString(),
      tokens: readDouble(p, 'newTokens', readDouble(p, 'tokens', readDouble(p, 'total'))),
      turns: readInt(p, 'turns'),
      sessions: readInt(p, 'sessions'),
      hours: readDouble(p, 'hours'),
      lastLabel: _readLabel(p['lastLabel']),
      rows: rows,
      spark: _parseSpark(p['spark']),
      share: asMap(p['share']) ?? const <String, Object?>{},
    );
  }

  _ParsedAccountCurve _parseCurve(Map<String, Object?> acc) {
    final String id = readString(acc, 'id', readString(acc, 'alias'));
    final String cli = readString(acc, 'cli');
    final String alias = readString(acc, 'alias', id);
    final String label = readString(acc, 'label', cli.isNotEmpty ? '$cli · $alias' : alias);
    final Map<String, Object?>? week = asMap(acc['week']);
    final Map<String, Object?>? month = asMap(acc['month']);
    final Map<String, Object?>? primary = week ?? month;
    final String periodLabel = week != null ? 'semana' : (month != null ? 'mes' : 'sin cuota');
    final Map<String, Object?> h5 = asMap(acc['h5']) ?? const <String, Object?>{};
    final Map<String, Object?> metered = asMap(acc['metered']) ?? asMap(acc['measured']) ?? const <String, Object?>{};

    final bool hasQuota = primary != null || acc['percent'] is num || acc['pct'] is num;
    final int pct = primary != null
        ? (primary['percent'] is num ? (primary['percent']! as num).round() : readInt(primary, 'pct')).clamp(0, 100)
        : (acc['percent'] is num ? (acc['percent']! as num).round() : readInt(acc, 'pct')).clamp(0, 100);
    final int h5Pct = (h5['percent'] is num ? (h5['percent']! as num).round() : readInt(h5, 'pct')).clamp(0, 100);
    final double? atReset = primary?['atReset'] is num ? (primary!['atReset']! as num).toDouble() : null;
    final String reset = _readLabel(primary?['resetLabel']);
    final String outLabel = _readLabel(primary?['outLabel']);
    final bool stale = primary?['stale'] == true;
    final bool estimated = primary?['estimated'] == true;

    final List<double> points = <double>[
      if (primary?['curve'] is List)
        for (final Object? pt in primary!['curve']! as List<Object?>)
          if (pt is num)
            pt.toDouble()
          else if (pt is Map && pt['y'] is num)
            (pt['y']! as num).toDouble()
          else if (pt is List && pt.length >= 2 && pt[1] is num)
            (pt[1]! as num).toDouble(),
    ];

    return _ParsedAccountCurve(
      raw: acc,
      id: id,
      label: label,
      periodLabel: periodLabel,
      hasQuota: hasQuota,
      pct: pct,
      h5Pct: h5Pct,
      atReset: atReset,
      reset: reset,
      outLabel: outLabel,
      stale: stale,
      estimated: estimated,
      points: points,
      meteredTokens: readDouble(metered, 'tokens', readDouble(acc, 'tokens')),
      meteredSessions: readInt(metered, 'sessions', readInt(acc, 'sessions')),
    );
  }

  /// Lee `/usage/board`. Con el tablero ya en pantalla es un refresco
  /// silencioso: el contenido se queda y un fallo se avisa en una franja.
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
      if (_board == null) _error = null;
    });
    try {
      final Map<String, Object?> data = await api.getUsageBoard(days: _days);
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _setBoard(data);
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

  static String _fmtTok(num n) {
    final double v = n.toDouble();
    if (v >= 1000000000) return '${(v / 1000000000).toStringAsFixed(2)}B';
    if (v >= 1000000) return '${(v / 1000000).toStringAsFixed(1)}M';
    if (v >= 1000) return '${(v / 1000).toStringAsFixed(1)}k';
    return v.round().toString();
  }

  String _readLabel(Object? raw) {
    if (raw is String) return raw;
    final Map<String, Object?>? m = asMap(raw);
    if (m == null) return '';
    final String primary = widget.lang == 'en' ? 'en' : 'es';
    final String secondary = widget.lang == 'en' ? 'es' : 'en';
    return readString(m, primary, readString(m, 'text', readString(m, secondary)));
  }

  static final RegExp _currencyRe = RegExp(r'\$\s?[0-9.,]+(?:\s*USD)?', caseSensitive: false);

  static String _scrubCurrency(String s) => s.replaceAll(_currencyRe, '').trim();

  static Color _accountColor(Map<String, Object?> acc, DesktopPalette pal) {
    final String cli = readString(acc, 'cli', readString(acc, 'harness')).toLowerCase();
    final Color? custom = tryParseHexColor(acc['color']);
    Color base;
    if (custom != null) {
      base = custom;
    } else {
      switch (cli) {
        case 'claude':
          base = const Color(0xFFD97757);
        case 'codex':
          base = const Color(0xFF10A37F);
        case 'gemini':
        case 'agy':
          base = const Color(0xFF4285F4);
        case 'grok':
          base = const Color(0xFFA78BFA);
        case 'opencode':
          base = const Color(0xFF38BDF8);
        case 'muse':
        case 'muse code':
          base = const Color(0xFF4F8CFF);
        case 'glm':
        case 'glm · z.ai':
        case 'z.ai':
          base = const Color(0xFF10B981);
        default:
          base = pal.brand;
      }
    }
    return ensureContrastColor(base, pal.panel, fallbackInk: pal.text, minRatio: 4.5);
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final Color borderColor = pal.isContrast ? pal.line2 : pal.line;
    final double borderW = pal.isContrast ? 1.5 : 1.0;

    if (_board == null) {
      if (_loading) {
        return AsyncLoadingView(
          key: const ValueKey<String>('settings-usage-loading'),
          label: 'Cargando tablero de consumos…',
          padding: EdgeInsets.zero,
          skeleton: const SingleChildScrollView(
            physics: NeverScrollableScrollPhysics(),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Expanded(child: SkeletonCard(lines: 1)),
                    SizedBox(width: 12),
                    Expanded(child: SkeletonCard(lines: 1)),
                    SizedBox(width: 12),
                    Expanded(child: SkeletonCard(lines: 1)),
                  ],
                ),
                SizedBox(height: 16),
                SkeletonCard(lines: 2),
                SizedBox(height: 16),
                SkeletonList(rows: 6, leading: false, trailing: true),
              ],
            ),
          ),
        );
      }
      return AsyncErrorView(
        key: const ValueKey<String>('settings-usage-error'),
        title: 'No se pudo cargar el tablero de consumos',
        message: _error ?? 'Error desconocido.',
        onRetry: () => unawaited(_load()),
        padding: EdgeInsets.zero,
      );
    }

    final Map<String, Color> accountColors = <String, Color>{
      for (final Map<String, Object?> a in _accounts)
        readString(a, 'id', readString(a, 'alias')): _accountColor(a, pal),
    };
    final Map<String, String> accountLabels = <String, String>{
      for (final _ParsedAccountCurve c in _curves) c.id: c.label,
    };

    final List<_ParsedProject> visibleProjects = _searchQuery.isEmpty
        ? _projects
        : _projects.where((_ParsedProject p) => p.searchKey.contains(_searchQuery)).toList();

    return Column(
      key: const ValueKey<String>('settings-tab-usage'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        // Top toolbar (Wrap-based so 360px + 2× text scale never overflows)
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: <Widget>[
              Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  Semantics(
                    header: true,
                    child: Text(
                      'Tablero de consumos · últimos $_days días',
                      style: TextStyle(fontFamily: Orbita.sans, fontSize: 13.5, fontWeight: FontWeight.w700, color: pal.text),
                    ),
                  ),
                ],
              ),
              Wrap(
                spacing: 4,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  for (final int d in const <int>[7, 14, 30])
                    ChoiceChip(
                      label: Text('${d}d', style: const TextStyle(fontFamily: Orbita.mono, fontSize: 10.5)),
                      selected: _days == d,
                      onSelected: (bool sel) {
                        if (!sel || _days == d) return;
                        setState(() => _days = d);
                        unawaited(_load());
                      },
                    ),
                  const SizedBox(width: 4),
                  BusyButton(
                    key: const ValueKey<String>('usage-refresh-btn'),
                    variant: BusyButtonVariant.neutral,
                    dense: true,
                    busy: _loading,
                    onPressed: _load,
                    icon: Icons.refresh_rounded,
                    label: 'Actualizar',
                  ),
                ],
              ),
            ],
          ),
        ),
        if (_error != null)
          AsyncErrorStrip(
            key: const ValueKey<String>('settings-usage-refresh-error'),
            message: 'No se pudo actualizar el tablero (se muestran los últimos datos): $_error',
            onRetry: _loading ? null : () => unawaited(_load()),
            margin: const EdgeInsets.only(bottom: 12),
          )
        else if (_boardLimitsError != null || _curves.any((_ParsedAccountCurve c) => c.stale))
          Semantics(
            liveRegion: true,
            child: Container(
              key: const ValueKey<String>('settings-usage-stale-banner'),
              margin: const EdgeInsets.only(bottom: 12),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: pal.waiting.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(9),
                border: Border.all(color: pal.waiting.withValues(alpha: 0.45)),
              ),
              child: Wrap(
                spacing: 10,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                alignment: WrapAlignment.spaceBetween,
                children: <Widget>[
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Icon(Icons.schedule_rounded, size: 15, color: pal.waiting),
                      const SizedBox(width: 7),
                      Flexible(
                        child: Text(
                          _boardLimitsError != null
                              ? formatProviderError(_boardLimitsError)
                              : 'Algunas cuentas muestran lecturas desactualizadas del proveedor.',
                          style: TextStyle(fontFamily: Orbita.sans, fontSize: 11.5, color: pal.text),
                        ),
                      ),
                    ],
                  ),
                  Wrap(
                    spacing: 6,
                    children: <Widget>[
                      TextButton(
                        onPressed: () {
                          final String diag = <String>[
                            if (_boardLimitsError != null) 'limitsError: $_boardLimitsError',
                            for (final _ParsedAccountCurve c in _curves.where((_ParsedAccountCurve x) => x.stale))
                              'stale: ${c.label} (${c.pct}% · 5h ${c.h5Pct}%)',
                          ].join('\n');
                          unawaited(Clipboard.setData(ClipboardData(text: diag)));
                          ScaffoldMessenger.maybeOf(context)
                            ?..hideCurrentSnackBar()
                            ..showSnackBar(const SnackBar(content: Text('Diagnóstico de cuotas copiado')));
                        },
                        style: TextButton.styleFrom(
                          foregroundColor: pal.dim,
                          visualDensity: VisualDensity.compact,
                        ),
                        child: const Text('Copiar diagnóstico', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5)),
                      ),
                      TextButton(
                        onPressed: _loading ? null : () => unawaited(_load()),
                        style: TextButton.styleFrom(
                          foregroundColor: pal.waiting,
                          visualDensity: VisualDensity.compact,
                        ),
                        child: const Text('Reintentar ahora', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, fontWeight: FontWeight.w700)),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        Expanded(
          child: LayoutBuilder(
            builder: (BuildContext _, BoxConstraints constraints) {
              final bool wide = constraints.maxWidth >= 780;
              final double tableWidth = wide ? (constraints.maxWidth - 14) * (7 / 11) : constraints.maxWidth;
              final bool compactTable = tableWidth < 520;

              final Widget curvesPanel = _buildCurvesPanel(pal, borderColor, borderW, wide);

              final List<Widget> topBlocks = <Widget>[
                if (_insights.isNotEmpty) ...<Widget>[
                  Wrap(
                    spacing: 10,
                    runSpacing: 10,
                    children: <Widget>[
                      for (final Map<String, Object?> ins in _insights) _buildInsightCard(pal, borderColor, borderW, ins),
                    ],
                  ),
                  const SizedBox(height: 14),
                ],
                _buildCapacityRecommendation(pal, borderColor, borderW, _free, _accounts),
                const SizedBox(height: 14),
                // On mobile/narrow viewports, show account quota curves BEFORE 131 projects!
                if (!wide) ...<Widget>[
                  curvesPanel,
                  const SizedBox(height: 14),
                ],
                if (_byHour.isNotEmpty) ...<Widget>[
                  _buildHourlyStrip(pal, borderColor, borderW, _byHour),
                  const SizedBox(height: 14),
                ],
                _buildProjectsHeaderAndSearch(pal, borderColor, borderW, visibleProjects.length, accountColors, accountLabels, compactTable),
              ];

              final Widget leftScroll = Scrollbar(
                child: CustomScrollView(
                  key: const ValueKey<String>('usage-projects-table'),
                  keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                  slivers: <Widget>[
                  SliverToBoxAdapter(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: topBlocks,
                    ),
                  ),
                  if (visibleProjects.isEmpty)
                    SliverToBoxAdapter(
                      child: Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: pal.panel2,
                          borderRadius: const BorderRadius.vertical(bottom: Radius.circular(8)),
                          border: Border(
                            left: BorderSide(color: borderColor, width: borderW),
                            right: BorderSide(color: borderColor, width: borderW),
                            bottom: BorderSide(color: borderColor, width: borderW),
                          ),
                        ),
                        child: Text(
                          _searchQuery.isEmpty
                              ? 'Sin actividad registrada en los últimos $_days días.'
                              : 'Sin proyectos que coincidan con «$_searchQuery».',
                          style: TextStyle(fontSize: 12, color: pal.faint),
                        ),
                      ),
                    )
                  else
                    SliverList.builder(
                      itemCount: visibleProjects.length,
                      itemBuilder: (BuildContext _, int idx) {
                        final bool isLast = idx == visibleProjects.length - 1;
                        return _buildVirtualizedProjectItem(
                          pal,
                          borderColor,
                          borderW,
                          visibleProjects[idx],
                          accountColors,
                          accountLabels,
                          compactTable,
                          isLast: isLast,
                        );
                      },
                    ),
                  const SliverToBoxAdapter(child: SizedBox(height: 16)),
                ],
              ),
              );

              if (!wide) return leftScroll;
              return Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Expanded(flex: 7, child: leftScroll),
                  const SizedBox(width: 14),
                  Expanded(flex: 4, child: curvesPanel),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildCurvesPanel(DesktopPalette pal, Color borderColor, double borderW, bool wide) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: pal.panel2,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: borderColor, width: borderW),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: wide ? MainAxisSize.max : MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.show_chart_rounded, size: 15, color: pal.brand),
              const SizedBox(width: 6),
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text(
                    'Curvas de cuota y proyección',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: Orbita.sans,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: pal.text,
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          if (_curves.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 16),
              child: Center(
                child: Text(
                  'Sin cuentas con cuota activa.',
                  style: TextStyle(fontSize: 12, color: pal.faint),
                ),
              ),
            )
          else if (wide)
            Expanded(
              child: Scrollbar(
                child: ListView.separated(
                  keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                  itemCount: _curves.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 10),
                  itemBuilder: (BuildContext _, int i) =>
                      _buildAccountCurveCard(pal, borderColor, borderW, _curves[i]),
                ),
              ),
            )
          else
            Column(
              children: <Widget>[
                for (int i = 0; i < _curves.length; i++) ...<Widget>[
                  if (i > 0) const SizedBox(height: 10),
                  _buildAccountCurveCard(pal, borderColor, borderW, _curves[i]),
                ],
              ],
            ),
        ],
      ),
    );
  }

  Widget _buildInsightCard(DesktopPalette pal, Color borderColor, double borderW, Map<String, Object?> ins) {
    final Map<String, Object?>? loc = widget.lang == 'en'
        ? (asMap(ins['en']) ?? asMap(ins['es']))
        : (asMap(ins['es']) ?? asMap(ins['en']));
    final String rawTitle = loc != null
        ? readString(loc, 'title', _readLabel(ins['title'] ?? ins['label']))
        : _readLabel(ins['title'] ?? ins['label']);
    final String title = _scrubCurrency(rawTitle);
    final String rawVal = loc != null
        ? readString(loc, 'text', _readLabel(ins['value'] ?? ins['metric'] ?? ins['text']))
        : _readLabel(ins['value'] ?? ins['metric'] ?? ins['text']);
    final String val = _scrubCurrency(rawVal);
    final String detail = _scrubCurrency(_readLabel(ins['detail'] ?? ins['sub']));
    final String tone = readString(ins, 'level', readString(ins, 'tone', readString(ins, 'kind')));
    final Color accent = tone == 'warn' || tone == 'amber'
        ? pal.waiting
        : tone == 'err' || tone == 'red' || tone == 'bad'
            ? pal.err
            : tone == 'ok' || tone == 'green' || tone == 'good'
                ? pal.done
                : pal.brand;

    final bool isNarrative = loc != null && detail.isEmpty && val.length > 36;
    return ConstrainedBox(
      constraints: BoxConstraints(minWidth: 185, maxWidth: isNarrative ? 320 : 220),
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: pal.panel2,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: tone.isEmpty ? borderColor : accent.withValues(alpha: pal.isLight ? 0.55 : 0.42),
            width: borderW,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              title,
              style: TextStyle(
                fontFamily: isNarrative ? Orbita.sans : Orbita.mono,
                fontSize: isNarrative ? 11.5 : 10.5,
                fontWeight: isNarrative ? FontWeight.w700 : FontWeight.w500,
                color: isNarrative ? accent : pal.dim,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              val.isEmpty ? '—' : val,
              maxLines: isNarrative ? 4 : 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: isNarrative ? Orbita.sans : Orbita.mono,
                fontSize: isNarrative ? 11.5 : 14.5,
                fontWeight: isNarrative ? FontWeight.w400 : FontWeight.w700,
                height: isNarrative ? 1.4 : 1.2,
                color: isNarrative ? pal.text : accent,
                fontFeatures: _tabular,
              ),
            ),
            if (detail.isNotEmpty) ...<Widget>[
              const SizedBox(height: 3),
              Text(detail, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11, color: pal.faint)),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildCapacityRecommendation(
    DesktopPalette pal,
    Color borderColor,
    double borderW,
    List<Map<String, Object?>> free,
    List<Map<String, Object?>> accounts,
  ) {
    final Map<String, String> friendlyNames = <String, String>{
      for (final Map<String, Object?> a in accounts)
        if (readString(a, 'id').isNotEmpty)
          readString(a, 'id'): '${readString(a, 'cli')} · ${readString(a, 'alias', readString(a, 'id'))}'.trim(),
    };
    final Map<String, int> h5ById = <String, int>{
      for (final _ParsedAccountCurve c in _curves) c.id: c.h5Pct,
    };
    int availOf(Map<String, Object?> a) {
      final Map<String, Object?> primary =
          asMap(a['week']) ?? asMap(a['month']) ?? const <String, Object?>{};
      return a['left'] is num
          ? (a['left']! as num).round().clamp(0, 100)
          : (100 - readInt(a, 'pct', readInt(primary, 'percent', readInt(primary, 'pct')))).clamp(0, 100);
    }

    final List<Map<String, Object?>> candidates = free.isNotEmpty ? free : accounts;
    final List<Map<String, Object?>> open = candidates
        .where((Map<String, Object?> a) => a['blocked'] != true)
        .toList()
      ..sort((Map<String, Object?> a, Map<String, Object?> b) {
        final String aId = readString(a, 'account', readString(a, 'id'));
        final String bId = readString(b, 'account', readString(b, 'id'));
        final int aH5 = h5ById[aId] ?? 0;
        final int bH5 = h5ById[bId] ?? 0;
        final int aScore = (aH5 >= 90 ? 1000 : 0) + (aH5 * 2) + (100 - availOf(a));
        final int bScore = (bH5 >= 90 ? 1000 : 0) + (bH5 * 2) + (100 - availOf(b));
        return aScore.compareTo(bScore);
      });
    final List<Map<String, Object?>> blocked = candidates
        .where((Map<String, Object?> a) => a['blocked'] == true)
        .toList();
    final List<Map<String, Object?>> shownOpen = _showAllCapacity ? open : open.take(6).toList();
    final int overflowCount = open.length > 6 ? open.length - 6 : 0;

    return Container(
      key: const ValueKey<String>('usage-where-capacity'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: pal.panel2,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: borderColor, width: borderW),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: <Widget>[
              Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(Icons.bolt_rounded, size: 15, color: pal.done),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Semantics(
                      header: true,
                      child: Text(
                        'Dónde hay cupo',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, fontWeight: FontWeight.w700, color: pal.text),
                      ),
                    ),
                  ),
                ],
              ),
              if (open.isNotEmpty)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: pal.done.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    'Ordenado por holgura',
                    style: TextStyle(fontFamily: Orbita.mono, fontSize: 9.5, fontWeight: FontWeight.w600, color: pal.done),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          if (open.isEmpty)
            Text(
              'Todas las cuentas monitoreadas están cerca del tope o sin datos recientes.',
              style: TextStyle(fontSize: 12, color: pal.dim),
            )
          else
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: <Widget>[
                for (int idx = 0; idx < shownOpen.length; idx++)
                  Builder(builder: (BuildContext _) {
                    final Map<String, Object?> a = shownOpen[idx];
                    final bool isBest = idx == 0;
                    final String acctId = readString(a, 'account', readString(a, 'id'));
                    final String label = readString(
                      a,
                      'label',
                      readString(a, 'alias', friendlyNames[acctId] ?? acctId),
                    );
                    final Map<String, Object?> primary =
                        asMap(a['week']) ?? asMap(a['month']) ?? const <String, Object?>{};
                    final int avail = availOf(a);
                    final int used = (100 - avail).clamp(0, 100);
                    final int h5Pct = h5ById[acctId] ?? 0;
                    final String reset = _readLabel(a['resetLabel'] ?? primary['resetLabel']);
                    final ({String label, UsageTone tone}) badge = usageStatusBadge(used: used, h5Used: h5Pct);
                    final Color c = quotaToneColor(
                      badge.tone,
                      normal: pal.done,
                      warn: pal.waiting,
                      bad: pal.err,
                    );
                    return Semantics(
                      label: '$label: $used% usado, $avail% libre${reset.isNotEmpty ? ', reinicia $reset' : ''}',
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                        decoration: BoxDecoration(
                          color: c.withValues(alpha: isBest ? 0.16 : 0.11),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: c.withValues(alpha: isBest ? 0.72 : 0.45),
                            width: isBest ? 1.4 : 1.0,
                          ),
                        ),
                        child: Wrap(
                          spacing: 6,
                          runSpacing: 2,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: <Widget>[
                            if (isBest)
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                decoration: BoxDecoration(
                                  color: c.withValues(alpha: 0.2),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  'Mejor ahora',
                                  style: TextStyle(fontFamily: Orbita.mono, fontSize: 9.5, fontWeight: FontWeight.w700, color: c),
                                ),
                              ),
                            Text(
                              label,
                              style: TextStyle(fontFamily: Orbita.sans, fontSize: 11.5, fontWeight: FontWeight.w700, color: pal.text),
                            ),
                            Text(
                              '$used% usado',
                              style: TextStyle(
                                fontFamily: Orbita.mono,
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: c,
                                fontFeatures: _tabular,
                              ),
                            ),
                            Text(
                              '$avail% libre',
                              style: TextStyle(
                                fontFamily: Orbita.mono,
                                fontSize: 10,
                                color: pal.dim,
                                fontFeatures: _tabular,
                              ),
                            ),
                            if (reset.isNotEmpty)
                              Text(
                                '· $reset',
                                style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim),
                              ),
                          ],
                        ),
                      ),
                    );
                  }),
                if (overflowCount > 0)
                  Semantics(
                    button: true,
                    label: _showAllCapacity ? 'Mostrar menos cuentas' : 'Mostrar $overflowCount cuentas más',
                    child: Material(
                      color: pal.panel,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                        side: BorderSide(color: borderColor),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        key: const ValueKey<String>('usage-capacity-overflow-btn'),
                        onTap: () => setState(() => _showAllCapacity = !_showAllCapacity),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                          child: Text(
                            _showAllCapacity ? 'Ver menos' : '+$overflowCount más',
                            style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, fontWeight: FontWeight.w600, color: pal.brand),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          if (blocked.isNotEmpty) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              'Bloqueadas temporalmente: ${blocked.map((Map<String, Object?> b) => readString(b, 'label', readString(b, 'alias', friendlyNames[readString(b, 'account')] ?? readString(b, 'account')))).join(', ')}',
              style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.waiting),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildHourlyStrip(DesktopPalette pal, Color borderColor, double borderW, List<double> byHour) {
    final List<double> slice = byHour.length > 48 ? byHour.sublist(byHour.length - 48) : byHour;
    final double maxVal = slice.fold<double>(1, math.max);
    final int activeHours = slice.where((double v) => v > 0).length;
    final int? sel = (_selectedHour != null && _selectedHour! >= 0 && _selectedHour! < slice.length)
        ? _selectedHour
        : null;
    final String selText = sel == null
        ? 'Pico ${_fmtTok(maxVal)}/h'
        : (sel == slice.length - 1
            ? 'Última hora · ${_fmtTok(slice[sel])}'
            : 'Hace ${slice.length - 1 - sel}h · ${_fmtTok(slice[sel])}');
    return Semantics(
      label: 'Ritmo últimas 48 horas, pico ${_fmtTok(maxVal)} por hora, $activeHours horas con actividad',
      child: Container(
        key: const ValueKey<String>('usage-hourly-48h'),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: pal.panel2,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: borderColor, width: borderW),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Semantics(
                    header: true,
                    child: Text(
                      'Ritmo últimas 48 horas',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, fontWeight: FontWeight.w700, color: pal.text),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  selText,
                  style: TextStyle(
                    fontFamily: Orbita.mono,
                    fontSize: 10.5,
                    fontWeight: sel != null ? FontWeight.w700 : FontWeight.w400,
                    color: sel != null ? pal.brand : pal.dim,
                    fontFeatures: _tabular,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            LayoutBuilder(
              builder: (BuildContext _, BoxConstraints stripBox) {
                void pickAt(double dx) {
                  if (slice.isEmpty || stripBox.maxWidth <= 0) return;
                  final int idx = ((dx / stripBox.maxWidth) * slice.length).floor().clamp(0, slice.length - 1);
                  if (idx != _selectedHour) setState(() => _selectedHour = idx);
                }

                return RepaintBoundary(
                  child: MouseRegion(
                    onHover: (PointerHoverEvent e) => pickAt(e.localPosition.dx),
                    onExit: (_) {
                      if (_selectedHour != null) setState(() => _selectedHour = null);
                    },
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTapDown: (TapDownDetails d) => pickAt(d.localPosition.dx),
                      onHorizontalDragUpdate: (DragUpdateDetails d) => pickAt(d.localPosition.dx),
                      child: SizedBox(
                        height: 46,
                        width: double.infinity,
                        child: CustomPaint(
                          painter: _HourlyStripPainter(
                            values: slice,
                            maxVal: maxVal,
                            selectedIndex: sel,
                            activeColor: pal.brand,
                            idleColor: pal.line,
                            highlightColor: pal.text,
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
            const SizedBox(height: 4),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: <Widget>[
                Text('-48h', style: TextStyle(fontFamily: Orbita.mono, fontSize: 9.5, color: pal.faint, fontFeatures: _tabular)),
                Text('-24h', style: TextStyle(fontFamily: Orbita.mono, fontSize: 9.5, color: pal.faint, fontFeatures: _tabular)),
                Text('Ahora', style: TextStyle(fontFamily: Orbita.mono, fontSize: 9.5, color: pal.faint)),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildProjectsHeaderAndSearch(
    DesktopPalette pal,
    Color borderColor,
    double borderW,
    int visibleCount,
    Map<String, Color> accountColors,
    Map<String, String> accountLabels,
    bool compact,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        // Search bar + account color legend
        Wrap(
          spacing: 10,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          alignment: WrapAlignment.spaceBetween,
          children: <Widget>[
            SizedBox(
              width: compact ? double.infinity : 260,
              child: TextField(
                key: const ValueKey<String>('usage-project-search'),
                controller: _searchCtrl,
                textInputAction: TextInputAction.search,
                style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.text),
                decoration: InputDecoration(
                  hintText: 'Filtrar ${_projects.length} proyectos o sesiones…',
                  hintStyle: TextStyle(fontFamily: Orbita.sans, fontSize: 11.5, color: pal.faint),
                  prefixIcon: Icon(Icons.search_rounded, size: 16, color: pal.dim),
                  suffixIcon: _searchQuery.isEmpty
                      ? null
                      : IconButton(
                          icon: Icon(Icons.close_rounded, size: 15, color: pal.dim),
                          tooltip: 'Limpiar filtro',
                          onPressed: _searchCtrl.clear,
                        ),
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  filled: true,
                  fillColor: pal.panel2,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                    borderSide: BorderSide(color: borderColor, width: borderW),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(8),
                    borderSide: BorderSide(color: borderColor, width: borderW),
                  ),
                ),
              ),
            ),
            if (accountColors.isNotEmpty)
              Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  for (final MapEntry<String, Color> e in accountColors.entries.take(6))
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Container(
                          width: 7,
                          height: 7,
                          decoration: BoxDecoration(color: e.value, shape: BoxShape.circle),
                        ),
                        const SizedBox(width: 4),
                        Text(
                          accountLabels[e.key] ?? e.key,
                          style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim),
                        ),
                      ],
                    ),
                ],
              ),
          ],
        ),
        if (_searchQuery.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              'Mostrando $visibleCount de ${_projects.length} proyectos',
              style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim, fontFeatures: _tabular),
            ),
          ),
        const SizedBox(height: 8),
        // Table column header
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: pal.panel2,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(8)),
            border: Border.all(color: borderColor, width: borderW),
          ),
          child: Row(
            children: <Widget>[
              Expanded(
                flex: 4,
                child: Text('Proyecto / Sesión', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.dim)),
              ),
              Expanded(
                flex: 2,
                child: Text('Tokens', textAlign: TextAlign.right, style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.dim)),
              ),
              if (!compact) ...<Widget>[
                const SizedBox(width: 12),
                Expanded(
                  flex: 3,
                  child: Text('Reparto cuentas', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.dim)),
                ),
                const SizedBox(width: 12),
                SizedBox(
                  width: 84,
                  child: Text('Tendencia', textAlign: TextAlign.right, style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.dim)),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildVirtualizedProjectItem(
    DesktopPalette pal,
    Color borderColor,
    double borderW,
    _ParsedProject p,
    Map<String, Color> accountColors,
    Map<String, String> accountLabels,
    bool compact, {
    required bool isLast,
  }) {
    final bool expanded = _expandedProjects.contains(p.key);
    final BorderRadius radius = isLast ? const BorderRadius.vertical(bottom: Radius.circular(8)) : BorderRadius.zero;

    return Material(
      color: pal.panel2,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: radius),
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(
            left: BorderSide(color: borderColor, width: borderW),
            right: BorderSide(color: borderColor, width: borderW),
            bottom: BorderSide(
              color: isLast ? borderColor : pal.line.withValues(alpha: 0.55),
              width: isLast ? borderW : 1,
            ),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Semantics(
              button: p.rows.isNotEmpty,
              expanded: p.rows.isNotEmpty ? expanded : null,
              label: '${p.name}, ${_fmtTok(p.tokens)} tokens, ${p.sessions} sesiones',
              child: InkWell(
                key: ValueKey<String>('usage-project-row-${p.key}'),
                onTap: p.rows.isEmpty
                    ? null
                    : () => setState(() {
                          if (expanded) {
                            _expandedProjects.remove(p.key);
                          } else {
                            _expandedProjects.add(p.key);
                          }
                        }),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                  child: _buildProjectRowBody(pal, p, accountColors, accountLabels, compact, expanded),
                ),
              ),
            ),
            if (expanded)
              Container(
                color: pal.panel,
                padding: EdgeInsets.fromLTRB(compact ? 16 : 12, 6, 12, 8),
                child: Column(
                  children: <Widget>[
                    for (final Map<String, Object?> r in p.rows)
                      _buildSessionSubRow(pal, r, accountColors, accountLabels, compact),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildProjectRowBody(
    DesktopPalette pal,
    _ParsedProject p,
    Map<String, Color> accountColors,
    Map<String, String> accountLabels,
    bool compact,
    bool expanded,
  ) {
    final Widget titleCell = Row(
      children: <Widget>[
        if (p.rows.isNotEmpty)
          Icon(
            expanded ? Icons.expand_more_rounded : Icons.chevron_right_rounded,
            size: 16,
            color: pal.dim,
          )
        else
          const SizedBox(width: 16),
        const SizedBox(width: 4),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                p.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, fontWeight: FontWeight.w600, color: pal.text),
              ),
              if (p.lastLabel.isNotEmpty || p.turns > 0 || p.sessions > 0 || p.hours > 0)
                Text(
                  <String>[
                    if (p.sessions > 0) '${p.sessions} ses.',
                    if (p.turns > 0) '${p.turns} turnos',
                    if (p.hours > 0) '${p.hours.toStringAsFixed(1)} h',
                    if (p.lastLabel.isNotEmpty) p.lastLabel,
                  ].join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint, fontFeatures: _tabular),
                ),
            ],
          ),
        ),
      ],
    );
    final Widget tokCell = Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: <Widget>[
        Text(
          _fmtTok(p.tokens),
          style: TextStyle(
            fontFamily: Orbita.mono,
            fontSize: 12,
            fontWeight: FontWeight.w700,
            color: pal.text,
            fontFeatures: _tabular,
          ),
        ),
        const SizedBox(height: 3),
        ClipRRect(
          borderRadius: BorderRadius.circular(2),
          child: SizedBox(
            height: 4,
            width: 64,
            child: LinearProgressIndicator(
              value: (p.tokens / _maxProjectTokens).clamp(0.0, 1.0),
              backgroundColor: pal.line,
              valueColor: AlwaysStoppedAnimation<Color>(pal.brand),
            ),
          ),
        ),
      ],
    );

    if (compact) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(child: titleCell),
              const SizedBox(width: 8),
              tokCell,
            ],
          ),
          const SizedBox(height: 6),
          Padding(
            padding: const EdgeInsets.only(left: 20),
            child: Row(
              children: <Widget>[
                Expanded(child: _buildShareBar(pal, p.share, accountColors, accountLabels)),
                const SizedBox(width: 10),
                SizedBox(
                  width: 64,
                  height: 18,
                  child: _Sparkline(values: p.spark, color: pal.brand),
                ),
              ],
            ),
          ),
        ],
      );
    }

    return Row(
      children: <Widget>[
        Expanded(flex: 4, child: titleCell),
        Expanded(flex: 2, child: tokCell),
        const SizedBox(width: 12),
        Expanded(flex: 3, child: _buildShareBar(pal, p.share, accountColors, accountLabels)),
        const SizedBox(width: 12),
        SizedBox(
          width: 84,
          height: 22,
          child: _Sparkline(values: p.spark, color: pal.brand),
        ),
      ],
    );
  }

  Widget _buildSessionSubRow(
    DesktopPalette pal,
    Map<String, Object?> r,
    Map<String, Color> accountColors,
    Map<String, String> accountLabels,
    bool compact,
  ) {
    final String lbl = _rowLabel(r);
    final String tokStr = _fmtTok(readDouble(r, 'newTokens', readDouble(r, 'tokens', readDouble(r, 'total'))));
    final Map<String, Object?> share = asMap(r['share']) ?? const <String, Object?>{};
    final List<double> spark = _parseSpark(r['spark']);

    if (compact) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 5),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    lbl,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.dim),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  tokStr,
                  style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w600, color: pal.text, fontFeatures: _tabular),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Row(
              children: <Widget>[
                Expanded(child: _buildShareBar(pal, share, accountColors, accountLabels)),
                const SizedBox(width: 10),
                SizedBox(
                  width: 64,
                  height: 14,
                  child: _Sparkline(values: spark, color: pal.working),
                ),
              ],
            ),
          ],
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: <Widget>[
          Expanded(
            flex: 4,
            child: Padding(
              padding: const EdgeInsets.only(left: 20),
              child: Text(
                lbl,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.dim),
              ),
            ),
          ),
          Expanded(
            flex: 2,
            child: Text(
              tokStr,
              textAlign: TextAlign.right,
              style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.text, fontFeatures: _tabular),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            flex: 3,
            child: _buildShareBar(pal, share, accountColors, accountLabels),
          ),
          const SizedBox(width: 12),
          SizedBox(
            width: 84,
            height: 16,
            child: _Sparkline(values: spark, color: pal.working),
          ),
        ],
      ),
    );
  }

  Widget _buildShareBar(
    DesktopPalette pal,
    Map<String, Object?> share,
    Map<String, Color> colors,
    Map<String, String> labels,
  ) {
    final List<MapEntry<String, double>> entries = <MapEntry<String, double>>[
      for (final MapEntry<String, Object?> e in share.entries)
        if (e.value is num && (e.value! as num) > 0) MapEntry<String, double>(e.key, (e.value! as num).toDouble()),
    ];
    if (entries.isEmpty) {
      return Container(
        height: 6,
        decoration: BoxDecoration(color: pal.line, borderRadius: BorderRadius.circular(3)),
      );
    }
    final double sum = entries.fold<double>(0, (double s, MapEntry<String, double> e) => s + e.value);
    final String tip = entries
        .map((MapEntry<String, double> e) => '${labels[e.key] ?? e.key}: ${((e.value / sum) * 100).round()}%')
        .join(' · ');
    return Tooltip(
      message: tip,
      child: Semantics(
        label: 'Reparto: $tip',
        child: ClipRRect(
          borderRadius: BorderRadius.circular(3),
          child: SizedBox(
            height: 7,
            child: Row(
              children: <Widget>[
                for (final MapEntry<String, double> e in entries)
                  Expanded(
                    flex: math.max(1, ((e.value / sum) * 100).round()),
                    child: Container(color: colors[e.key] ?? pal.brand),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildAccountCurveCard(
    DesktopPalette pal,
    Color borderColor,
    double borderW,
    _ParsedAccountCurve acc,
  ) {
    final Color color = _accountColor(acc.raw, pal);
    final Color pctColor = quotaToneColor(
      usageTone(acc.pct),
      normal: color,
      warn: pal.waiting,
      bad: pal.err,
    );

    // Honest metered-only card (never fabricate 0% or a fake curve!).
    if (!acc.hasQuota) {
      return Semantics(
        label: '${acc.label}, sin cuota fija, ${_fmtTok(acc.meteredTokens)} tokens, ${acc.meteredSessions} sesiones',
        child: Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: pal.panel,
            borderRadius: BorderRadius.circular(9),
            border: Border.all(color: borderColor, width: borderW),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Container(width: 8, height: 8, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      acc.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, fontWeight: FontWeight.w700, color: pal.text),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: pal.done.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      'Sin cuota',
                      style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, color: pal.done),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                '${_fmtTok(acc.meteredTokens)} tokens · ${acc.meteredSessions} sesiones',
                style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.dim, fontFeatures: _tabular),
              ),
            ],
          ),
        ),
      );
    }

    final String provider = readString(acc.raw, 'provider', readString(acc.raw, 'cli')).toLowerCase();
    final ({String label, UsageTone tone}) badge = usageStatusBadge(used: acc.pct, h5Used: acc.h5Pct);
    final Color badgeCol = quotaToneColor(badge.tone, normal: pal.done, warn: pal.waiting, bad: pal.err);
    final Color h5Col = quotaToneColor(usageTone(acc.h5Pct), normal: color, warn: pal.waiting, bad: pal.err);
    final double scale = MediaQuery.textScalerOf(context).scale(1.0);
    final double chartH = math.max(56.0, 48.0 * scale.clamp(1.0, 1.65));

    return Semantics(
      label: '${acc.label}: ${acc.pct}% ${acc.periodLabel}${acc.h5Pct > 0 ? ', bloque 5 horas ${acc.h5Pct}%' : ''}${acc.reset.isNotEmpty ? ', reinicia ${acc.reset}' : ''}',
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: pal.panel,
          borderRadius: BorderRadius.circular(9),
          border: Border.all(
            color: badge.tone == UsageTone.bad ? pal.err.withValues(alpha: 0.55) : borderColor,
            width: borderW,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Wrap(
              spacing: 6,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              alignment: WrapAlignment.spaceBetween,
              children: <Widget>[
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    if (hasUsageLogo(provider))
                      UsageLogo(provider, size: 14, ink: pal.text)
                    else
                      Container(width: 8, height: 8, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        acc.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, fontWeight: FontWeight.w700, color: pal.text),
                      ),
                    ),
                  ],
                ),
                Wrap(
                  spacing: 5,
                  runSpacing: 2,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    if (badge.tone != UsageTone.normal)
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                        decoration: BoxDecoration(
                          color: badgeCol.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(color: badgeCol.withValues(alpha: 0.45)),
                        ),
                        child: Text(
                          badge.label,
                          style: TextStyle(fontFamily: Orbita.mono, fontSize: 9, fontWeight: FontWeight.w700, color: badgeCol),
                        ),
                      ),
                    Text(
                      '${acc.pct}%',
                      style: TextStyle(
                        fontFamily: Orbita.mono,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: pctColor,
                        fontFeatures: _tabular,
                      ),
                    ),
                    Text(
                      acc.periodLabel,
                      style: TextStyle(fontFamily: Orbita.mono, fontSize: 9.5, color: pal.faint),
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 6),
            RepaintBoundary(
              child: SizedBox(
                height: chartH,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    ConstrainedBox(
                      constraints: const BoxConstraints(minWidth: 28),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: <Widget>[
                          Text('100', style: TextStyle(fontFamily: Orbita.mono, fontSize: 8.5, height: 1.0, color: pal.faint, fontFeatures: _tabular)),
                          Text('50', style: TextStyle(fontFamily: Orbita.mono, fontSize: 8.5, height: 1.0, color: pal.faint, fontFeatures: _tabular)),
                          Text('0', style: TextStyle(fontFamily: Orbita.mono, fontSize: 8.5, height: 1.0, color: pal.faint, fontFeatures: _tabular)),
                        ],
                      ),
                    ),
                    const SizedBox(width: 5),
                    Expanded(
                      child: CustomPaint(
                        painter: _WeeklyCurvePainter(
                          points: acc.points,
                          currentPct: acc.pct.toDouble(),
                          projectedPct: acc.atReset,
                          color: color,
                          gridColor: pal.line,
                          warnColor: pal.err,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            if (acc.h5Pct > 0) ...<Widget>[
              const SizedBox(height: 7),
              Row(
                children: <Widget>[
                  Text(
                    '5h: ${acc.h5Pct}%',
                    style: TextStyle(
                      fontFamily: Orbita.mono,
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                      color: acc.h5Pct >= 70 ? h5Col : pal.dim,
                      fontFeatures: _tabular,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: SegmentedQuotaBar(
                      lit: (acc.h5Pct / 5 + .5).floor().clamp(0, 20),
                      fillColor: h5Col,
                      trackColor: pal.line.withValues(alpha: 0.6),
                      height: 5,
                      gap: 1.2,
                      radius: 1.2,
                    ),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 3,
              children: <Widget>[
                if (acc.reset.isNotEmpty)
                  Text('Reset: ${acc.reset}', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
                if (acc.outLabel.isNotEmpty)
                  Text('Proyección: ${acc.outLabel}', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w600, color: pal.waiting))
                else if (acc.atReset != null && acc.atReset! > 0)
                  Text(
                    acc.atReset! > 100
                        ? 'Al reinicio: >100% (≈${acc.atReset!.round()}%)'
                        : 'Al reinicio: ≈${acc.atReset!.round()}%',
                    style: TextStyle(
                      fontFamily: Orbita.mono,
                      fontSize: 10,
                      fontWeight: acc.atReset! >= 100 ? FontWeight.w700 : FontWeight.w400,
                      color: acc.atReset! >= 100 ? pal.err : pal.dim,
                      fontFeatures: _tabular,
                    ),
                  ),
                if (acc.estimated)
                  Text('estimado', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint)),
                if (acc.stale)
                  Text('desactualizado', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w600, color: pal.waiting)),
              ],
            ),
          ],
        ),
      ),
    );
  }

  String _rowLabel(Map<String, Object?> r) {
    final String explicit = readString(r, 'label', readString(r, 'session', readString(r, 'name')));
    final double hrs = readDouble(r, 'hours');
    if (explicit.isNotEmpty) {
      return hrs > 0 ? '$explicit · ${hrs.toStringAsFixed(1)}h' : explicit;
    }
    final String model = readString(r, 'model');
    final String account = readString(r, 'account');
    final String last = _readLabel(r['lastLabel']);
    final List<String> parts = <String>[
      if (model.isNotEmpty) model,
      if (account.isNotEmpty) account,
      if (hrs > 0) '${hrs.toStringAsFixed(1)}h',
      if (last.isNotEmpty) last,
    ];
    if (parts.isNotEmpty) return parts.join(' · ');
    final String id = readString(r, 'id');
    return id.length > 14 ? id.substring(0, 14) : id;
  }

  static List<double> _parseSpark(Object? raw) {
    if (raw is! List) return const <double>[];
    return <double>[
      for (final Object? v in raw)
        if (v is num) v.toDouble() else 0,
    ];
  }
}

/// GPU-painted sparkline inside a [RepaintBoundary] (replaces 42-widget Row trees
/// and scales cleanly to the exact painted height without top-clamping).
class _Sparkline extends StatelessWidget {
  const _Sparkline({required this.values, required this.color});

  final List<double> values;
  final Color color;

  @override
  Widget build(BuildContext context) {
    if (values.isEmpty) return const SizedBox.shrink();
    return RepaintBoundary(
      child: CustomPaint(
        painter: _SparklinePainter(values: values, color: color),
      ),
    );
  }
}

class _SparklinePainter extends CustomPainter {
  const _SparklinePainter({required this.values, required this.color});

  final List<double> values;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (values.isEmpty || size.width <= 0 || size.height <= 0) return;
    final double maxV = values.fold<double>(1, math.max);
    final int n = values.length;
    const double gap = 1.4;
    final double barW = math.max(1.0, (size.width - gap * (n - 1)) / n);
    final Paint active = Paint()..color = color.withValues(alpha: 0.84);
    final Paint idle = Paint()..color = color.withValues(alpha: 0.16);
    final Radius r = const Radius.circular(1.5);

    for (int i = 0; i < n; i++) {
      final double v = values[i];
      final double h = v > 0 ? math.max(2.0, (v / maxV) * size.height) : 2.0;
      final double x = i * (barW + gap);
      final double y = size.height - h;
      canvas.drawRRect(
        RRect.fromRectAndRadius(Rect.fromLTWH(x, y, barW, h), r),
        v > 0 ? active : idle,
      );
    }
  }

  @override
  bool shouldRepaint(_SparklinePainter old) =>
      old.color != color || !listEquals(old.values, values);
}

class _WeeklyCurvePainter extends CustomPainter {
  const _WeeklyCurvePainter({
    required this.points,
    required this.currentPct,
    required this.projectedPct,
    required this.color,
    required this.gridColor,
    required this.warnColor,
  });

  final List<double> points;
  final double currentPct;
  final double? projectedPct;
  final Color color;
  final Color gridColor;
  final Color warnColor;

  @override
  void paint(Canvas canvas, Size size) {
    final Paint grid = Paint()
      ..color = gridColor.withValues(alpha: 0.65)
      ..strokeWidth = 0.8;
    // 0%, 50%, and 100% guide lines
    canvas.drawLine(Offset(0, size.height - 1), Offset(size.width, size.height - 1), grid);
    canvas.drawLine(Offset(0, size.height * 0.5), Offset(size.width, size.height * 0.5), grid);
    canvas.drawLine(
      const Offset(0, 1),
      Offset(size.width, 1),
      Paint()
        ..color = warnColor.withValues(alpha: 0.45)
        ..strokeWidth = 0.9,
    );

    double yFor(double pct) => size.height - (pct.clamp(0.0, 100.0) / 100.0) * (size.height - 4) - 2;

    // Never fabricate a fake 0 → pct% diagonal when fewer than 2 real points exist:
    // draw an honest flat current-level marker instead.
    if (points.length < 2) {
      final double y = yFor(currentPct);
      canvas.drawLine(
        Offset(0, y),
        Offset(size.width, y),
        Paint()
          ..color = color.withValues(alpha: 0.55)
          ..strokeWidth = 1.5,
      );
      canvas.drawCircle(Offset(size.width - 3, y), 2.8, Paint()..color = color);
      return;
    }

    final bool hasProj = projectedPct != null && projectedPct! > currentPct;
    final double curveEndX = hasProj ? size.width * 0.78 : size.width;

    final Path line = Path();
    final Path fill = Path();
    double lastX = 0;
    double lastY = yFor(points.first);
    for (int i = 0; i < points.length; i++) {
      final double x = (i / (points.length - 1)) * curveEndX;
      final double y = yFor(points[i]);
      lastX = x;
      lastY = y;
      if (i == 0) {
        line.moveTo(x, y);
        fill.moveTo(x, size.height - 1);
        fill.lineTo(x, y);
      } else {
        line.lineTo(x, y);
        fill.lineTo(x, y);
      }
    }
    fill.lineTo(lastX, size.height - 1);
    fill.close();
    canvas.drawPath(fill, Paint()..color = color.withValues(alpha: 0.16));
    canvas.drawPath(
      line,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.8
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );

    if (hasProj) {
      final double endY = yFor(projectedPct!);
      final bool overshoots = projectedPct! > 100;
      final Paint dashPaint = Paint()
        ..color = (projectedPct! >= 100 ? warnColor : color).withValues(alpha: 0.78)
        ..strokeWidth = 1.4
        ..strokeCap = StrokeCap.round;
      const int steps = 5;
      for (int s = 0; s < steps; s++) {
        final double t0 = s / steps;
        final double t1 = (s + 0.55) / steps;
        canvas.drawLine(
          Offset(lastX + (size.width - lastX) * t0, lastY + (endY - lastY) * t0),
          Offset(lastX + (size.width - lastX) * t1, lastY + (endY - lastY) * t1),
          dashPaint,
        );
      }
      if (overshoots) {
        canvas.drawCircle(Offset(size.width - 3, endY + 1), 2.8, Paint()..color = warnColor);
        final TextPainter tp = TextPainter(
          text: TextSpan(
            text: '↑ ${projectedPct!.round()}%',
            style: TextStyle(
              fontFamily: Orbita.mono,
              fontSize: 8.5,
              fontWeight: FontWeight.w700,
              color: warnColor,
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        tp.paint(canvas, Offset(math.max(0, size.width - tp.width - 8), 2));
      }
    }
  }

  @override
  bool shouldRepaint(_WeeklyCurvePainter old) =>
      old.currentPct != currentPct ||
      old.projectedPct != projectedPct ||
      old.color != color ||
      old.gridColor != gridColor ||
      old.warnColor != warnColor ||
      !listEquals(old.points, points);
}

/// GPU-painted 48-hour activity strip replacing 48 nested Tooltip+Container
/// widgets; supports both desktop hover and mobile tap/scrub selection.
class _HourlyStripPainter extends CustomPainter {
  const _HourlyStripPainter({
    required this.values,
    required this.maxVal,
    required this.selectedIndex,
    required this.activeColor,
    required this.idleColor,
    required this.highlightColor,
  });

  final List<double> values;
  final double maxVal;
  final int? selectedIndex;
  final Color activeColor;
  final Color idleColor;
  final Color highlightColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (values.isEmpty || size.width <= 0 || size.height <= 0) return;
    final int n = values.length;
    final double slotW = size.width / n;
    final double barW = math.max(1.5, slotW - 2.0);
    final double safeMax = maxVal <= 0 ? 1.0 : maxVal;

    for (int i = 0; i < n; i++) {
      final double v = values[i];
      final bool sel = i == selectedIndex;
      final double h = v > 0 ? math.max(4.0, (v / safeMax) * (size.height - 2.0)) : 2.5;
      final double x = i * slotW + (slotW - barW) / 2.0;
      final RRect rect = RRect.fromRectAndRadius(
        Rect.fromLTWH(x, size.height - h, barW, h),
        const Radius.circular(2),
      );
      final Color c = sel
          ? highlightColor
          : (v > 0
              ? activeColor.withValues(alpha: 0.35 + 0.65 * (v / safeMax).clamp(0.0, 1.0))
              : idleColor.withValues(alpha: 0.45));
      canvas.drawRRect(rect, Paint()..color = c);
    }
  }

  @override
  bool shouldRepaint(covariant _HourlyStripPainter old) =>
      old.selectedIndex != selectedIndex ||
      old.maxVal != maxVal ||
      old.activeColor != activeColor ||
      old.idleColor != idleColor ||
      old.highlightColor != highlightColor ||
      !listEquals(old.values, values);
}
