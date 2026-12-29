import 'json_read.dart';

// Pure Dart port of the «Consumos» cards of the side panel
// (crates/comandos-web-view/src/command_sidebar.rs: acc_limits, limits_html,
// limit_detail, token_text, hours, tone). Source: the `accounts` of
// `GET /analytics/week?offset=0&sidebar=1`.
//
// Owner rule: no money anywhere. `measured.costUsd` («costo · semana», «Costo
// semana») is never read, even though the server sends it.

/// What a meter measures: the week, one model's weekly cap, the month (Codex's
/// Free plan) or the 5-hour block.
enum UsageKind { week, model, month, h5 }

/// One quota meter of an account («Semana», each model's weekly cap, «Mes», «5 horas»).
class UsageLimit {
  const UsageLimit({required this.name, required this.used, this.left = '', this.reset = '', this.kind = UsageKind.week});

  final String name;
  final UsageKind kind;

  /// Percent used, rounded half up and clamped to 0…100.
  final int used;

  /// «6d 11h» (time until the reset), or empty.
  final String left;

  /// «sáb 28 nov, 02:00» (when it resets), or empty.
  final String reset;

  /// The line under the meter.
  String get resetLine => left.isNotEmpty ? 'se reinicia en $left' : 'sin reinicio reportado';

  /// The detail row value: «6% · reinicia sáb 28 nov, 02:00».
  String get detail {
    final String r = reset.isNotEmpty
        ? 'reinicia $reset'
        : left.isNotEmpty
            ? 'se reinicia en $left'
            : 'sin reinicio reportado';
    return '$used% · $r';
  }

  /// Lit segments of the 20-segment bar.
  int get segments => (used / 5 + .5).floor();

  /// Expected fraction (`0.02..0.98`) of the quota window already elapsed,
  /// inferred from [left] (e.g. `6d 11h` in a 7-day cycle or `3h 20m` in a
  /// 5-hour block). Null when no countdown is reported.
  double? get paceFraction {
    if (left.isEmpty) return null;
    final double totalHours = switch (kind) {
      UsageKind.week || UsageKind.model => 168.0,
      UsageKind.month => 720.0,
      UsageKind.h5 => 5.0,
    };
    final double? remHours = _parseLeftHours(left);
    if (remHours == null || remHours < 0 || remHours > totalHours * 1.1) return null;
    final double elapsed = (totalHours - remHours) / totalHours;
    return elapsed.clamp(0.02, 0.98);
  }

  @override
  bool operator ==(Object other) =>
      other is UsageLimit && other.name == name && other.used == used && other.left == left && other.reset == reset;

  @override
  int get hashCode => Object.hash(name, used, left, reset);
}

/// Severity of a percentage: `bad` ≥ 90, `warn` ≥ 70.
enum UsageTone { normal, warn, bad }

UsageTone usageTone(num u) => u >= 90
    ? UsageTone.bad
    : u >= 70
        ? UsageTone.warn
        : UsageTone.normal;

/// Dual-coded status label so severity is never conveyed by color alone.
({String label, UsageTone tone}) usageStatusBadge({required int used, int h5Used = 0}) {
  if (h5Used >= 90) return (label: '5h llena', tone: UsageTone.bad);
  if (used >= 90) return (label: 'Crítico', tone: UsageTone.bad);
  if (used >= 70 || h5Used >= 75) return (label: 'Alto', tone: UsageTone.warn);
  return (label: 'OK', tone: UsageTone.normal);
}

/// Translates raw provider `limitsError` strings (HTTP 429, auth, timeouts)
/// into concise, actionable Spanish copy for banners.
String formatProviderError(String? raw) {
  final String t = (raw ?? '').trim();
  if (t.isEmpty) return 'El proveedor no respondió la última consulta; mostrando la última lectura válida.';
  final String low = t.toLowerCase();
  if (low.contains('429') || low.contains('rate') || low.contains('too many')) {
    return 'El proveedor limitó consultas temporalmente (HTTP 429); mostrando la última lectura válida.';
  }
  if (low.contains('401') || low.contains('403') || low.contains('auth') || low.contains('token') || low.contains('expired')) {
    return 'Sesión o credenciales vencidas con el proveedor; vuelve a autenticar esa cuenta.';
  }
  if (low.contains('timeout') || low.contains('timed out') || low.contains('connect') || low.contains('network')) {
    return 'Sin respuesta de red del proveedor (timeout); mostrando la última lectura válida.';
  }
  return t.length > 120 ? '${t.substring(0, 119)}…' : t;
}

/// Picks the best account to use right now (lowest effective pressure taking
/// both the active 5-hour block and weekly/monthly quota into account).
UsageAccount? pickBestAccount(List<UsageAccount> accounts) {
  UsageAccount? best;
  int bestScore = 1 << 30;
  for (final UsageAccount a in accounts) {
    if (a.free) continue;
    final int w = a.main?.used ?? 0;
    final int h5 = a.h5?.used ?? 0;
    // Heavily penalize an almost-full 5h block since it blocks work immediately.
    final int score = (h5 >= 90 ? 1000 : 0) + (w >= 95 ? 500 : 0) + (h5 * 2) + w;
    if (score < bestScore) {
      bestScore = score;
      best = a;
    }
  }
  return best;
}

/// Sorts accounts so urgent/high-risk accounts bubble to the top, followed by
/// descending weekly usage, with metered-only (`free`) accounts at the bottom.
int compareUsageRisk(UsageAccount a, UsageAccount b) {
  if (a.free != b.free) return a.free ? 1 : -1;
  final int aUrgent = (a.h5?.used ?? 0) >= 90 ? 2 : ((a.main?.used ?? 0) >= 90 ? 1 : 0);
  final int bUrgent = (b.h5?.used ?? 0) >= 90 ? 2 : ((b.main?.used ?? 0) >= 90 ? 1 : 0);
  if (aUrgent != bUrgent) return bUrgent.compareTo(aUrgent);
  final int aPressure = (a.main?.used ?? 0) > (a.h5?.used ?? 0) ? (a.main?.used ?? 0) : (a.h5?.used ?? 0);
  final int bPressure = (b.main?.used ?? 0) > (b.h5?.used ?? 0) ? (b.main?.used ?? 0) : (b.h5?.used ?? 0);
  if (aPressure != bPressure) return bPressure.compareTo(aPressure);
  return a.alias.compareTo(b.alias);
}

/// One card.
class UsageAccount {
  const UsageAccount({
    required this.id,
    required this.provider,
    required this.cli,
    required this.alias,
    this.color = '',
    this.limits = const <UsageLimit>[],
    this.today = '—',
    this.week = '—',
    this.plan = '',
    this.sessions = '—',
    this.tokens = '—',
    this.models = '—',
  });

  /// Null for rows without a string `id` (the web skips them).
  static UsageAccount? fromJson(Map<String, Object?> a) {
    final Object? id = a['id'];
    if (id is! String) return null;
    final Map<String, Object?> measured = asMap(a['measured']) ?? const <String, Object?>{};
    final Object? models = measured['models'];
    final String modelText = models is List ? models.map(_txt).join(' · ') : '';
    return UsageAccount(
      id: id,
      provider: _txt(a['provider']),
      cli: _txt(a['cli']),
      alias: _txt(a['alias']),
      color: _txt(a['color']),
      limits: accountLimits(a),
      today: hours(a['hoy']),
      week: hours(a['sem']),
      plan: _yes(a['plan']) ? _txt(a['plan']) : '',
      sessions: _measured(measured['sessions']) == null ? '—' : numText(_measured(measured['sessions'])!),
      tokens: tokenText(measured['tokens']),
      models: modelText.isEmpty ? '—' : modelText,
    );
  }

  final String id;
  final String provider;
  final String cli;
  final String alias;

  /// `#rrggbb` (validated by [colorHex]).
  final String color;
  final List<UsageLimit> limits;

  /// «2.8 h · 12 ses» (or «—»).
  final String today;
  final String week;
  final String plan;

  /// Free cards («sin cuota»): sessions and tokens of the week.
  final String sessions;
  final String tokens;

  /// «claude-fable-5-1 · claude-opus-5-5» (detail of a free card).
  final String models;

  /// No quota reported: the «sin cuota» card.
  bool get free => limits.isEmpty;

  /// Active 5-hour block meter when reported.
  UsageLimit? get h5 {
    for (final UsageLimit l in limits) {
      if (l.kind == UsageKind.h5) return l;
    }
    return null;
  }

  /// The highest meter; null on a free card.
  UsageLimit? get peak {
    UsageLimit? best;
    for (final UsageLimit l in limits) {
      if (best == null || l.used >= best.used) best = l;
    }
    return best;
  }

  /// The big number: the weekly limit, the one that matters most; without one,
  /// the monthly (Codex Free); if that primary window is 0% (e.g. just reset on
  /// a huge Ultra pool) while another active meter (like 5h) is >0%, surface
  /// the active peak so the card never looks stuck at 0%. Null on a free card.
  UsageLimit? get main {
    UsageLimit? primary;
    for (final UsageKind k in const <UsageKind>[UsageKind.week, UsageKind.month]) {
      for (final UsageLimit l in limits) {
        if (l.kind == k) {
          primary = l;
          break;
        }
      }
      if (primary != null) break;
    }
    if (primary != null) {
      if (primary.used == 0) {
        final UsageLimit? p = peak;
        if (p != null && p.used > 0) return p;
      }
      return primary;
    }
    return peak;
  }

  /// The caption under the big number: «semana», «mes», «5 h» or «más alto».
  String get mainCaption => switch (main?.kind) {
        UsageKind.week => 'semana',
        UsageKind.month => 'mes',
        UsageKind.h5 => '5 h',
        null => '',
        _ => 'más alto',
      };

  /// The account colour when it is a valid hex colour (`#rgb`, `#rgba`,
  /// `#rrggbb`, `#rrggbbaa`), else null (the theme's brand).
  String? get colorHex {
    final String v = color;
    if (!v.startsWith('#') || !<int>[4, 5, 7, 9].contains(v.length)) return null;
    return RegExp(r'^#[0-9a-fA-F]+$').hasMatch(v) ? v : null;
  }

  /// Accessible summary: «Claude main: 6% usado» / «… consumo medido».
  String get semanticsLabel =>
      '$cli $alias: ${main == null ? 'consumo medido' : '${main!.used}% usado ($mainCaption)'}';

  /// Rows of the detail block (no money: «Costo semana» is left out).
  List<(String, String)> get details => <(String, String)>[
        for (final UsageLimit l in limits) (l.name, l.detail),
        if (limits.isEmpty) ('Modelo', models) else ...<(String, String)>[('Hoy', today), ('Semana', week)],
        if (plan.isNotEmpty) ('Plan', plan),
      ];

  /// Same visible content (used to skip repaints when a poll brings nothing new).
  String get signature =>
      '$id|$provider|$cli|$alias|$color|${limits.map((UsageLimit l) => '${l.name}:${l.used}:${l.left}:${l.reset}').join(',')}|$today|$week|$plan|$sessions|$tokens|$models';
}

/// `acc_limits(a)`: the week, every model's weekly cap (`models` from the live
/// view; else the tightest, `model`), the month (Codex Free) and the 5-hour block.
List<UsageLimit> accountLimits(Map<String, Object?> a) {
  final List<(UsageKind, String, Object?, Object?, Object?)> raw = <(UsageKind, String, Object?, Object?, Object?)>[];
  if (a['week'] != null) raw.add((UsageKind.week, 'Semana', a['week'], a['left'], a['reset']));
  final Object? listed = a['models'];
  final List<Object?> models = listed is List && listed.isNotEmpty ? listed : <Object?>[a['model']];
  for (final Object? model in models) {
    if (!_yes(model) || model is! Map) continue;
    final Map<String, Object?> m = model.cast<String, Object?>();
    raw.add((UsageKind.model, _txt(m['n']), m['v'], m['left'] ?? a['left'], m['reset'] ?? a['reset']));
  }
  final Object? month = a['month'];
  if (_yes(month) && month is Map) {
    final Map<String, Object?> m = month.cast<String, Object?>();
    raw.add((UsageKind.month, 'Mes', m['v'], m['left'], m['reset']));
  }
  if (a['h5'] != null) raw.add((UsageKind.h5, '5 horas', a['h5'], a['h5Left'], a['h5Reset']));
  return <UsageLimit>[
    for (final (UsageKind k, String n, Object? u, Object? left, Object? reset) in raw)
      if (u is num && u.isFinite)
        UsageLimit(
          name: n,
          kind: k,
          used: (u + .5).floor().clamp(0, 100),
          left: _yes(left) ? _txt(left) : '',
          reset: _yes(reset) ? _txt(reset) : '',
        ),
  ];
}

/// `hours(d)`: «2.8 h · 12 ses», or «—».
String hours(Object? d) {
  if (d is! Map) return '—';
  final Object? h = d['h'];
  if (h is! num || !h.isFinite) return '—';
  final Object? ses = d['ses'];
  return '${h.toStringAsFixed(1)} h · ${ses == null ? '0' : _txt(ses)} ses';
}

/// `token_text(v)`: 6550342854 → «6.6B».
String tokenText(Object? v) {
  final double? n = _measured(v);
  if (n == null) return '—';
  for (final (double scale, String unit) in const <(double, String)>[(1e9, 'B'), (1e6, 'M'), (1000, 'K')]) {
    if (n >= scale) return '${(n / scale).toStringAsFixed(1)}$unit';
  }
  return numText(n);
}

/// JS-like number text: 6.0 → «6», 2.5 → «2.5».
String numText(num n) => n == n.truncate() ? n.toInt().toString() : n.toString();

/// Parses the `accounts` list of `/analytics/week?…&sidebar=1`.
List<UsageAccount>? parseUsageAccounts(Object? json) {
  final Map<String, Object?>? m = asMap(json);
  if (m == null) return null;
  final Object? list = m['accounts'];
  if (list is! List) return const <UsageAccount>[];
  return <UsageAccount>[
    for (final Object? a in list)
      if (asMap(a) != null)
        if (UsageAccount.fromJson(asMap(a)!) case final UsageAccount acc) acc,
  ];
}

double? _parseLeftHours(String raw) {
  double hours = 0;
  bool matched = false;
  for (final RegExpMatch m in RegExp(r'(\d+(?:\.\d+)?)\s*([dhm])', caseSensitive: false).allMatches(raw)) {
    final double? val = double.tryParse(m.group(1)!);
    if (val == null) continue;
    matched = true;
    switch (m.group(2)!.toLowerCase()) {
      case 'd':
        hours += val * 24.0;
      case 'h':
        hours += val;
      case 'm':
        hours += val / 60.0;
    }
  }
  return matched ? hours : null;
}

double? _measured(Object? v) => v is num && v.isFinite && v >= 0 ? v.toDouble() : null;

String _txt(Object? v) => switch (v) {
      null => '',
      String s => s,
      num n => numText(n),
      _ => v.toString(),
    };

bool _yes(Object? v) => switch (v) {
      null => false,
      bool b => b,
      num n => n != 0,
      String s => s.isNotEmpty,
      _ => true,
    };
