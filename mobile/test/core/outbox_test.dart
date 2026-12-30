import 'dart:async';
import 'dart:io';

import 'package:comandos_mobile/core/outbox/drafts.dart';
import 'package:comandos_mobile/core/outbox/message_transport.dart';
import 'package:comandos_mobile/core/outbox/outbox.dart';
import 'package:comandos_mobile/core/outbox/outbox_item.dart';
import 'package:comandos_mobile/core/outbox/outbox_store.dart';
import 'package:comandos_mobile/core/outbox/send_result.dart';
import 'package:flutter_test/flutter_test.dart';

const String host = 'mi-equipo.mi-red.ts.net';

/// Scripted transport: each call pops the next result for its method
/// (default: delivered / unknown / null) and records what was called.
class FakeTransport implements MessageTransport {
  final List<SendResult> sendResults = <SendResult>[];
  final List<SendResult> lookupResults = <SendResult>[];
  final List<SendResult> legacyResults = <SendResult>[];
  final List<int?> counts = <int?>[];
  final List<String> calls = <String>[];

  /// When set, `send` waits on it (to test what happens mid-flight).
  Completer<void>? gate;

  @override
  Future<SendResult> send(OutboxItem item) async {
    calls.add('send:${item.id}:${item.session}:${item.text}');
    if (gate != null) await gate!.future;
    return sendResults.isEmpty ? const Delivered() : sendResults.removeAt(0);
  }

  @override
  Future<SendResult> lookup(OutboxItem item) async {
    calls.add('lookup:${item.id}');
    return lookupResults.isEmpty ? const UnknownReceipt() : lookupResults.removeAt(0);
  }

  @override
  Future<SendResult> legacySend(OutboxItem item) async {
    calls.add('legacy:${item.id}');
    return legacyResults.isEmpty ? const Delivered() : legacyResults.removeAt(0);
  }

  @override
  Future<int?> countUserMessages(String session, String? pane, String text) async {
    calls.add('count:$session');
    return counts.isEmpty ? null : counts.removeAt(0);
  }

  List<String> get sends => calls.where((String c) => c.startsWith('send:')).toList();
}

class _NoTimer implements Timer {
  @override
  void cancel() {}
  @override
  bool get isActive => false;
  @override
  int get tick => 0;
}

class Harness {
  Harness({OutboxStore? store}) : store = store ?? MemoryOutboxStore() {
    outbox = build();
  }

  final OutboxStore store;
  final FakeTransport transport = FakeTransport();
  int nowMs = 1000000;
  int _ids = 0;
  late Outbox outbox;

  Outbox build() => Outbox(
        store: store,
        transport: transport,
        now: () => nowMs,
        timer: (Duration d, void Function() cb) => _NoTimer(),
        newId: () => 'id-${++_ids}',
      );

  Future<void> start() async {
    await outbox.load();
    outbox.setHost(host);
  }

  void advance(Duration d) => nowMs += d.inMilliseconds;

  OutboxItem only() => outbox.items.single;
}

void main() {
  group('Outbox', () {
    test('send is durable before delivery starts, then delivered', () async {
      final Harness h = Harness();
      await h.start();
      final MemoryOutboxStore store = h.store as MemoryOutboxStore;
      final OutboxItem item = await h.outbox.enqueue(session: 's1', pane: '%1', text: 'hola');
      expect(store.saved.map((OutboxItem i) => i.id), contains(item.id));
      await h.outbox.pump();
      expect(h.transport.sends, <String>['send:id-1:s1:hola']);
      expect(h.only().state, OutboxState.delivered);
    });

    test('a failed disk write rejects the send and keeps nothing', () async {
      final Harness h = Harness();
      await h.start();
      (h.store as MemoryOutboxStore).failNext = true;
      await expectLater(
        h.outbox.enqueue(session: 's1', text: 'hola'),
        throwsA(isA<OutboxRejection>()),
      );
      await h.outbox.pump();
      expect(h.outbox.items, isEmpty);
      expect(h.transport.sends, isEmpty);
    });

    test('duplicate replay from the server counts as delivered', () async {
      final Harness h = Harness();
      await h.start();
      h.transport.sendResults.add(const Delivered(duplicate: true));
      await h.outbox.enqueue(session: 's1', text: 'hola');
      await h.outbox.pump();
      expect(h.only().state, OutboxState.delivered);
      expect(h.transport.sends, hasLength(1));
    });

    test('retry after a network error keeps the same clientMessageId', () async {
      final Harness h = Harness();
      await h.start();
      h.transport.sendResults.add(const TransientFailure('sin red'));
      await h.outbox.enqueue(session: 's1', text: 'hola');
      await h.outbox.pump();
      expect(h.only().state, OutboxState.queued);
      expect(h.only().ambiguous, isTrue);

      // Not due yet: nothing happens.
      await h.outbox.pump();
      expect(h.transport.sends, hasLength(1));

      h.advance(const Duration(seconds: 1));
      await h.outbox.pump();
      // Ambiguous failure: ask for the receipt first, then re-POST the same id.
      expect(h.transport.calls, <String>[
        'send:id-1:s1:hola',
        'lookup:id-1',
        'send:id-1:s1:hola',
      ]);
      expect(h.only().state, OutboxState.delivered);
      expect(h.only().id, 'id-1');
    });

    test('a receipt from the lookup settles it without sending again', () async {
      final Harness h = Harness();
      await h.start();
      h.transport.sendResults.add(const TransientFailure('timeout'));
      h.transport.lookupResults.add(const Delivered());
      await h.outbox.enqueue(session: 's1', text: 'hola');
      await h.outbox.pump();
      h.advance(const Duration(seconds: 1));
      await h.outbox.pump();
      expect(h.transport.sends, hasLength(1));
      expect(h.only().state, OutboxState.delivered);
    });

    test('backoff follows 1, 2, 5, 10, 30, then 60 s', () async {
      final Harness h = Harness();
      await h.start();
      for (int i = 0; i < 8; i++) {
        h.transport.sendResults.add(const TransientFailure('x'));
      }
      await h.outbox.enqueue(session: 's1', text: 'hola');
      final List<int> gaps = <int>[];
      await h.outbox.pump();
      for (int i = 0; i < 6; i++) {
        gaps.add(h.only().nextAttemptAtMs - h.nowMs);
        h.nowMs = h.only().nextAttemptAtMs;
        await h.outbox.pump();
      }
      expect(gaps, <int>[1000, 2000, 5000, 10000, 30000, 60000]);
    });

    test('nudge (connectivity back / resume) retries immediately', () async {
      final Harness h = Harness();
      await h.start();
      h.transport.sendResults.addAll(<SendResult>[
        const TransientFailure('x'),
        const TransientFailure('x'),
        const TransientFailure('x'),
      ]);
      await h.outbox.enqueue(session: 's1', text: 'hola');
      await h.outbox.pump();
      h.advance(const Duration(seconds: 1));
      await h.outbox.pump();
      h.advance(const Duration(seconds: 2));
      await h.outbox.pump(); // now waiting 10 s
      expect(h.only().nextAttemptAtMs, greaterThan(h.nowMs));
      h.outbox.nudge();
      await h.outbox.pump();
      expect(h.only().state, OutboxState.delivered);
    });

    test('a message stuck without signal can be discarded and is never sent', () async {
      final Harness h = Harness();
      await h.start();
      h.transport.sendResults.add(const TransientFailure('x'));
      await h.outbox.enqueue(session: 's1', text: 'prueba');
      await h.outbox.pump();
      expect(h.only().state, OutboxState.queued);
      final int sends = h.transport.calls.length;
      expect(await h.outbox.cancelQueued('id-1'), isTrue);
      expect(h.outbox.items, isEmpty);
      h.outbox.nudge();
      await h.outbox.pump();
      expect(h.transport.calls, hasLength(sends));
    });

    test('a message whose request is out cannot be discarded as queued', () async {
      final Harness h = Harness();
      await h.start();
      await h.outbox.enqueue(session: 's1', text: 'hola');
      final Future<void> going = h.outbox.pump();
      expect(h.only().state, OutboxState.sending);
      expect(await h.outbox.cancelQueued('id-1'), isFalse);
      await going;
      expect(h.only().state, OutboxState.delivered);
    });

    test('strict FIFO per session; other sessions are independent', () async {
      final Harness h = Harness();
      await h.start();
      h.transport.sendResults.add(const TransientFailure('x')); // A1 fails once
      await h.outbox.enqueue(session: 'A', text: 'a1');
      await h.outbox.enqueue(session: 'A', text: 'a2');
      await h.outbox.enqueue(session: 'B', text: 'b1');
      await h.outbox.pump();
      expect(h.transport.sends, <String>['send:id-1:A:a1', 'send:id-3:B:b1']);
      expect(h.outbox.byId('id-2')!.state, OutboxState.queued);

      h.advance(const Duration(seconds: 1));
      await h.outbox.pump();
      expect(h.transport.sends, <String>[
        'send:id-1:A:a1',
        'send:id-3:B:b1',
        'send:id-1:A:a1',
        'send:id-2:A:a2',
      ]);
      expect(h.outbox.items.every((OutboxItem i) => i.state == OutboxState.delivered), isTrue);
    });

    test('pane_gone is not retried and blocks the session until discarded', () async {
      final Harness h = Harness();
      await h.start();
      h.transport.sendResults.add(const Rejected(FailCode.paneGone));
      await h.outbox.enqueue(session: 'A', pane: '%9', text: 'a1');
      await h.outbox.enqueue(session: 'A', text: 'a2');
      await h.outbox.pump();
      final OutboxItem first = h.outbox.byId('id-1')!;
      expect(first.state, OutboxState.failed);
      expect(first.failCode, FailCode.paneGone);
      expect(outboxFailureMessage(first.failCode), contains('panel'));

      h.advance(const Duration(minutes: 10));
      await h.outbox.pump();
      expect(h.transport.sends, hasLength(1), reason: 'never auto-retried, a2 waits');

      await h.outbox.discard('id-1');
      await h.outbox.pump();
      expect(h.transport.sends.last, 'send:id-2:A:a2');
    });

    test('6: Reintentar on a failed item keeps its id (and takes the new pane)', () async {
      final Harness h = Harness();
      await h.start();
      h.transport.sendResults.add(const Rejected(FailCode.paneGone));
      await h.outbox.enqueue(session: 'A', pane: '%9', text: 'a1');
      await h.outbox.pump();
      await h.outbox.retry('id-1', pane: '%3');
      await h.outbox.pump();
      expect(h.only().id, 'id-1', reason: 'no receipt for a rejection: a duplicate is answered as such');
      expect(h.only().pane, '%3');
      expect(h.only().state, OutboxState.delivered);
      expect(h.transport.sends, <String>['send:id-1:A:a1', 'send:id-1:A:a1']);
    });

    test('6: a timeout that did arrive, then a refused receipt check: Reintentar is answered duplicate', () async {
      final Harness h = Harness();
      await h.start();
      h.transport.sendResults.add(const TransientFailure('tiempo agotado'));
      h.transport.lookupResults.add(const Rejected(FailCode.unauthorized)); // token changed
      await h.outbox.enqueue(session: 'A', text: 'despliega');
      await h.outbox.pump();
      h.advance(const Duration(seconds: 1));
      await h.outbox.pump();
      expect(h.only().state, OutboxState.failed);
      h.transport.sendResults.add(const Delivered(duplicate: true));
      await h.outbox.retry('id-1');
      await h.outbox.pump();
      expect(h.transport.sends, <String>['send:id-1:A:despliega', 'send:id-1:A:despliega']);
      expect(h.only().state, OutboxState.delivered);
    });

    test('6: Reenviar on an uncertain item is an explicit resend: fresh id', () async {
      final Harness h = Harness();
      await h.start();
      h.transport.sendResults.add(const Uncertain());
      await h.outbox.enqueue(session: 'A', text: 'x');
      await h.outbox.pump();
      expect(h.only().state, OutboxState.uncertain);
      await h.outbox.retry('id-1');
      await h.outbox.pump();
      expect(h.only().id, 'id-2');
      expect(h.only().state, OutboxState.delivered);
    });

    test('11: Reintentar after pane_gone drops the dead pane', () async {
      final Harness h = Harness();
      await h.start();
      h.transport.sendResults.addAll(<SendResult>[
        const Rejected(FailCode.paneGone),
        const Rejected(FailCode.paneGone),
      ]);
      await h.outbox.enqueue(session: 'A', pane: '%9', text: 'a1');
      await h.outbox.pump();
      // The chat has not learned the new pane yet: it still says %9.
      await h.outbox.retry('id-1', pane: '%9');
      expect(h.only().pane, isNull, reason: 'the desktop picks the session\'s current pane');
      await h.outbox.pump();
      await h.outbox.retry('id-1');
      expect(h.only().pane, isNull);
    });

    test('10: Editar holds the later messages until the edited text takes its place', () async {
      final Harness h = Harness();
      await h.start();
      h.transport.sendResults.add(const Rejected(FailCode.invalid));
      await h.outbox.enqueue(session: 'A', text: 'no borres nada');
      await h.outbox.pump();
      await h.outbox.enqueue(session: 'A', text: 'adelante');
      await h.outbox.enqueue(session: 'A', text: 'y luego publica');
      await h.outbox.beginEdit('id-1');
      expect(h.outbox.editingFor('A')!.id, 'id-1');
      expect(h.outbox.heldBehindEdit('A'), 2);
      h.advance(const Duration(minutes: 5));
      await h.outbox.pump();
      expect(h.transport.sends, hasLength(1), reason: 'nothing jumps ahead while editing');

      await h.outbox.enqueue(session: 'A', text: 'no borres nada, por favor', replaces: 'id-1');
      expect(h.outbox.items.map((OutboxItem i) => i.text),
          <String>['no borres nada, por favor', 'adelante', 'y luego publica']);
      expect(h.outbox.editingFor('A'), isNull);
      await h.outbox.pump();
      expect(h.transport.sends.skip(1), <String>[
        'send:id-4:A:no borres nada, por favor',
        'send:id-2:A:adelante',
        'send:id-3:A:y luego publica',
      ]);
    });

    test('10: discarding the edit releases the queue', () async {
      final Harness h = Harness();
      await h.start();
      h.transport.sendResults.add(const Rejected(FailCode.invalid));
      await h.outbox.enqueue(session: 'A', text: 'a1');
      await h.outbox.pump();
      await h.outbox.enqueue(session: 'A', text: 'a2');
      await h.outbox.beginEdit('id-1');
      await h.outbox.pump();
      expect(h.transport.sends, hasLength(1));
      await h.outbox.discard('id-1');
      await h.outbox.pump();
      expect(h.transport.sends.last, 'send:id-2:A:a2');
    });

    test('14: control characters are stripped before queueing (\\n and \\t stay)', () async {
      final Harness h = Harness();
      await h.start();
      await h.outbox.enqueue(session: 'A', text: 'ho\u0007la\r\nmun\u001bdo\tfin\u0085\u007f\rx');
      expect(h.only().text, 'hola\nmundo\tfin\nx');
      await expectLater(
        h.outbox.enqueue(session: 'A', text: '\u0000\u0001\u0002'),
        throwsA(isA<OutboxRejection>()),
      );
    });

    test('15: prompt_open keeps the same id, waits, and goes out once the prompt is gone', () async {
      final Harness h = Harness();
      await h.start();
      h.transport.sendResults.addAll(<SendResult>[const PromptOpen(), const PromptOpen()]);
      await h.outbox.enqueue(session: 'A', text: 'sigue');
      await h.outbox.enqueue(session: 'A', text: 'después');
      await h.outbox.pump();
      expect(h.only, throwsStateError);
      final OutboxItem first = h.outbox.byId('id-1')!;
      expect(first.state, OutboxState.queued);
      expect(first.waitCode, WaitCode.promptOpen);
      expect(first.lastError, kWaitingForPrompt);
      expect(first.ambiguous, isFalse, reason: 'refused: no receipt to ask for');
      expect(first.nextAttemptAtMs - h.nowMs, Outbox.promptRetry.inMilliseconds);
      h.advance(Outbox.promptRetry);
      await h.outbox.pump();
      h.advance(Outbox.promptRetry);
      await h.outbox.pump(); // the prompt was answered: delivered
      expect(h.transport.sends, <String>[
        'send:id-1:A:sigue',
        'send:id-1:A:sigue',
        'send:id-1:A:sigue',
        'send:id-2:A:después',
      ]);
      expect(h.outbox.byId('id-1')!.state, OutboxState.delivered);
      expect(h.outbox.byId('id-1')!.waitCode, isNull);
    });

    test('401 and 422 fail without retry', () async {
      final Harness h = Harness();
      await h.start();
      h.transport.sendResults.addAll(<SendResult>[
        const Rejected(FailCode.unauthorized),
        const Rejected(FailCode.invalid),
      ]);
      await h.outbox.enqueue(session: 'A', text: 'a');
      await h.outbox.enqueue(session: 'B', text: 'b');
      await h.outbox.pump();
      h.advance(const Duration(minutes: 5));
      await h.outbox.pump();
      expect(h.transport.sends, hasLength(2));
      expect(h.outbox.attentionCount, 2);
    });

    test('409 pane_busy retries with a short backoff', () async {
      final Harness h = Harness();
      await h.start();
      h.transport.sendResults.addAll(<SendResult>[const Busy(), const Busy()]);
      await h.outbox.enqueue(session: 'A', text: 'a');
      await h.outbox.pump();
      expect(h.only().nextAttemptAtMs - h.nowMs, lessThanOrEqualTo(1000));
      h.advance(const Duration(seconds: 1));
      await h.outbox.pump();
      h.advance(const Duration(seconds: 1));
      await h.outbox.pump();
      expect(h.only().state, OutboxState.delivered);
      expect(h.transport.sends.toSet(), <String>{'send:id-1:A:a'});
    });

    test('202 delivering asks for the receipt next time', () async {
      final Harness h = Harness();
      await h.start();
      h.transport.sendResults.add(const InProgress());
      h.transport.lookupResults.add(const Delivered());
      await h.outbox.enqueue(session: 'A', text: 'a');
      await h.outbox.pump();
      h.advance(const Duration(seconds: 1));
      await h.outbox.pump();
      expect(h.transport.calls, <String>['send:id-1:A:a', 'lookup:id-1']);
      expect(h.only().state, OutboxState.delivered);
    });

    test('old server: legacy /send once, network error → uncertain, never resent', () async {
      final Harness h = Harness();
      await h.start();
      h.transport.sendResults.add(const RouteMissing());
      h.transport.legacyResults.add(const Uncertain());
      await h.outbox.enqueue(session: 'A', text: 'a1', transcriptBaseline: 0);
      await h.outbox.enqueue(session: 'A', text: 'a2', transcriptBaseline: 0);
      await h.outbox.pump();
      expect(h.outbox.byId('id-1')!.state, OutboxState.uncertain);
      expect(h.outbox.byId('id-1')!.legacyTried, isTrue);

      for (int i = 0; i < 12; i++) {
        h.advance(const Duration(seconds: 20));
        await h.outbox.pump();
      }
      expect(h.transport.calls.where((String c) => c.startsWith('legacy:')), hasLength(1));
      expect(h.outbox.byId('id-1')!.state, OutboxState.uncertain);
      expect(h.outbox.byId('id-2')!.state, OutboxState.queued, reason: 'FIFO holds a2');
    });

    test('uncertain resolves to delivered when the transcript shows it', () async {
      final Harness h = Harness();
      await h.start();
      h.transport.sendResults.add(const RouteMissing());
      h.transport.legacyResults.add(const Uncertain());
      h.transport.counts.add(1); // first check: the message appeared
      await h.outbox.enqueue(session: 'A', text: 'a1', transcriptBaseline: 0);
      await h.outbox.pump();
      h.advance(const Duration(seconds: 5));
      await h.outbox.pump();
      expect(h.only().state, OutboxState.delivered);
    });

    test('legacy 200 → delivered; long text refused instead of truncated', () async {
      final Harness h = Harness();
      await h.start();
      h.transport.sendResults.addAll(<SendResult>[const RouteMissing(), const RouteMissing()]);
      await h.outbox.enqueue(session: 'A', text: 'corto', transcriptBaseline: 0);
      await h.outbox.enqueue(session: 'B', text: 'x' * 5000, transcriptBaseline: 0);
      await h.outbox.pump();
      expect(h.outbox.byId('id-1')!.state, OutboxState.delivered);
      expect(h.outbox.byId('id-2')!.state, OutboxState.failed);
      expect(h.outbox.byId('id-2')!.failCode, FailCode.legacyTooLong);
      expect(h.transport.calls.where((String c) => c.startsWith('legacy:')), hasLength(1));
    });

    test('text over Outbox.maxChars is refused, never truncated', () async {
      final Harness h = Harness();
      await h.start();
      await expectLater(
        h.outbox.enqueue(session: 'A', text: 'x' * (Outbox.maxChars + 1)),
        throwsA(isA<OutboxRejection>()),
      );
      expect(h.outbox.items, isEmpty);
    });

    test('delivered bubble hides once the transcript shows the message', () async {
      final Harness h = Harness();
      await h.start();
      await h.outbox.enqueue(session: 'A', text: 'sí', transcriptBaseline: 1);
      await h.outbox.enqueue(session: 'A', text: 'sí', transcriptBaseline: 1);
      await h.outbox.pump();
      // An older identical "sí" alone does not count.
      h.outbox.observeTranscript('A', <String>['sí']);
      expect(h.outbox.items, hasLength(2));
      // One new "sí" settles only the first of the two.
      h.outbox.observeTranscript('A', <String>['sí', 'sí']);
      expect(h.outbox.items.single.id, 'id-2');
      h.outbox.observeTranscript('A', <String>['sí', 'sí', 'sí']);
      expect(h.outbox.items, isEmpty);
    });

    test('a split session shows each message only in the pane it went to', () async {
      final Harness h = Harness();
      await h.start();
      await h.outbox.enqueue(session: 'A', pane: '%1', text: 'para uno', transcriptBaseline: 0);
      await h.outbox.enqueue(session: 'A', pane: '%2', text: 'para dos', transcriptBaseline: 0);
      await h.outbox.enqueue(session: 'A', text: 'sin pane', transcriptBaseline: 0);
      await h.outbox.enqueue(session: 'A', pane: '%9', text: 'pane cerrado', transcriptBaseline: 0);
      List<String> texts(String? pane) => h.outbox
          .itemsForPane('A', pane, livePanes: <String>['%1', '%2'])
          .map((OutboxItem i) => i.text)
          .toList();
      expect(texts('%1'), <String>['para uno', 'sin pane', 'pane cerrado']);
      expect(texts('%2'), <String>['para dos', 'sin pane', 'pane cerrado']);
      expect(texts(null), hasLength(4));
    });

    test("another pane's transcript does not hide a bubble", () async {
      final Harness h = Harness();
      await h.start();
      await h.outbox.enqueue(session: 'A', pane: '%1', text: 'sí', transcriptBaseline: 0);
      await h.outbox.pump();
      h.outbox.observeTranscript('A', <String>['sí'], pane: '%2');
      expect(h.outbox.items, hasLength(1));
      h.outbox.observeTranscript('A', <String>['sí'], pane: '%1');
      expect(h.outbox.items, isEmpty);
    });

    test('delivered bubble expires after its linger time', () async {
      final Harness h = Harness();
      await h.start();
      await h.outbox.enqueue(session: 'A', text: 'hola');
      await h.outbox.pump();
      h.advance(Outbox.deliveredLinger);
      await h.outbox.pump();
      expect(h.outbox.items, isEmpty);
    });

    test('delivered bubble stays alive while the AI is working (>2 min) and gets a fresh grace window after', () async {
      final Harness h = Harness();
      await h.start();
      h.outbox.setSessionWorking('A', true, pane: '%1');
      await h.outbox.enqueue(session: 'A', pane: '%1', text: 'seguimiento largo', transcriptBaseline: 0);
      await h.outbox.pump();
      // Even after 10 minutes of active AI work, the queued follow-up stays visible.
      h.advance(const Duration(minutes: 10));
      await h.outbox.pump();
      expect(h.outbox.itemsFor('A'), hasLength(1));
      // Once the AI finishes, the linger clock resets so the transcript has a full window to flush.
      h.outbox.setSessionWorking('A', false, pane: '%1');
      h.advance(const Duration(seconds: 90));
      await h.outbox.pump();
      expect(h.outbox.itemsFor('A'), hasLength(1));
      h.advance(const Duration(seconds: 35));
      await h.outbox.pump();
      expect(h.outbox.itemsFor('A'), isEmpty);
    });

    test('reconcileDelivered respects non-null transcriptBaseline for repeated short prompts', () async {
      final Harness h = Harness();
      await h.start();
      await h.outbox.enqueue(session: 'A', pane: '%1', text: 'sí', transcriptBaseline: 1);
      await h.outbox.pump();
      // Returning from terminal with only the older "sí" still in the transcript must NOT erase the new one.
      h.outbox.observeTranscript('A', <String>['sí'], pane: '%1', reconcileDelivered: true);
      expect(h.outbox.itemsFor('A'), hasLength(1));
      // Once the 2nd "sí" lands in the transcript, the bubble settles cleanly.
      h.outbox.observeTranscript('A', <String>['sí', 'sí'], pane: '%1', reconcileDelivered: true);
      expect(h.outbox.itemsFor('A'), isEmpty);
    });

    test('delivered slash command (/exit) expires after 6s even while working and never jumps under newer prompts',
        () async {
      final Harness h = Harness();
      await h.start();
      h.outbox.setSessionWorking('A', true, pane: '%48');
      await h.outbox.enqueue(session: 'A', pane: '%48', text: '/exit', transcriptBaseline: 0);
      await h.outbox.pump();
      expect(h.outbox.itemsFor('A'), hasLength(1));

      // Finishing work must NOT extend /exit's linger timer.
      h.advance(const Duration(seconds: 4));
      h.outbox.setSessionWorking('A', false, pane: '%48');
      h.advance(const Duration(seconds: 3));
      await h.outbox.pump();
      expect(h.outbox.itemsFor('A'), isEmpty);

      // Even before 6s elapse, if a newer user message lands in the transcript,
      // the older /exit retires immediately so it never appears below the newer message.
      await h.outbox.enqueue(session: 'A', pane: '%48', text: '/exit', transcriptBaseline: 0);
      await h.outbox.pump();
      h.advance(const Duration(seconds: 1));
      await h.outbox.enqueue(session: 'A', pane: '%48', text: 'como vas?', transcriptBaseline: 0);
      await h.outbox.pump();
      expect(h.outbox.itemsFor('A'), hasLength(2));
      h.outbox.observeTranscript('A', <String>['como vas?'], pane: '%48', working: true);
      expect(h.outbox.itemsFor('A'), isEmpty);
    });

    test('never sent to a different host', () async {
      final Harness h = Harness();
      await h.start();
      h.outbox.setHost(null); // unpaired
      await expectLater(
        h.outbox.enqueue(session: 'A', text: 'x'),
        throwsA(isA<OutboxRejection>()),
      );
      h.outbox.setHost(host);
      h.transport.gate = Completer<void>();
      h.transport.sendResults.add(const TransientFailure('x'));
      await h.outbox.enqueue(session: 'A', text: 'x');
      h.transport.gate!.complete();
      await h.outbox.pump();
      h.outbox.setHost('otro.mi-red.ts.net');
      h.advance(const Duration(seconds: 5));
      await h.outbox.pump();
      expect(h.only().state, OutboxState.failed);
      expect(h.only().failCode, FailCode.otherHost);
      expect(h.transport.sends, hasLength(1));
    });
  });

  group('Persistence', () {
    late Directory dir;

    setUp(() async => dir = await Directory.systemTemp.createTemp('outbox_test'));
    tearDown(() async => dir.delete(recursive: true));

    test('queue survives a restart; an in-flight item resumes with the same id', () async {
      final String path = '${dir.path}/outbox.json';
      final Harness first = Harness(store: FileOutboxStore(path));
      await first.start();
      first.transport.gate = Completer<void>(); // "process dies" mid-send
      await first.outbox.enqueue(session: 'A', pane: '%1', text: 'línea 1\nlínea 2');
      await first.outbox.enqueue(session: 'A', text: 'segundo');
      first.outbox.pump(); // ignore: unawaited_futures
      await Future<void>.delayed(Duration.zero);
      expect(first.only, throwsStateError); // two items
      expect(first.outbox.byId('id-1')!.state, OutboxState.sending);

      // A new process reads the same file.
      final Harness second = Harness(store: FileOutboxStore(path));
      await second.outbox.load();
      final List<OutboxItem> items = second.outbox.items;
      expect(items.map((OutboxItem i) => i.text), <String>['línea 1\nlínea 2', 'segundo']);
      expect(items.first.id, 'id-1');
      expect(items.first.state, OutboxState.queued);
      expect(items.first.ambiguous, isTrue);
      second.outbox.setHost(host);
      await second.outbox.pump();
      expect(second.transport.calls.first, 'lookup:id-1');
      expect(second.transport.sends.first, 'send:id-1:A:línea 1\nlínea 2');
      expect(second.outbox.items.every((OutboxItem i) => i.state == OutboxState.delivered), isTrue);
      // The first "process" is dead: its gated send never completes.
    });

    test('a legacy send in flight at death comes back uncertain', () async {
      final String path = '${dir.path}/outbox.json';
      final FileOutboxStore store = FileOutboxStore(path);
      await store.save(<OutboxItem>[
        const OutboxItem(
          id: 'x',
          host: host,
          session: 'A',
          text: 'hola',
          createdAtMs: 1,
          state: OutboxState.sending,
          legacyTried: true,
        ),
      ]);
      final Harness h = Harness(store: FileOutboxStore(path));
      await h.start();
      expect(h.only().state, OutboxState.uncertain);
      await h.outbox.pump();
      expect(h.transport.calls.where((String c) => !c.startsWith('count')), isEmpty);
    });

    test('13: a file with invalid UTF-8 is moved aside; the app starts empty', () async {
      final String path = '${dir.path}/outbox.json';
      await File(path).writeAsBytes(<int>[0x7b, 0xff, 0xfe, 0x22, 0xc3, 0x28, 0x7d]);
      final List<OutboxItem> items = await FileOutboxStore(path).load();
      expect(items, isEmpty);
      final List<String> names =
          dir.listSync().map((FileSystemEntity e) => e.uri.pathSegments.last).toList();
      expect(names.any((String n) => n.startsWith('outbox.json.corrupt-')), isTrue);
      // Drafts too.
      final String drafts = '${dir.path}/drafts.json';
      await File(drafts).writeAsBytes(<int>[0xff, 0xff, 0xff]);
      final DraftStore d = DraftStore(drafts);
      await d.load();
      expect(d.get('A'), '');
      d.dispose();
    });

    test('an item being edited survives a restart', () async {
      final String path = '${dir.path}/outbox.json';
      final Harness first = Harness(store: FileOutboxStore(path));
      await first.start();
      first.transport.sendResults.add(const Rejected(FailCode.invalid));
      await first.outbox.enqueue(session: 'A', text: 'a1');
      await first.outbox.pump();
      await first.outbox.enqueue(session: 'A', text: 'a2');
      await first.outbox.beginEdit('id-1');
      final Harness second = Harness(store: FileOutboxStore(path));
      await second.start();
      expect(second.outbox.editingFor('A')!.text, 'a1');
      await second.outbox.pump();
      expect(second.transport.sends, isEmpty);
    });

    test('a corrupt file is moved aside, not deleted', () async {
      final String path = '${dir.path}/outbox.json';
      await File(path).writeAsString('{not json');
      final List<OutboxItem> items = await FileOutboxStore(path).load();
      expect(items, isEmpty);
      final List<String> names =
          dir.listSync().map((FileSystemEntity e) => e.uri.pathSegments.last).toList();
      expect(names.any((String n) => n.startsWith('outbox.json.corrupt-')), isTrue);
    });

    test('drafts are restored after a restart', () async {
      final String path = '${dir.path}/drafts.json';
      final DraftStore a = DraftStore(path, debounce: const Duration(milliseconds: 1));
      await a.load();
      a.set('A', 'borrador a medias');
      a.set('B', 'otro');
      a.set('B', '');
      await a.flush();
      final DraftStore b = DraftStore(path);
      await b.load();
      expect(b.get('A'), 'borrador a medias');
      expect(b.get('B'), '');
      a.dispose();
      b.dispose();
    });
  });

  group('transcript matching', () {
    test('normalises whitespace and handles the server clip', () {
      expect(transcriptTextMatches('  hola\n mundo ', 'hola mundo'), isTrue);
      final String long = 'a' * 7000;
      expect(transcriptTextMatches('${'a' * 6000}…', long), isTrue);
      expect(transcriptTextMatches('hola', 'hola!'), isFalse);
    });
  });
}
