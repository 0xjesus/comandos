import 'dart:async';
import 'dart:convert';

import 'package:comandos_mobile/core/api/api_client.dart';
import 'package:comandos_mobile/core/api/api_errors.dart';
import 'package:comandos_mobile/core/config/paired_server.dart';
import 'package:comandos_mobile/core/models/session_feed.dart';
import 'package:comandos_mobile/features/notifications/handoff_controller.dart';
import 'package:comandos_mobile/features/notifications/handoff_job.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const List<String> _full = <String>['preparing', 'saving', 'closing', 'cleaning', 'starting', 'sending', 'done'];

Map<String, Object?> _job({
  String session = 's1',
  String pane = '%1',
  String id = 'j1',
  String phase = 'closing',
  int seq = 1,
  int startedAtMs = 1000,
  String kind = 'handoff',
  Object? error,
  List<String> actions = const <String>[],
}) =>
    <String, Object?>{
      'id': id,
      'kind': kind,
      'session': session,
      'pane': pane,
      'phase': phase,
      'phases': _full,
      'step': _full.indexOf(phase) + 1,
      'steps': 7,
      'seq': seq,
      'startedAtMs': startedAtMs,
      'phaseAtMs': startedAtMs + 500,
      'error': error,
      'actions': actions,
    };

http.Response _json(Object? body, [int status = 200]) => http.Response(
      jsonEncode(body),
      status,
      headers: const <String, String>{'content-type': 'application/json; charset=utf-8'},
    );

/// A desktop whose answers the test writes, request by request.
class _Desk {
  final List<Map<String, Object?>> posts = <Map<String, Object?>>[];
  final List<String> exits = <String>[];
  int statusCalls = 0;
  int statusInFlight = 0;
  int statusMaxInFlight = 0;

  FutureOr<http.Response> Function(Map<String, Object?> body) onPost = (_) => _json(<String, Object?>{'ok': true});
  FutureOr<http.Response> Function(Map<String, Object?> body) onExit =
      (_) => _json(<String, Object?>{'ok': true, 'exited': true});
  FutureOr<http.Response> Function(String session, String pane) onStatus =
      (_, _) => _json(<String, Object?>{'ok': true, 'job': null});

  late final ComandosApi api = ComandosApi(
    const PairedServer(host: '127.0.0.1', port: 4777, scheme: 'http', token: 'tok'),
    client: MockClient((http.Request req) async {
      switch (req.url.path) {
        case '/api/session/handoff-terminate':
          final Map<String, Object?> body = jsonDecode(req.body) as Map<String, Object?>;
          posts.add(body);
          return onPost(body);
        case '/api/session/exit-pane':
          final Map<String, Object?> body = jsonDecode(req.body) as Map<String, Object?>;
          exits.add('${body['pane']}:${body['closeTerminal']}');
          return onExit(body);
        case '/api/session/handoff-status':
          statusCalls++;
          statusInFlight++;
          if (statusInFlight > statusMaxInFlight) statusMaxInFlight = statusInFlight;
          try {
            return await onStatus(req.url.queryParameters['session']!, req.url.queryParameters['pane']!);
          } finally {
            statusInFlight--;
          }
      }
      return _json(<String, Object?>{'error': 'not found'}, 404);
    }),
  );
}

void main() {
  test('HandoffJob.tryParse tolerates missing and mistyped fields', () {
    expect(HandoffJob.tryParse(null), isNull);
    expect(HandoffJob.tryParse('x'), isNull);
    expect(HandoffJob.tryParse(<String, Object?>{'phase': 'saving'}), isNull, reason: 'names no pane');

    final HandoffJob bare = HandoffJob.tryParse(<String, Object?>{'session': 's', 'pane': '%2'})!;
    expect(bare.key, 's|%2');
    expect(bare.phase, 'preparing');
    expect(bare.kind, 'handoff');
    expect(bare.isActive, isTrue);
    expect(bare.phases, isEmpty);
    expect(bare.survivors, isEmpty);
    expect(bare.delivery, isNull);
    expect(bare.error, isNull);

    final HandoffJob odd = HandoffJob.tryParse(<String, Object?>{
      'session': 's',
      'pane': '%2',
      'phase': 'error',
      'phases': <Object?>['preparing', 7, null, 'cleaning', 'done'],
      'seq': '12',
      'survivors': 'pnpm dev',
      'delivery': false,
      'error': <String, Object?>{'code': 'agent_stuck', 'message': 'El agente no cerró', 'phase': 'cleaning'},
      'actions': <Object?>['retry', 3, 'dismiss'],
    })!;
    expect(odd.isError, isTrue);
    expect(odd.seq, 0, reason: 'a mistyped seq is the default, not a crash');
    expect(odd.phases, <String>['preparing', '7', 'cleaning', 'done']);
    expect(odd.step, 3, reason: 'on error the step is the phase that failed');
    expect(odd.error!.message, 'El agente no cerró');
    expect(odd.can('retry'), isTrue);
    expect(odd.can('force_close'), isFalse);

    final HandoffJob text = HandoffJob.tryParse(<String, Object?>{'error': 'se cayó'}, session: 's', pane: '%1')!;
    expect(text.isError, isTrue);
    expect(text.error!.message, 'se cayó');
    expect(HandoffPhases.label('closing'), 'Cerrando sesión anterior');
    expect(HandoffPhases.label('una-fase-nueva'), 'En curso');
  });

  test('a 409 keeps the server code and text (BusyException) and the feed reads handoffJobs', () {
    final ApiException e = exceptionFor(
      const ApiResponse(409, <String, Object?>{'ok': false, 'code': 'pane_moved', 'error': 'El pane cambió de sesión'}),
    );
    expect(e, isA<BusyException>());
    expect((e as BusyException).code, 'pane_moved');
    expect(e.literalMessage, 'El pane cambió de sesión');
    // What every other caller shows did not change.
    expect(e.userMessage, 'Tu equipo está ocupado con esa sesión. Reintento en un momento.');
    expect(e.isTransient, isTrue);
    expect((exceptionFor(const ApiResponse(429, null)) as BusyException).literalMessage, e.userMessage);

    final SessionFeed old = SessionFeed.tryParse(<String, Object?>{'now': 1, 'sessions': <Object?>[]})!;
    expect(old.handoffJobs, isEmpty, reason: 'a desktop that does not send it');
    final SessionFeed fresh = SessionFeed.tryParse(<String, Object?>{
      'now': 1,
      'sessions': <Object?>[],
      'handoffJobs': <Object?>[_job(), 'basura'],
    })!;
    expect(fresh.handoffJobs, hasLength(1));
  });

  testWidgets('start asks async, polls only while the job runs, never overlaps, and stops when it ends',
      (WidgetTester tester) async {
    final _Desk desk = _Desk();
    final HandoffController c = HandoffController(() => desk.api);
    addTearDown(c.dispose);
    desk.onPost = (_) => _json(<String, Object?>{'ok': true, 'attached': false, 'job': _job(phase: 'preparing')}, 202);
    Completer<http.Response> held = Completer<http.Response>();
    desk.onStatus = (_, _) => held.future;

    expect(c.isPolling, isFalse);
    final ValueListenable<HandoffJob?> jobs = c.listenableFor('s1', '%1');
    int notified = 0;
    jobs.addListener(() => notified++);

    final Future<HandoffStartResult> pending = c.start('s1', '%1');
    // Before any answer every surface of the pane is already locked.
    expect(jobs.value!.isActive, isTrue);
    expect(jobs.value!.local, isTrue);
    expect(c.isPolling, isFalse, reason: 'a request in flight is not polled');
    // A double tap is the same request, not a second POST.
    expect(identical(c.start('s1', '%1'), pending), isTrue);
    await tester.pump();
    final HandoffStartResult r = await pending;
    expect(r, isA<HandoffStarted>());
    expect(desk.posts.single['async'], isTrue);
    expect(desk.posts.single['force'], isNull);
    expect(jobs.value!.local, isFalse);
    expect(c.isPolling, isTrue);

    // One round in flight: the next ticks are skipped, nothing piles up.
    await tester.pump(const Duration(milliseconds: 2600));
    expect(desk.statusCalls, 1);
    expect(desk.statusMaxInFlight, 1);

    held.complete(_json(<String, Object?>{'ok': true, 'job': _job(phase: 'cleaning', seq: 4)}));
    await tester.pump();
    expect(jobs.value!.phase, 'cleaning');
    held = Completer<http.Response>()..complete(_json(<String, Object?>{'ok': true, 'job': _job(phase: 'done', seq: 9)}));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    expect(jobs.value!.isDone, isTrue);
    expect(c.isPolling, isFalse, reason: 'no running job, no timer');

    final int calls = desk.statusCalls;
    final int seen = notified;
    await tester.pump(const Duration(seconds: 5));
    expect(desk.statusCalls, calls);
    expect(notified, seen);

    // A server job already running: a new tap joins it without another POST.
    c.mergeFeed(<Object?>[_job(id: 'j2', phase: 'saving', startedAtMs: 9000)]);
    expect(c.isPolling, isTrue);
    expect(await c.start('s1', '%1'), isA<HandoffAttached>());
    expect(desk.posts, hasLength(1));

    c.dispose();
    expect(c.isPolling, isFalse);
    final int after = desk.statusCalls;
    await tester.pump(const Duration(seconds: 3));
    expect(desk.statusCalls, after, reason: 'dispose cancels the timer');
    desk.api.close();
  });

  testWidgets('attached and alreadyDone are told apart, and neither is an error', (WidgetTester tester) async {
    final _Desk desk = _Desk();
    final HandoffController c = HandoffController(() => desk.api);
    addTearDown(c.dispose);
    desk.onPost = (_) => _json(<String, Object?>{'ok': true, 'attached': true, 'job': _job(seq: 7)}, 202);
    final Future<HandoffStartResult> a = c.start('s1', '%1');
    await tester.pump();
    final HandoffStartResult attached = await a;
    expect(attached, isA<HandoffAttached>());
    expect(attached.accepted, isTrue);
    expect(c.jobFor('s1', '%1')!.seq, 7);

    desk.onPost = (_) => _json(<String, Object?>{
          'ok': true,
          'alreadyDone': true,
          'job': _job(session: 's2', phase: 'done', seq: 12),
        });
    final Future<HandoffStartResult> b = c.start('s2', '%1');
    await tester.pump();
    expect(await b, isA<HandoffAlreadyDone>());
    expect(c.jobFor('s2', '%1')!.isDone, isTrue);
    c.dispose();
    desk.api.close();
  });

  test('mergeFeed keeps the greater seq, ignores older news, drops a finished «Listo» and keeps errors', () {
    final HandoffController c = HandoffController(() => null);
    addTearDown(c.dispose);
    c.mergeFeed(<Object?>[_job(seq: 5, phase: 'cleaning')]);
    expect(c.jobFor('s1', '%1')!.seq, 5);
    c.mergeFeed(<Object?>[_job(seq: 3, phase: 'saving')]);
    expect(c.jobFor('s1', '%1')!.phase, 'cleaning', reason: 'a step back is ignored');
    c.mergeFeed(<Object?>[_job(seq: 6, phase: 'starting'), 'basura', <String, Object?>{'phase': 'done'}]);
    expect(c.jobFor('s1', '%1')!.phase, 'starting');

    // A running job the feed does not list yet stays: its status decides.
    c.mergeFeed(const <Object?>[]);
    expect(c.jobFor('s1', '%1')!.phase, 'starting');

    c.mergeFeed(<Object?>[
      _job(seq: 9, phase: 'done'),
      _job(
        pane: '%2',
        id: 'k1',
        phase: 'error',
        error: <String, Object?>{'code': 'agent_stuck', 'message': 'no cerró'},
        actions: <String>['retry', 'dismiss'],
      ),
    ]);
    expect(c.entryCount, 2);
    expect(c.isPolling, isFalse);
    // An older job of the same pane does not replace a newer one.
    c.mergeFeed(<Object?>[_job(id: 'viejo', seq: 40, phase: 'done', startedAtMs: 10)]);
    expect(c.jobFor('s1', '%1')!.id, 'j1');
    c.mergeFeed(const <Object?>[]);
    expect(c.jobFor('s1', '%1'), isNull, reason: 'j1 is done and no longer listed: gone');
    expect(c.jobFor('s1', '%2')!.isError, isTrue, reason: 'an error stays until dismissed');
    c.mergeFeed(const <Object?>[]);
    expect(c.entryCount, 1, reason: 'one entry per pane with a job, none for the rest');
    expect(c.jobFor('s1', '%2')!.error!.message, 'no cerró');

    // A listenable nobody listens to and with no job is not kept.
    c.listenableFor('s9', '%9');
    expect(c.entryCount, 2);
    c.mergeFeed(const <Object?>[]);
    expect(c.entryCount, 1);
  });

  testWidgets('a desktop without jobs: the 200 is the final answer, nothing is polled', (WidgetTester tester) async {
    final _Desk desk = _Desk();
    int now = 100000;
    final HandoffController c = HandoffController(() => desk.api, now: () => now);
    addTearDown(c.dispose);
    desk.onPost = (_) => _json(<String, Object?>{'ok': true, 'handoffId': 'h1', 'closed': true, 'reopened': true});
    final Future<HandoffStartResult> ok = c.start('s1', '%1');
    await tester.pump();
    final HandoffStartResult r = await ok;
    expect(r, isA<HandoffAlreadyDone>());
    final HandoffJob done = c.jobFor('s1', '%1')!;
    expect(done.isDone, isTrue);
    expect(done.local, isTrue);
    expect(done.handoffId, 'h1');
    expect(c.isPolling, isFalse);
    await tester.pump(const Duration(seconds: 3));
    expect(desk.statusCalls, 0);
    // Its feed has no `handoffJobs`: the «Listo» leaves by itself.
    c.mergeFeed(const <Object?>[]);
    expect(c.jobFor('s1', '%1'), isNotNull);
    now += 9000;
    c.mergeFeed(const <Object?>[]);
    expect(c.jobFor('s1', '%1'), isNull);

    // Its busy 409 has no `code`, only `busy: true`.
    desk.onPost = (_) => _json(<String, Object?>{'error': 'hay tareas', 'busy': true, 'activeChildren': <String>['npm (7)']}, 409);
    final Future<HandoffStartResult> busy = c.start('s1', '%1');
    await tester.pump();
    final HandoffStartResult b = await busy;
    expect(b, isA<HandoffBusyChildren>());
    expect((b as HandoffBusyChildren).children, <String>['npm (7)']);
    expect(c.jobFor('s1', '%1')!.forceOffered, isTrue);

    // And its failure is an error with the server's words.
    desk.onPost = (_) => _json(<String, Object?>{'ok': false, 'error': 'no se pudo relanzar'}, 502);
    final Future<HandoffStartResult> bad = c.start('s1', '%3');
    await tester.pump();
    final HandoffStartResult f = await bad;
    expect((f as HandoffRejected).message, 'no se pudo relanzar');
    expect(c.jobFor('s1', '%3')!.error!.message, 'no se pudo relanzar');
    expect(c.jobFor('s1', '%3')!.forceOffered, isFalse);
    c.dispose();
    desk.api.close();
  });

  testWidgets('a late answer lands on the pane it left for; only busy_children offers force, for a while',
      (WidgetTester tester) async {
    final _Desk desk = _Desk();
    final HandoffController c = HandoffController(() => desk.api);
    addTearDown(c.dispose);
    final Completer<http.Response> lateA = Completer<http.Response>();
    desk.onPost = (Map<String, Object?> body) => body['pane'] == '%A'
        ? lateA.future
        : _json(<String, Object?>{'ok': false, 'code': 'no_agent', 'error': 'No hay agente en el pane'}, 409);

    final Future<HandoffStartResult> a = c.start('s1', '%A');
    final Future<HandoffStartResult> b = c.start('s1', '%B');
    await tester.pump();
    final HandoffStartResult rb = await b;
    expect(rb, isA<HandoffRejected>());
    expect((rb as HandoffRejected).code, 'no_agent');
    expect(c.jobFor('s1', '%B')!.error!.message, 'No hay agente en el pane');
    expect(c.jobFor('s1', '%B')!.forceOffered, isFalse, reason: 'any other 409 is a literal error');

    lateA.complete(_json(<String, Object?>{
      'ok': false,
      'code': 'busy_children',
      'busy': true,
      'error': 'Hay tareas activas',
      'activeChildren': <String>['cargo build (1)'],
    }, 409));
    await tester.pump();
    expect(await a, isA<HandoffBusyChildren>());
    expect(c.jobFor('s1', '%A')!.forceOffered, isTrue);
    expect(c.jobFor('s1', '%B')!.forceOffered, isFalse, reason: 'A answered: nothing is armed on B');

    // «force» asked for B is not sent: B never got busy_children.
    desk.posts.clear();
    final Future<HandoffStartResult> forcedB = c.start('s1', '%B', force: true);
    await tester.pump();
    await forcedB;
    expect(desk.posts.single['pane'], '%B');
    expect(desk.posts.single['force'], isNull);

    // The offer lapses by itself; the cause stays on screen.
    await tester.pump(const Duration(seconds: 11));
    expect(c.jobFor('s1', '%A')!.forceOffered, isFalse);
    expect(c.jobFor('s1', '%A')!.error!.message, 'Hay tareas activas');
    desk.posts.clear();
    desk.onPost = (_) => _json(<String, Object?>{'ok': true, 'job': _job(pane: '%A')}, 202);
    final Future<HandoffStartResult> lapsed = c.start('s1', '%A', force: true);
    await tester.pump();
    await lapsed;
    expect(desk.posts.single['force'], isNull, reason: 'a lapsed offer forces nothing');
    c.dispose();
    desk.api.close();
  });

  testWidgets('a fresh busy_children offer sends force: true once', (WidgetTester tester) async {
    final _Desk desk = _Desk();
    final HandoffController c = HandoffController(() => desk.api);
    addTearDown(c.dispose);
    desk.onPost = (Map<String, Object?> body) => body['force'] == true
        ? _json(<String, Object?>{'ok': true, 'job': _job(phase: 'preparing')}, 202)
        : _json(<String, Object?>{'ok': false, 'code': 'busy_children', 'error': 'tareas'}, 409);
    Future<HandoffStartResult> f = c.start('s1', '%1');
    await tester.pump();
    expect(await f, isA<HandoffBusyChildren>());
    f = c.start('s1', '%1', force: true);
    await tester.pump();
    expect(await f, isA<HandoffStarted>());
    expect(desk.posts.last['force'], isTrue);
    expect(c.jobFor('s1', '%1')!.forceOffered, isFalse);
    c.dispose();
    await tester.pump(const Duration(seconds: 11));
    desk.api.close();
  });

  testWidgets('hidden app: no timer; back on screen it asks at once', (WidgetTester tester) async {
    final _Desk desk = _Desk();
    final ValueNotifier<bool> visible = ValueNotifier<bool>(true);
    final HandoffController c = HandoffController(() => desk.api, visibility: visible);
    addTearDown(c.dispose);
    desk.onStatus = (_, _) => _json(<String, Object?>{'ok': true, 'job': _job(seq: 2)});
    // ignore: invalid_use_of_protected_member
    expect(visible.hasListeners, isFalse, reason: 'at rest it listens to nothing');
    c.mergeFeed(<Object?>[_job(seq: 2)]);
    expect(c.isPolling, isTrue);
    await tester.pump(const Duration(milliseconds: 600));
    expect(desk.statusCalls, 1);

    visible.value = false;
    expect(c.isPolling, isFalse);
    await tester.pump(const Duration(seconds: 4));
    expect(desk.statusCalls, 1, reason: 'nothing is asked in the background');

    desk.onStatus = (_, _) => _json(<String, Object?>{'ok': true, 'job': _job(seq: 8, phase: 'done')});
    visible.value = true;
    await tester.pump();
    expect(desk.statusCalls, 2, reason: 're-synced on return, without waiting for a tick');
    expect(c.jobFor('s1', '%1')!.isDone, isTrue);
    expect(c.isPolling, isFalse);
    // ignore: invalid_use_of_protected_member
    expect(visible.hasListeners, isFalse);
    c.dispose();
    desk.api.close();
  });

  testWidgets('a running job nobody can be asked about stops showing as running', (WidgetTester tester) async {
    final _Desk desk = _Desk();
    int now = 0;
    final HandoffController c = HandoffController(() => desk.api, now: () => now);
    addTearDown(c.dispose);
    desk.onStatus = (_, _) => _json(<String, Object?>{'error': 'caído'}, 503);
    c.mergeFeed(<Object?>[_job(seq: 2)]);
    await tester.pump(const Duration(milliseconds: 600));
    expect(c.jobFor('s1', '%1')!.isActive, isTrue);
    now = 21000;
    await tester.pump(const Duration(milliseconds: 600));
    final HandoffJob lost = c.jobFor('s1', '%1')!;
    expect(lost.isError, isTrue);
    expect(lost.error!.code, HandoffCodes.unreachable);
    expect(c.isPolling, isFalse, reason: 'it does not ask for ever');
    // The feed brings the real state back.
    c.mergeFeed(<Object?>[_job(seq: 3, phase: 'starting')]);
    expect(c.jobFor('s1', '%1')!.phase, 'starting');

    // The desktop no longer has the job (the pane died): the entry goes.
    desk.onStatus = (_, _) => _json(<String, Object?>{'ok': true, 'job': null});
    await tester.pump(const Duration(milliseconds: 600));
    expect(c.jobFor('s1', '%1'), isNull);
    expect(c.isPolling, isFalse);
    c.dispose();
    desk.api.close();
  });

  testWidgets('exit-pane: success is ok in the body with the agent gone; failures are literal',
      (WidgetTester tester) async {
    final _Desk desk = _Desk();
    final HandoffController c = HandoffController(() => desk.api);
    addTearDown(c.dispose);

    desk.onExit = (_) => _json(<String, Object?>{'ok': false, 'exited': false, 'code': 'agent_stuck', 'error': 'El agente no cerró'}, 502);
    Future<HandoffExitResult> f = c.exitPane('s1', '%1', closeTerminal: false);
    expect(c.jobFor('s1', '%1')!.isActive, isTrue, reason: 'locked while it runs');
    expect(c.jobFor('s1', '%1')!.isExit, isTrue);
    // A handoff tapped meanwhile is not sent.
    expect(await c.start('s1', '%1'), isA<HandoffRejected>());
    await tester.pump();
    HandoffExitResult r = await f;
    expect(r.ok, isFalse);
    expect(r.code, 'agent_stuck');
    expect(r.message, 'El agente no cerró');
    expect(c.jobFor('s1', '%1')!.error!.message, 'El agente no cerró');

    // An older desktop: 200 `ok: true` with `exited: false` is not a success.
    desk.onExit = (_) => _json(<String, Object?>{'ok': true, 'exited': false});
    f = c.exitPane('s1', '%1', closeTerminal: false);
    await tester.pump();
    expect((await f).ok, isFalse);

    desk.onExit = (_) => _json(<String, Object?>{'ok': false, 'code': 'handoff_in_progress', 'error': 'Hay un handoff en curso'}, 409);
    desk.onStatus = (_, _) => _json(<String, Object?>{'ok': true, 'job': _job(pane: '%2', seq: 3)});
    f = c.exitPane('s1', '%2', closeTerminal: true);
    await tester.pump();
    r = await f;
    expect(r.message, 'Hay un handoff en curso');
    await tester.pump();
    expect(c.jobFor('s1', '%2')!.isActive, isTrue, reason: 'the running handoff shows instead of the refusal');
    expect(c.jobFor('s1', '%2')!.isExit, isFalse);
    // With that handoff running, exit is not even sent.
    final int sent = desk.exits.length;
    expect((await c.exitPane('s1', '%2', closeTerminal: true)).code, 'handoff_in_progress');
    expect(desk.exits, hasLength(sent));

    desk.onExit = (_) => _json(<String, Object?>{'ok': true, 'exited': true, 'closedPane': true, 'closedTab': false});
    f = c.exitPane('s1', '%4', closeTerminal: true);
    await tester.pump();
    r = await f;
    expect(r.ok, isTrue);
    expect(r.closedPane, isTrue);
    expect(c.jobFor('s1', '%4')!.isDone, isTrue);
    c.dispose();
    desk.api.close();
  });

  testWidgets('retry, force_close and dismiss act on the job on screen', (WidgetTester tester) async {
    final _Desk desk = _Desk();
    final HandoffController c = HandoffController(() => desk.api);
    addTearDown(c.dispose);
    Map<String, Object?> failed({int seq = 5, List<String> actions = const <String>['retry', 'dismiss']}) => _job(
          phase: 'error',
          seq: seq,
          error: <String, Object?>{'code': 'agent_stuck', 'message': 'no cerró', 'phase': 'cleaning'},
          actions: actions,
        );
    c.mergeFeed(<Object?>[failed()]);
    expect(c.isPolling, isFalse);

    // Not offered by the server: not sent.
    expect(await c.act('s1', '%1', 'force_close', 'j1'), isNotNull);
    expect(await c.act('s1', '%1', 'retry', 'otro-id'), isNotNull);
    expect(desk.posts, isEmpty);

    desk.onPost = (_) => _json(<String, Object?>{'ok': true, 'job': _job(phase: 'cleaning', seq: 6)}, 202);
    Future<String?> f = c.act('s1', '%1', 'retry', 'j1');
    expect(c.jobFor('s1', '%1')!.isActive, isTrue, reason: 'locked while the desktop takes it up');
    // The placeholder keeps the steps of the job it takes up: the strip does
    // not collapse to one line while the desktop answers.
    expect(c.jobFor('s1', '%1')!.local, isTrue);
    expect(c.jobFor('s1', '%1')!.phases, _full);
    expect(c.jobFor('s1', '%1')!.phase, 'cleaning');
    expect(c.jobFor('s1', '%1')!.step, 4);
    await tester.pump();
    expect(await f, isNull);
    expect(desk.posts.single, <String, Object?>{'session': 's1', 'pane': '%1', 'action': 'retry', 'jobId': 'j1'});
    expect(c.jobFor('s1', '%1')!.phase, 'cleaning');
    expect(c.isPolling, isTrue);

    // It fails again; an action the desktop refuses leaves the notice as it was.
    c.mergeFeed(<Object?>[failed(seq: 8, actions: <String>['retry', 'force_close', 'dismiss'])]);
    desk.onPost = (_) => _json(<String, Object?>{'ok': false, 'code': 'bad_request', 'error': 'no ahora'}, 400);
    f = c.act('s1', '%1', 'force_close', 'j1');
    await tester.pump();
    expect(await f, 'no ahora');
    expect(c.jobFor('s1', '%1')!.isError, isTrue);
    expect(c.jobFor('s1', '%1')!.seq, 8);

    desk.onPost = (_) => _json(<String, Object?>{'ok': true, 'job': null});
    f = c.act('s1', '%1', 'dismiss', 'j1');
    await tester.pump();
    expect(await f, isNull);
    expect(c.jobFor('s1', '%1'), isNull);
    // A feed read before the dismiss does not bring the notice back.
    c.mergeFeed(<Object?>[failed(seq: 8)]);
    expect(c.jobFor('s1', '%1'), isNull);

    // The desktop no longer has the job: the notice must not stay stuck.
    c.mergeFeed(<Object?>[_job(pane: '%2', id: 'k', phase: 'error', seq: 2, error: 'x', actions: <String>['dismiss'])]);
    desk.onPost = (_) => _json(<String, Object?>{'ok': false, 'code': 'job_not_found', 'error': 'ya no existe'}, 409);
    f = c.act('s1', '%2', 'dismiss', 'k');
    await tester.pump();
    expect(await f, isNull);
    await tester.pump();
    expect(c.jobFor('s1', '%2'), isNull);
    c.dispose();
    desk.api.close();
  });

  testWidgets('«it goes on over there» is retired by a feed that no longer lists the pane', (WidgetTester tester) async {
    final _Desk desk = _Desk();
    int now = 0;
    final HandoffController c = HandoffController(() => desk.api, now: () => now);
    addTearDown(c.dispose);
    desk.onStatus = (_, _) => _json(<String, Object?>{'error': 'caído'}, 503);
    c.mergeFeed(<Object?>[_job(seq: 2)]);
    await tester.pump(const Duration(milliseconds: 600));
    now = 21000;
    await tester.pump(const Duration(milliseconds: 600));
    expect(c.jobFor('s1', '%1')!.error!.code, HandoffCodes.unreachable);
    // A feed that still lists another pane only: this one has no job left.
    c.mergeFeed(<Object?>[_job(pane: '%9', id: 'z', phase: 'error', seq: 1, error: 'x')]);
    expect(c.jobFor('s1', '%1'), isNull);
    expect(c.jobFor('s1', '%9')!.isError, isTrue);

    // A refusal of the person's own tap is not that notice: a feed leaves it.
    desk.onPost = (_) => _json(<String, Object?>{'ok': false, 'code': 'pane_moved', 'error': 'El pane cambió'}, 409);
    final Future<HandoffStartResult> f = c.start('s1', '%3');
    await tester.pump();
    await f;
    c.mergeFeed(const <Object?>[]);
    expect(c.jobFor('s1', '%3')!.error!.message, 'El pane cambió');
    c.dispose();
    desk.api.close();
  });

  testWidgets('tmux_unavailable (409) and a 503 are literal refusals without «Forzar»; a seq that jumps up wins',
      (WidgetTester tester) async {
    final _Desk desk = _Desk();
    final HandoffController c = HandoffController(() => desk.api);
    addTearDown(c.dispose);
    for (final (int status, String code, String text) in <(int, String, String)>[
      (409, 'tmux_unavailable', 'tmux no responde en tu equipo'),
      (503, 'tmux_unavailable', 'El tablero se está reiniciando'),
      (409, 'handoff_in_progress', 'Ya hay un handoff en curso en este pane'),
    ]) {
      desk.onPost = (_) => _json(<String, Object?>{'ok': false, 'code': code, 'error': text}, status);
      final Future<HandoffStartResult> f = c.start('s1', '%1');
      await tester.pump();
      final HandoffStartResult r = await f;
      expect(r, isA<HandoffRejected>(), reason: '$status $code');
      expect(r.accepted, isFalse);
      final HandoffJob shown = c.jobFor('s1', '%1')!;
      expect(shown.error!.message, text, reason: 'the server text, word for word');
      expect(shown.forceOffered, isFalse, reason: 'only busy_children offers force');
    }
    // A second tap after those never sends force.
    desk.posts.clear();
    desk.onPost = (_) => _json(<String, Object?>{'ok': true, 'job': _job(seq: 3)}, 202);
    final Future<HandoffStartResult> again = c.start('s1', '%1', force: true);
    await tester.pump();
    await again;
    expect(desk.posts.single['force'], isNot(true));

    // The board restarted: its seq jumps far up. That is news; what was read
    // before the restart is not.
    c.mergeFeed(<Object?>[_job(seq: 1000004, phase: 'starting')]);
    expect(c.jobFor('s1', '%1')!.phase, 'starting');
    c.mergeFeed(<Object?>[_job(seq: 4, phase: 'saving')]);
    expect(c.jobFor('s1', '%1')!.phase, 'starting');
    c.dispose();
    desk.api.close();
  });
}
