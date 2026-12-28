import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../core/models/json_read.dart';
import '../../../ui/palettes.dart';
import '../../../ui/theme.dart';
import '../../../ui/widgets/async_view.dart';
import '../../../ui/widgets/busy_button.dart';
import '../../../ui/widgets/skeletons.dart';
import '../desktop_api.dart';

/// Settings Tab 1 — Consumos (`GET /usage/board`).
///
/// Renders:
/// - Insight cards (strictly ZERO `$USD` totals — only tokens / % / hours)
/// - 14-day table expandable by project → session with inline sparklines,
///   mini-bars and 48h hourly bar strip
/// - Recommendation box «Dónde hay cupo»
/// - Right panel with weekly usage curves (`CustomPainter`) & projection
class SettingsUsageTab extends StatefulWidget {
  const SettingsUsageTab({super.key, required this.api, this.lang = 'es'});

  final DesktopApi? api;
  final String lang;

  @override
  State<SettingsUsageTab> createState() => _SettingsUsageTabState();
}

class _SettingsUsageTabState extends State<SettingsUsageTab> {
  Map<String, Object?>? _board;
  bool _loading = true;
  String? _error;
  final Set<String> _expandedProjects = <String>{};
  int _days = 14;

  /// Generación de la lectura vigente: al cambiar de 7d/14d/30d deprisa, la
  /// respuesta del periodo anterior se descarta.
  int _loadGen = 0;

  // Vistas del tablero ya extraídas: se calculan una vez por respuesta, no en
  // cada `build` (expandir una fila no vuelve a recorrer el JSON).
  List<Map<String, Object?>> _insights = const <Map<String, Object?>>[];
  List<Map<String, Object?>> _accounts = const <Map<String, Object?>>[];
  List<Map<String, Object?>> _projects = const <Map<String, Object?>>[];
  List<Map<String, Object?>> _free = const <Map<String, Object?>>[];
  List<double> _byHour = const <double>[];
  double _maxProjectTokens = 1;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  void _setBoard(Map<String, Object?> board) {
    _board = board;
    _insights = readMapList(board, 'insights');
    _accounts = readMapList(board, 'accounts');
    _projects = readMapList(board, 'projects');
    _free = readMapList(board, 'free');
    _byHour = _extractByHour(board, _projects);
    _maxProjectTokens = _projects.fold<double>(
      1,
      (double m, Map<String, Object?> p) =>
          math.max(m, readDouble(p, 'newTokens', readDouble(p, 'tokens', readDouble(p, 'total')))),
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

  /// Compilada una sola vez (antes se construía en cada tarjeta y cada build).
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
        default:
          base = pal.brand;
      }
    }
    if (pal.isLight && wcagContrastRatio(base, pal.panel) < 3.8) {
      return Color.lerp(base, pal.text, 0.36)!;
    }
    return base;
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    if (_board == null) {
      if (_loading) {
        // Primera carga: la forma del tablero (tarjetas + tabla), no un texto.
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

    final List<Map<String, Object?>> insights = _insights;
    final List<Map<String, Object?>> accounts = _accounts;
    final List<Map<String, Object?>> projects = _projects;
    final List<Map<String, Object?>> free = _free;
    final List<double> byHour = _byHour;

    final Map<String, Color> accountColors = <String, Color>{
      for (final Map<String, Object?> a in accounts)
        readString(a, 'id', readString(a, 'alias')): _accountColor(a, pal),
    };

    return Column(
      key: const ValueKey<String>('settings-tab-usage'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        // Top toolbar
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: <Widget>[
              Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Flexible(
                    child: Text(
                      'Tablero de consumos · últimos $_days días',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, fontWeight: FontWeight.w700, color: pal.text),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                    decoration: BoxDecoration(
                      color: pal.panel2,
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: pal.line),
                    ),
                    child: Text(
                      'Solo tokens y cupo',
                      style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim),
                    ),
                  ),
                ],
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  for (final int d in const <int>[7, 14, 30])
                    Padding(
                      padding: const EdgeInsets.only(right: 4),
                      child: ChoiceChip(
                        label: Text('${d}d', style: const TextStyle(fontFamily: Orbita.mono, fontSize: 10)),
                        selected: _days == d,
                        onSelected: (bool sel) {
                          if (!sel || _days == d) return;
                          setState(() => _days = d);
                          unawaited(_load());
                        },
                      ),
                    ),
                  const SizedBox(width: 4),
                  // Mismo ancho mientras actualiza (antes cambiaba de texto y
                  // empujaba la barra).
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
        // Refresco fallido: el tablero anterior sigue visible debajo.
        if (_error != null)
          AsyncErrorStrip(
            key: const ValueKey<String>('settings-usage-refresh-error'),
            message: 'No se pudo actualizar el tablero (se muestran los últimos datos): $_error',
            onRetry: _loading ? null : () => unawaited(_load()),
            margin: const EdgeInsets.only(bottom: 12),
          ),
        Expanded(
          child: LayoutBuilder(
            builder: (BuildContext _, BoxConstraints constraints) {
              final bool wide = constraints.maxWidth >= 780;
              final Widget curvesPanel = Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: pal.panel2,
                  borderRadius: BorderRadius.circular(11),
                  border: Border.all(color: pal.line),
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
                          child: Text(
                            'Curvas semanales y proyección',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontFamily: Orbita.sans,
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: pal.text,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    if (accounts.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        child: Center(
                          child: Text(
                            'Sin cuentas con curva semanal activa.',
                            style: TextStyle(fontSize: 12, color: pal.faint),
                          ),
                        ),
                      )
                    else if (wide)
                      Expanded(
                        child: ListView.separated(
                          itemCount: accounts.length,
                          separatorBuilder: (_, _) => const SizedBox(height: 10),
                          itemBuilder: (BuildContext _, int i) =>
                              _buildAccountCurveCard(pal, accounts[i]),
                        ),
                      )
                    else
                      Column(
                        children: <Widget>[
                          for (int i = 0; i < accounts.length; i++) ...<Widget>[
                            if (i > 0) const SizedBox(height: 10),
                            _buildAccountCurveCard(pal, accounts[i]),
                          ],
                        ],
                      ),
                  ],
                ),
              );

              final List<Widget> leftChildren = <Widget>[
                if (insights.isNotEmpty) ...<Widget>[
                  Wrap(
                    spacing: 10,
                    runSpacing: 10,
                    children: <Widget>[
                      for (final Map<String, Object?> ins in insights) _buildInsightCard(pal, ins),
                    ],
                  ),
                  const SizedBox(height: 14),
                ],
                _buildCapacityRecommendation(pal, free, accounts),
                const SizedBox(height: 14),
                if (byHour.isNotEmpty) ...<Widget>[
                  _buildHourlyStrip(pal, byHour),
                  const SizedBox(height: 14),
                ],
                _buildProjectsTable(pal, projects, accountColors),
                if (!wide) ...<Widget>[
                  const SizedBox(height: 14),
                  curvesPanel,
                ],
              ];

              if (!wide) {
                return ListView(children: leftChildren);
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Expanded(
                    flex: 7,
                    child: ListView(children: leftChildren),
                  ),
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

  Widget _buildInsightCard(DesktopPalette pal, Map<String, Object?> ins) {
    // Live `/usage/board` nests localized `{title, text}` under `es` / `en` and uses `level` (`good`/`warn`/`bad`).
    final Map<String, Object?>? loc = widget.lang == 'en'
        ? (asMap(ins['en']) ?? asMap(ins['es']))
        : (asMap(ins['es']) ?? asMap(ins['en']));
    final String rawTitle = loc != null
        ? readString(loc, 'title', _readLabel(ins['title'] ?? ins['label']))
        : _readLabel(ins['title'] ?? ins['label']);
    final String title = _scrubCurrency(rawTitle);
    // Strip any accidental `$` currency figure to strictly enforce zero-$USD rule.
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
      constraints: BoxConstraints(minWidth: 185, maxWidth: isNarrative ? 310 : 220),
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: pal.panel2,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: accent.withValues(alpha: pal.isLight ? 0.6 : 0.45)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              title,
              style: TextStyle(
                fontFamily: isNarrative ? Orbita.sans : Orbita.mono,
                fontSize: isNarrative ? 11 : 10,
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
                fontSize: isNarrative ? 11 : 14.5,
                fontWeight: isNarrative ? FontWeight.w400 : FontWeight.w700,
                height: isNarrative ? 1.38 : 1.2,
                color: isNarrative ? pal.text : accent,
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
    List<Map<String, Object?>> free,
    List<Map<String, Object?>> accounts,
  ) {
    final Map<String, String> friendlyNames = <String, String>{
      for (final Map<String, Object?> a in accounts)
        if (readString(a, 'id').isNotEmpty)
          readString(a, 'id'): '${readString(a, 'cli')} · ${readString(a, 'alias', readString(a, 'id'))}'.trim(),
    };
    final List<Map<String, Object?>> candidates = free.isNotEmpty ? free : accounts;
    final List<Map<String, Object?>> open = candidates
        .where((Map<String, Object?> a) => a['blocked'] != true)
        .toList();
    final List<Map<String, Object?>> blocked = candidates
        .where((Map<String, Object?> a) => a['blocked'] == true)
        .toList();

    return Container(
      key: const ValueKey<String>('usage-where-capacity'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: pal.panel2,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: pal.done.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.bolt_rounded, size: 15, color: pal.done),
              const SizedBox(width: 6),
              Text(
                'Dónde hay cupo',
                style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, fontWeight: FontWeight.w700, color: pal.text),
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
                for (final Map<String, Object?> a in open.take(6))
                  Builder(builder: (BuildContext _) {
                    final String acctId = readString(a, 'account', readString(a, 'id'));
                    final String label = readString(
                      a,
                      'label',
                      readString(a, 'alias', friendlyNames[acctId] ?? acctId),
                    );
                    final int avail = a['left'] is num
                        ? (a['left']! as num).round().clamp(0, 100)
                        : (100 -
                                readInt(
                                  a,
                                  'pct',
                                  readInt(
                                    asMap(a['week']) ?? const <String, Object?>{},
                                    'percent',
                                    readInt(asMap(a['week']) ?? const <String, Object?>{}, 'pct'),
                                  ),
                                ))
                            .clamp(0, 100);
                    final String reset = _readLabel(a['resetLabel'] ?? asMap(a['week'])?['resetLabel']);
                    final Color c = avail >= 40 ? pal.done : (avail >= 15 ? pal.waiting : pal.err);
                    return Container(
                      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                      decoration: BoxDecoration(
                        color: c.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: c.withValues(alpha: 0.45)),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(label, style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, fontWeight: FontWeight.w700, color: pal.text)),
                          const SizedBox(width: 6),
                          Text('$avail% libre', style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w700, color: c)),
                          if (reset.isNotEmpty) ...<Widget>[
                            const SizedBox(width: 5),
                            Text('· $reset', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
                          ],
                        ],
                      ),
                    );
                  }),
              ],
            ),
          if (blocked.isNotEmpty) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              'Bloqueadas temporalmente: ${blocked.map((Map<String, Object?> b) => readString(b, 'label', readString(b, 'alias', friendlyNames[readString(b, 'account')] ?? readString(b, 'account')))).join(', ')}',
              style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.waiting),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildHourlyStrip(DesktopPalette pal, List<double> byHour) {
    final List<double> slice = byHour.length > 48 ? byHour.sublist(byHour.length - 48) : byHour;
    final double maxVal = slice.fold<double>(1, math.max);
    return Container(
      key: const ValueKey<String>('usage-hourly-48h'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: pal.panel2,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: pal.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Text(
                'Ritmo últimas 48 horas',
                style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, fontWeight: FontWeight.w700, color: pal.text),
              ),
              const Spacer(),
              Text(
                'Pico ${_fmtTok(maxVal)} tok/h',
                style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim),
              ),
            ],
          ),
          const SizedBox(height: 8),
          SizedBox(
            height: 44,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: <Widget>[
                for (int i = 0; i < slice.length; i++)
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 1),
                      child: Tooltip(
                        message: 'Hace ${slice.length - 1 - i}h: ${_fmtTok(slice[i])} tok',
                        child: Container(
                          height: math.max(3, (slice[i] / maxVal) * 42),
                          decoration: BoxDecoration(
                            color: slice[i] > 0
                                ? pal.brand.withValues(alpha: 0.35 + 0.65 * (slice[i] / maxVal))
                                : pal.line.withValues(alpha: 0.4),
                            borderRadius: BorderRadius.circular(2),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildProjectsTable(
    DesktopPalette pal,
    List<Map<String, Object?>> projects,
    Map<String, Color> accountColors,
  ) {
    final double maxTok = _maxProjectTokens;

    // Material (no Container opaco): el hover/foco de cada fila se ve.
    return LayoutBuilder(
      builder: (BuildContext _, BoxConstraints box) {
        final bool compact = box.maxWidth < 520;
        return Material(
          key: const ValueKey<String>('usage-projects-table'),
          color: pal.panel2,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(8),
            side: BorderSide(color: pal.line),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      flex: 4,
                      child: Text('Proyecto / Sesión', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint)),
                    ),
                    Expanded(
                      flex: 2,
                      child: Text('Tokens', textAlign: TextAlign.right, style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint)),
                    ),
                    if (!compact) ...<Widget>[
                      const SizedBox(width: 12),
                      Expanded(
                        flex: 3,
                        child: Text('Reparto cuentas', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint)),
                      ),
                      const SizedBox(width: 12),
                      SizedBox(
                        width: 84,
                        child: Text('Tendencia', textAlign: TextAlign.right, style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint)),
                      ),
                    ],
                  ],
                ),
              ),
              Divider(height: 1, color: pal.line),
              if (projects.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text('Sin actividad registrada en los últimos $_days días.', style: TextStyle(fontSize: 12, color: pal.faint)),
                )
              else
                for (final Map<String, Object?> p in projects) ...<Widget>[
                  _buildProjectRow(pal, p, maxTok, accountColors),
                  Divider(height: 1, color: pal.line.withValues(alpha: 0.5)),
                ],
            ],
          ),
        );
      },
    );
  }

  Widget _buildProjectRow(
    DesktopPalette pal,
    Map<String, Object?> p,
    double maxTok,
    Map<String, Color> accountColors,
  ) {
    final String key = readString(p, 'id', readString(p, 'name', readString(p, 'project')));
    final String name = readString(p, 'name', readString(p, 'project', key));
    final double tok = readDouble(p, 'newTokens', readDouble(p, 'tokens', readDouble(p, 'total')));
    final int turns = readInt(p, 'turns');
    final int sessionsCount = readInt(p, 'sessions');
    final double hrs = readDouble(p, 'hours');
    final String last = _readLabel(p['lastLabel']);
    final List<Map<String, Object?>> rows = readMapList(p, 'rows');
    final bool expanded = _expandedProjects.contains(key);
    final List<double> spark = _parseSpark(p['spark']);
    final Map<String, Object?> share = asMap(p['share']) ?? const <String, Object?>{};

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        InkWell(
          key: ValueKey<String>('usage-project-row-$key'),
          onTap: rows.isEmpty
              ? null
              : () => setState(() {
                    if (expanded) {
                      _expandedProjects.remove(key);
                    } else {
                      _expandedProjects.add(key);
                    }
                  }),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            child: LayoutBuilder(
              builder: (BuildContext _, BoxConstraints rowBox) {
                final bool compact = rowBox.maxWidth < 496;
                final Widget titleCell = Row(
                  children: <Widget>[
                    if (rows.isNotEmpty)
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
                            name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, fontWeight: FontWeight.w600, color: pal.text),
                          ),
                          if (last.isNotEmpty || turns > 0 || sessionsCount > 0 || hrs > 0)
                            Text(
                              <String>[
                                if (sessionsCount > 0) '$sessionsCount ses.',
                                if (turns > 0) '$turns turnos',
                                if (hrs > 0) '${hrs.toStringAsFixed(1)} h',
                                if (last.isNotEmpty) last,
                              ].join(' · '),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint),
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
                      _fmtTok(tok),
                      style: TextStyle(fontFamily: Orbita.mono, fontSize: 12, fontWeight: FontWeight.w700, color: pal.text),
                    ),
                    const SizedBox(height: 3),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(2),
                      child: SizedBox(
                        height: 4,
                        width: 64,
                        child: LinearProgressIndicator(
                          value: (tok / maxTok).clamp(0.0, 1.0),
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
                            Expanded(child: _buildShareBar(pal, share, accountColors)),
                            const SizedBox(width: 10),
                            SizedBox(
                              width: 64,
                              height: 18,
                              child: _Sparkline(values: spark, color: pal.brand),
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
                    Expanded(flex: 3, child: _buildShareBar(pal, share, accountColors)),
                    const SizedBox(width: 12),
                    SizedBox(
                      width: 84,
                      height: 22,
                      child: _Sparkline(values: spark, color: pal.brand),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
        if (expanded)
          Container(
            color: pal.panel,
            padding: const EdgeInsets.only(left: 28, right: 12, top: 6, bottom: 8),
            child: Column(
              children: <Widget>[
                for (final Map<String, Object?> r in rows)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(
                      children: <Widget>[
                        Expanded(
                          flex: 4,
                          child: Text(
                            _rowLabel(r),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.dim),
                          ),
                        ),
                        Expanded(
                          flex: 2,
                          child: Text(
                            _fmtTok(readDouble(r, 'newTokens', readDouble(r, 'tokens', readDouble(r, 'total')))),
                            textAlign: TextAlign.right,
                            style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.text),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          flex: 3,
                          child: _buildShareBar(pal, asMap(r['share']) ?? const <String, Object?>{}, accountColors),
                        ),
                        const SizedBox(width: 12),
                        SizedBox(
                          width: 84,
                          height: 16,
                          child: _Sparkline(values: _parseSpark(r['spark']), color: pal.working),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildShareBar(DesktopPalette pal, Map<String, Object?> share, Map<String, Color> colors) {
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
    return ClipRRect(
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
    );
  }

  Widget _buildAccountCurveCard(DesktopPalette pal, Map<String, Object?> acc) {
    final String cli = readString(acc, 'cli');
    final String alias = readString(acc, 'alias', readString(acc, 'id'));
    final String label = readString(acc, 'label', cli.isNotEmpty ? '$cli · $alias' : alias);
    final Color color = _accountColor(acc, pal);
    final Map<String, Object?> week = asMap(acc['week']) ?? const <String, Object?>{};
    final Map<String, Object?> h5 = asMap(acc['h5']) ?? const <String, Object?>{};
    final int pct = (week['percent'] is num
            ? (week['percent']! as num).round()
            : readInt(week, 'pct', readInt(acc, 'percent', readInt(acc, 'pct'))))
        .clamp(0, 100);
    final int h5Pct = (h5['percent'] is num ? (h5['percent']! as num).round() : readInt(h5, 'pct')).clamp(0, 100);
    final double? atReset = week['atReset'] is num ? (week['atReset']! as num).toDouble() : null;
    final String reset = _readLabel(week['resetLabel']);
    final String outLabel = _readLabel(week['outLabel']);
    final bool stale = week['stale'] == true;
    final bool estimated = week['estimated'] == true;

    final List<double> points = <double>[
      if (week['curve'] is List)
        for (final Object? pt in week['curve']! as List<Object?>)
          if (pt is num)
            pt.toDouble()
          else if (pt is Map && pt['y'] is num)
            (pt['y']! as num).toDouble()
          else if (pt is List && pt.length >= 2 && pt[1] is num)
            (pt[1]! as num).toDouble(),
    ];

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: pal.panel,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: color.withValues(alpha: 0.45)),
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
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, fontWeight: FontWeight.w700, color: pal.text),
                ),
              ),
              Text(
                '$pct%',
                style: TextStyle(
                  fontFamily: Orbita.mono,
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: pct >= 90 ? pal.err : (pct >= 70 ? pal.waiting : color),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          SizedBox(
            height: 54,
            child: CustomPaint(
              painter: _WeeklyCurvePainter(
                points: points.isEmpty ? <double>[0, pct.toDouble()] : points,
                color: color,
                gridColor: pal.line,
                warnColor: pal.err,
              ),
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 3,
            children: <Widget>[
              if (reset.isNotEmpty)
                Text('Reset: $reset', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
              if (outLabel.isNotEmpty)
                Text('Proyección: $outLabel', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.waiting))
              else if (atReset != null && atReset > 0)
                Text('Al reinicio: ≈${atReset.round()}%', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
              if (h5.isNotEmpty && h5Pct > 0)
                Text('5h: $h5Pct%', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
              if (estimated)
                Text('estimado', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint)),
              if (stale)
                Text('desactualizado', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.waiting)),
            ],
          ),
        ],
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

  static List<double> _extractByHour(Map<String, Object?> board, List<Map<String, Object?>> projects) {
    if (board['byHour'] is List) {
      final List<double> direct = <double>[
        for (final Object? v in board['byHour']! as List<Object?>)
          if (v is num) v.toDouble() else 0,
      ];
      if (direct.isNotEmpty) return direct;
    }
    final List<double> sum = List<double>.filled(48, 0);
    bool any = false;
    for (final Map<String, Object?> p in projects) {
      for (final Map<String, Object?> r in readMapList(p, 'rows')) {
        final Object? raw = r['byHour'];
        if (raw is List && raw.isNotEmpty) {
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

  static List<double> _parseSpark(Object? raw) {
    if (raw is! List) return const <double>[];
    return <double>[
      for (final Object? v in raw)
        if (v is num) v.toDouble() else 0,
    ];
  }
}

class _Sparkline extends StatelessWidget {
  const _Sparkline({required this.values, required this.color});

  final List<double> values;
  final Color color;

  @override
  Widget build(BuildContext context) {
    if (values.isEmpty) return const SizedBox.shrink();
    final double maxV = values.fold<double>(1, math.max);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: <Widget>[
        for (final double v in values)
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 0.7),
              child: Container(
                height: math.max(2, (v / maxV) * 20),
                decoration: BoxDecoration(
                  color: v > 0 ? color.withValues(alpha: 0.8) : color.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(1.5),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _WeeklyCurvePainter extends CustomPainter {
  _WeeklyCurvePainter({
    required this.points,
    required this.color,
    required this.gridColor,
    required this.warnColor,
  });

  final List<double> points;
  final Color color;
  final Color gridColor;
  final Color warnColor;

  @override
  void paint(Canvas canvas, Size size) {
    final Paint grid = Paint()
      ..color = gridColor.withValues(alpha: 0.65)
      ..strokeWidth = 0.8;
    // 50% and 100% guide lines
    canvas.drawLine(Offset(0, size.height * 0.5), Offset(size.width, size.height * 0.5), grid);
    canvas.drawLine(
      Offset(0, 1),
      Offset(size.width, 1),
      Paint()
        ..color = warnColor.withValues(alpha: 0.45)
        ..strokeWidth = 0.9,
    );
    if (points.length < 2) return;
    final Path line = Path();
    final Path fill = Path();
    for (int i = 0; i < points.length; i++) {
      final double x = (i / (points.length - 1)) * size.width;
      final double y = size.height - (points[i].clamp(0.0, 100.0) / 100.0) * (size.height - 2) - 1;
      if (i == 0) {
        line.moveTo(x, y);
        fill.moveTo(x, size.height);
        fill.lineTo(x, y);
      } else {
        line.lineTo(x, y);
        fill.lineTo(x, y);
      }
    }
    fill.lineTo(size.width, size.height);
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
  }

  @override
  bool shouldRepaint(_WeeklyCurvePainter old) =>
      old.points != points || old.color != color || old.gridColor != gridColor;
}
