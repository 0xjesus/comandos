import 'dart:convert';

import 'package:comandos_mobile/core/api/api_client.dart';
import 'package:comandos_mobile/core/config/credential_store.dart';
import 'package:comandos_mobile/core/config/paired_server.dart';
import 'package:comandos_mobile/core/connection.dart';
import 'package:comandos_mobile/core/locator.dart';
import 'package:comandos_mobile/core/models/usage_limits.dart';
import 'package:comandos_mobile/core/polling/app_visibility.dart';
import 'package:comandos_mobile/features/desktop/desktop_api.dart';
import 'package:comandos_mobile/features/desktop/modals/settings_usage_tab.dart';
import 'package:comandos_mobile/features/usage/usage_summary.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

// `GET /analytics/week?offset=0&sidebar=1` of the live dashboard (21-nov-2026),
// aliases anonymised.
const String weekJson =
    r'''{"accounts":[{"id":"claude:main","provider":"claude","cli":"Claude","alias":"main","color":"#8B7CFF"'''
    r''',"week":6,"model":{"n":"Fable","v":8,"reset":"sáb 28 nov, 01:59","left":"6d 11h"},"h5":null,"reset":'''
    r'''"sáb 28 nov, 02:00","left":"6d 11h","h5Reset":null,"h5Left":null,"hoy":{"h":2.8206555554601884,"tok"'''
    r''':82,"ses":12},"sem":{"h":122.25188416679713,"tok":6.6,"ses":439},"weekUsed":6,"measured":{"sessions"'''
    r''':36,"tokens":6550342854,"costUsd":0.0,"models":["claude-fable-5-1","claude-fable-5-2","claude-haiku-'''
    r'''5-5","claude-opus-5-5","claude-sonnet-5-5"]}},{"id":"claude:work","provider":"claude","cli":"Claude"'''
    r''',"alias":"work","color":"#2fd3c0","week":0,"model":{"n":"Fable","v":0,"reset":"sáb 28 nov, 03:00","l'''
    r'''eft":"6d 12h"},"h5":null,"reset":"sáb 28 nov, 03:00","left":"6d 12h","h5Reset":null,"h5Left":null,"h'''
    r'''oy":{"h":3.1610966666539504,"tok":105,"ses":5},"sem":{"h":46.63217666665713,"tok":1.6,"ses":140},"we'''
    r'''ekUsed":0,"measured":{"sessions":18,"tokens":1593095872,"costUsd":0.0,"models":["claude-fable-5-2","'''
    r'''claude-haiku-5-5","claude-opus-5-5","claude-sonnet-5-5"]}},{"id":"claude:side","provider":"claude","'''
    r'''cli":"Claude","alias":"side","color":"#FF6B5B","week":45,"model":{"n":"Fable","v":53,"reset":"sáb 21'''
    r''' nov, 19:00","left":"4h 8m"},"h5":9,"reset":"sáb 21 nov, 19:00","left":"4h 8m","h5Reset":"sáb 21 nov'''
    r''', 19:40","h5Left":"4h 48m","hoy":{"h":0.1528636111153503,"tok":24,"ses":2},"sem":{"h":18.96893222232'''
    r'''6593,"tok":0.9,"ses":94},"weekUsed":45,"measured":{"sessions":8,"tokens":934631653,"costUsd":0.0,"mo'''
    r'''dels":["claude-fable-5-2","claude-opus-4-8","claude-opus-5-5"]}},{"id":"agy:main","provider":"agy","'''
    r'''cli":"Antigravity","alias":"main","color":"#5BD6A0","week":2,"model":{"n":"Claude·GPT","v":0,"reset"'''
    r''':"mié 25 nov, 10:46","left":"3d 19h"},"h5":0,"reset":"mar 24 nov, 21:08","left":"3d 6h","h5Reset":nu'''
    r'''ll,"h5Left":null,"hoy":{"h":0,"tok":0,"ses":0},"sem":{"h":0,"tok":0.0,"ses":0},"weekUsed":2,"plan":"'''
    r'''Google AI Pro"},{"id":"opencode:main","provider":"opencode","cli":"OpenCode","alias":"main","color":'''
    r'''"#2fd3c0","week":null,"model":null,"h5":null,"measured":{"sessions":143,"tokens":5141109,"costUsd":0'''
    r'''.0,"models":["opencode/big-pickle"]}}]}''';

List<UsageAccount> accounts() => parseUsageAccounts(jsonDecode(weekJson))!;

void main() {
  group('usage model (real /analytics/week)', () {
    test('every model, the month and the 5 h block; the week is the big number', () {
      final List<UsageAccount> a = parseUsageAccounts(<String, Object?>{
        'accounts': <Object?>[
          <String, Object?>{'id': 'claude:main', 'provider': 'claude', 'cli': 'Claude', 'alias': 'main', 'week': 52, 'h5': 95,
            'model': <String, Object?>{'n': 'Fable', 'v': 73},
            'models': <Object?>[<String, Object?>{'n': 'Fable', 'v': 73, 'left': '3d'}, <String, Object?>{'n': 'Opus', 'v': 40}]},
          <String, Object?>{'id': 'codex:main', 'provider': 'codex', 'cli': 'Codex', 'alias': 'main', 'week': null,
            'month': <String, Object?>{'n': 'Mes', 'v': 95, 'left': '25d'}},
        ],
      })!;
      expect(a[0].limits.map((UsageLimit l) => l.name).toList(), <String>['Semana', 'Fable', 'Opus', '5 horas']);
      expect((a[0].main!.used, a[0].mainCaption), (52, 'semana'));
      expect((a[1].main!.used, a[1].mainCaption, a[1].limits.single.resetLine), (95, 'mes', 'se reinicia en 25d'));
    });

    test('limits: Semana, the model cap, 5 horas; rounded and in order', () {
      final List<UsageAccount> a = accounts();
      expect(a.map((UsageAccount x) => x.id).toList(),
          <String>['claude:main', 'claude:work', 'claude:side', 'agy:main', 'opencode:main']);
      final UsageAccount side = a[2];
      expect(side.limits.map((UsageLimit l) => '${l.name} ${l.used}').toList(),
          <String>['Semana 45', 'Fable 53', '5 horas 9']);
      expect(side.peak!.used, 53);
      // The big number is the week (45), not the tightest meter (53).
      expect((side.main!.used, side.mainCaption), (45, 'semana'));
      expect(side.limits[0].resetLine, 'se reinicia en 4h 8m');
      expect(side.limits[2].resetLine, 'se reinicia en 4h 48m');
      expect(side.limits[0].segments, 9);
      expect(a[0].today, '2.8 h · 12 ses');
      expect(a[0].week, '122.3 h · 439 ses');
    });

    test('detail rows: limits with reset date, Hoy, Semana, Plan; never money', () {
      final List<UsageAccount> a = accounts();
      expect(a[0].details, <(String, String)>[
        ('Semana', '6% · reinicia sáb 28 nov, 02:00'),
        ('Fable', '8% · reinicia sáb 28 nov, 01:59'),
        ('Hoy', '2.8 h · 12 ses'),
        ('Semana', '122.3 h · 439 ses'),
      ]);
      expect(a[3].details.last, ('Plan', 'Google AI Pro'));
      final UsageAccount free = a[4];
      expect(free.free, isTrue);
      expect(free.sessions, '143');
      expect(free.tokens, '5.1M');
      expect(free.details, <(String, String)>[('Modelo', 'opencode/big-pickle')]);
      for (final UsageAccount x in a) {
        for (final (String k, String v) in x.details) {
          expect('$k $v', isNot(contains(r'$')));
          expect(k.toLowerCase(), isNot(contains('costo')));
        }
      }
    });

    test('tone, colour and odd values', () {
      expect(usageTone(69), UsageTone.normal);
      expect(usageTone(70), UsageTone.warn);
      expect(usageTone(90), UsageTone.bad);
      expect(accountLimits(<String, Object?>{'week': '90', 'h5': null}), isEmpty);
      expect(accountLimits(<String, Object?>{'week': 999}).single.used, 100);
      expect(accountLimits(<String, Object?>{'week': 44.5}).single.used, 45);
      expect(const UsageAccount(id: 'x', provider: '', cli: '', alias: '', color: '#2fd3c0').colorHex, '#2fd3c0');
      expect(const UsageAccount(id: 'x', provider: '', cli: '', alias: '', color: 'red').colorHex, isNull);
      expect(tokenText(6550342854), '6.6B');
      expect(tokenText(null), '—');
      expect(hours(null), '—');
      expect(parseUsageAccounts(<String, Object?>{'accounts': <Object?>[<String, Object?>{'id': 3}]}), isEmpty);
    });

    test('SettingsUsageTab.extractByHour parses [epochSec, count] tuples into 48h buckets', () {
      const int nowSec = 1798495200;
      final int latestHour = (nowSec ~/ 3600) * 3600;
      final List<Map<String, Object?>> projects = <Map<String, Object?>>[
        <String, Object?>{
          'name': 'ComandOS',
          'rows': <Object?>[
            <String, Object?>{
              'byHour': <Object?>[
                <Object?>[latestHour - 2 * 3600, 1200],
                <Object?>[latestHour, 4500],
                <Object?>[latestHour - 60 * 3600, 9999], // outside 48h window
              ],
            },
          ],
        },
      ];
      final List<double> buckets = SettingsUsageTab.extractByHour(
        const <String, Object?>{},
        projects,
        nowEpochSec: nowSec,
      );
      expect(buckets.length, 48);
      expect(buckets[45], 1200);
      expect(buckets[47], 4500);
      expect(buckets.reduce((double a, double b) => a + b), 5700);
    });
  });

  group('UsageSummary', () {
    late int calls;
    Map<String, String>? query;
    late http.Response Function() answer;

    setUp(() async {
      UsageCache.reset();
      sl.reset();
      calls = 0;
      answer = () => http.Response.bytes(utf8.encode(weekJson), 200,
          headers: <String, String>{'content-type': 'application/json; charset=utf-8'});
      final MockClient client = MockClient((http.Request r) async {
        if (r.url.path == '/analytics/week') {
          query = r.url.queryParameters;
          calls++;
          return answer();
        }
        return http.Response('{"error":"Not found"}', 404);
      });
      final MemoryCredentialStore creds = MemoryCredentialStore()
        ..value = const PairedServer(host: 'mi-equipo.mi-red.ts.net', token: 'TOKEN');
      final Connection connection =
          Connection(creds, apiFactory: (PairedServer s) => ComandosApi(s, client: client));
      await connection.load();
      sl
        ..register<Connection>(connection)
        ..register<AppVisibility>(AppVisibility());
    });

    tearDown(sl.reset);

    Future<void> pump(WidgetTester tester) async {
      UsageCache.now = () => tester.binding.clock.now().millisecondsSinceEpoch;
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(const MaterialApp(home: Scaffold(body: UsageSummary())));
    }

    testWidgets('loading, then one card per account with meters and no money', (WidgetTester tester) async {
      await pump(tester);
      expect(find.text('Leyendo el uso…'), findsOneWidget);
      await tester.pumpAndSettle();
      expect(find.text('USO DE TUS CUENTAS'), findsOneWidget);
      expect(find.text('% usado'), findsOneWidget);
      expect(find.text('Claude'), findsNWidgets(3));
      expect(find.text('Antigravity'), findsOneWidget);
      // The big number is the week (45 %, also its meter), not the Fable cap (53 %).
      expect(find.text('45%'), findsNWidgets(2));
      expect(find.text('53%'), findsOneWidget);
      expect(find.text('5 horas'), findsNWidgets(2));
      expect(find.text('se reinicia en 4h 8m'), findsNWidgets(2));
      expect(find.text('SIN CUOTA'), findsOneWidget);
      expect(find.text('sesiones · semana'), findsOneWidget);
      expect(find.textContaining(r'$'), findsNothing);
      expect(find.textContaining('costo'), findsNothing);
      expect(find.textContaining('Costo'), findsNothing);
      expect(calls, 1);
      expect(query, <String, String>{'offset': '0', 'sidebar': '1', 'live': '1'});
    });

    testWidgets('says how old the quotas are, and ↻ reads them again now', (WidgetTester tester) async {
      String withAge(int age, {bool reading = false}) {
        final Map<String, Object?> body = jsonDecode(weekJson) as Map<String, Object?>;
        body['limitsAge'] = age;
        body['refreshing'] = reading;
        return jsonEncode(body);
      }

      http.Response ok(String body) => http.Response.bytes(utf8.encode(body), 200,
          headers: <String, String>{'content-type': 'application/json; charset=utf-8'});
      answer = () => ok(withAge(20));
      await pump(tester);
      await tester.pumpAndSettle();
      expect(find.text('% usado · hace 20 s'), findsOneWidget);
      // The label keeps counting without asking the server.
      await tester.pump(const Duration(seconds: 21));
      expect(find.text('% usado · hace 40 s'), findsOneWidget);
      expect(calls, 1);
      // ↻: asks now with `fresh`, long before the minute is up.
      answer = () => ok(withAge(0));
      await tester.tap(find.byKey(const ValueKey<String>('usage-refresh')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(calls, 2);
      expect(query, <String, String>{'offset': '0', 'sidebar': '1', 'live': '1', 'fresh': '1'});
      expect(find.text('% usado · ahora'), findsOneWidget);
      // The desktop was still reading: ask again in a few seconds, not in a minute.
      answer = () => ok(withAge(70, reading: true));
      await tester.tap(find.byKey(const ValueKey<String>('usage-refresh')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(calls, 3);
      answer = () => ok(withAge(1));
      await tester.pump(const Duration(seconds: 5));
      await tester.pump(const Duration(milliseconds: 50));
      expect(calls, 4);
      expect(find.text('% usado · ahora'), findsOneWidget);
      // The desktop reads the providers every three minutes: come back then.
      answer = () {
        final Map<String, Object?> body = jsonDecode(withAge(0)) as Map<String, Object?>;
        body['limitsNext'] = 178;
        return ok(jsonEncode(body));
      };
      await tester.pump(const Duration(seconds: 61));
      await tester.pump(const Duration(milliseconds: 50));
      expect(calls, 5);
      await tester.pump(const Duration(seconds: 170));
      expect(calls, 5);
      // The provider refused the read (429): say so; the figures stay.
      answer = () {
        final Map<String, Object?> body = jsonDecode(withAge(200)) as Map<String, Object?>;
        body['limitsError'] = 'HTTP Error 429: Too Many Requests';
        return ok(jsonEncode(body));
      };
      await tester.pump(const Duration(seconds: 11));
      await tester.pump(const Duration(milliseconds: 50));
      expect(calls, 6);
      expect(find.text('sin respuesta · hace 3 min'), findsOneWidget);
      expect(find.text('Claude'), findsNWidgets(3));
    });

    testWidgets('tapping a card opens its detail; tapping again closes it', (WidgetTester tester) async {
      await pump(tester);
      await tester.pumpAndSettle();
      expect(find.text('Hoy'), findsNothing);
      await tester.tap(find.text('side'));
      await tester.pump();
      expect(find.text('Hoy'), findsOneWidget);
      expect(find.text('45% · reinicia sáb 21 nov, 19:00'), findsOneWidget);
      await tester.tap(find.text('side'));
      await tester.pump();
      expect(find.text('Hoy'), findsNothing);
    });

    testWidgets('re-reads once a minute; an unchanged answer rebuilds nothing', (WidgetTester tester) async {
      await pump(tester);
      await tester.pumpAndSettle();
      expect(calls, 1);
      await tester.pump(const Duration(seconds: 30));
      expect(calls, 1);
      int rebuilt = 0;
      debugOnRebuildDirtyWidget = (Element e, bool builtOnce) => rebuilt++;
      await tester.pump(const Duration(seconds: 31));
      await tester.pumpAndSettle();
      debugOnRebuildDirtyWidget = null;
      expect(calls, 2);
      expect(rebuilt, 0);
    });

    testWidgets('a failure shows retry and auto-retries after 15 s; empty list says so', (WidgetTester tester) async {
      answer = () => http.Response('{"error":"Consumos no disponible"}', 503);
      await pump(tester);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('usage-retry-btn')), findsOneWidget);
      expect(find.text('Reintentar'), findsOneWidget);
      answer = () => http.Response('{"accounts":[]}', 200);
      await tester.pump(const Duration(seconds: 16));
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(find.text('Sin límites que mostrar'), findsOneWidget);
    });

    testWidgets('stops polling while the app is hidden', (WidgetTester tester) async {
      await pump(tester);
      await tester.pumpAndSettle();
      sl.get<AppVisibility>().value = false;
      await tester.pump(const Duration(minutes: 3));
      expect(calls, 1);
      sl.get<AppVisibility>().value = true;
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(calls, 2);
    });

    testWidgets('SettingsUsageTab shows 30d monthly quota, honest metered card, 48h strip, and project search',
        (WidgetTester tester) async {
      final int nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final int h = (nowSec ~/ 3600) * 3600;
      final Map<String, Object?> boardPayload = <String, Object?>{
        'now': nowSec,
        'days': List<String>.generate(14, (int i) => '2026-12-${(15 + i).toString().padLeft(2, '0')}'),
        'accounts': <Object?>[
          <String, Object?>{
            'id': 'codex:main',
            'cli': 'Codex',
            'alias': 'main',
            'color': '#10A37F',
            'week': null,
            'month': <String, Object?>{
              'percent': 70,
              'resetLabel': 'en 12d',
              'curve': <double>[20, 45, 70],
            },
          },
          <String, Object?>{
            'id': 'opencode:main',
            'cli': 'OpenCode',
            'alias': 'main',
            'color': '#38BDF8',
            'week': null,
            'month': null,
            'metered': <String, Object?>{'tokens': 5100000, 'sessions': 12},
          },
        ],
        'free': <Object?>[
          <String, Object?>{'account': 'codex:main', 'left': 30, 'resetLabel': 'en 12d', 'blocked': false},
        ],
        'projects': <Object?>[
          <String, Object?>{
            'id': 'comandos',
            'name': 'ComandOS',
            'newTokens': 1200000,
            'sessions': 4,
            'turns': 18,
            'hours': 2.5,
            'spark': List<int>.filled(14, 100),
            'share': <String, Object?>{'codex:main': 1200000},
            'rows': <Object?>[
              <String, Object?>{
                'id': 's1',
                'label': 'sesion-consumos',
                'newTokens': 1200000,
                'byHour': <Object?>[
                  <Object?>[h - 3600, 300000],
                  <Object?>[h, 900000],
                ],
                'spark': List<int>.filled(14, 100),
                'share': <String, Object?>{'codex:main': 1200000},
              },
            ],
          },
          <String, Object?>{
            'id': 'otro',
            'name': 'OtroRepo',
            'newTokens': 40000,
            'sessions': 1,
            'turns': 2,
            'hours': 0.2,
            'spark': List<int>.filled(14, 10),
            'share': <String, Object?>{'opencode:main': 40000},
            'rows': const <Object?>[],
          },
        ],
      };

      final MockClient boardClient = MockClient((http.Request r) async {
        if (r.url.path == '/usage/board') {
          return http.Response.bytes(
            utf8.encode(jsonEncode(boardPayload)),
            200,
            headers: <String, String>{'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response('{}', 404);
      });
      final DesktopApi boardApi = DesktopApi(
        ComandosApi(const PairedServer(host: 'mi-equipo.mi-red.ts.net', token: 'TOKEN'), client: boardClient),
      );

      tester.view.physicalSize = const Size(1100, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SettingsUsageTab(api: boardApi),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Monthly quota & honest metered card (no fake 0%!)
      expect(find.text('70%'), findsOneWidget);
      expect(find.text('mes'), findsOneWidget);
      expect(find.text('Sin cuota'), findsOneWidget);
      expect(find.text('5.1M tokens · 12 sesiones'), findsOneWidget);
      // 48h hourly strip rendered from [epochSec, count] tuples
      expect(find.byKey(const ValueKey<String>('usage-hourly-48h')), findsOneWidget);
      // Live project search filters table
      expect(find.text('OtroRepo'), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey<String>('usage-project-search')), 'ComandOS');
      await tester.pump();
      expect(find.byKey(const ValueKey<String>('usage-project-row-comandos')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('usage-project-row-otro')), findsNothing);
      // Noise badge removed
      expect(find.text('Solo tokens y cupo'), findsNothing);
    });

    test('Bloque 3 helpers: paceFraction, dual-coded badges, 429 copy & best-account ranking', () {
      const UsageLimit weekMid = UsageLimit(name: 'Semana', used: 42, left: '3d 12h', kind: UsageKind.week);
      expect(weekMid.paceFraction, closeTo(0.5, 0.02));
      const UsageLimit h5Hot = UsageLimit(name: '5 horas', used: 92, left: '1h', kind: UsageKind.h5);
      expect(h5Hot.paceFraction, closeTo(0.8, 0.02));

      expect(usageStatusBadge(used: 40, h5Used: 92).label, '5h llena');
      expect(usageStatusBadge(used: 95, h5Used: 20).label, 'Crítico');
      expect(usageStatusBadge(used: 75, h5Used: 10).label, 'Alto');
      expect(usageStatusBadge(used: 30, h5Used: 10).label, 'OK');

      expect(formatProviderError('HTTP 429 too many requests'), contains('429'));
      expect(formatProviderError('401 token expired'), contains('credenciales'));
      expect(formatProviderError('request timed out'), contains('timeout'));

      const UsageAccount hot = UsageAccount(
        id: 'hot',
        provider: 'claude',
        cli: 'Claude',
        alias: 'principal',
        limits: <UsageLimit>[
          UsageLimit(name: 'Semana', used: 88, kind: UsageKind.week),
          UsageLimit(name: '5 horas', used: 95, kind: UsageKind.h5),
        ],
      );
      const UsageAccount calm = UsageAccount(
        id: 'calm',
        provider: 'codex',
        cli: 'Codex',
        alias: 'secundaria',
        limits: <UsageLimit>[
          UsageLimit(name: 'Semana', used: 22, kind: UsageKind.week),
          UsageLimit(name: '5 horas', used: 10, kind: UsageKind.h5),
        ],
      );
      expect(pickBestAccount(<UsageAccount>[hot, calm])?.id, 'calm');
      final List<UsageAccount> byRisk = <UsageAccount>[calm, hot]..sort(compareUsageRisk);
      expect(byRisk.first.id, 'hot');
    });

    testWidgets('Bloque 3: 429 diagnostic banner, Hero, expandable +N más & 200% zoom zero overflow', (WidgetTester tester) async {
      final Map<String, Object?> boardPayload = <String, Object?>{
        'limitsError': 'HTTP 429 rate limit exceeded',
        'insights': <Object?>[],
        'free': <Object?>[
          for (int i = 0; i < 8; i++)
            <String, Object?>{
              'account': 'acc-$i',
              'label': 'Cuenta $i',
              'left': 90 - i * 8,
              'resetLabel': 'lun 10:00',
            },
        ],
        'accounts': <Object?>[
          <String, Object?>{
            'id': 'acc-hot',
            'provider': 'codex',
            'cli': 'Codex',
            'alias': 'caliente',
            'week': <String, Object?>{
              'percent': 84,
              'atReset': 165,
              'resetLabel': 'mar 14:00',
              'stale': true,
              'curve': <double>[10, 40, 84],
            },
            'h5': <String, Object?>{'percent': 92},
          },
        ],
        'projects': <Object?>[],
        'byHour': List<double>.generate(48, (int i) => (i % 6) * 50000.0),
      };
      final MockClient client = MockClient((http.Request req) async => http.Response.bytes(
            utf8.encode(jsonEncode(boardPayload)),
            200,
            headers: <String, String>{'content-type': 'application/json; charset=utf-8'},
          ));
      final DesktopApi api = DesktopApi(
        ComandosApi(const PairedServer(host: 'mi-equipo.mi-red.ts.net', token: 'TOKEN'), client: client),
      );

      tester.view.physicalSize = const Size(380, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.light(),
          home: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(2.0)),
            child: Scaffold(body: SettingsUsageTab(api: api)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull, reason: 'Zero overflow at 380px + 200% zoom');
      expect(find.byKey(const ValueKey<String>('settings-usage-stale-banner')), findsOneWidget);
      expect(find.textContaining('429'), findsOneWidget);
      expect(find.text('Mejor ahora'), findsOneWidget);
      expect(find.text('5h llena'), findsOneWidget);
      expect(find.text('Al reinicio: >100% (≈165%)'), findsOneWidget);

      // Expandable +2 más toggle works
      expect(find.byKey(const ValueKey<String>('usage-capacity-overflow-btn')), findsOneWidget);
      expect(find.text('+2 más'), findsOneWidget);
      await tester.ensureVisible(find.byKey(const ValueKey<String>('usage-capacity-overflow-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey<String>('usage-capacity-overflow-btn')));
      await tester.pumpAndSettle();
      expect(find.text('Ver menos'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
