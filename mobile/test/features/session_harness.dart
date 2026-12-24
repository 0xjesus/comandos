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
import 'package:comandos_mobile/core/outbox/drafts.dart';
import 'package:comandos_mobile/core/outbox/message_transport.dart';
import 'package:comandos_mobile/core/outbox/outbox.dart';
import 'package:comandos_mobile/core/outbox/outbox_store.dart';
import 'package:comandos_mobile/core/polling/app_visibility.dart';
import 'package:comandos_mobile/features/chat/pane_rows.dart';
import 'package:comandos_mobile/features/chat/session_view.dart';
import 'package:comandos_mobile/features/chat/term_keys.dart';
import 'package:comandos_mobile/ui/palettes.dart';
import 'package:comandos_mobile/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _NoTimer implements Timer {
  @override
  void cancel() {}
  @override
  bool get isActive => false;
  @override
  int get tick => 0;
}

/// Records what the dock types over the terminal WebSocket.
class HarnessTermInput implements TermInput {
  final List<({String? pane, bool split, String bytes})> typed = <({String? pane, bool split, String bytes})>[];

  @override
  Future<String?> type({required String session, String? pane, required bool split, required String bytes}) async {
    typed.add((pane: pane, split: split, bytes: bytes));
    return null;
  }

  @override
  void close() {}
}

http.Response jsonResponse(Object body, [int status = 200]) => http.Response.bytes(utf8.encode(jsonEncode(body)), status,
    headers: <String, String>{'content-type': 'application/json; charset=utf-8'});

/// A [SessionView] over a fake desktop: what it answers is set by the test,
/// and every request is recorded. Nothing here leaves the process.
class SessionHarness {
  late Directory dir;
  late HarnessTermInput term;
  late Connection connection;
  late Outbox outbox;

  /// Every request: its path and its body (or its query, for a GET).
  final List<(String, Map<String, Object?>)> calls = <(String, Map<String, Object?>)>[];

  List<Map<String, Object?>> messages = <Map<String, Object?>>[];

  /// The open question; null: `ask: null` (nothing asked).
  Map<String, Object?>? ask;

  /// False: the answer carries no `ask` key (the screen could not be read).
  bool askKey = true;
  Map<String, Object?>? hubApproval;
  List<Map<String, Object?>> stateRows = <Map<String, Object?>>[];

  /// What `POST /chat/answer` does; null: `{ok: true}`.
  FutureOr<http.Response> Function(Map<String, Object?> body)? onAnswer;

  /// What `GET /commands/slash` answers; null: 404 (an older desktop).
  FutureOr<http.Response> Function(Map<String, String> query)? onSlash;

  Iterable<Map<String, Object?>> callsTo(String path) =>
      calls.where(((String, Map<String, Object?>) c) => c.$1 == path).map(((String, Map<String, Object?>) c) => c.$2);

  static Map<String, Object?> pane(String id, {String agent = 'claude', String status = 'idle', bool active = false}) =>
      <String, Object?>{
        'session': 'term-r1',
        'pane': id,
        'agent': agent,
        'model': 'claude-fable-5-2',
        'status': status,
        'alive': true,
        if (active) 'paneActive': true,
      };

  Future<void> setUp() async {
    dir = await Directory.systemTemp.createTemp('session_harness');
    calls.clear();
    savedPanes.clear();
    ask = null;
    askKey = true;
    hubApproval = null;
    onAnswer = null;
    onSlash = null;
    messages = <Map<String, Object?>>[
      <String, Object?>{'r': 'u', 't': 'primera pregunta'},
      <String, Object?>{'r': 'a', 't': 'Respuesta de la IA'},
    ];
    stateRows = <Map<String, Object?>>[pane('%1', active: true)];
    term = HarnessTermInput();
    TermKeys.debugInput = (Connection _) => term;
    sl.reset();
    final MockClient client = MockClient((http.Request r) async {
      final Map<String, Object?> body = r.method == 'GET'
          ? <String, Object?>{...r.url.queryParameters}
          : (r.body.isEmpty ? <String, Object?>{} : jsonDecode(r.body) as Map<String, Object?>);
      calls.add((r.url.path, body));
      switch (r.url.path) {
        case '/state':
          return jsonResponse(stateRows);
        case '/chat/transcript':
          return jsonResponse(<String, Object?>{
            'ok': true,
            'agent': 'claude',
            'pane': body['pane'] ?? '%1',
            'token': 't-${messages.length}',
            'age': 500,
            'messages': messages,
            if (askKey) 'ask': ask,
            'hubApproval': hubApproval,
          });
        case '/chat/answer':
          return await onAnswer?.call(body) ?? jsonResponse(<String, Object?>{'ok': true});
        case '/commands/slash':
          return await onSlash?.call(r.url.queryParameters) ?? http.Response('{"error":"Not found"}', 404);
        case '/session-seen' || '/key':
          return jsonResponse(<String, Object?>{'ok': true});
        case '/session/message':
          return jsonResponse(<String, Object?>{'ok': true, 'status': 'delivered', 'duplicate': false});
      }
      return http.Response('{"error":"Not found"}', 404);
    });
    final MemoryCredentialStore creds = MemoryCredentialStore()
      ..value = const PairedServer(host: 'mi-equipo.mi-red.ts.net', token: 'TOKEN');
    connection = Connection(creds, apiFactory: (PairedServer s) => ComandosApi(s, client: client));
    await connection.load();
    outbox = Outbox(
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
  }

  Future<void> tearDown() async {
    TermKeys.debugInput = null;
    sl.reset();
    await dir.delete(recursive: true);
  }

  /// Lets the fake's answers arrive and the view paint them.
  Future<void> settle(WidgetTester tester, {int rounds = 4}) async {
    for (int i = 0; i < rounds; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
  }

  /// The next poll of the transcript (every 2 s while the chat is open).
  Future<void> poll(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 3));
    await settle(tester);
  }

  Future<void> pumpView(
    WidgetTester tester, {
    DesktopPalette? palette,
    bool terminal = false,
    Size? size,
    String agent = 'claude',
    String account = 'main',
    EdgeInsets viewInsets = EdgeInsets.zero,
    VoidCallback? onOpenTerminal,
    ValueChanged<bool>? onAsking,
  }) async {
    final Size s = size ?? (palette == null ? const Size(412, 915) : const Size(1200, 800));
    tester.view.physicalSize = s * 2;
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: palette?.toThemeData() ?? buildTheme(),
      navigatorKey: AppNavigator.key,
      navigatorObservers: <NavigatorObserver>[AppNavigator.routes],
      home: Builder(
        builder: (BuildContext context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(viewInsets: viewInsets),
          child: Scaffold(
            resizeToAvoidBottomInset: false,
            body: SafeArea(
              child: SessionView(
                session: 'term-r1',
                title: 'Tienda',
                agent: agent,
                account: account,
                terminal: terminal,
                desktopPalette: palette,
                onOpenTerminal: onOpenTerminal,
                onAsking: onAsking,
                terminalBuilder: (BuildContext _, String _, String? _, String _) => const SizedBox.expand(),
              ),
            ),
          ),
        ),
      ),
    ));
    await settle(tester);
  }

  Future<void> leave(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 6));
  }

  /// The composer's field: the desktop box, or the phone's composer.
  Finder get box => find.byType(TextField).last;

  TextEditingController controllerOf(WidgetTester tester) => tester.widget<TextField>(box).controller!;
}
