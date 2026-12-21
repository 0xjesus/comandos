import 'dart:convert';

import 'package:comandos_mobile/core/api/api_client.dart';
import 'package:comandos_mobile/core/config/paired_server.dart';
import 'package:comandos_mobile/core/models/session_feed.dart';
import 'package:comandos_mobile/features/notifications/context_limit_dialog.dart';
import 'package:comandos_mobile/features/notifications/notice.dart';
import 'package:comandos_mobile/features/notifications/notice_alerts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('SessionFeed parses contextAlerts and Notice classifies context_limit', () {
    final SessionFeed? feed = SessionFeed.tryParse(<String, Object?>{
      'now': 100.0,
      'sessions': <Object?>[],
      'contextAlerts': <Object?>[
        <String, Object?>{
          'session': 'demo-app',
          'pane': '%12',
          'project': 'DemoApp',
          'harness': 'claude',
          'model': 'claude-opus-5-5',
          'tokens': 215000,
          'threshold': 200000,
          'eventId': 'context_limit:1:abcd',
        },
      ],
    });
    expect(feed, isNotNull);
    expect(feed!.contextAlerts, hasLength(1));
    final ContextLimitAlert alert = feed.contextAlerts.first;
    expect(alert.session, 'demo-app');
    expect(alert.pane, '%12');
    expect(alert.tokens, 215000);
    expect(alert.key, 'demo-app|%12|200000');

    final Notice? notice = Notice.tryParse(<String, Object?>{
      'eventId': 'context_limit:1:abcd',
      'sequence': 42,
      'kind': 'context_limit',
      'category': 'usage',
      'needsHuman': true,
      'project': 'DemoApp',
      'sessionKey': 'demo-app',
      'paneId': '%12',
      'title': 'Sesión cara (≥200k)',
      'excerpt': 'DemoApp lleva 215k tokens.',
      'occurredAtMs': 1700000000000,
    });
    expect(notice, isNotNull);
    expect(notice!.phoneKind, NoticeKind.contextLimit);
    final local = alertFor(notice);
    expect(local.urgent, isTrue);
    expect(local.title, contains('sesión cara'));
  });

  testWidgets('ContextLimitDialog renders 3 buttons and maps each choice to API calls', (WidgetTester tester) async {
    final List<(String, Map<String, Object?>)> calls = <(String, Map<String, Object?>)>[];
    final MockClient client = MockClient((http.Request req) async {
      calls.add((req.url.path, jsonDecode(req.body) as Map<String, Object?>));
      return http.Response(jsonEncode(<String, Object?>{'ok': true}), 200);
    });
    final ComandosApi api = ComandosApi(
      const PairedServer(host: '127.0.0.1', port: 4777, token: 'test-token'),
      client: client,
    );
    const ContextLimitAlert alert = ContextLimitAlert(
      session: 'demo-app',
      pane: '%12',
      project: 'DemoApp',
      harness: 'claude',
      model: 'claude-opus-5-5',
      tokens: 215000,
      threshold: 200000,
    );

    Future<ContextLimitChoice?> openAndTap(String key) async {
      ContextLimitChoice? picked;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (BuildContext context) => ElevatedButton(
              onPressed: () async {
                picked = await showContextLimitDialog(context, alert: alert);
              },
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.text('Sesión cara (≥200k)'), findsOneWidget);
      expect(find.text('Reiniciar limpia con Handoff'), findsOneWidget);
      expect(find.text('Solo terminar con Handoff'), findsOneWidget);
      expect(find.text('Posponer +50k'), findsOneWidget);
      await tester.tap(find.byKey(ValueKey<String>(key)));
      await tester.pumpAndSettle();
      return picked;
    }

    expect(await openAndTap('ctx-limit-reopen'), ContextLimitChoice.restartCleanWithHandoff);
    await api.handoffTerminate(session: alert.session, pane: alert.pane, reopen: true);

    expect(await openAndTap('ctx-limit-terminate'), ContextLimitChoice.terminateWithHandoff);
    await api.handoffTerminate(session: alert.session, pane: alert.pane, reopen: false);

    expect(await openAndTap('ctx-limit-snooze'), ContextLimitChoice.snooze50k);
    await api.contextSnooze(session: alert.session, pane: alert.pane, deltaTokens: 50000);

    expect(calls, hasLength(3));
    expect(calls[0].$1, '/api/session/handoff-terminate');
    expect(calls[0].$2, <String, Object?>{'session': 'demo-app', 'pane': '%12', 'reopen': true});
    expect(calls[1].$1, '/api/session/handoff-terminate');
    expect(calls[1].$2, <String, Object?>{'session': 'demo-app', 'pane': '%12', 'reopen': false});
    expect(calls[2].$1, '/api/session/context-snooze');
    expect(calls[2].$2, <String, Object?>{'session': 'demo-app', 'pane': '%12', 'deltaTokens': 50000});
    api.close();
  });
}
