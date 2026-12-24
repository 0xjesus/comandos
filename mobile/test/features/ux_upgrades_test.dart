import 'dart:convert';

import 'package:comandos_mobile/core/api/api_client.dart';
import 'package:comandos_mobile/core/config/paired_server.dart';
import 'package:comandos_mobile/core/models/session_feed.dart';
import 'package:comandos_mobile/core/models/transcript.dart';
import 'package:comandos_mobile/features/chat/message_view.dart';
import 'package:comandos_mobile/features/chat/pane_extensions.dart';
import 'package:comandos_mobile/features/chat/pane_rows.dart';
import 'package:comandos_mobile/features/notifications/pane_guard.dart';
import 'package:comandos_mobile/features/webpanel/terminal_pane.dart';
import 'package:comandos_mobile/features/webpanel/web_session.dart';
import 'package:comandos_mobile/features/webpanel/web_surface.dart';
import 'package:comandos_mobile/ui/style_prefs.dart';
import 'package:comandos_mobile/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _MemStyleStore implements StylePrefsStore {
  Map<String, Object?>? saved;

  @override
  Future<Map<String, Object?>?> read() async => saved;

  @override
  Future<void> write(Map<String, Object?> value) async => saved = value;
}

class _FakeWebSurface implements WebSurface {
  _FakeWebSurface(this.events);
  final WebSurfaceEvents events;
  final List<String> scripts = <String>[];

  @override
  Future<void> load(Uri url) async {}

  @override
  Future<void> runJs(String source) async => scripts.add(source);

  @override
  Widget view() => const SizedBox.expand(key: Key('fake-term-surface'));

  @override
  Future<void> dispose() async {}
}

class _FakeWebStore implements WebStore {
  @override
  Future<void> setTokenCookie(String host, String token) async {}

  @override
  Future<void> clearCookies() async {}

  @override
  Future<void> clearAll() async {}
}

void main() {
  String? lastClipboard;

  setUp(() {
    lastClipboard = null;
    StylePrefs.resetForTest(store: _MemStyleStore());
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        if (call.method == 'Clipboard.setData') {
          final Map<Object?, Object?> args = call.arguments as Map<Object?, Object?>;
          lastClipboard = args['text'] as String?;
          return null;
        }
        if (call.method == 'Clipboard.getData') {
          return <String, Object?>{'text': lastClipboard};
        }
        return null;
      },
    );
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    );
  });

  group('Entrega 1 — 1D Lectura + 5-style Markdown switcher + per-block Copy/MD', () {
    const String sampleMarkdown = '''
## Resumen

Texto con **negrita** y `codigo`.

> Una cita **editorial** importante.

```dart
final x = 42;
```

| Nombre | Estado |
| --- | --- |
| API | **OK** |
''';

    testWidgets('per-block Copiar (plain) and MD (raw) work on blockquote, code, table, and full AI response',
        (WidgetTester tester) async {
      final BubbleEdits edits = BubbleEdits();
      final ChatMessage msg = ChatMessage(ChatRole.assistant, sampleMarkdown);
      await tester.pumpWidget(MaterialApp(
        theme: buildTheme(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: MessageView(msg, edits: edits),
            ),
          ),
        ),
      ));

      // Default style is 1D · Lectura
      expect(find.byKey(const ValueKey<String>('ai-card-lectura')), findsOneWidget);

      // 1. Blockquote Copy plain & MD
      await tester.tap(find.byKey(const ValueKey<String>('copy-plain-quote')));
      await tester.pump();
      expect(lastClipboard, 'Una cita editorial importante.');
      expect(find.text('Copiado'), findsWidgets);

      await tester.tap(find.byKey(const ValueKey<String>('copy-md-quote')));
      await tester.pump();
      expect(lastClipboard, '> Una cita **editorial** importante.');
      expect(find.text('MD copiado'), findsWidgets);

      // 2. Code block Copy plain & MD
      await tester.tap(find.byKey(const ValueKey<String>('copy-plain-code')));
      await tester.pump();
      expect(lastClipboard, 'final x = 42;');

      await tester.tap(find.byKey(const ValueKey<String>('copy-md-code')));
      await tester.pump();
      expect(lastClipboard, '```dart\nfinal x = 42;\n```');

      // 3. Table Copy plain & MD
      await tester.tap(find.byKey(const ValueKey<String>('copy-plain-table')));
      await tester.pump();
      expect(lastClipboard, 'Nombre\tEstado\nAPI\tOK');

      await tester.tap(find.byKey(const ValueKey<String>('copy-md-table')));
      await tester.pump();
      expect(lastClipboard, contains('| Nombre | Estado |'));
      expect(lastClipboard, contains('| API | **OK** |'));

      // 4. Full AI response Copy plain & MD
      await tester.ensureVisible(find.byKey(const ValueKey<String>('ai-copy-plain')));
      await tester.tap(find.byKey(const ValueKey<String>('ai-copy-plain')));
      await tester.pump();
      expect(lastClipboard, contains('Resumen'));
      expect(lastClipboard, isNot(contains('**negrita**')));

      await tester.ensureVisible(find.byKey(const ValueKey<String>('ai-copy-md')));
      await tester.tap(find.byKey(const ValueKey<String>('ai-copy-md')));
      await tester.pump();
      expect(lastClipboard, sampleMarkdown);

      // Flush timers
      await tester.pump(const Duration(seconds: 2));
      edits.dispose();
    });

    testWidgets('all 5 Markdown styles render cleanly, persist, and preserve per-block Copy/MD',
        (WidgetTester tester) async {
      final _MemStyleStore store = _MemStyleStore();
      StylePrefs.resetForTest(store: store);
      final BubbleEdits edits = BubbleEdits();
      final ChatMessage msg = ChatMessage(ChatRole.assistant, sampleMarkdown);

      await tester.pumpWidget(MaterialApp(
        theme: buildTheme(),
        home: Scaffold(
          body: SingleChildScrollView(child: MessageView(msg, edits: edits)),
        ),
      ));

      for (final ChatMarkdownStyle style in ChatMarkdownStyle.values) {
        StylePrefs.instance.setChatStyle(style);
        await tester.pump();
        expect(find.byKey(ValueKey<String>('ai-card-${style.id}')), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('copy-plain-quote')), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('copy-md-quote')), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('copy-plain-code')), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('copy-md-code')), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('copy-plain-table')), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('copy-md-table')), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('ai-copy-plain')), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('ai-copy-md')), findsOneWidget);
      }

      // Verify persistence round-trip
      expect(store.saved?['chatStyle'], ChatMarkdownStyle.denso.id);
      StylePrefs.resetForTest(store: store);
      await StylePrefs.instance.load();
      expect(StylePrefs.instance.chatStyle.value, ChatMarkdownStyle.denso);
      edits.dispose();
    });
  });

  group('Entrega 2 — 2B Unified Right Chip & Guard Tab', () {
    testWidgets('AcctChip merges guard left segment + MCP/skills with zero emojis', (WidgetTester tester) async {
      const PaneRow row = PaneRow(
        pane: '%3',
        agent: 'claude',
        account: 'signara',
        guardHealth: GuardHealth(status: 'warn', tokens: 142000, label: '142k'),
      );
      int taps = 0;
      await tester.pumpWidget(MaterialApp(
        theme: buildTheme(),
        home: Scaffold(
          body: Center(
            child: AcctChip(
              row: row,
              summary: const <String, Object?>{
                'ok': true,
                'mcps': <String, Object?>{'on': 10, 'total': 12, 'down': <Object?>['jira', 'slack']},
                'skills': <String, Object?>{'on': 42},
              },
              onTap: () => taps++,
            ),
          ),
        ),
      ));

      expect(find.byKey(const ValueKey<String>('unified-guard-chip')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('guard-pill-warn')), findsOneWidget);
      expect(find.text('142k'), findsOneWidget);
      expect(find.text('10/12 MCP'), findsOneWidget);
      expect(find.text('42 skills'), findsOneWidget);
      expect(find.byIcon(Icons.warning_amber_rounded), findsNWidgets(2));
      for (final String emoji in <String>['⚡', '⚠', '🔴', '✅', '🔌']) {
        expect(find.textContaining(emoji), findsNothing);
      }

      await tester.tap(find.byKey(const ValueKey<String>('unified-guard-chip')));
      expect(taps, 1);
    });

    testWidgets('PaneExtensionsSheet Guard tab shows sleep, tokens, hub status, and 2-click micro-confirm with feedback',
        (WidgetTester tester) async {
      final List<(String, Map<String, Object?>)> calls = <(String, Map<String, Object?>)>[];
      final MockClient client = MockClient((http.Request req) async {
        calls.add((req.url.path, jsonDecode(req.body) as Map<String, Object?>));
        return http.Response(jsonEncode(<String, Object?>{'ok': true}), 200);
      });
      final ComandosApi api = ComandosApi(
        const PairedServer(host: '127.0.0.1', port: 4777, token: 'test'),
        client: client,
      );
      const PaneRow row = PaneRow(
        pane: '%9',
        agent: 'claude',
        account: 'main',
        guardHealth: GuardHealth(status: 'danger', sleepActive: true, tokens: 215000, hubActive: true, label: 'sleep'),
      );

      await tester.pumpWidget(MaterialApp(
        theme: buildTheme(),
        home: Scaffold(
          body: PaneExtensionsSheet(
            row: row,
            session: 'term-z',
            summary: const <String, Object?>{'ok': true, 'account': 'main'},
            api: api,
          ),
        ),
      ));

      // Urgent/sleep guard opens directly on the Guard tab!
      expect(find.text('Proceso sleep detectado'), findsOneWidget);
      expect(find.text('215k / 200k'), findsWidgets);
      expect(find.text('Conectado'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('guard-sheet-exit')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('guard-sheet-exit-close')), findsOneWidget);

      // 1-tap Terminar sesión
      await tester.ensureVisible(find.byKey(const ValueKey<String>('guard-sheet-exit')));
      await tester.tap(find.byKey(const ValueKey<String>('guard-sheet-exit')));
      await tester.pumpAndSettle();
      expect(calls, hasLength(1));
      expect(calls.last.$1, '/api/session/exit-pane');
      expect(calls.last.$2['closeTerminal'], isFalse);
      expect(find.byKey(const ValueKey<String>('guard-sheet-feedback')), findsOneWidget);
      expect(find.text('Sesión terminada · terminal libre'), findsWidgets);

      // 2-click inline micro-confirm on Terminar sesión y cerrar terminal
      await tester.ensureVisible(find.byKey(const ValueKey<String>('guard-sheet-exit-close')));
      await tester.tap(find.byKey(const ValueKey<String>('guard-sheet-exit-close')));
      await tester.pump();
      expect(calls, hasLength(1));
      expect(find.text('¿Cerrar terminal? Confirmar'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('guard-sheet-exit-close')));
      await tester.pumpAndSettle();
      expect(calls, hasLength(2));
      expect(calls.last.$2['closeTerminal'], isTrue);
      expect(find.text('Sesión terminada y terminal cerrada'), findsWidgets);
      await tester.pump(const Duration(seconds: 4));
      api.close();
    });
  });

  group('Entrega 3 — 3E PaneGuardOverlay (always starts folded and non-blocking, veil only on tap, never silent)', () {
    testWidgets(
        '>=200k starts as the slim bar with the chat usable; the veil opens only on tap, folds back, '
        'is never re-opened by a new prompt or alert, and shows explicit error feedback',
        (WidgetTester tester) async {
      final MockClient client = MockClient((http.Request req) async {
        return http.Response(jsonEncode(<String, Object?>{'ok': false, 'error': 'Backend ocupado'}), 200);
      });
      final ComandosApi api = ComandosApi(
        const PairedServer(host: '127.0.0.1', port: 4777, token: 'test'),
        client: client,
      );

      final PaneGuardInfo info = PaneGuardInfo.resolve(
        session: 'term-a',
        pane: '%1',
        project: 'Pagos',
        guardHealth: const GuardHealth(status: 'danger', tokens: 225000, label: '225k'),
      )!;

      expect(info.urgent, isTrue, reason: 'the most severe kind of guard is the one under test');

      final Finder veil = find.byKey(const ValueKey<String>('pane-guard-veil'));
      final Finder bar = find.byKey(const ValueKey<String>('pane-guard-bar'));
      // The chat is usable only while nothing is painted over it.
      final Finder chatReachable = find.text('CHAT BODY VISIBLE').hitTestable();

      int epoch = 0;
      int expanded = 0;
      PaneGuardInfo current = info;
      late StateSetter outerSetState;
      await tester.pumpWidget(MaterialApp(
        theme: buildTheme(),
        home: Scaffold(
          body: StatefulBuilder(
            builder: (BuildContext _, StateSetter setState) {
              outerSetState = setState;
              return PaneGuardOverlay(
                info: current,
                promptEpoch: epoch,
                api: api,
                onExpanded: () => expanded++,
                child: const Center(child: Text('CHAT BODY VISIBLE')),
              );
            },
          ),
        ),
      ));

      // Starts FOLDED even at >=200k: a slim bar inside the pane, no veil, the chat in reach.
      expect(veil, findsNothing, reason: 'the guard never covers the pane by itself');
      expect(bar, findsOneWidget);
      expect(find.textContaining('contexto crítico'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('pane-guard-bar-handoff')), findsOneWidget);
      expect(find.text('Ver chat (plegar arriba)'), findsNothing);
      expect(chatReachable, findsOneWidget);
      expect(tester.getSize(bar).height, lessThan(tester.getSize(find.byType(PaneGuardOverlay)).height * 0.1),
          reason: 'slim: under a tenth of the pane');
      expect(tester.getRect(find.text('CHAT BODY VISIBLE')).top, greaterThanOrEqualTo(tester.getRect(bar).bottom),
          reason: 'the bar takes its own room above the chat, it does not sit on it');
      expect(expanded, 0);

      // The veil is opt-in: only the bar's «expand» key opens it, over this pane.
      await tester.tap(find.byKey(const ValueKey<String>('pane-guard-expand')));
      await tester.pump();
      expect(veil, findsOneWidget);
      expect(bar, findsNothing);
      expect(find.text('Ver chat (plegar arriba)'), findsOneWidget);
      expect(chatReachable, findsNothing, reason: 'open, the veil does cover the chat');
      expect(expanded, 1);

      // Error feedback is never silent!
      await tester.tap(find.byKey(const ValueKey<String>('pane-guard-handoff')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('pane-guard-feedback')), findsOneWidget);
      expect(find.text('Backend ocupado'), findsWidgets);

      // Fold to slim top bar: the failure stays in sight under it.
      await tester.tap(find.byKey(const ValueKey<String>('pane-guard-fold')));
      await tester.pump();
      expect(veil, findsNothing);
      expect(bar, findsOneWidget);
      expect(find.byKey(const ValueKey<String>('pane-guard-feedback')), findsOneWidget);
      expect(chatReachable, findsOneWidget);

      // Next prompt (promptEpoch++) while still >=200k: it used to re-open the veil. Not any more.
      outerSetState(() => epoch = 1);
      await tester.pump();
      expect(veil, findsNothing, reason: 'a new prompt never re-opens the veil');
      expect(bar, findsOneWidget);
      expect(chatReachable, findsOneWidget);

      // Nor does a brand-new alert of the same pane (another eventKey): sleep, the other urgent kind.
      final PaneGuardInfo sleepInfo = PaneGuardInfo.resolve(
        session: 'term-a',
        pane: '%1',
        project: 'Pagos',
        guardHealth: const GuardHealth(status: 'danger', sleepActive: true, tokens: 40000, label: 'sleep'),
      )!;
      expect(sleepInfo.sleepActive, isTrue);
      expect(sleepInfo.urgent, isTrue);
      expect(sleepInfo.eventKey, isNot(info.eventKey));
      outerSetState(() => current = sleepInfo);
      await tester.pump();
      expect(veil, findsNothing, reason: 'sleep does not open the veil either');
      expect(bar, findsOneWidget);
      expect(find.text('Proceso sleep detectado'), findsOneWidget);
      expect(chatReachable, findsOneWidget);
      expect(expanded, 1, reason: 'nothing but the tap ever expanded it');

      // And sleep's veil is one tap away too.
      await tester.tap(find.byKey(const ValueKey<String>('pane-guard-expand')));
      await tester.pump();
      expect(veil, findsOneWidget);
      expect(find.text('SLEEP DETECTADO'), findsOneWidget);
      expect(find.text('Proceso sleep activo en este pane'), findsOneWidget);
      expect(expanded, 2);

      await tester.pump(const Duration(seconds: 4));
      api.close();
    });

    testWidgets('>=120k starts folded as slim top bar inside the pane', (WidgetTester tester) async {
      final PaneGuardInfo info = PaneGuardInfo.resolve(
        session: 'term-b',
        pane: '%2',
        project: 'Docs',
        guardHealth: const GuardHealth(status: 'warn', tokens: 138000, label: '138k'),
      )!;

      await tester.pumpWidget(MaterialApp(
        theme: buildTheme(),
        home: Scaffold(
          body: PaneGuardOverlay(
            info: info,
            child: const Center(child: Text('CONVERSACION LEGIBLE')),
          ),
        ),
      ));

      expect(find.byKey(const ValueKey<String>('pane-guard-bar')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('pane-guard-veil')), findsNothing);
      expect(find.text('CONVERSACION LEGIBLE'), findsOneWidget);
    });

    testWidgets('a healthy pane has no guard at all: no bar, no veil, the chat takes the whole pane',
        (WidgetTester tester) async {
      final PaneGuardInfo? info = PaneGuardInfo.resolve(
        session: 'term-c',
        pane: '%3',
        project: 'Sano',
        guardHealth: const GuardHealth(tokens: 60000, label: '60k'),
      );
      expect(info, isNull);

      await tester.pumpWidget(MaterialApp(
        theme: buildTheme(),
        home: Scaffold(
          body: PaneGuardOverlay(
            info: info,
            session: 'term-c',
            pane: '%3',
            child: const SizedBox.expand(key: ValueKey<String>('chat-sano')),
          ),
        ),
      ));

      expect(find.byKey(const ValueKey<String>('pane-guard-bar')), findsNothing);
      expect(find.byKey(const ValueKey<String>('pane-guard-veil')), findsNothing);
      expect(find.byKey(const ValueKey<String>('pane-guard-expand')), findsNothing);
      expect(find.byKey(const ValueKey<String>('pane-guard-feedback')), findsNothing);
      expect(tester.getSize(find.byKey(const ValueKey<String>('chat-sano'))), tester.getSize(find.byType(PaneGuardOverlay)));
    });
  });

  group('Terminal 5-style visual preset switcher', () {
    testWidgets('switches all 5 terminal presets (Linear default 4E, Studio, Editorial, Bloques, Zen) and persists',
        (WidgetTester tester) async {
      final _MemStyleStore store = _MemStyleStore();
      StylePrefs.resetForTest(store: store);

      final List<_FakeWebSurface> created = <_FakeWebSurface>[];
      final ValueNotifier<bool> vis = ValueNotifier<bool>(true);
      WebPorts.surfaces = (WebSurfaceEvents e) {
        final _FakeWebSurface s = _FakeWebSurface(e);
        created.add(s);
        return s;
      };
      WebPorts.store = _FakeWebStore();
      WebPorts.server = () => const PairedServer(host: 'mi-equipo.mi-red.ts.net', token: 'TOK');
      WebPorts.visibility = () => vis;
      WebPorts.request = (String m, String p, {Map<String, String>? query, Map<String, Object?>? body}) async =>
          const ApiResponse(200, <String, Object?>{'theme': 'noche', 'button_style': 'sutil'});

      addTearDown(() {
        TerminalEngine.resetForTest();
        WebSession.resetForTest();
        WebPorts.reset();
        webDataDroppers.clear();
        TerminalBridge.active.value = null;
      });

      await tester.pumpWidget(MaterialApp(
        theme: buildTheme(),
        home: const Scaffold(body: TerminalPane(session: 'term-1', pane: '%1')),
      ));
      await tester.pump();
      created.single.events.onMessage(jsonEncode(<String, Object?>{'t': 'ready'}));
      await tester.pump();

      // Default is Linear (4E)
      expect(find.byKey(const ValueKey<String>('term-style-switcher')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('term-preset-linear')), findsOneWidget);

      for (final TerminalVisualStyle preset in TerminalVisualStyle.values) {
        await tester.tap(find.byKey(ValueKey<String>('term-style-opt-${preset.id}')));
        await tester.pump();
        expect(find.byKey(ValueKey<String>('term-preset-${preset.id}')), findsOneWidget);
      }

      // Verify CSS preset script injected into surface and persisted
      expect(created.single.scripts.any((String s) => s.contains('cmd-term-preset-style')), isTrue);
      expect(store.saved?['terminalStyle'], TerminalVisualStyle.zen.id);

      await tester.pumpWidget(const SizedBox());
      TerminalEngine.resetForTest();
      await tester.pump();
    });
  });
}
