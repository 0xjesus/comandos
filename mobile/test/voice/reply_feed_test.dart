import 'dart:async';

import 'package:comandos_mobile/core/api/api_errors.dart';
import 'package:comandos_mobile/features/voice/reply_feed.dart';
import 'package:flutter_test/flutter_test.dart';

/// One `GET /replies` answer: a page, null (404) or an error.
typedef Answer = FutureOr<ReplyPage?> Function();

class FakeSource implements ReplySource {
  final List<Answer> answers = <Answer>[];
  final List<(int, int)> calls = <(int, int)>[];

  /// Called once the scripted answers ran out: blocks until cancelled.
  @override
  Future<ReplyPage?> fetch({required int after, required int wait, Future<void>? cancel}) async {
    calls.add((after, wait));
    if (answers.isEmpty) {
      await (cancel ?? Completer<void>().future);
      throw const RequestTimeoutException();
    }
    return answers.removeAt(0)();
  }
}

ReplyEvent ev(int seq, String turn, {ReplyKind kind = ReplyKind.done, String session = 'relotto', String text = 'Listo.'}) =>
    ReplyEvent(seq: seq, session: session, kind: kind, turn: turn, text: text);

Future<void> settle() async {
  for (int i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  test('events parse from the server contract; malformed ones are skipped', () {
    final ReplyEvent? e = ReplyEvent.tryParse(<String, Object?>{
      'seq': 7,
      'session': 'relotto',
      'pane': '%3',
      'agent': 'claude',
      'kind': 'ask_cleared',
      'turn': 't-1',
      'text': '',
      'at_ms': 1700000000000,
    });
    expect(e!.kind, ReplyKind.askCleared);
    expect(e.pane, '%3');
    expect(e.isFor('relotto', '%3'), isTrue);
    expect(e.isFor('relotto', '%4'), isFalse);
    expect(e.isFor('relotto', null), isTrue);
    expect(ReplyEvent.tryParse(<String, Object?>{'seq': 1, 'session': 's', 'kind': 'weird', 'turn': 't'}), isNull);
    expect(ReplyEvent.tryParse(<String, Object?>{'seq': 1, 'session': 's', 'kind': 'done'}), isNull);
    final ReplyEvent nullPane =
        ReplyEvent.tryParse(<String, Object?>{'seq': 1, 'session': 's', 'pane': null, 'kind': 'done', 'turn': 't'})!;
    expect(nullPane.pane, isNull);
  });

  test('first run starts at the present; then events come once each, in order, and the cursor is saved', () async {
    final FakeSource src = FakeSource();
    final MemoryCursorStore store = MemoryCursorStore();
    final List<Duration> slept = <Duration>[];
    final ReplyFeed f = ReplyFeed(source: src, cursor: store, sleep: (Duration d, Future<void> _) async => slept.add(d));
    final List<ReplyEvent> got = <ReplyEvent>[];
    f.events.listen(got.add);
    src.answers
      ..add(() => ReplyPage(10, <ReplyEvent>[ev(9, 'old')])) // history: not replayed
      ..add(() => ReplyPage(12, <ReplyEvent>[ev(12, 'b'), ev(11, 'a')]))
      ..add(() => ReplyPage(13, <ReplyEvent>[ev(13, 'a')])); // the same turn again: once
    f.acquire();
    await settle();
    expect(src.calls.first, (0, 0));
    expect(src.calls[1], (10, 25));
    expect(src.calls[2], (12, 25));
    expect(got.map((ReplyEvent e) => e.turn), <String>['a', 'b']);
    expect(store.value, 13);
    expect(f.live, isTrue);
    f.release();
    f.dispose();
  });

  test('a saved cursor is where a restart continues', () async {
    final FakeSource src = FakeSource();
    final ReplyFeed f = ReplyFeed(source: src, cursor: MemoryCursorStore(40), sleep: (Duration d, Future<void> _) async {});
    final List<ReplyEvent> got = <ReplyEvent>[];
    f.events.listen(got.add);
    src.answers.add(() => ReplyPage(41, <ReplyEvent>[ev(41, 'x')]));
    f.acquire();
    await settle();
    expect(src.calls.first, (40, 25));
    expect(got.single.turn, 'x');
    f.dispose();
  });

  test('failures back off 1, 2, 4… up to the cap and a success resets it', () async {
    final FakeSource src = FakeSource();
    final List<Duration> slept = <Duration>[];
    final ReplyFeed f = ReplyFeed(
      source: src,
      cursor: MemoryCursorStore(1),
      maxBackoff: const Duration(seconds: 5),
      sleep: (Duration d, Future<void> _) async => slept.add(d),
    );
    Answer fail() => () => throw const NetworkException();
    src.answers
      ..addAll(<Answer>[fail(), fail(), fail(), fail()])
      ..add(() => ReplyPage(2, <ReplyEvent>[ev(2, 'ok')]))
      ..add(fail());
    f.acquire();
    await settle();
    expect(slept, <Duration>[
      const Duration(seconds: 1),
      const Duration(seconds: 2),
      const Duration(seconds: 4),
      const Duration(seconds: 5),
      const Duration(seconds: 1),
    ]);
    expect(f.backoff(30), const Duration(seconds: 5));
    f.dispose();
  });

  test('404: the feed is unsupported (callers fall back) and only probes now and then', () async {
    final FakeSource src = FakeSource();
    final List<Duration> slept = <Duration>[];
    final ReplyFeed f = ReplyFeed(
      source: src,
      cursor: MemoryCursorStore(5),
      sleep: (Duration d, Future<void> _) async => slept.add(d),
    );
    src.answers
      ..add(() => null)
      ..add(() => ReplyPage(6, <ReplyEvent>[ev(6, 'n')]));
    final List<FeedAvailability> seen = <FeedAvailability>[];
    f.availability.addListener(() => seen.add(f.availability.value));
    f.acquire();
    await settle();
    expect(seen.first, FeedAvailability.unsupported);
    expect(slept.first, const Duration(minutes: 5));
    // The desktop was updated: live again.
    expect(f.live, isTrue);
    f.dispose();
  });

  test('a server whose seq went back (restarted) is followed from its present, without replaying', () async {
    final FakeSource src = FakeSource();
    final MemoryCursorStore store = MemoryCursorStore(500);
    final ReplyFeed f = ReplyFeed(source: src, cursor: store, sleep: (Duration d, Future<void> _) async {});
    final List<ReplyEvent> got = <ReplyEvent>[];
    f.events.listen(got.add);
    src.answers
      ..add(() => ReplyPage(3, <ReplyEvent>[ev(1, 'r1'), ev(3, 'r3')]))
      ..add(() => ReplyPage(4, <ReplyEvent>[ev(4, 'r4')]));
    f.acquire();
    await settle();
    expect(got.map((ReplyEvent e) => e.turn), <String>['r4']);
    expect(store.value, 4);
    f.dispose();
  });

  test('it polls only while held', () async {
    final FakeSource src = FakeSource();
    final ReplyFeed f = ReplyFeed(source: src, cursor: MemoryCursorStore(1), sleep: (Duration d, Future<void> _) async {});
    f.acquire();
    f.acquire();
    await settle();
    expect(src.calls, hasLength(1)); // one loop, blocked in its long poll
    f.release();
    await settle();
    expect(src.calls, hasLength(1));
    f.release(); // the long poll is cancelled
    await settle();
    expect(src.calls, hasLength(1));
    f.dispose();
  });
}
