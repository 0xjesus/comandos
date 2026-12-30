import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:comandos_mobile/app_navigator.dart';
import 'package:comandos_mobile/core/api/api_client.dart';
import 'package:comandos_mobile/core/config/credential_store.dart';
import 'package:comandos_mobile/core/config/paired_server.dart';
import 'package:comandos_mobile/core/connection.dart';
import 'package:comandos_mobile/core/error_reporter.dart';
import 'package:comandos_mobile/core/locator.dart';
import 'package:comandos_mobile/core/models/transcript.dart';
import 'package:comandos_mobile/core/outbox/drafts.dart';
import 'package:comandos_mobile/core/outbox/message_transport.dart';
import 'package:comandos_mobile/core/outbox/outbox.dart';
import 'package:comandos_mobile/core/outbox/outbox_item.dart';
import 'package:comandos_mobile/core/outbox/outbox_store.dart';
import 'package:comandos_mobile/core/polling/app_visibility.dart';
import 'package:comandos_mobile/features/chat/dock.dart';
import 'package:comandos_mobile/features/chat/markdown.dart';
import 'package:comandos_mobile/features/chat/outbox_bubble.dart';
import 'package:comandos_mobile/features/chat/pane_extensions.dart';
import 'package:comandos_mobile/features/chat/pane_rows.dart';
import 'package:comandos_mobile/features/chat/session_view.dart';
import 'package:comandos_mobile/features/chat/term_keys.dart';
import 'package:comandos_mobile/features/chat/transcript_merge.dart';
import 'package:comandos_mobile/features/usage/usage_logos.dart';
import 'package:comandos_mobile/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

ChatMessage u(String t) => ChatMessage(ChatRole.user, t);
ChatMessage a(String t) => ChatMessage(ChatRole.assistant, t);
ChatMessage tool(String t) => ChatMessage(ChatRole.tool, t);

class _NoTimer implements Timer {
  @override
  void cancel() {}
  @override
  bool get isActive => false;
  @override
  int get tick => 0;
}

/// Records what the dock types over the terminal WebSocket.
class FakeTermInput implements TermInput {
  final List<({String? pane, bool split, String bytes})> typed = <({String? pane, bool split, String bytes})>[];

  @override
  Future<String?> type({required String session, String? pane, required bool split, required String bytes}) async {
    typed.add((pane: pane, split: split, bytes: bytes));
    return null;
  }

  @override
  void close() {}
}

http.Response _json(Object body, [int status = 200]) => http.Response.bytes(utf8.encode(jsonEncode(body)), status,
    headers: <String, String>{'content-type': 'application/json; charset=utf-8'});

void main() {
  group('adoptWindow', () {
    List<String> texts(List<ChatMessage> l) => <String>[for (final ChatMessage m in l) m.text];

    test('the chat is exactly the server window', () {
      final WindowUpdate w = adoptWindow(<ChatMessage>[], <ChatMessage>[u('1'), a('2')]);
      expect(w.changed, isTrue);
      expect(texts(w.messages), <String>['1', '2']);
    });

    test('an unchanged message keeps its object (widget, markdown, edit)', () {
      final List<ChatMessage> cur = <ChatMessage>[u('1'), a('2')];
      final WindowUpdate w = adoptWindow(cur, <ChatMessage>[u('1'), a('2'), u('3')]);
      expect(texts(w.messages), <String>['1', '2', '3']);
      expect(identical(w.messages[0], cur[0]), isTrue);
      expect(identical(w.messages[1], cur[1]), isTrue);
    });

    test('a window that moved on drops what left it, and still reuses objects', () {
      final List<ChatMessage> cur = <ChatMessage>[u('1'), a('2'), u('3')];
      final WindowUpdate w = adoptWindow(cur, <ChatMessage>[a('2'), u('3'), a('4')]);
      expect(texts(w.messages), <String>['2', '3', '4'], reason: 'nothing older than the window, like the web');
      expect(identical(w.messages[0], cur[1]), isTrue);
      expect(identical(w.messages[1], cur[2]), isTrue);
    });

    test('a tool group that grew is replaced, not duplicated', () {
      final List<ChatMessage> cur = <ChatMessage>[u('1'), tool('Bash · ls')];
      final WindowUpdate w = adoptWindow(cur, <ChatMessage>[u('1'), tool('Bash · ls\nRead · /a.rs'), a('ok')]);
      expect(texts(w.messages), <String>['1', 'Bash · ls\nRead · /a.rs', 'ok']);
    });

    test('identical window is unchanged', () {
      final List<ChatMessage> cur = <ChatMessage>[u('1'), a('2')];
      final WindowUpdate w = adoptWindow(cur, <ChatMessage>[u('1'), a('2')]);
      expect(w.changed, isFalse);
      expect(identical(w.messages, cur), isTrue);
    });

    test('two equal messages stay two objects', () {
      final List<ChatMessage> cur = <ChatMessage>[tool('Bash · git status')];
      final WindowUpdate w =
          adoptWindow(cur, <ChatMessage>[tool('Bash · git status'), a('ok'), tool('Bash · git status')]);
      expect(identical(w.messages[0], cur[0]), isTrue);
      expect(identical(w.messages[0], w.messages[2]), isFalse);
    });

    // 2.0.0 lined windows up by content to keep older messages. The server
    // window is a byte tail: its first tool group loses lines as it moves and
    // the same tool line repeats, so the old window matched by its last line
    // and the new one was pasted whole after it: the chat repeated itself.
    test('a window whose first tool group lost lines is never pasted twice', () {
      const String same = 'Bash · cd /srv/app && git status';
      final List<ChatMessage> cur = <ChatMessage>[tool('Read · /a.rs\n$same'), a('Reviso el estado.'), tool(same)];
      final List<ChatMessage> next = <ChatMessage>[
        tool(same),
        a('Reviso el estado.'),
        tool('$same\nRead · /b.rs'),
        u('sigue'),
      ];
      final WindowUpdate w = adoptWindow(cur, next);
      expect(texts(w.messages), texts(next));
      expect(w.messages.where((ChatMessage m) => m.text == 'Reviso el estado.'), hasLength(1));
    });

    // With no answer left in the window the web starts at the last prompt;
    // 2.0.0 kept the old answer and showed everything after it again.
    test('no answer in the window: nothing is kept from before', () {
      final List<ChatMessage> cur = <ChatMessage>[u('hazlo'), a('Respuesta vieja'), tool('Bash · ls')];
      final WindowUpdate w = adoptWindow(cur, <ChatMessage>[tool('Bash · ls\nBash · make'), u('y ahora esto')]);
      expect(texts(w.messages), <String>['Bash · ls\nBash · make', 'y ahora esto']);
      expect(foldIndex(w.messages), 1);
    });
  });

  group('markdown', () {
    test('blocks', () {
      final List<MdBlock> b = parseMarkdown(
          '# Título\n\nUn **párrafo** con `code`.\nsegunda línea\n\n- uno\n  - dos\n1. tres\n\n```Rust title="x"\nfn main() {}\n```\n> cita\n---\n| a | b:|\n|---|--:|\n| 1 | 2 |\n\n- [x] hecho\n\n> [!WARNING]\n> cuidado');
      expect(b[0], isA<MdParagraph>().having((MdParagraph p) => p.heading, 'heading', 1));
      expect(b[1], isA<MdParagraph>().having((MdParagraph p) => p.text, 'text', contains('segunda línea')));
      expect(b[2], isA<MdListItem>().having((MdListItem l) => l.marker, 'marker', '•'));
      expect(b[3], isA<MdListItem>().having((MdListItem l) => l.indent, 'indent', 1));
      expect(b[4], isA<MdListItem>().having((MdListItem l) => l.marker, 'marker', '1.'));
      expect(b[5], isA<MdCode>().having((MdCode c) => c.code, 'code', 'fn main() {}').having((MdCode c) => c.lang, 'lang', 'rust'));
      expect(b[6], isA<MdQuote>().having((MdQuote q) => q.alert, 'alert', isNull));
      expect(b[7], isA<MdRule>());
      expect(
        b[8],
        isA<MdTable>()
            .having((MdTable t) => t.header, 'header', <String>['a', 'b:'])
            .having((MdTable t) => t.align, 'align', <MdAlign>[MdAlign.left, MdAlign.right])
            .having((MdTable t) => t.rows.single, 'row', <String>['1', '2']),
      );
      expect(b[9], isA<MdListItem>().having((MdListItem l) => l.checked, 'checked', isTrue));
      expect(b[10], isA<MdQuote>().having((MdQuote q) => q.alert, 'alert', 'warning'));
    });

    test('an unclosed fence does not swallow the parser', () {
      final List<MdBlock> b = parseMarkdown('texto\n```\ncodigo sin cerrar');
      expect(b.last, isA<MdCode>());
    });

    test('plain text for the clipboard drops the marks', () {
      expect(markdownPlain(parseMarkdown('## Plan\n\nHaz **esto** y [mira](https://x.io).\n\n- uno\n- dos')),
          'Plan\n\nHaz esto y mira (https://x.io).\n\n• uno\n• dos');
    });

    test('only http(s)/mailto links open anything', () {
      expect(safeHref('https://x.io'), 'https://x.io');
      expect(safeHref('mailto:a@b.c'), 'mailto:a@b.c');
      expect(safeHref('javascript:alert(1)'), isNull);
      expect(safeHref('src/main.rs'), isNull);
    });
  });

  group('web rules', () {
    PaneRow row(String pane, String agent, String model, {bool active = false}) =>
        PaneRow(pane: pane, agent: agent, model: model, active: active);

    test('pane chips name agent and model', () {
      expect(paneLabel(row('%1', 'claude', 'claude-opus-5-5')), 'Claude · opus-5.5');
      expect(paneLabel(row('%1', 'claude', 'claude-fable-5-2')), 'Claude · fable-5.2');
      expect(paneLabel(row('%1', 'codex', 'gpt-6-astra')), 'Codex · gpt-6-astra');
      expect(paneLabel(row('%1', 'codex', 'gpt-6.1-sol')), 'Codex · gpt-6.1-sol');
      expect(paneLabel(row('%1', 'claude', '')), 'Claude');
      expect(paneLabel(row('%1', '', '')), 'Terminal');
      expect(paneLabel(row('%1', 'grok', '')), 'Grok');
    });

    test('the phone keeps its pane and moves on when it closes', () {
      final List<PaneRow> rows = <PaneRow>[row('%7', 'claude', ''), row('%39', 'claude', '', active: true), row('%44', '', '')];
      expect(choosePane(rows, ''), (pane: '%39', closed: false));
      expect(choosePane(rows, '%7'), (pane: '%7', closed: false));
      expect(choosePane(rows, '%40'), (pane: '%44', closed: true));
      expect(choosePane(rows, '%99'), (pane: '%7', closed: true));
      expect(choosePane(const <PaneRow>[], '%7'), (pane: '%7', closed: false));
    });

    test('placeholder names the target on a split', () {
      final List<PaneRow> rows = <PaneRow>[row('%1', 'claude', 'claude-fable-5-2'), row('%2', 'claude', 'claude-fable-5-2')];
      expect(composerHint(rows, '%1'), 'Escribe a 1 · Claude…');
      expect(composerHint(rows.sublist(0, 1), '%1'), 'Escribe a la sesión…');
    });

    test('/state rows: live panes of the session only, in tmux order', () {
      final List<PaneRow> rows = paneRowsFor(<Object?>[
        <String, Object?>{'session': 's', 'pane': '%76', 'agent': 'claude', 'status': 'waiting', 'alive': true},
        <String, Object?>{'session': 's', 'pane': '%51', 'agent': 'claude', 'status': 'done', 'alive': true, 'paneActive': true},
        <String, Object?>{'session': 's', 'agent': 'claude', 'alive': false},
        <String, Object?>{'session': 'otra', 'pane': '%3', 'alive': true},
        <String, Object?>{'session': 's', 'pane': '%51', 'alive': true},
      ], 's');
      expect(rows.map((PaneRow r) => r.pane), <String>['%51', '%76']);
      expect(rows.first.active, isTrue);
      expect(rows.last.status, 'waiting');
    });

    test('a split chip carries its conversation title and account', () {
      final List<PaneRow> rows = paneRowsFor(<Object?>[
        <String, Object?>{
          'session': 's', 'pane': '%5', 'agent': 'claude', 'model': 'claude-opus-5-5', 'alive': true,
          'agentTitle': 'Arreglo del dictado', 'account': 'relotto-jesus',
        },
        <String, Object?>{'session': 's', 'pane': '%6', 'agent': '', 'alive': true, 'account': 'unknown'},
      ], 's');
      expect(rows.first.title, 'Arreglo del dictado');
      expect(paneDetail(rows.first), 'Claude · opus-5.5 · relotto-jesus');
      expect(paneDetail(rows.last), 'Terminal');
    });

    test('a pill names its split with one word', () {
      String w(String t, [String agent = 'claude']) => paneWord(PaneRow(pane: '%1', agent: agent, title: t));
      expect(w('Respuesta a Juna en Teams'), 'Juna');
      expect(w('Matriz de notificaciones para feature testing'), 'Matriz');
      expect(w('«Video» de reportería v3'), 'Video');
      expect(w('', ''), 'Terminal');
    });

    testWidgets('the pill shows one word; the whole title is in the header', (WidgetTester tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: PaneChip(number: 1, label: 'Claude · opus-5.5 · main', title: 'Dictado', status: 'done', on: false, onTap: () {}),
        ),
      ));
      expect(find.text('Dictado'), findsOneWidget);
      expect(find.text('Claude · opus-5.5 · main'), findsNothing);
    });

    test('the MCP chip names MCPs and skills', () {
      expect(acctChipText(null), ('MCPs', 'Skills'));
      final Map<String, Object?> s = <String, Object?>{
        'ok': true,
        'mcps': <String, Object?>{'on': 34, 'total': 40, 'down': <Object?>['a', 'b']},
        'skills': <String, Object?>{'on': 136},
      };
      expect(acctChipText(s), ('34/40 MCP', '136 skills'));
      expect(downCount(s), 2);
      expect(extHarness(''), isFalse);
    });

    testWidgets('the account sheet lists the account, MCPs and skills', (WidgetTester tester) async {
      const PaneRow r = PaneRow(pane: '%5', agent: 'claude', account: 'relotto-jesus', title: 'Dictado');
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: PaneExtensionsSheet(row: r, summary: <String, Object?>{
            'ok': true,
            'account': 'relotto-jesus',
            'mcps': <String, Object?>{
              'on': 1, 'total': 2,
              'up': <Object?>[<String, Object?>{'name': 'gmail'}],
              'down': <Object?>[<String, Object?>{'name': 'atlassian'}],
            },
            'skills': <String, Object?>{'on': 1, 'list': <Object?>[<String, Object?>{'name': 'humanamente'}]},
          }),
        ),
      ));
      expect(find.text('relotto-jesus'), findsOneWidget);
      await tester.tap(find.text('MCPs 1/2'));
      await tester.pumpAndSettle();
      expect(find.text('atlassian'), findsOneWidget);
      expect(find.text('gmail'), findsOneWidget);
      await tester.tap(find.text('Skills 1'));
      await tester.pumpAndSettle();
      expect(find.text('humanamente'), findsOneWidget);
    });

    test('collapsed view starts at the last answer', () {
      final List<ChatMessage> list = <ChatMessage>[u('a'), a('b'), u('c'), tool('Bash'), a('d'), tool('Read')];
      expect(foldIndex(list), 4);
      expect(foldIndex(list.sublist(0, 4)), 1);
      expect(foldIndex(<ChatMessage>[tool('x'), u('y')]), 1);
      expect(moreLabel(9, expanded: false), 'Ver 9 mensajes anteriores');
      expect(moreLabel(1, expanded: false), 'Ver 1 mensaje anterior');
      expect(moreLabel(9, expanded: true), 'Ocultar mensajes anteriores');
    });

    test('only a clear sideways swipe changes session', () {
      expect(swipeStep(-120, 10), 1);
      expect(swipeStep(120, -20), -1);
      expect(swipeStep(-60, 0), 0);
      expect(swipeStep(-100, 80), 0);
    });

    test('Ctrl + letter', () {
      expect(controlByte('c'), 3);
      expect(controlByte('C'), 3);
      expect(controlByte(' '), 0);
      expect(controlByte('['), 27);
      expect(controlByte('1'), isNull);
    });
  });

  testWidgets('15b: a message held by an open prompt says so (queued or retrying)', (WidgetTester tester) async {
    for (final OutboxState st in <OutboxState>[OutboxState.queued, OutboxState.sending]) {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: OutboxBubble(
            item: OutboxItem(
              id: 'x',
              host: 'h',
              session: 's',
              text: 'sigue',
              createdAtMs: 1,
              state: st,
              waitCode: WaitCode.promptOpen,
              lastError: kWaitingForPrompt,
            ),
            blocked: false,
            onRetry: () {},
            onEdit: () {},
            onDiscard: () {},
            onArrived: () {},
          ),
        ),
      ));
      expect(find.text('Esperando a que respondas el permiso'), findsOneWidget, reason: st.name);
    }
  });

  testWidgets('an uncertain message offers Sí llegó, Reenviar, Editar and an inline Descartar', (WidgetTester tester) async {
    int discarded = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: OutboxBubble(
          item: OutboxItem(id: 'x', host: 'h', session: 's', text: 'hola', createdAtMs: 1, state: OutboxState.uncertain),
          blocked: false,
          onRetry: () {},
          onEdit: () {},
          onDiscard: () => discarded++,
          onArrived: () {},
        ),
      ),
    ));
    for (final String label in <String>['Sí llegó', 'Reenviar', 'Editar', 'Descartar']) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    await tester.tap(find.text('Descartar'));
    await tester.pump();
    expect(discarded, 0, reason: 'asks first');
    await tester.tap(find.text('Descartar'));
    await tester.pump();
    expect(discarded, 1);
  });

  testWidgets('a message stuck without signal offers only Descartar; a fresh one offers nothing', (WidgetTester tester) async {
    int discarded = 0;
    Future<void> show(int attempts) => tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: OutboxBubble(
              item: OutboxItem(
                id: 'x',
                host: 'h',
                session: 's',
                text: 'hola',
                createdAtMs: 1,
                state: OutboxState.queued,
                attempts: attempts,
                lastError: 'No llego a tu equipo.',
              ),
              blocked: false,
              onRetry: () {},
              onEdit: () {},
              onDiscard: () => discarded++,
              onArrived: () {},
            ),
          ),
        ));
    await show(0);
    expect(find.text('Descartar'), findsNothing);
    await show(2);
    expect(find.text('Descartar'), findsOneWidget);
    expect(find.text('Reintentar'), findsNothing);
    expect(find.text('Editar'), findsNothing);
    await tester.tap(find.text('Descartar'));
    await tester.pump();
    expect(find.text('¿Descartar? No se enviará.'), findsOneWidget);
    expect(discarded, 0);
    await tester.tap(find.text('Descartar'));
    await tester.pump();
    expect(discarded, 1);
  });

  group('SessionView', () {
    late Directory dir;
    late FakeTermInput term;
    final List<(String, Map<String, Object?>)> calls = <(String, Map<String, Object?>)>[];
    late List<Map<String, Object?>> messages;
    Map<String, Object?>? ask;
    Map<String, Object?>? hubApproval;
    late List<Map<String, Object?>> stateRows;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('session_view');
      calls.clear();
      savedPanes.clear();
      ask = null;
      hubApproval = null;
      messages = <Map<String, Object?>>[
        <String, Object?>{'r': 'u', 't': 'primera pregunta'},
        <String, Object?>{'r': 'a', 't': 'Respuesta vieja'},
        <String, Object?>{'r': 'u', 't': '¿ya abrió algún PR?'},
        <String, Object?>{'r': 't', 't': 'Bash · gh pr list'},
        <String, Object?>{'r': 'a', 't': '## Lo que ya corre\n\n- **Conversaciones:** cada 5 minutos.\n- Errores en `pagos-api`.'},
      ];
      stateRows = <Map<String, Object?>>[
        <String, Object?>{'session': 'term-r1', 'pane': '%1', 'agent': 'claude', 'model': 'claude-fable-5-2', 'status': 'waiting', 'alive': true, 'paneActive': true},
        <String, Object?>{'session': 'term-r1', 'pane': '%2', 'agent': 'claude', 'model': 'claude-fable-5-2', 'status': 'waiting', 'alive': true},
      ];
      term = FakeTermInput();
      TermKeys.debugInput = (Connection _) => term;
      sl.reset();
      final MockClient client = MockClient((http.Request r) async {
        final Map<String, Object?> body = r.body.isEmpty ? <String, Object?>{} : jsonDecode(r.body) as Map<String, Object?>;
        calls.add((r.url.path, body));
        switch (r.url.path) {
          case '/state':
            return _json(stateRows);
          case '/chat/transcript':
            return _json(<String, Object?>{
              'ok': true, 'agent': 'claude', 'pane': body['pane'] ?? '%1', 'token': 't-${messages.length}', 'age': 500,
              'messages': messages,
              'ask': ask,
              'hubApproval': hubApproval,
            });
          case '/api/hub/approval-decide':
            hubApproval = null;
            return _json(<String, Object?>{'ok': true, 'id': body['id'], 'status': body['decision'] == 'approve' ? 'approved' : 'denied'});
          case '/session-seen' || '/key':
            return _json(<String, Object?>{'ok': true});
          case '/session/message':
            return _json(<String, Object?>{'ok': true, 'status': 'delivered', 'duplicate': false});
        }
        return http.Response('{"error":"Not found"}', 404);
      });
      final MemoryCredentialStore creds = MemoryCredentialStore()
        ..value = const PairedServer(host: 'mi-equipo.mi-red.ts.net', token: 'TOKEN');
      final Connection connection = Connection(creds, apiFactory: (PairedServer s) => ComandosApi(s, client: client));
      await connection.load();
      final Outbox outbox = Outbox(
        store: MemoryOutboxStore(),
        transport: ApiMessageTransport(() => connection.api),
        timer: (Duration d, void Function() cb) => _NoTimer(),
      );
      await outbox.load();
      outbox.setHost('mi-equipo.mi-red.ts.net');
      sl
        ..register<ErrorReporter>(ErrorReporter())
        ..register<AppVisibility>(AppVisibility())
        ..register<Connection>(connection)
        ..register<Outbox>(outbox)
        ..register<DraftStore>(DraftStore('${dir.path}/drafts.json'));
    });

    tearDown(() async {
      TermKeys.debugInput = null;
      sl.reset();
      await dir.delete(recursive: true);
    });

    Future<void> settle(WidgetTester tester) async {
      for (int i = 0; i < 4; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
    }

    Future<void> pumpView(WidgetTester tester,
        {bool terminal = false, VoidCallback? onNext, String agent = '', String account = ''}) async {
      tester.view.physicalSize = const Size(412 * 2, 915 * 2);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        theme: buildTheme(),
        navigatorKey: AppNavigator.key,
        navigatorObservers: <NavigatorObserver>[AppNavigator.routes],
        home: Scaffold(
          body: SafeArea(
            child: SessionView(
                session: 'term-r1',
                title: 'Tienda',
                subtitle: 'fable-5-2 +1',
                agent: agent,
                account: account,
                terminal: terminal,
                onNext: onNext),
          ),
        ),
      ));
      await settle(tester);
    }

    Future<void> leave(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 6));
    }

    testWidgets('the head names the account after the model line, like the web', (WidgetTester tester) async {
      await pumpView(tester, account: 'signara');
      expect(find.byKey(const ValueKey<String>('head-account')), findsOneWidget);
      expect(find.text('signara'), findsOneWidget);
      final Rect model = tester.getRect(find.text('fable-5-2 +1'));
      final Rect account = tester.getRect(find.text('signara'));
      expect(account.left, greaterThan(model.right), reason: 'after the model');
      expect((account.center.dy - model.center.dy).abs(), lessThan(2), reason: 'on the same line');
      await leave(tester);
      await pumpView(tester);
      expect(find.byKey(const ValueKey<String>('head-account')), findsNothing);
      await leave(tester);
    });

    testWidgets('head, folded feed with the last answer, Copiar / ✎ Editar, dock', (WidgetTester tester) async {
      await pumpView(tester);
      expect(find.text('fable-5-2 +1'), findsOneWidget);
      expect(find.text('Lo que ya corre'), findsOneWidget);
      // Scrolled up: the pill that unfolds the older messages (screenshot 03).
      await tester.ensureVisible(find.text('Ver 4 mensajes anteriores', skipOffstage: false));
      await tester.pump();
      expect(find.text('Ver 4 mensajes anteriores'), findsOneWidget);
      expect(find.textContaining('Conversaciones:'), findsOneWidget);
      expect(find.text('primera pregunta'), findsNothing, reason: 'folded behind the pill');
      expect(find.text('Copiar'), findsWidgets);
      expect(find.text('MD'), findsWidgets);
      expect(find.text('Editar'), findsOneWidget);

      // Pane pills live in the bottom dock (not top tabs) and the composer names its target.
      expect(find.byType(PaneChips), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('chat-split-tabs')), findsNothing);
      expect(find.text('Claude', skipOffstage: false), findsNWidgets(2));
      expect(find.text('Escribe a 1 · Claude…'), findsOneWidget);
      // DockKeys starts folded in Chat mode to maximize reading space, and unfolds via the keyboard toggle.
      expect(find.byType(DockKeys), findsNothing);
      await tester.tap(find.byKey(const ValueKey<String>('dock-keys-toggle')));
      await tester.pump();
      expect(find.byType(DockKeys), findsOneWidget);
      // The web's keys, in its order.
      final List<String> labels = <String>[
        for (final Element e in find.byType(DockKeyButton).evaluate()) (e.widget as DockKeyButton).label,
      ];
      const List<String> web = <String>[
        'Esc', 'Ctrl+C', 'Seleccionar', 'Paneles', '⌫', 'Historial', 'Copiar', 'Pegar', 'Teclado directo', 'Ctrl', 'Tab',
        'Izquierda', 'Arriba', 'Abajo', 'Derecha', 'Espacio', '↵', '1', '2',
      ];
      final int n = labels.length < web.length ? labels.length : web.length;
      expect(n, greaterThan(2));
      expect(labels.sublist(0, n), web.sublist(0, n));

      await tester.tap(find.text('Ver 4 mensajes anteriores'));
      await tester.pump();
      expect(find.text('primera pregunta'), findsOneWidget);
      expect(find.text('Ocultar mensajes anteriores'), findsOneWidget);
      await leave(tester);
    });

    testWidgets('Editar edits only here: Listo keeps it, Ver original restores', (WidgetTester tester) async {
      await pumpView(tester);
      await tester.ensureVisible(find.text('Editar'));
      await tester.pump();
      await tester.tap(find.text('Editar'));
      await tester.pump();
      expect(find.text('Copiar editado'), findsOneWidget);
      expect(find.text('Listo'), findsOneWidget);
      expect(find.text('Deshacer'), findsOneWidget);
      final Finder editor = find.descendant(of: find.byType(SelectionArea), matching: find.byType(TextField));
      await tester.enterText(editor, 'Texto corregido');
      await tester.ensureVisible(find.text('Listo'));
      await tester.pump();
      await tester.tap(find.text('Listo'));
      await tester.pump();
      expect(find.text('Texto corregido'), findsOneWidget);
      expect(find.text('Editado solo aquí'), findsOneWidget);
      await tester.ensureVisible(find.text('Ver original'));
      await tester.pump();
      await tester.tap(find.text('Ver original'));
      await tester.pump();
      expect(find.text('Lo que ya corre'), findsOneWidget);
      expect(find.text('Editado solo aquí'), findsNothing);
      expect(calls.where(((String, Map<String, Object?>) c) => c.$1 == '/session/message'), isEmpty,
          reason: 'the agent never sees an edit');
      await leave(tester);
    });

    Finder headLogo(String agent) => find.descendant(
        of: find.ancestor(of: find.text('fable-5-2 +1'), matching: find.byType(Row)).first,
        matching: find.byWidgetPredicate((Widget w) => w is UsageLogo && w.provider == agent));

    for (final String agent in <String>['claude', 'codex', 'opencode', 'omp', 'agy', 'grok']) {
      testWidgets('the header leads the model line with the $agent logo, discreet', (WidgetTester tester) async {
        stateRows = <Map<String, Object?>>[
          <String, Object?>{'session': 'term-r1', 'pane': '%1', 'agent': agent, 'model': 'm-1', 'status': 'idle', 'alive': true, 'paneActive': true},
        ];
        await pumpView(tester);
        expect(headLogo(agent), findsOneWidget);
        final Rect logo = tester.getRect(headLogo(agent));
        final Rect line = tester.getRect(find.text('fable-5-2 +1'));
        expect(logo.right, lessThanOrEqualTo(line.left));
        expect(logo.center.dy, closeTo(line.center.dy, 1.5));
        // Greyscale at 55 %, 12 px: the project leads, the tool is a mark.
        expect(logo.width, 12);
        final ColorFiltered quiet = tester.widget(find.ancestor(of: headLogo(agent), matching: find.byType(ColorFiltered)).first);
        expect(quiet.colorFilter, quietLogoFilter);
        await leave(tester);
      });
    }

    testWidgets('the header logo follows the pane picked, and a terminal pane has none', (WidgetTester tester) async {
      stateRows = <Map<String, Object?>>[
        <String, Object?>{'session': 'term-r1', 'pane': '%1', 'agent': 'claude', 'model': 'claude-fable-5-2', 'status': 'idle', 'alive': true, 'paneActive': true},
        <String, Object?>{'session': 'term-r1', 'pane': '%2', 'agent': 'codex', 'model': 'gpt-6-luna', 'status': 'idle', 'alive': true},
        <String, Object?>{'session': 'term-r1', 'pane': '%3', 'agent': '', 'model': '', 'status': 'idle', 'alive': true},
      ];
      // Before the live rows: the feed's tool.
      await pumpView(tester, agent: 'claude');
      expect(headLogo('claude'), findsOneWidget);
      // The pane chips carry their own.
      expect(find.descendant(of: find.byType(PaneChips, skipOffstage: false), matching: find.byType(UsageLogo, skipOffstage: false), skipOffstage: false), findsNWidgets(2));
      final Finder chip2 = find.byWidgetPredicate((Widget w) => w is PaneChip && w.number == 2, skipOffstage: false);
      await tester.ensureVisible(chip2);
      await tester.pump();
      await tester.tap(chip2);
      await settle(tester);
      expect(headLogo('codex'), findsOneWidget);
      expect(headLogo('claude'), findsNothing);
      final Finder chip3 = find.byWidgetPredicate((Widget w) => w is PaneChip && w.number == 3, skipOffstage: false);
      await tester.ensureVisible(chip3);
      await tester.pump();
      await tester.tap(chip3);
      await settle(tester);
      expect(find.descendant(of: find.ancestor(of: find.text('fable-5-2 +1'), matching: find.byType(Row)).first,
          matching: find.byType(UsageLogo)), findsNothing);
      await leave(tester);
    });

    testWidgets('a pane chip switches what the chat reads and where it writes', (WidgetTester tester) async {
      await pumpView(tester);
      final Finder chip2 = find.byWidgetPredicate((Widget w) => w is PaneChip && w.number == 2, skipOffstage: false);
      await tester.ensureVisible(chip2);
      await tester.pump();
      await tester.tap(chip2);
      await settle(tester);
      expect(calls.where(((String, Map<String, Object?>) c) => c.$1 == '/chat/transcript').last.$2['pane'], '%2');
      expect(find.text('Escribe a 2 · Claude…'), findsOneWidget);
      await leave(tester);
    });

    testWidgets('send goes through the outbox; empty send is Enter; keys go to the right route', (WidgetTester tester) async {
      await pumpView(tester);
      final Finder composer = find.byType(TextField).last;
      await tester.enterText(composer, 'hola agente');
      await tester.pump();
      await tester.runAsync(() async {
        await tester.tap(find.byTooltip('Enviar; vacío envía Enter'));
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await sl.get<Outbox>().pump();
      });
      await settle(tester);
      final Map<String, Object?> sent = calls.firstWhere(((String, Map<String, Object?>) c) => c.$1 == '/session/message').$2;
      expect(sent['text'], 'hola agente');
      expect(sent['pane'], '%1');
      expect(tester.widget<TextField>(composer).controller!.text, isEmpty);

      calls.clear();
      await tester.tap(find.byTooltip('Enviar; vacío envía Enter'));
      await settle(tester);
      expect(calls.where(((String, Map<String, Object?>) c) => c.$1 == '/key').single.$2['key'], 'Enter');

      calls.clear();
      await tester.tap(find.byKey(const ValueKey<String>('dock-keys-toggle')));
      await tester.pump();
      await tester.tap(find.text('Esc'));
      await settle(tester);
      expect(calls.firstWhere(((String, Map<String, Object?>) c) => c.$1 == '/key').$2,
          <String, Object?>{'session': 'term-r1', 'pane': '%1', 'key': 'Escape'});

      await tester.tap(find.text('Ctrl+C'));
      await settle(tester);
      expect(term.typed.single.bytes, '\x03');
      expect(term.typed.single.pane, '%1');
      expect(term.typed.single.split, isTrue);

      final Finder two = find.byWidgetPredicate((Widget w) => w is DockKeyButton && w.label == '2');
      await tester.dragUntilVisible(two, find.byType(DockKeys), const Offset(-200, 0));
      calls.clear();
      await tester.tap(two);
      await settle(tester);
      expect(calls.firstWhere(((String, Map<String, Object?>) c) => c.$1 == '/key').$2['key'], '2');
      await leave(tester);
    });

    testWidgets('Ctrl armed turns the next letter into Ctrl+letter', (WidgetTester tester) async {
      await pumpView(tester);
      await tester.tap(find.byKey(const ValueKey<String>('dock-keys-toggle')));
      await tester.pump();
      final Finder ctrl = find.byWidgetPredicate((Widget w) => w is DockKeyButton && w.label == 'Ctrl');
      await tester.dragUntilVisible(ctrl, find.byType(DockKeys), const Offset(-200, 0));
      await tester.tap(ctrl);
      await tester.pump();
      final Finder composer = find.byType(TextField).last;
      await tester.enterText(composer, 'd');
      await settle(tester);
      expect(term.typed.single.bytes, '\x04');
      expect(tester.widget<TextField>(composer).controller!.text, isEmpty);
      await leave(tester);
    });

    testWidgets('a permission prompt: sending waits; the answer is bound to the prompt shown', (WidgetTester tester) async {
      ask = <String, Object?>{
        'question': 'Do you want to proceed?',
        'detail': <Object?>['Bash command', 'git push'],
        'options': <Object?>[
          <String, Object?>{'key': '1', 'label': 'Yes', 'on': true},
          <String, Object?>{'key': '2', 'label': 'No', 'on': false},
        ],
      };
      await pumpView(tester);
      expect(find.text('Do you want to proceed?'), findsOneWidget);
      expect(find.text('Responde primero la pregunta de arriba'), findsOneWidget);

      // The prompt on the desktop changes before the tap lands: nothing is typed.
      ask = <String, Object?>{
        'question': 'Another question?',
        'options': <Object?>[
          <String, Object?>{'key': '1', 'label': 'Yes', 'on': true},
          <String, Object?>{'key': '2', 'label': 'No', 'on': false},
        ],
      };
      calls.clear();
      await tester.ensureVisible(find.byTooltip('1. Yes'));
      await tester.tap(find.byTooltip('1. Yes'));
      await settle(tester);
      expect(calls.where(((String, Map<String, Object?>) c) => c.$1 == '/key'), isEmpty);

      // The same prompt still open: digit, then Enter.
      ScaffoldMessenger.of(tester.element(find.byType(SessionView))).removeCurrentSnackBar();
      await tester.pump(const Duration(seconds: 3));
      await settle(tester);
      expect(find.text('Another question?'), findsOneWidget);
      calls.clear();
      ScaffoldMessenger.of(tester.element(find.byType(SessionView))).clearSnackBars();
      await tester.pumpAndSettle();
      await tester.drag(find.byKey(const ValueKey<String>('cv-feed')), const Offset(0, -3000));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.byTooltip('2. No'));
        await Future<void>.delayed(const Duration(milliseconds: 400));
      });
      await settle(tester);
      expect(<Object?>[for (final (String, Map<String, Object?>) c in calls) if (c.$1 == '/key') c.$2['key']], <Object?>['2', 'Enter']);
      await leave(tester);
    });

    testWidgets('Bottom split pills + compact 1-line header + 5-style Markdown switcher + 2B unified guard chip',
        (WidgetTester tester) async {
      await pumpView(tester, account: 'signara');
      // Splits render as bottom pills in the dock (no top tab strip eating header height)
      expect(find.byType(PaneChips), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('chat-split-tabs')), findsNothing);
      // 2B unified guard + account/MCP chip (no duplicate floating pill)
      expect(find.byKey(const ValueKey<String>('unified-guard-chip')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('guard-pill-ok')), findsOneWidget);
      // 5-style Markdown switcher chip defaults to Lectura
      expect(find.byKey(const ValueKey<String>('chat-style-switcher')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('ai-card-lectura')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('chat-style-switcher')));
      await tester.pumpAndSettle();
      for (final String opt in <String>['Lectura', 'Documento', 'Terminal', 'Tarjetas', 'Denso']) {
        expect(find.text(opt), findsWidgets);
      }
      await tester.tap(find.byKey(const ValueKey<String>('chat-style-opt-terminal')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('ai-card-terminal')), findsAtLeastNWidgets(1));
      // Restore default Lectura
      await tester.tap(find.byKey(const ValueKey<String>('chat-style-switcher')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey<String>('chat-style-opt-lectura')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('ai-card-lectura')), findsOneWidget);
      await leave(tester);
    });

    testWidgets('Camino B: inline hub approval card approves in-session via /api/hub/approval-decide',
        (WidgetTester tester) async {
      hubApproval = <String, Object?>{
        'id': 'ha-1234',
        'server': 'whatsapp',
        'tool': 'send_message',
        'preview': 'whatsapp/send_message\nPara: +5212220000000\nMensaje: Hola de prueba',
        'actionLabel': 'Enviar ahora',
        'remainingSecs': 85,
      };
      await pumpView(tester);
      expect(find.text('CONFIRMAR ENVÍO'), findsOneWidget);
      expect(find.text('whatsapp/send_message'), findsOneWidget);
      expect(find.text('Enviar ahora'), findsOneWidget);
      expect(find.text('Cancelar'), findsOneWidget);

      calls.clear();
      await tester.ensureVisible(find.byKey(const ValueKey<String>('hub-approve-btn')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey<String>('hub-approve-btn')));
      await settle(tester);

      final Map<String, Object?> decide =
          calls.firstWhere(((String, Map<String, Object?>) c) => c.$1 == '/api/hub/approval-decide').$2;
      expect(decide, <String, Object?>{'id': 'ha-1234', 'decision': 'approve'});
      expect(find.byKey(const ValueKey<String>('hub-approve-btn')), findsNothing);
      await leave(tester);
    });

    testWidgets('scrolling up in a short-overflow feed unpins and stays at top without snapping back',
        (WidgetTester tester) async {
      messages = <Map<String, Object?>>[
        <String, Object?>{'r': 'u', 't': 'pregunta anterior'},
        <String, Object?>{'r': 'a', 't': 'respuesta anterior'},
        <String, Object?>{
          'r': 'a',
          't': List<String>.generate(18, (int i) => 'Línea ${i + 1} de una respuesta moderada para desbordar poco el viewport.').join('\n\n'),
        },
      ];
      await pumpView(tester);
      final ScrollableState scrollable = tester.state<ScrollableState>(
        find.descendant(of: find.byKey(const ValueKey<String>('cv-feed')), matching: find.byType(Scrollable)).first,
      );
      final double initialMax = scrollable.position.maxScrollExtent;
      expect(initialMax, greaterThan(20));

      // Drag down (scroll UP toward older messages / top of message).
      await tester.drag(find.byKey(const ValueKey<String>('cv-feed')), const Offset(0, 300));
      await tester.pumpAndSettle();
      final double afterScroll = scrollable.position.pixels;
      expect(afterScroll, lessThan(initialMax - 15), reason: 'must stay scrolled up and never snap back to bottom');

      // Simulate another poll tick; view must NOT snap back to bottom.
      await tester.pump(const Duration(seconds: 3));
      await settle(tester);
      expect(scrollable.position.pixels, closeTo(afterScroll, 2.0));
      await leave(tester);
    });
  });
}
