import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:comandos_mobile/core/api/api_client.dart';
import 'package:comandos_mobile/core/config/credential_store.dart';
import 'package:comandos_mobile/core/config/paired_server.dart';
import 'package:comandos_mobile/core/connection.dart';
import 'package:comandos_mobile/core/locator.dart';
import 'package:comandos_mobile/core/models/transcript.dart';
import 'package:comandos_mobile/core/outbox/message_transport.dart';
import 'package:comandos_mobile/core/outbox/outbox.dart';
import 'package:comandos_mobile/core/outbox/outbox_store.dart';
import 'package:comandos_mobile/features/chat/chat_controller.dart';
import 'package:comandos_mobile/features/voice/chat_voice.dart';
import 'package:comandos_mobile/features/voice/reply_feed.dart';
import 'package:comandos_mobile/features/voice/voice.dart';
import 'package:comandos_mobile/features/voice/voice_services.dart';
import 'package:comandos_mobile/features/voice/voice_settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'reply_feed_test.dart' show FakeSource;
import 'voice_fakes.dart';

class _NoTransport implements MessageTransport {
  @override
  dynamic noSuchMethod(Invocation invocation) => Completer<Never>().future;
}

class _MemoryCreds implements CredentialStore {
  PairedServer? server;
  @override
  Future<PairedServer?> load() async => server;
  @override
  Future<void> save(PairedServer s) async => server = s;
  @override
  Future<void> clear() async => server = null;
}

class _FakeChatController extends ChatController {
  _FakeChatController({
    required super.session,
    super.pane,
    required super.connection,
    required super.outbox,
  });

  List<ChatMessage> fakeMessages = const <ChatMessage>[];
  bool fakeLoaded = true;
  bool fakeWorking = false;
  int pokes = 0;

  @override
  List<ChatMessage> get messages => fakeMessages;
  @override
  bool get loaded => fakeLoaded;
  @override
  bool get working => fakeWorking;

  @override
  void poke() {
    pokes++;
  }

  void pushTurn(String question, String answer) {
    fakeMessages = <ChatMessage>[
      ...fakeMessages,
      ChatMessage(ChatRole.user, question),
      ChatMessage(ChatRole.assistant, answer),
    ];
    fakeWorking = false;
    notifyListeners();
  }
}

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('auto-reader-fallback');
  });

  tearDown(() async {
    await dir.delete(recursive: true);
  });

  testWidgets(
      'empty-text ReplyKind.done on live feed pokes chat and falls back to reading transcript',
      (WidgetTester tester) async {
    sl.reset();
    final List<String> spoken = <String>[];
    final VoiceServices v = VoiceServices.instance = testVoiceServices(dir: dir.path);
    await v.ready();
    await v.settings.setAutoRead('demo', true);
    registerVoice();

    final Connection conn = Connection(
      _MemoryCreds(),
      apiFactory: (PairedServer s) => ComandosApi(
        s,
        client: MockClient((http.Request _) async => http.Response(jsonEncode(<String, Object?>{'ok': true}), 200)),
      ),
    );
    final Outbox outbox = Outbox(store: MemoryOutboxStore(), transport: _NoTransport());
    await outbox.load();

    final _FakeChatController chat = _FakeChatController(
      session: 'demo',
      pane: '%5',
      connection: conn,
      outbox: outbox,
    )..fakeMessages = <ChatMessage>[
        ChatMessage(ChatRole.assistant, 'Mensaje inicial ya escuchado.'),
      ];

    final FakeSource src = FakeSource();
    final Completer<ReplyPage?> nextEvent = Completer<ReplyPage?>();
    src.answers
      ..add(() => const ReplyPage(10, <ReplyEvent>[])) // initial baseline -> feed is live
      ..add(() => nextEvent.future);
    final ReplyFeed feed = ReplyFeed(
      source: src,
      cursor: MemoryCursorStore(),
      sleep: (Duration _, Future<void> _) async {},
    );

    await tester.pumpWidget(MaterialApp(
      home: ChatAutoReader(
        session: 'demo',
        chat: chat,
        feed: feed,
        watcherSettle: Duration.zero,
        onRead: (String text, {required ReadMode mode}) async {
          spoken.add(text);
        },
      ),
    ));
    await tester.pump();
    await tester.pump();

    expect(feed.live, isTrue);
    expect(spoken, <String>['Mensaje inicial ya escuchado.']);
    expect(chat.pokes, 0);

    // Provider hook sends an empty-text `done` event for the active session/pane.
    nextEvent.complete(const ReplyPage(11, <ReplyEvent>[
      ReplyEvent(seq: 11, session: 'demo', pane: '%5', kind: ReplyKind.done, turn: 't2', text: ''),
    ]));
    await tester.pump();
    await tester.pump();

    expect(chat.pokes, greaterThanOrEqualTo(1));

    // Poked transcript arrives right after the empty-text `done` event -> must be read!
    chat.pushTurn('Siguiente pregunta', 'Respuesta nueva leída por el fallback del transcript.');
    await tester.pump();

    expect(spoken, <String>[
      'Mensaje inicial ya escuchado.',
      'Respuesta nueva leída por el fallback del transcript.',
    ]);

    await tester.pumpWidget(const SizedBox());
    feed.dispose();
    chat.dispose();
    conn.dispose();
    sl.reset();
    VoiceServices.instance = null;
  });

  testWidgets(
      'empty-text ReplyKind.done still reads transcript when transcript beat the hook',
      (WidgetTester tester) async {
    sl.reset();
    final List<String> spoken = <String>[];
    final VoiceServices v = VoiceServices.instance = testVoiceServices(dir: dir.path);
    await v.ready();
    await v.settings.setAutoRead('demo', true);
    registerVoice();

    final Connection conn = Connection(
      _MemoryCreds(),
      apiFactory: (PairedServer s) => ComandosApi(
        s,
        client: MockClient((http.Request _) async => http.Response(jsonEncode(<String, Object?>{'ok': true}), 200)),
      ),
    );
    final Outbox outbox = Outbox(store: MemoryOutboxStore(), transport: _NoTransport());
    await outbox.load();

    final _FakeChatController chat = _FakeChatController(
      session: 'demo',
      pane: '%5',
      connection: conn,
      outbox: outbox,
    )..fakeMessages = <ChatMessage>[
        ChatMessage(ChatRole.assistant, 'Turno uno.'),
      ];

    final FakeSource src = FakeSource();
    final Completer<ReplyPage?> nextEvent = Completer<ReplyPage?>();
    src.answers
      ..add(() => const ReplyPage(20, <ReplyEvent>[]))
      ..add(() => nextEvent.future);
    final ReplyFeed feed = ReplyFeed(
      source: src,
      cursor: MemoryCursorStore(),
      sleep: (Duration _, Future<void> _) async {},
    );

    await tester.pumpWidget(MaterialApp(
      home: ChatAutoReader(
        session: 'demo',
        chat: chat,
        feed: feed,
        watcherSettle: Duration.zero,
        onRead: (String text, {required ReadMode mode}) async {
          spoken.add(text);
        },
      ),
    ));
    await tester.pump();
    await tester.pump();
    expect(feed.live, isTrue);
    expect(spoken, <String>['Turno uno.']);

    // Transcript updates BEFORE the empty-text `done` event arrives: while the
    // feed is live, `_onChat` suppresses speaking because it expects the feed.
    chat.pushTurn('Pregunta dos', 'Turno dos ya visible en transcript.');
    await tester.pump();
    expect(spoken, <String>['Turno uno.']);

    // Hook arrives late with empty text: fallback must immediately read Turno dos.
    nextEvent.complete(const ReplyPage(21, <ReplyEvent>[
      ReplyEvent(seq: 21, session: 'demo', pane: '%5', kind: ReplyKind.done, turn: 't3', text: ''),
    ]));
    await tester.pump();
    await tester.pump();

    expect(chat.pokes, greaterThanOrEqualTo(1));
    expect(spoken, <String>[
      'Turno uno.',
      'Turno dos ya visible en transcript.',
    ]);

    await tester.pumpWidget(const SizedBox());
    feed.dispose();
    chat.dispose();
    conn.dispose();
    sl.reset();
    VoiceServices.instance = null;
  });
}
