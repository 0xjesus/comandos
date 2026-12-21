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
  test('SessionFeed parses contextAlerts, contextWarnings and tracks key by eventId', () {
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
          'eventId': 'ctx-demo-app-%12-p2',
          'severity': 'high',
          'promptSeq': 2,
          'ignoredCount': 1,
          'costMultiplier': 2.2,
          'ignoreCooldownSecs': 3,
          'retriggersNextPrompt': true,
        },
      ],
      'contextWarnings': <Object?>[
        <String, Object?>{
          'session': 'warm-app',
          'pane': '%3',
          'project': 'WarmApp',
          'harness': 'codex',
          'model': 'gpt-5',
          'tokens': 140000,
          'threshold': 200000,
          'eventId': 'ctx-warm-app-%3-p0',
          'severity': 'warn',
          'costMultiplier': 1.4,
        },
      ],
    });
    expect(feed, isNotNull);
    expect(feed!.contextAlerts, hasLength(1));
    final ContextLimitAlert alert = feed.contextAlerts.first;
    expect(alert.session, 'demo-app');
    expect(alert.pane, '%12');
    expect(alert.tokens, 215000);
    expect(alert.key, 'ctx-demo-app-%12-p2');
    expect(alert.severity, 'high');
    expect(alert.promptSeq, 2);
    expect(alert.ignoredCount, 1);
    expect(alert.effectiveMultiplier, 2.2);
    expect(alert.isCritical, isFalse);

    expect(feed.contextWarnings, hasLength(1));
    final ContextLimitAlert warn = feed.contextWarnings.first;
    expect(warn.severity, 'warn');
    expect(warn.isHighOrCritical, isFalse);

    final Notice? notice = Notice.tryParse(<String, Object?>{
      'eventId': 'ctx-demo-app-%12-p2',
      'sequence': 42,
      'kind': 'context_limit',
      'category': 'usage',
      'needsHuman': true,
      'project': 'DemoApp',
      'sessionKey': 'demo-app',
      'paneId': '%12',
      'title': '⚠ SESIÓN QUEMANDO CUOTA · 215k tokens',
      'excerpt': 'DemoApp reenvía 215k tokens.',
      'occurredAtMs': 1700000000000,
    });
    expect(notice, isNotNull);
    expect(notice!.phoneKind, NoticeKind.contextLimit);
    final local = alertFor(notice);
    expect(local.urgent, isTrue);
    expect(local.title, contains('sesión cara'));
  });

  testWidgets(
    'ContextLimitDialog uses PopScope(canPop:false), has no X, enforces 3s cooldown on ignore, and maps API calls',
    (WidgetTester tester) async {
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
        tokens: 260000,
        threshold: 200000,
        eventId: 'ctx-demo-app-%12-p3',
        severity: 'critical',
        promptSeq: 3,
        ignoredCount: 2,
        costMultiplier: 2.6,
        ignoreCooldownSecs: 3,
      );

      ContextLimitChoice? picked;
      Future<void> openDialog() async {
        picked = null;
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
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
      }

      // 1. Verify PopScope(canPop: false), NO × button, critical badge, ignored pill, progress bar, and 3s cooldown
      await openDialog();
      final PopScope scope = tester.widget<PopScope>(find.byType(PopScope));
      expect(scope.canPop, isFalse);
      expect(find.byKey(const ValueKey<String>('ctx-limit-close')), findsNothing);
      expect(find.text('×'), findsNothing);
      expect(find.text('CRÍTICO'), findsOneWidget);
      expect(find.text('Ignorado 2 veces'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('ctx-limit-progress')), findsOneWidget);
      expect(find.textContaining('~2.6×'), findsWidgets);
      expect(find.text('Reiniciar limpia con Handoff (0k)'), findsOneWidget);
      expect(find.text('Solo terminar con Handoff'), findsOneWidget);
      expect(find.text('Terminar sesión y cerrar terminal'), findsOneWidget);
      expect(find.text('Ignorar en 3s…'), findsOneWidget);
      expect(find.text('Volverá a salir en el siguiente prompt'), findsOneWidget);
      // Strictly zero emojis in the dialog!
      for (final String emoji in <String>['⚡', '⚠', '🔴', '✅']) {
        expect(find.textContaining(emoji), findsNothing, reason: 'unexpected emoji $emoji');
      }

      // Tapping ignore during cooldown must NOT dismiss the dialog!
      await tester.tap(find.byKey(const ValueKey<String>('ctx-limit-ignore')));
      await tester.pump();
      expect(picked, isNull);
      expect(find.byType(ContextLimitDialog), findsOneWidget);

      // Advance 1s -> 2s…; 1s -> 1s…; 1s -> unlocked!
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Ignorar en 2s…'), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Ignorar en 1s…'), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Ignorar SOLO este prompt'), findsOneWidget);

      // Now tapping ignore works and returns ignoreThisPrompt
      await tester.tap(find.byKey(const ValueKey<String>('ctx-limit-ignore')));
      await tester.pumpAndSettle();
      expect(picked, ContextLimitChoice.ignoreThisPrompt);
      await api.contextSnooze(session: alert.session, pane: alert.pane, mode: 'this_prompt');

      // 2. Reopen action works immediately (no cooldown on primary/secondary actions)
      await openDialog();
      await tester.tap(find.byKey(const ValueKey<String>('ctx-limit-reopen')));
      await tester.pumpAndSettle();
      expect(picked, ContextLimitChoice.restartCleanWithHandoff);
      await api.handoffTerminate(session: alert.session, pane: alert.pane, reopen: true);

      // 3. Terminate action works immediately
      await openDialog();
      await tester.tap(find.byKey(const ValueKey<String>('ctx-limit-terminate')));
      await tester.pumpAndSettle();
      expect(picked, ContextLimitChoice.terminateWithHandoff);
      await api.handoffTerminate(session: alert.session, pane: alert.pane, reopen: false);

      // 4. «Terminar sesión y cerrar terminal» uses 2-click inline micro-confirm (5s reset)
      await openDialog();
      await tester.tap(find.byKey(const ValueKey<String>('ctx-limit-exit-close')));
      await tester.pump();
      expect(picked, isNull, reason: '1st tap must arm micro-confirm, not close immediately');
      expect(find.text('¿Cerrar terminal? Confirmar'), findsOneWidget);
      // Wait 5s -> resets back to original label
      await tester.pump(const Duration(seconds: 5));
      expect(find.text('Terminar sesión y cerrar terminal'), findsOneWidget);
      // Tap 1st -> armed, tap 2nd -> confirms!
      await tester.tap(find.byKey(const ValueKey<String>('ctx-limit-exit-close')));
      await tester.pump();
      expect(find.text('¿Cerrar terminal? Confirmar'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey<String>('ctx-limit-exit-close')));
      await tester.pumpAndSettle();
      expect(picked, ContextLimitChoice.exitAndCloseTerminal);
      await api.exitPane(session: alert.session, pane: alert.pane, closeTerminal: true);

      expect(calls, hasLength(4));
      expect(calls[0].$1, '/api/session/context-snooze');
      expect(calls[0].$2, <String, Object?>{'session': 'demo-app', 'pane': '%12', 'mode': 'this_prompt'});
      expect(calls[1].$1, '/api/session/handoff-terminate');
      expect(calls[1].$2, <String, Object?>{'session': 'demo-app', 'pane': '%12', 'reopen': true});
      expect(calls[2].$1, '/api/session/handoff-terminate');
      expect(calls[2].$2, <String, Object?>{'session': 'demo-app', 'pane': '%12', 'reopen': false});
      expect(calls[3].$1, '/api/session/exit-pane');
      expect(calls[3].$2, <String, Object?>{'session': 'demo-app', 'pane': '%12', 'closeTerminal': true});
      api.close();
    },
  );
}
