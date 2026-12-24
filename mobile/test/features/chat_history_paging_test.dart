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
import 'package:comandos_mobile/core/outbox/outbox_store.dart';
import 'package:comandos_mobile/core/polling/app_visibility.dart';
import 'package:comandos_mobile/features/car/car_mode.dart';
import 'package:comandos_mobile/features/chat/chat_controller.dart';
import 'package:comandos_mobile/features/chat/chat_screen.dart';
import 'package:comandos_mobile/features/chat/message_view.dart';
import 'package:comandos_mobile/features/chat/transcript_merge.dart';
import 'package:comandos_mobile/features/notifications/notifications_hook.dart';
import 'package:comandos_mobile/features/voice/voice.dart';
import 'package:comandos_mobile/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

// Synthetic data only. The whole conversation must be readable back in the
// rendered chat: pages of older messages join the live window by id, what
// leaves the window stays, memory is bounded, and one page is asked at a time.

class _NoTimer implements Timer {
  @override
  void cancel() {}
  @override
  bool get isActive => false;
  @override
  int get tick => 0;
}

/// A desktop with a transcript of [total] messages (`u`, `a`, `t` in turn)
/// that answers `POST /chat/transcript` as the server does: a live window of
/// [window] messages with ids, and pages before a cursor.
class FakeDesktop {
  FakeDesktop({required this.total, this.window = 8, this.ids = true, this.long = false});

  /// Answers of 40 paragraphs: taller than the screen.
  final bool long;

  int total;
  final int window;

  /// False: a desktop from before pages (no `id`, `hasMore`, `oldestCursor`).
  final bool ids;
  final List<Map<String, Object?>> requests = <Map<String, Object?>>[];

  /// While set, a page waits for it; its value fails the page when not 200.
  Completer<int>? hold;

  List<Map<String, Object?>> get pages =>
      <Map<String, Object?>>[for (final Map<String, Object?> r in requests) if (r.containsKey('before')) r];
  List<Map<String, Object?>> get polls =>
      <Map<String, Object?>>[for (final Map<String, Object?> r in requests) if (!r.containsKey('before')) r];

  static String idOf(int i) => 'abc123abc123:${i * 100}.0';
  static String longOf(int i) => <String>[textOf(i), for (int n = 0; n < 40; n++) 'Párrafo $n de la respuesta $i.'].join('\n\n');
  static String textOf(int i) => switch (i % 3) { 0 => 'Pregunta $i', 1 => 'Respuesta $i', _ => 'Bash · paso $i' };

  Map<String, Object?> message(int i) => <String, Object?>{
        'r': const <String>['u', 'a', 't'][i % 3],
        't': long && i % 3 == 1 ? longOf(i) : textOf(i),
        if (ids) 'id': idOf(i),
      };

  Map<String, Object?> live() {
    final int from = total > window ? total - window : 0;
    return <String, Object?>{
      'ok': true,
      'agent': 'claude',
      'pane': '%1',
      'token': 'tok-$total',
      'age': 500,
      'messages': <Object?>[for (int i = from; i < total; i++) message(i)],
      if (ids) 'hasMore': from > 0,
      if (ids) 'oldestCursor': total == 0 ? null : idOf(from),
    };
  }

  Map<String, Object?> page(String before, int limit) {
    final int end = int.parse(before.split(':').last.split('.').first) ~/ 100;
    final int from = end > limit ? end - limit : 0;
    return <String, Object?>{
      'ok': true,
      'agent': 'claude',
      'pane': '%1',
      'messages': <Object?>[for (int i = from; i < end; i++) message(i)],
      'hasMore': from > 0,
      'oldestCursor': end == 0 ? null : idOf(from),
    };
  }

  Future<http.Response> handle(http.Request r) async {
    Object body = <String, Object?>{'ok': true};
    int status = 200;
    if (r.url.path == '/chat/transcript') {
      final Map<String, Object?> q = jsonDecode(r.body) as Map<String, Object?>;
      requests.add(q);
      final Object? before = q['before'];
      if (before is String && ids) {
        final Completer<int>? wait = hold;
        if (wait != null) status = await wait.future;
        body = status == 200 ? page(before, (q['limit'] as int?) ?? 80) : <String, Object?>{'error': 'Chat busy'};
      } else if (q['since'] == 'tok-$total') {
        body = <String, Object?>{'ok': true, 'unchanged': true, 'token': 'tok-$total', 'pane': '%1', 'age': 500};
      } else {
        // A desktop that knows no pages ignores `before` and answers its window.
        body = live();
      }
    } else if (r.url.path == '/state') {
      body = <Object?>[];
    }
    return http.Response.bytes(utf8.encode(jsonEncode(body)), status,
        headers: <String, String>{'content-type': 'application/json; charset=utf-8'});
  }
}

ChatMessage msg(int i) =>
    ChatMessage(const <ChatRole>[ChatRole.user, ChatRole.assistant, ChatRole.tool][i % 3], FakeDesktop.textOf(i),
        id: FakeDesktop.idOf(i));
List<ChatMessage> span(int from, int to) => <ChatMessage>[for (int i = from; i < to; i++) msg(i)];
List<String> idsOf(List<ChatMessage> l) => <String>[for (final ChatMessage m in l) m.id];
List<String> idsSpan(int from, int to) => <String>[for (int i = from; i < to; i++) FakeDesktop.idOf(i)];
TranscriptPage pageOf(int from, int to) =>
    TranscriptPage(messages: span(from, to), hasMore: from > 0, oldestCursor: FakeDesktop.idOf(from));

void main() {
  group('ChatHistory', () {
    test('windows join by id: what leaves the window stays, nothing repeats', () {
      final ChatHistory h = ChatHistory();
      expect(h.applyLive(span(10, 18), hasMore: true, cursor: FakeDesktop.idOf(10)), isTrue);
      final List<ChatMessage> first = h.messages;
      expect(h.applyLive(span(13, 21), hasMore: true, cursor: FakeDesktop.idOf(13)), isTrue);
      expect(idsOf(h.messages), idsSpan(10, 21));
      expect(idsOf(h.live), idsSpan(13, 21));
      expect(idsOf(h.messages).toSet(), hasLength(11));
      // A message that did not change keeps its object (widget, parsed markdown, edit).
      expect(identical(h.messages[0], first[0]), isTrue);
      expect(identical(h.messages[5], first[5]), isTrue);
      // What is above the first message kept is still what the server said of it.
      expect(h.hasOlder, isTrue);
      expect(h.cursor, FakeDesktop.idOf(10));
      // The same window again changes nothing.
      final List<ChatMessage> shown = h.messages;
      expect(h.applyLive(span(13, 21), hasMore: true, cursor: FakeDesktop.idOf(13)), isFalse);
      expect(identical(h.messages, shown), isTrue);
    });

    test('a message that grew is replaced in place, never doubled', () {
      final ChatHistory h = ChatHistory()..applyLive(span(0, 3));
      final ChatMessage grown = ChatMessage(ChatRole.tool, 'Bash · paso 2\nRead · /a.rs', id: FakeDesktop.idOf(2));
      h.applyLive(<ChatMessage>[...span(0, 2), grown, msg(3)]);
      expect(idsOf(h.messages), idsSpan(0, 4));
      expect(h.messages[2].text, 'Bash · paso 2\nRead · /a.rs');
    });

    test('a window that shares nothing with the last one is not pasted under old messages', () {
      final ChatHistory h = ChatHistory()
        ..applyLive(span(0, 8))
        ..applyLive(span(4, 12));
      expect(h.messages, hasLength(12));
      // The chat slept through more than a window: what lies between is unknown.
      h.applyLive(span(40, 48), hasMore: true, cursor: FakeDesktop.idOf(40));
      expect(idsOf(h.messages), idsSpan(40, 48));
      expect(h.hasOlder, isTrue);
      expect(h.cursor, FakeDesktop.idOf(40), reason: 'and it can be read back from there');
    });

    test('pages go above everything by id; a page seen twice adds nothing', () {
      final ChatHistory h = ChatHistory()..applyLive(span(20, 28), hasMore: true, cursor: FakeDesktop.idOf(20));
      expect(h.prepend(pageOf(12, 20)), 8);
      expect(idsOf(h.messages), idsSpan(12, 28));
      expect(h.cursor, FakeDesktop.idOf(12));
      expect(h.prepend(pageOf(12, 20)), 0);
      expect(h.hasOlder, isFalse, reason: 'a page that brings nothing and moves nowhere ends the paging');
      // A page that overlaps what is kept only adds what is new.
      final ChatHistory g = ChatHistory()..applyLive(span(20, 28), hasMore: true, cursor: FakeDesktop.idOf(20));
      expect(g.prepend(pageOf(16, 24)), 4);
      expect(idsOf(g.messages), idsSpan(16, 28));
      // The start of the conversation: nothing more above.
      expect(g.prepend(TranscriptPage(messages: span(0, 16), hasMore: false, oldestCursor: FakeDesktop.idOf(0))), 16);
      expect(g.hasOlder, isFalse);
      expect(idsOf(g.messages), idsSpan(0, 28));
    });

    test('memory is bounded: at the end, the oldest give way and can be asked again', () {
      final ChatHistory h = ChatHistory(maxRetained: 20);
      for (int end = 8; end <= 200; end += 3) {
        h.applyLive(span(end - 8, end), hasMore: end > 8, cursor: FakeDesktop.idOf(end - 8));
        expect(h.messages.length, lessThanOrEqualTo(20));
      }
      expect(idsOf(h.messages), idsSpan(180, 200), reason: 'the latest 20, with no hole');
      expect(h.hasOlder, isTrue);
      expect(h.cursor, FakeDesktop.idOf(180), reason: 'the cursor follows the first message kept');
      expect(h.gapIndex, isNull);
    });

    test('memory is bounded: reading far up, the ones next to the live window give way', () {
      final ChatHistory h = ChatHistory(maxRetained: 20)
        ..applyLive(span(92, 100), hasMore: true, cursor: FakeDesktop.idOf(92));
      for (int from = 84; from >= 60; from -= 8) {
        h.prepend(pageOf(from, from + 8));
        expect(h.messages.length, lessThanOrEqualTo(20));
      }
      // The oldest 12 loaded are kept, then the live window; between them a gap.
      expect(idsOf(h.messages), <String>[...idsSpan(60, 72), ...idsSpan(92, 100)]);
      expect(h.gapIndex, 12);
      expect(h.cursor, FakeDesktop.idOf(60));
      expect(h.hasOlder, isTrue);
      // The agent goes on: the window moves, the kept block does not grow into the gap.
      h.applyLive(span(95, 103), hasMore: true, cursor: FakeDesktop.idOf(95), keepOldest: true);
      expect(idsOf(h.messages), <String>[...idsSpan(60, 72), ...idsSpan(95, 103)]);
      // Back at the end with the block still kept apart: if it must give way,
      // it does from its top, and the cursor follows its first message.
      final ChatHistory tight = ChatHistory(maxRetained: 1000, maxOlderChars: 60)
        ..applyLive(span(92, 100), hasMore: true, cursor: FakeDesktop.idOf(92))
        ..prepend(pageOf(84, 92))
        ..prepend(pageOf(76, 84));
      expect(tight.gapIndex, isNotNull);
      final int kept = tight.messages.length;
      tight.applyLive(
        <ChatMessage>[...span(93, 100), ChatMessage(ChatRole.assistant, 'x' * 10, id: FakeDesktop.idOf(100))],
        hasMore: true,
        cursor: FakeDesktop.idOf(93),
      );
      expect(tight.messages.length, lessThanOrEqualTo(kept));
      expect(tight.cursor, tight.messages.first.id);
      expect(tight.hasOlder, isTrue);
      // «Ir a lo más reciente»: only the window, and the page above it can be asked again.
      h.dropOlder();
      expect(idsOf(h.messages), idsSpan(95, 103));
      expect(h.gapIndex, isNull);
      expect(h.cursor, FakeDesktop.idOf(95));
      expect(h.hasOlder, isTrue);
    });

    test('memory is bounded in characters too', () {
      final ChatHistory h = ChatHistory(maxRetained: 1000, maxOlderChars: 5000)
        ..applyLive(span(50, 58), hasMore: true, cursor: FakeDesktop.idOf(50));
      final List<ChatMessage> big = <ChatMessage>[
        for (int i = 40; i < 50; i++) ChatMessage(ChatRole.assistant, 'x' * 1000, id: FakeDesktop.idOf(i)),
      ];
      h.prepend(TranscriptPage(messages: big, hasMore: true, oldestCursor: FakeDesktop.idOf(40)));
      final int above = h.messages.length - h.live.length;
      expect(above, 5, reason: '5 000 characters above the window, no more');
      expect(h.messages.first.id, FakeDesktop.idOf(40), reason: 'the reader is at the top: the oldest stay');
    });

    test('a desktop that names no messages: its window is the chat, as before', () {
      List<ChatMessage> plain(int from, int to) =>
          <ChatMessage>[for (final ChatMessage m in span(from, to)) ChatMessage(m.role, m.text)];
      final ChatHistory h = ChatHistory()..applyLive(plain(0, 8));
      h.applyLive(plain(3, 11));
      expect(<String>[for (final ChatMessage m in h.messages) m.text], <String>[for (int i = 3; i < 11; i++) FakeDesktop.textOf(i)]);
      expect(h.hasOlder, isFalse);
      expect(h.cursor, isNull);
      expect(h.gapIndex, isNull);
    });
  });

  group('ChatController', () {
    late FakeDesktop desktop;
    late Connection connection;
    late Outbox outbox;
    late ChatController chat;

    Future<void> start(FakeDesktop d, {int maxRetained = ChatHistory.maxRetainedMobile}) async {
      desktop = d;
      final MemoryCredentialStore creds = MemoryCredentialStore()
        ..value = const PairedServer(host: 'mi-equipo.mi-red.ts.net', token: 'TOKEN');
      connection = Connection(creds, apiFactory: (PairedServer s) => ComandosApi(s, client: MockClient(d.handle)));
      await connection.load();
      outbox = Outbox(
        store: MemoryOutboxStore(),
        transport: ApiMessageTransport(() => connection.api),
        timer: (Duration d, void Function() cb) => _NoTimer(),
      );
      await outbox.load();
      chat = ChatController(session: 'term-r1', connection: connection, outbox: outbox, maxRetained: maxRetained)
        ..setVisible(true);
      await pumpEventQueue();
    }

    Future<void> poll() async {
      chat.poke();
      await pumpEventQueue();
    }

    tearDown(() {
      chat
        ..setVisible(false)
        ..dispose();
    });

    test('one page on its way at a time, only when asked, and it joins above the window', () async {
      await start(FakeDesktop(total: 100));
      expect(idsOf(chat.messages), idsSpan(92, 100));
      expect(chat.hasOlder, isTrue);
      expect(desktop.pages, isEmpty, reason: 'polling never asks for a page');

      desktop.hold = Completer<int>();
      final Future<void> first = chat.loadOlder();
      unawaited(chat.loadOlder());
      unawaited(chat.loadOlder());
      await pumpEventQueue();
      expect(chat.loadingOlder, isTrue);
      expect(desktop.pages, hasLength(1));
      expect(desktop.pages.single['before'], FakeDesktop.idOf(92));
      expect(desktop.pages.single['limit'], ChatController.pageSize);
      // Polling goes on meanwhile, without a cursor, and a new message arrives.
      desktop.total = 101;
      await poll();
      expect(desktop.pages, hasLength(1));
      expect(idsOf(chat.messages), idsSpan(92, 101));

      desktop.hold!.complete(200);
      await first;
      expect(chat.loadingOlder, isFalse);
      expect(chat.olderError, isNull);
      expect(idsOf(chat.messages), idsSpan(12, 101));
      expect(chat.hasOlder, isTrue);
      // Nothing asks for the next page by itself.
      desktop.hold = null;
      await poll();
      await poll();
      expect(desktop.pages, hasLength(1));
      // The next one starts where this one ended, and the last one ends the paging.
      await chat.loadOlder();
      expect(desktop.pages.last['before'], FakeDesktop.idOf(12));
      expect(idsOf(chat.messages), idsSpan(0, 101));
      expect(chat.hasOlder, isFalse);
      await chat.loadOlder();
      expect(desktop.pages, hasLength(2));
      expect(desktop.polls.every((Map<String, Object?> q) => !q.containsKey('limit')), isTrue);
    });

    test('older messages loaded are not lost when the window moves on', () async {
      await start(FakeDesktop(total: 100));
      await chat.loadOlder();
      expect(idsOf(chat.messages), idsSpan(12, 100));
      desktop.total = 105;
      await poll();
      expect(idsOf(chat.messages), idsSpan(12, 105));
      expect(idsOf(chat.live), idsSpan(97, 105));
      // The outbox still counts in the live window only, as the desktop does.
      expect(chat.baselineFor(FakeDesktop.textOf(15)), 0);
      expect(chat.baselineFor(FakeDesktop.textOf(99)), 1);
    });

    test('kept messages never go over the bound, whatever is loaded', () async {
      await start(FakeDesktop(total: 2000), maxRetained: 200);
      for (int i = 0; i < 8; i++) {
        await chat.loadOlder();
        expect(chat.messages.length, lessThanOrEqualTo(200));
      }
      expect(desktop.pages, hasLength(8));
      // Far up: the oldest loaded stay, the live window stays, the middle was let go.
      expect(chat.messages.first.id, FakeDesktop.idOf(2000 - 8 - 8 * 80));
      expect(chat.gapIndex, 192);
      expect(idsOf(chat.live), idsSpan(1992, 2000));
      chat.backToLatest();
      expect(idsOf(chat.messages), idsSpan(1992, 2000));
      expect(chat.hasOlder, isTrue);
      await chat.loadOlder();
      expect(idsOf(chat.messages), idsSpan(1912, 2000), reason: 'and it loads again from the window up');
    });

    test('a page that fails says so and can be asked again; a busy desktop is tried once more', () async {
      await start(FakeDesktop(total: 100));
      desktop.hold = Completer<int>()..complete(500);
      await chat.loadOlder();
      expect(chat.olderError, isNotNull);
      expect(chat.loadingOlder, isFalse);
      expect(idsOf(chat.messages), idsSpan(92, 100));
      expect(chat.hasOlder, isTrue);
      desktop.hold = null;
      await chat.loadOlder();
      expect(chat.olderError, isNull);
      expect(idsOf(chat.messages), idsSpan(12, 100));
      // 429: the same page once more after a moment, not a loop.
      final int before = desktop.pages.length;
      desktop.hold = Completer<int>()..complete(429);
      await chat.loadOlder();
      expect(desktop.pages.length, before + 2);
      expect(chat.olderError, isNotNull);
    });

    test('a page that arrives after the pane changed is dropped', () async {
      await start(FakeDesktop(total: 100));
      desktop.hold = Completer<int>();
      final Future<void> late_ = chat.loadOlder();
      await pumpEventQueue();
      chat.setPane('%2');
      expect(chat.loadingOlder, isFalse);
      await pumpEventQueue();
      desktop.hold!.complete(200);
      await late_;
      await pumpEventQueue();
      expect(idsOf(chat.messages), idsSpan(92, 100), reason: 'only the window of the new pane');
    });

    test('a desktop from before pages: the window is the chat and nothing is asked', () async {
      await start(FakeDesktop(total: 100, ids: false));
      expect(chat.messages, hasLength(8));
      expect(chat.messages.every((ChatMessage m) => m.id.isEmpty), isTrue);
      expect(chat.hasOlder, isFalse);
      await chat.loadOlder();
      expect(desktop.pages, isEmpty);
      desktop.total = 103;
      await poll();
      expect(<String>[for (final ChatMessage m in chat.messages) m.text],
          <String>[for (int i = 95; i < 103; i++) FakeDesktop.textOf(i)],
          reason: 'what leaves the window cannot be told apart, so it goes, as before');
      // Its answer to a `before` it does not know is its window: never a page.
      final TranscriptPage page =
          await connection.api!.transcriptBefore(session: 'term-r1', before: FakeDesktop.idOf(95));
      expect(page.messages, isEmpty);
      expect(page.hasMore, isFalse);
    });
  });

  group('feed', () {
    late Directory dir;
    late FakeDesktop desktop;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('paging');
      sl.reset();
    });

    tearDown(() async {
      sl.reset();
      await dir.delete(recursive: true);
    });

    Future<void> open(WidgetTester tester, FakeDesktop d) async {
      desktop = d;
      final MemoryCredentialStore creds = MemoryCredentialStore()
        ..value = const PairedServer(host: 'mi-equipo.mi-red.ts.net', token: 'TOKEN');
      final Connection connection =
          Connection(creds, apiFactory: (PairedServer s) => ComandosApi(s, client: MockClient(d.handle)));
      await connection.load();
      final Outbox outbox = Outbox(
        store: MemoryOutboxStore(),
        transport: ApiMessageTransport(() => connection.api),
        timer: (Duration d, void Function() cb) => _NoTimer(),
      );
      await outbox.load();
      sl
        ..register<ErrorReporter>(ErrorReporter())
        ..register<AppVisibility>(AppVisibility())
        ..register<Connection>(connection)
        ..register<Outbox>(outbox)
        ..register<DraftStore>(DraftStore('${dir.path}/drafts.json'))
        ..register<NotificationsHook>(NoNotifications());
      registerVoice();
      registerCarMode();
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        theme: buildTheme(),
        navigatorKey: AppNavigator.key,
        navigatorObservers: <NavigatorObserver>[AppNavigator.routes],
        home: const ChatScreen(session: 'term-r1'),
      ));
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
    }

    Future<void> settle(WidgetTester tester) async {
      for (int i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
    }

    Future<void> close(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 3));
    }

    /// Texts of the messages mounted in the feed, top to bottom.
    List<String> drawn(WidgetTester tester) {
      final List<(double, String)> rows = <(double, String)>[
        for (final Element e in find.byType(MessageView, skipOffstage: false).evaluate())
          (
            tester.getTopLeft(find.byElementPredicate((Element x) => identical(x, e), skipOffstage: false)).dy,
            (e.widget as MessageView).message.text,
          ),
      ]..sort(((double, String) a, (double, String) b) => a.$1.compareTo(b.$1));
      return <String>[for (final (double, String) r in rows) r.$2];
    }

    /// Where on screen the message that starts with [text] begins.
    double topOf(WidgetTester tester, String text) {
      final Finder f = find.byWidgetPredicate((Widget w) => w is MessageView && w.message.text.startsWith(text));
      expect(f, findsOneWidget, reason: text);
      return tester.getTopLeft(f).dy;
    }

    /// Scrolls up as a finger does, a stretch at a time, to the top of what is loaded.
    Future<void> toTop(WidgetTester tester) async {
      // Until the feed stops moving (a page of prompts is taller since each
      // one is a «TÚ» surface), a fixed number of drags at most.
      final ScrollPosition p = Scrollable.of(tester.element(find.byType(MessageView).first)).position;
      for (int i = 0; i < 30; i++) {
        final double before = p.pixels;
        await tester.drag(find.byKey(const ValueKey<String>('cv-feed')), const Offset(0, 500));
        await tester.pump(const Duration(milliseconds: 40));
        if (i >= 13 && p.pixels == before) break;
      }
      await tester.pump(const Duration(milliseconds: 400));
    }

    int numberOf(String text) => int.parse(text.split('\n').first.split(' ').last);

    testWidgets('unfolding and loading older messages never moves what is on screen', (WidgetTester tester) async {
      await open(tester, FakeDesktop(total: 400, window: 8, long: true));
      // Folded: from the last answer on, and one pill that says there is more.
      expect(drawn(tester).first, startsWith('Respuesta 397'));
      expect(find.byKey(const ValueKey<String>('cv-older')), findsNothing);
      // The reader goes to the top of the answer, where the pill is.
      await tester.drag(find.byKey(const ValueKey<String>('cv-feed')), const Offset(0, 3000));
      await settle(tester);
      expect(find.text('Ver mensajes anteriores'), findsOneWidget);
      final double answer = topOf(tester, 'Respuesta 397');

      await tester.tap(find.text('Ver mensajes anteriores'));
      await settle(tester);
      expect(topOf(tester, 'Respuesta 397'), moreOrLessEquals(answer, epsilon: 0.5),
          reason: 'the last answer stays where it was');
      expect(find.text('Ver mensajes anteriores'), findsNothing);
      expect(topOf(tester, 'Pregunta 396'), lessThan(answer), reason: 'the older ones are above it');
      expect(desktop.pages, isEmpty, reason: 'unfolding what is already here asks for nothing');

      // Up to the top of what is loaded: the page above is asked for by itself, once.
      desktop.hold = Completer<int>();
      await toTop(tester);
      expect(desktop.pages, hasLength(1));
      expect(desktop.pages.single['before'], FakeDesktop.idOf(392));
      // One row at the top while there is more: it loads (or says so), or hides. No second pill.
      expect(find.text('Cargando anteriores…'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('cv-hide')), findsOneWidget);
      expect(find.text('Ocultar mensajes anteriores'), findsNothing);
      final double seen = topOf(tester, 'Pregunta 393');
      // Scrolling about while it loads asks for nothing more.
      await tester.drag(find.byKey(const ValueKey<String>('cv-feed')), const Offset(0, -30));
      await tester.drag(find.byKey(const ValueKey<String>('cv-feed')), const Offset(0, 30));
      await tester.pump(const Duration(seconds: 1));
      expect(desktop.pages, hasLength(1));
      desktop.hold!.complete(200);
      desktop.hold = null;
      await settle(tester);
      expect(topOf(tester, 'Pregunta 393'), moreOrLessEquals(seen, epsilon: 0.5),
          reason: 'the page went in above; what was on screen did not move');
      // Staying there loads nothing else.
      await tester.pump(const Duration(seconds: 2));
      await settle(tester);
      expect(desktop.pages, hasLength(1));

      // Going on up: the page is there, above, in order and without repeats.
      await tester.drag(find.byKey(const ValueKey<String>('cv-feed')), const Offset(0, 2500));
      await settle(tester);
      final List<String> shown = drawn(tester);
      expect(shown.toSet().length, shown.length, reason: 'no message twice');
      expect(numberOf(shown.first), lessThan(392), reason: 'messages of the page are on screen');
      int last = -1;
      for (final String text in shown) {
        expect(numberOf(text), greaterThan(last), reason: 'out of order');
        last = numberOf(text);
      }
      expect(desktop.pages, hasLength(1), reason: 'far from its top: nothing asked');
      // Only what is near the screen is built, not the hundreds kept.
      expect(find.byType(MessageView, skipOffstage: false).evaluate().length, lessThan(40));
      await close(tester);
    });

    testWidgets('«Cargar anteriores» loads by hand, says it is loading, and a failure can be retried',
        (WidgetTester tester) async {
      // One short answer in the window: nothing to scroll, so nothing loads by itself.
      await open(tester, FakeDesktop(total: 401, window: 1));
      expect(drawn(tester), <String>['Respuesta 400']);
      // Nothing kept above the last answer: unfolding asks for the first page at once.
      desktop.hold = Completer<int>();
      await tester.tap(find.text('Ver mensajes anteriores'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      expect(desktop.pages, hasLength(1));
      expect(find.text('Cargando anteriores…'), findsOneWidget);
      desktop.hold!.complete(500);
      await settle(tester);
      expect(find.text('No se pudieron cargar · Reintentar'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      expect(desktop.pages, hasLength(1), reason: 'a failure is not retried by itself');

      desktop.hold = null;
      await tester.tap(find.byKey(const ValueKey<String>('cv-older')));
      await settle(tester);
      expect(desktop.pages, hasLength(2));
      expect(find.text('Cargando anteriores…'), findsNothing);
      final List<String> shown = drawn(tester);
      expect(shown.last, 'Respuesta 400');
      expect(shown.length, greaterThan(5), reason: 'the page is above the answer: $shown');
      // The end of the conversation stays at the bottom of the view, older messages above it.
      final Rect view = tester.getRect(find.byKey(const ValueKey<String>('cv-feed')));
      final Rect answer = tester.getRect(find.byWidgetPredicate((Widget w) => w is MessageView && w.message.text == 'Respuesta 400'));
      expect(answer.bottom, inInclusiveRange(view.bottom - 40, view.bottom));

      // «Ocultar» folds it all back to the last answer (the page asked for on
      // the way to the top arrives folded, and shows nothing).
      desktop.hold = Completer<int>();
      await toTop(tester);
      await tester.tap(find.byKey(const ValueKey<String>('cv-hide')));
      desktop.hold!.complete(200);
      desktop.hold = null;
      await settle(tester);
      expect(drawn(tester), <String>['Respuesta 400']);
      expect(find.text('Ver mensajes anteriores'), findsOneWidget);
      await close(tester);
    });

    testWidgets('a desktop from before pages: the fold works as it did and nothing offers to load',
        (WidgetTester tester) async {
      await open(tester, FakeDesktop(total: 400, window: 8, ids: false));
      expect(find.text('Ver 5 mensajes anteriores'), findsOneWidget);
      await tester.tap(find.text('Ver 5 mensajes anteriores'));
      await settle(tester);
      expect(find.text('Ocultar mensajes anteriores'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('cv-older')), findsNothing);
      await tester.drag(find.byKey(const ValueKey<String>('cv-feed')), const Offset(0, 600));
      await settle(tester);
      expect(desktop.pages, isEmpty);
      expect(drawn(tester), <String>[for (int i = 392; i < 400; i++) FakeDesktop.textOf(i)]);
      await close(tester);
    });
  });
}
