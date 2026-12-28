import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../core/api/api_client.dart';
import '../../core/connection.dart';
import '../../core/locator.dart';
import '../../core/models/usage_limits.dart';
import '../../core/polling/app_visibility.dart';
import '../../core/polling/poller.dart';
import '../../core/util/clock.dart';
import '../../ui/theme.dart';
import '../new_session/wizard_api.dart';
import 'segmented_quota_bar.dart';
import 'usage_logos.dart';

// The «Consumos» tab of the side panel: theme-aware mobile/side-panel summary
// with 20-segment quota bars, real freshness age, and zero money totals.

class _UsageColors {
  const _UsageColors({
    required this.panel,
    required this.panel2,
    required this.line,
    required this.track,
    required this.text,
    required this.dim,
    required this.faint,
    required this.brand,
    required this.green,
    required this.amber,
    required this.red,
  });

  final Color panel;
  final Color panel2;
  final Color line;
  final Color track;
  final Color text;
  final Color dim;
  final Color faint;
  final Color brand;
  final Color green;
  final Color amber;
  final Color red;

  factory _UsageColors.of(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final bool light = theme.brightness == Brightness.light;
    if (light) {
      return const _UsageColors(
        panel: Color(0xFFFFFFFF),
        panel2: Color(0xFFF3F5F9),
        line: Color(0xFFD5DCE8),
        track: Color(0xFFD5DCE8),
        text: Color(0xFF141822),
        dim: Color(0xFF475063),
        faint: Color(0xFF566075),
        brand: Color(0xFF5945D6),
        green: Color(0xFF187A4E),
        amber: Color(0xFF9A6100),
        red: Color(0xFFB4232C),
      );
    }
    return const _UsageColors(
      panel: Color(0xFF171B24),
      panel2: Color(0xFF121722),
      line: Color(0xFF2A303E),
      track: Color(0xFF343D4F),
      text: Color(0xFFEAF0FB),
      dim: Color(0xFF9AA4B8),
      // WCAG 2.2 AA (>= 4.5:1 on both #171B24 and #121722).
      faint: Color(0xFF838EA3),
      brand: Color(0xFFAD9CFF),
      green: Color(0xFF8ACEAC),
      amber: Color(0xFFE6BA75),
      red: Color(0xFFE08A8A),
    );
  }
}

/// What the web keeps in `SB_LIMITS` (and localStorage): the last accounts and
/// when they were read. Shared by every [UsageSummary] while the app lives.
class UsageCache {
  UsageCache._();

  static List<UsageAccount>? accounts;

  /// When [accounts] were read (milliseconds since epoch).
  static int? at;

  /// When the desktop read those quotas from the providers, on this phone's
  /// clock (the answer says how many seconds ago: `limitsAge`).
  static int? readAt;

  /// The provider refused the last read (`limitsError`): [accounts] are the last
  /// good ones.
  static bool failed = false;

  /// Clock (tests drive it).
  static NowMs now = systemNowMs;

  /// Test hook.
  @visibleForTesting
  static void reset() {
    accounts = null;
    at = null;
    readAt = null;
    failed = false;
    now = systemNowMs;
  }
}

/// The "Consumos" tab of the side panel.
class UsageSummary extends StatefulWidget {
  const UsageSummary({super.key});

  /// Re-read at most once a minute (`limits()`), 15 s after a failure.
  static const Duration refresh = Duration(seconds: 60);
  static const Duration retry = Duration(seconds: 15);

  /// The desktop was still reading the quotas when it answered: ask again soon.
  static const Duration pending = Duration(seconds: 4);

  /// How often «hace N s» is repainted (only when its text changes).
  static const Duration ageEvery = Duration(seconds: 10);

  @override
  State<UsageSummary> createState() => _UsageSummaryState();
}

class _UsageSummaryState extends State<UsageSummary> {
  late final Poller _poller = Poller(interval: UsageSummary.refresh, task: _tick);
  AppVisibility? _visibility;
  String _signature = '';
  String _openId = '';
  bool _firstLoadFailed = false;

  /// «% usado · hace 40 s» (the heading's right side) and the refresh busy flag.
  final ValueNotifier<String> _age = ValueNotifier<String>(_Head.used);
  final ValueNotifier<bool> _busy = ValueNotifier<bool>(false);
  Timer? _ageTimer;
  bool _force = false;

  @override
  void initState() {
    super.initState();
    _signature = _sig(UsageCache.accounts);
    _visibility = sl.maybe<AppVisibility>();
    _visibility?.addListener(_onVisibility);
    _paintAge();
    if (_visibility?.value ?? true) _watch();
  }

  @override
  void dispose() {
    _visibility?.removeListener(_onVisibility);
    _poller.stop();
    _ageTimer?.cancel();
    _age.dispose();
    _busy.dispose();
    super.dispose();
  }

  void _watch() {
    _poller.start();
    _ageTimer ??= Timer.periodic(UsageSummary.ageEvery, (_) => _paintAge());
  }

  void _onVisibility() {
    if (_visibility!.value) {
      _paintAge();
      _watch();
    } else {
      _poller.stop();
      _ageTimer?.cancel();
      _ageTimer = null;
      _busy.value = false;
    }
  }

  void _paintAge() {
    final int? read = UsageCache.readAt;
    if (read == null) {
      _age.value = _Head.used;
      return;
    }
    final int s = ((UsageCache.now() - read) / 1000).floor().clamp(0, 86400 * 7);
    final String age = s < 5
        ? 'ahora'
        : s < 90
            ? 'hace $s s'
            : s < 3600
                ? 'hace ${s ~/ 60} min'
                : 'hace ${s ~/ 3600} h';
    _age.value = '${UsageCache.failed ? 'sin respuesta' : _Head.used} · $age';
  }

  /// Read the quotas again now (the desktop reads them from the providers).
  void _refresh() {
    if (!_poller.isRunning || _busy.value) return;
    _force = true;
    _busy.value = true;
    _poller.poke();
  }

  static String _sig(List<UsageAccount>? a) =>
      a == null ? '-' : '#${a.map((UsageAccount x) => x.signature).join('\n')}';

  Future<Duration?> _tick() async {
    final bool force = _force;
    _force = false;
    final int? at = UsageCache.at;
    final int age = at == null ? 1 << 40 : UsageCache.now() - at;
    if (!force && age < UsageSummary.refresh.inMilliseconds) {
      return Duration(milliseconds: UsageSummary.refresh.inMilliseconds - age);
    }
    final ComandosApi? api = sl.maybe<Connection>()?.api;
    if (api == null) {
      if (mounted && UsageCache.accounts == null && !_firstLoadFailed) {
        setState(() => _firstLoadFailed = true);
      }
      if (force && mounted) _busy.value = false;
      return UsageSummary.retry;
    }
    try {
      // `live`: the desktop reads the quotas before answering; `fresh`: manual refresh.
      final Object? json = await api.getJson(
        '/analytics/week',
        query: <String, String>{'offset': '0', 'sidebar': '1', 'live': '1', if (force) 'fresh': '1'},
      );
      final List<UsageAccount>? accounts = parseUsageAccounts(json);
      if (accounts == null) {
        if (mounted && UsageCache.accounts == null && !_firstLoadFailed) {
          setState(() => _firstLoadFailed = true);
        }
        return UsageSummary.retry;
      }
      final Map<Object?, Object?> body = json is Map ? json : const <Object?, Object?>{};
      final Object? read = body['limitsAge'];
      final bool reading = body['refreshing'] == true;
      UsageCache.accounts = accounts;
      final Object? next = body['limitsNext'];
      final Duration wait = reading
          ? UsageSummary.pending
          : next is num
              ? Duration(seconds: (next.round() + 2).clamp(20, 300))
              : UsageSummary.refresh;
      UsageCache.at = UsageCache.now() - UsageSummary.refresh.inMilliseconds + wait.inMilliseconds;
      if (read is num && read >= 0) UsageCache.readAt = UsageCache.now() - (read * 1000).round();
      UsageCache.failed = body['limitsError'] is String;
      if (mounted) _paintAge();
      final String sig = _sig(accounts);
      if (mounted && (sig != _signature || _firstLoadFailed)) {
        setState(() {
          _signature = sig;
          _firstLoadFailed = false;
          if (!accounts.any((UsageAccount a) => a.id == _openId)) _openId = '';
        });
      }
      return wait;
    } on Object {
      if (mounted && UsageCache.accounts == null && !_firstLoadFailed) {
        setState(() => _firstLoadFailed = true);
      }
      return UsageSummary.retry;
    } finally {
      if (force && mounted) _busy.value = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final _UsageColors c = _UsageColors.of(context);
    final List<UsageAccount>? accounts = UsageCache.accounts;
    final int count = accounts == null || accounts.isEmpty ? 1 : accounts.length;
    return ColoredBox(
      color: c.panel2,
      child: ListView.builder(
        // Clear Android's navigation buttons (edge-to-edge).
        padding: EdgeInsets.only(bottom: 18 + MediaQuery.paddingOf(context).bottom),
        itemCount: 1 + count,
        itemBuilder: (BuildContext context, int index) {
          if (index == 0) return _Head(age: _age, busy: _busy, onRefresh: _refresh, colors: c);
          if (accounts == null) {
            if (_firstLoadFailed) {
              return _ErrorRetry(colors: c, onRetry: _refresh);
            }
            return _Wait('Leyendo el uso…', colors: c);
          }
          if (accounts.isEmpty) return _Wait('Sin límites que mostrar', colors: c);
          final int i = index - 1;
          final UsageAccount a = accounts[i];
          return Padding(
            key: ValueKey<String>(a.id),
            padding: EdgeInsets.fromLTRB(14, i == 0 ? 0 : 10, 14, 0),
            child: UsageCard(
              account: a,
              open: a.id == _openId,
              onToggle: () => setState(() => _openId = _openId == a.id ? '' : a.id),
            ),
          );
        },
      ),
    );
  }
}

/// «USO DE TUS CUENTAS» … «% usado · hace 40 s» and a keyboard-accessible refresh button.
class _Head extends StatelessWidget {
  const _Head({
    required this.age,
    required this.busy,
    required this.onRefresh,
    required this.colors,
  });

  static const String used = '% usado';

  final ValueListenable<String> age;
  final ValueListenable<bool> busy;
  final VoidCallback onRefresh;
  final _UsageColors colors;

  /// The provider refused the last read, or nothing new for three minutes.
  static bool _old() {
    final int? read = UsageCache.readAt;
    return UsageCache.failed || (read != null && UsageCache.now() - read > 180000);
  }

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
        child: Row(
          children: <Widget>[
            Flexible(
              child: Semantics(
                header: true,
                child: Text(
                  'USO DE TUS CUENTAS',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: Orbita.mono,
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 1.4,
                    height: 1.1,
                    color: colors.dim,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: ValueListenableBuilder<String>(
                valueListenable: age,
                builder: (BuildContext context, String text, Widget? _) => Text(
                  text,
                  textAlign: TextAlign.right,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: Orbita.mono,
                    fontSize: 10.5,
                    height: 1.1,
                    color: _old() ? colors.amber : colors.faint,
                    fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ),
            const SizedBox(width: 4),
            ValueListenableBuilder<bool>(
              valueListenable: busy,
              builder: (BuildContext context, bool reading, Widget? _) => Tooltip(
                message: 'Actualizar límites',
                child: Semantics(
                  button: true,
                  enabled: !reading,
                  label: 'Actualizar límites',
                  child: Material(
                    color: Colors.transparent,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      key: const ValueKey<String>('usage-refresh'),
                      onTap: reading ? null : onRefresh,
                      child: SizedBox(
                        width: 44,
                        height: 44,
                        child: Center(
                          child: reading
                              ? SizedBox(
                                  width: 14,
                                  height: 14,
                                  child: CircularProgressIndicator(strokeWidth: 1.8, color: colors.brand),
                                )
                              : Icon(Icons.refresh_rounded, size: 17, color: colors.dim),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      );
}

class _Wait extends StatelessWidget {
  const _Wait(this.text, {required this.colors});

  final String text;
  final _UsageColors colors;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Text(
          text,
          style: TextStyle(fontFamily: Orbita.mono, fontSize: 12, height: 1.4, color: colors.dim),
        ),
      );
}

class _ErrorRetry extends StatelessWidget {
  const _ErrorRetry({required this.colors, required this.onRetry});

  final _UsageColors colors;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: colors.panel,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: colors.red.withValues(alpha: 0.45)),
          ),
          child: Row(
            children: <Widget>[
              Icon(Icons.cloud_off_rounded, size: 16, color: colors.red),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  'No se pudo leer el uso. Reintentando…',
                  style: TextStyle(fontFamily: Orbita.mono, fontSize: 11.5, height: 1.35, color: colors.text),
                ),
              ),
              const SizedBox(width: 8),
              Material(
                color: colors.brand.withValues(alpha: 0.16),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(7),
                  side: BorderSide(color: colors.brand.withValues(alpha: 0.5)),
                ),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  key: const ValueKey<String>('usage-retry-btn'),
                  onTap: onRetry,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                    child: Text(
                      'Reintentar',
                      style: TextStyle(
                        fontFamily: Orbita.mono,
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: colors.brand,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
}

Color _hex(String? h, Color fallback) {
  if (h == null) return fallback;
  String s = h.substring(1);
  if (s.length == 3 || s.length == 4) s = s.split('').map((String c) => '$c$c').join();
  final int v = int.parse(s, radix: 16);
  return s.length == 6 ? Color(0xFF000000 | v) : Color(((v & 0xFF) << 24) | (v >> 8));
}

/// One account card: logo, CLI and alias, the peak %, a 20-segment meter per quota;
/// tapping or activating via keyboard opens the detail rows.
class UsageCard extends StatelessWidget {
  const UsageCard({super.key, required this.account, required this.open, required this.onToggle});

  final UsageAccount account;
  final bool open;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final _UsageColors c = _UsageColors.of(context);
    final UsageAccount a = account;
    final Color rawAc = _hex(a.colorHex, c.brand);
    final Color ac = ensureContrastColor(rawAc, c.panel, fallbackInk: c.text, minRatio: 4.5);
    final UsageLimit? peak = a.main;
    final List<Widget> rows = <Widget>[
      _nameRow(c, ac, peak),
      if (peak != null)
        for (final UsageLimit l in a.limits)
          _Meter(
            limit: l,
            color: quotaToneColor(usageTone(l.used), normal: ac, warn: c.amber, bad: c.red),
            colors: c,
          )
      else
        _freeNumbers(c),
    ];
    return Semantics(
      button: true,
      expanded: open,
      label: a.semanticsLabel,
      child: Material(
        color: c.panel,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: c.line),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onToggle,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: DefaultTextStyle(
              style: TextStyle(fontFamily: Orbita.mono, fontSize: 12, height: 1.4, color: c.text),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  for (int i = 0; i < rows.length; i++) ...<Widget>[if (i > 0) const SizedBox(height: 10), rows[i]],
                  if (open) _Detail(rows: a.details, colors: c),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _nameRow(_UsageColors c, Color ac, UsageLimit? peak) {
    final UsageAccount a = account;
    final Widget logo = Container(
      width: 24,
      height: 24,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: ac.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: ac.withValues(alpha: 0.32)),
      ),
      child: hasUsageLogo(a.provider)
          ? UsageLogo(a.provider, ink: c.text)
          : Text(
              a.cli.isEmpty ? '?' : String.fromCharCode(a.cli.runes.first),
              style: TextStyle(
                fontFamily: Orbita.mono,
                fontSize: 11,
                fontWeight: FontWeight.w700,
                height: 1,
                color: ac,
              ),
            ),
    );
    final Widget trailing = peak != null
        ? Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: <Widget>[
              Text(
                '${peak.used}%',
                style: TextStyle(
                  fontFamily: Orbita.mono,
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                  height: 1,
                  color: quotaToneColor(usageTone(peak.used), normal: c.text, warn: c.amber, bad: c.red),
                  fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                ),
              ),
              const SizedBox(height: 3),
              Text(
                a.mainCaption,
                key: const ValueKey<String>('usage-main-caption'),
                style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, height: 1.2, color: c.faint),
              ),
            ],
          )
        : Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
            decoration: BoxDecoration(
              color: c.green.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(5),
            ),
            child: Text(
              'SIN CUOTA',
              style: TextStyle(
                fontFamily: Orbita.mono,
                fontSize: 9.5,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.57,
                height: 1,
                color: c.green,
              ),
            ),
          );
    return Row(
      children: <Widget>[
        logo,
        const SizedBox(width: 9),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                a.cli,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, height: 1.25),
              ),
              const SizedBox(height: 2),
              Text(
                a.alias,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, height: 1.3, color: c.dim),
              ),
            ],
          ),
        ),
        const SizedBox(width: 9),
        trailing,
      ],
    );
  }

  /// Sessions and tokens of the week (two balanced columns, zero money shown).
  Widget _freeNumbers(_UsageColors c) {
    Widget cell(String value, String label) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                height: 1.2,
                fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
              ),
            ),
            const SizedBox(height: 2),
            Text(label, style: TextStyle(fontSize: 10.5, height: 1.3, color: c.dim)),
          ],
        );
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Expanded(child: cell(account.sessions, 'sesiones · semana')),
        const SizedBox(width: 12),
        Expanded(child: cell(account.tokens, 'tokens · semana')),
      ],
    );
  }
}

/// Name (76 px) · 20-segment bar · value (min 38 px), reset line aligned at 84 px.
class _Meter extends StatelessWidget {
  const _Meter({required this.limit, required this.color, required this.colors});

  final UsageLimit limit;
  final Color color;
  final _UsageColors colors;

  @override
  Widget build(BuildContext context) {
    final UsageTone tone = usageTone(limit.used);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            SizedBox(
              width: 76,
              child: Text(
                limit.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, height: 1.3, color: colors.dim),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: SegmentedQuotaBar(
                lit: limit.segments,
                fillColor: color,
                trackColor: colors.track,
                height: 6,
                gap: 1.5,
                radius: 1.5,
              ),
            ),
            const SizedBox(width: 8),
            ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 38),
              child: Text(
                '${limit.used}%',
                textAlign: TextAlign.right,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
                  height: 1.3,
                  color: quotaToneColor(tone, normal: colors.text, warn: colors.amber, bad: colors.red),
                  fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 3),
        Padding(
          padding: const EdgeInsets.only(left: 84),
          child: Text(limit.resetLine, style: TextStyle(fontSize: 10.5, height: 1.3, color: colors.faint)),
        ),
      ],
    );
  }
}

/// The open card's key/value rows.
class _Detail extends StatelessWidget {
  const _Detail({required this.rows, required this.colors});

  final List<(String, String)> rows;
  final _UsageColors colors;

  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.only(top: 12),
        padding: const EdgeInsets.only(top: 12),
        decoration: BoxDecoration(border: Border(top: BorderSide(color: colors.line))),
        child: Table(
          columnWidths: const <int, TableColumnWidth>{0: IntrinsicColumnWidth(), 1: FlexColumnWidth()},
          children: <TableRow>[
            for (int i = 0; i < rows.length; i++)
              TableRow(
                children: <Widget>[
                  Padding(
                    padding: EdgeInsets.only(right: 12, top: i == 0 ? 0 : 4),
                    child: Text(rows[i].$1, style: TextStyle(fontSize: 11.5, height: 1.4, color: colors.dim)),
                  ),
                  Padding(
                    padding: EdgeInsets.only(top: i == 0 ? 0 : 4),
                    child: Text(
                      rows[i].$2,
                      style: TextStyle(
                        fontSize: 11,
                        height: 1.4,
                        fontWeight: FontWeight.w500,
                        color: colors.text,
                        fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ],
              ),
          ],
        ),
      );
}
