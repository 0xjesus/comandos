import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:comandos_mobile/core/api/api_client.dart';
import 'package:comandos_mobile/core/config/paired_server.dart';
import 'package:comandos_mobile/core/locator.dart';
import 'package:comandos_mobile/features/desktop/context_guard_banner.dart';
import 'package:comandos_mobile/features/desktop/native_terminal_pane.dart';
import 'package:comandos_mobile/features/desktop/split_close_key.dart';
import 'package:comandos_mobile/features/notifications/handoff_controller.dart';
import 'package:comandos_mobile/features/notifications/handoff_progress_strip.dart';
import 'package:comandos_mobile/features/notifications/pane_guard.dart';
import 'package:comandos_mobile/ui/palettes.dart';
import 'package:comandos_mobile/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'session_harness.dart';

const List<String> _full = <String>['preparing', 'saving', 'closing', 'cleaning', 'starting', 'sending', 'done'];

Map<String, Object?> _job(String pane, {String phase = 'closing', int seq = 1, Object? error, List<String>? actions}) =>
    <String, Object?>{
      'id': 'job-$pane',
      'kind': 'handoff',
      'session': 'local',
      'pane': pane,
      'phase': phase,
      'phases': _full,
      'seq': seq,
      'startedAtMs': 1000,
      'phaseAtMs': 2000,
      'error': error,
      'actions': actions ?? const <String>[],
    };

http.Response _json(Object? body, [int status = 200]) => http.Response(
      jsonEncode(body),
      status,
      headers: const <String, String>{'content-type': 'application/json; charset=utf-8'},
    );

PaneGuardInfo _info(String pane, {bool urgent = false}) => PaneGuardInfo(
      session: 'local',
      pane: pane,
      project: 'ComandOS',
      tokens: urgent ? 360000 : 230000,
      threshold: 350000,
      sleepActive: false,
      urgent: urgent,
      critical: urgent,
      eventKey: 'ev-$pane',
      costMultiplier: 2.3,
    );

class _FakePty implements DesktopPtyHandle {
  _FakePty(this.output, this.exitCode);

  @override
  final Stream<Uint8List> output;

  @override
  final Future<int> exitCode;

  @override
  void write(Uint8List data) {}

  @override
  void resize(int rows, int cols) {}

  @override
  void kill() {}
}

const Map<String, Object?> _stuck = <String, Object?>{
  'code': 'agent_stuck',
  'message': 'El agente no cerró tras /exit, SIGTERM y SIGKILL (pid 4242).',
  'phase': 'cleaning',
};

/// Counts how many times the body under the banner was mounted.
class _Body extends StatefulWidget {
  const _Body({required this.onMount});
  final VoidCallback onMount;
  @override
  State<_Body> createState() => _BodyState();
}

class _BodyState extends State<_Body> {
  @override
  void initState() {
    super.initState();
    widget.onMount();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.expand(key: ValueKey<String>('body'));
}

const ValueKey<String> _quickHandoff = ValueKey<String>('desktop-guard-quick-handoff');
const ValueKey<String> _quickExit = ValueKey<String>('desktop-guard-quick-exit');
const ValueKey<String> _quickClose = ValueKey<String>('desktop-guard-quick-close');

String _label(WidgetTester tester, Key key) =>
    tester.widget<Text>(find.descendant(of: find.byKey(key), matching: find.byType(Text))).data!;

bool _enabled(WidgetTester tester, Key key) =>
    tester.widget<InkWell>(find.descendant(of: find.byKey(key), matching: find.byType(InkWell))).onTap != null;

void main() {
  late List<Map<String, Object?>> posts;
  late List<Map<String, Object?>> exits;
  late FutureOr<http.Response> Function(Map<String, Object?> body) onPost;
  late ComandosApi api;
  late HandoffController controller;

  setUp(() {
    sl.reset();
    posts = <Map<String, Object?>>[];
    exits = <Map<String, Object?>>[];
    onPost = (_) => _json(<String, Object?>{'ok': true});
    api = ComandosApi(
      const PairedServer(host: '127.0.0.1', port: 4777, scheme: 'http', token: 'tok'),
      client: MockClient((http.Request req) async {
        if (req.url.path == '/api/session/handoff-terminate') {
          final Map<String, Object?> body = jsonDecode(req.body) as Map<String, Object?>;
          posts.add(body);
          return onPost(body);
        }
        if (req.url.path == '/api/session/exit-pane') {
          exits.add(jsonDecode(req.body) as Map<String, Object?>);
          return _json(<String, Object?>{'ok': true, 'exited': true});
        }
        return _json(<String, Object?>{'ok': true, 'job': null});
      }),
    );
    controller = HandoffController(() => api);
  });

  tearDown(() {
    controller.dispose();
    api.close();
    sl.reset();
  });

  Widget desktop(Widget child, {Size size = const Size(900, 600)}) => MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(width: size.width, height: size.height, child: child),
          ),
        ),
      );

  testWidgets('two panes under one banner: what pane A answers arms nothing on pane B (H2)',
      (WidgetTester tester) async {
    final Completer<http.Response> lateA = Completer<http.Response>();
    onPost = (Map<String, Object?> body) => body['pane'] == '%A' ? lateA.future : _json(<String, Object?>{'ok': true});
    int mounts = 0;
    String pane = '%A';
    late StateSetter setPane;
    await tester.pumpWidget(desktop(
      StatefulBuilder(
        builder: (BuildContext _, StateSetter set) {
          setPane = set;
          // The chat's banner: one key per session, whatever pane is active.
          return ContextGuardBanner(
            key: const ValueKey<String>('desktop-guard:local'),
            info: _info(pane),
            session: 'local',
            pane: pane,
            handoff: controller,
            child: _Body(onMount: () => mounts++),
          );
        },
      ),
    ));

    await tester.tap(find.byKey(_quickHandoff));
    await tester.pump();
    expect(posts.single['pane'], '%A');
    expect(_enabled(tester, _quickHandoff), isFalse, reason: 'A is locked while its request is out');
    expect(_enabled(tester, _quickExit), isFalse);
    expect(_enabled(tester, _quickClose), isFalse);

    // The person moves to pane B before A answers.
    setPane(() => pane = '%B');
    await tester.pump();
    expect(_enabled(tester, _quickHandoff), isTrue, reason: 'B has no job: its keys are its own');
    expect(find.byKey(const ValueKey<String>('handoff-strip')), findsNothing);

    lateA.complete(_json(<String, Object?>{
      'ok': false,
      'code': 'busy_children',
      'busy': true,
      'error': 'Hay tareas activas en A',
      'activeChildren': <String>['cargo build (1)'],
    }, 409));
    await tester.pump();
    await tester.pump();
    expect(_label(tester, _quickHandoff), 'Handoff', reason: 'A said busy_children; B shows no «Forzar»');
    expect(find.textContaining('Hay tareas activas en A'), findsNothing);
    expect(controller.jobFor('local', '%A')!.forceOffered, isTrue, reason: 'the answer is kept on A');

    // A click on B is a plain handoff of B, never a forced one.
    await tester.tap(find.byKey(_quickHandoff));
    await tester.pumpAndSettle();
    expect(posts.last['pane'], '%B');
    expect(posts.last['force'], isNull);

    // Back on A, its own answer is there.
    setPane(() => pane = '%A');
    await tester.pump();
    expect(_label(tester, _quickHandoff), 'Forzar Handoff');
    expect(find.text('Hay tareas activas en A'), findsOneWidget);
    await tester.tap(find.byKey(_quickHandoff));
    await tester.pump();
    expect(posts.last['pane'], '%A');
    expect(posts.last['force'], isTrue);

    expect(mounts, 1, reason: 'switching panes or a job moving never remounts the body');
    expect(tester.takeException(), isNull);
    controller.dispose();
  });

  testWidgets('arming one confirmation disarms the others, and none stays armed for ever (H24)',
      (WidgetTester tester) async {
    onPost = (_) => _json(<String, Object?>{'ok': false, 'code': 'busy_children', 'error': 'tareas'}, 409);
    await tester.pumpWidget(desktop(
      ContextGuardBanner(info: _info('%1'), handoff: controller, child: const SizedBox.expand()),
    ));
    expect(_label(tester, _quickExit), 'Terminar');
    expect(_label(tester, _quickClose), 'Cerrar');

    await tester.tap(find.byKey(_quickExit));
    await tester.pump();
    expect(_label(tester, _quickExit), 'Confirmar salir');
    await tester.pump(const Duration(seconds: 5));
    // Arming «Cerrar» 5 s later: «Terminar» is disarmed right then, not left
    // armed behind the timer that now watches «Cerrar».
    await tester.tap(find.byKey(_quickClose));
    await tester.pump();
    expect(_label(tester, _quickClose), 'Confirmar cierre');
    expect(_label(tester, _quickExit), 'Terminar');
    await tester.pump(const Duration(seconds: 5));
    expect(_label(tester, _quickClose), 'Confirmar cierre', reason: 'its own 8 s, counted from its own arming');
    await tester.pump(const Duration(seconds: 4));
    expect(_label(tester, _quickClose), 'Cerrar');
    expect(exits, isEmpty, reason: 'nothing was sent by arming');

    // «Forzar» on offer, then «Cerrar» armed: the offer is withdrawn.
    await tester.tap(find.byKey(_quickHandoff));
    await tester.pump();
    await tester.pump();
    expect(_label(tester, _quickHandoff), 'Forzar Handoff');
    await tester.tap(find.byKey(_quickClose));
    await tester.pump();
    expect(_label(tester, _quickClose), 'Confirmar cierre');
    expect(_label(tester, _quickHandoff), 'Handoff');
    await tester.tap(find.byKey(_quickHandoff));
    await tester.pump();
    await tester.pump();
    expect(posts.last['force'], isNull, reason: 'a withdrawn offer forces nothing');
    // And «Forzar» on offer again disarms «Cerrar».
    expect(_label(tester, _quickHandoff), 'Forzar Handoff');
    expect(_label(tester, _quickClose), 'Cerrar');
    // Left alone, the offer lapses too.
    await tester.pump(const Duration(seconds: 11));
    expect(_label(tester, _quickHandoff), 'Handoff');
    expect(tester.takeException(), isNull);
  });

  testWidgets('the strip shows with no alert, locks every key of its pane, and never moves a terminal body',
      (WidgetTester tester) async {
    int mounts = 0;
    PaneGuardInfo? info;
    late StateSetter setInfo;
    await tester.pumpWidget(desktop(
      StatefulBuilder(
        builder: (BuildContext _, StateSetter set) {
          setInfo = set;
          return ContextGuardBanner(
            key: const ValueKey<String>('desktop-guard:local'),
            info: info,
            session: 'local',
            pane: '%1',
            pinBody: true,
            handoff: controller,
            child: _Body(onMount: () => mounts++),
          );
        },
      ),
    ));
    final Rect idle = tester.getRect(find.byKey(const ValueKey<String>('body')));
    expect(find.byKey(const ValueKey<String>('handoff-strip')), findsNothing);

    // The job arrives by the feed (started from the popup, the web, a phone).
    controller.mergeFeed(<Object?>[_job('%1', phase: 'cleaning', seq: 4), _job('%2', phase: 'saving', seq: 2)]);
    await tester.pump();
    expect(find.text('Handoff · Limpiando procesos'), findsOneWidget);
    expect(find.text('Handoff · Guardando handoff'), findsNothing, reason: 'the other pane is not this banner');
    expect(tester.getRect(find.byKey(const ValueKey<String>('body'))), idle, reason: 'painted over: no resize');

    // With an alert on screen, its three keys are off while the job runs.
    setInfo(() => info = _info('%1'));
    await tester.pump();
    final Rect alerted = tester.getRect(find.byKey(const ValueKey<String>('body')));
    for (final Key k in <Key>[_quickHandoff, _quickExit, _quickClose]) {
      expect(_enabled(tester, k), isFalse);
    }
    await tester.tap(find.byKey(_quickHandoff), warnIfMissed: false);
    await tester.tap(find.byKey(_quickExit), warnIfMissed: false);
    await tester.pump();
    expect(posts, isEmpty);
    expect(exits, isEmpty);

    // It fails: the cause as written, the keys the job allows, the pane unlocked.
    controller.mergeFeed(<Object?>[
      _job(
        '%1',
        phase: 'error',
        seq: 7,
        error: <String, Object?>{'code': 'agent_stuck', 'message': 'El agente no cerró', 'phase': 'cleaning'},
        actions: <String>['retry', 'dismiss'],
      ),
    ]);
    await tester.pump();
    expect(find.text('El agente no cerró'), findsOneWidget);
    expect(find.text('Reintentar'), findsOneWidget);
    expect(find.text('Forzar cierre'), findsNothing);
    expect(_enabled(tester, _quickHandoff), isTrue);
    expect(tester.getRect(find.byKey(const ValueKey<String>('body'))), alerted);

    // Retry takes it up again; then it ends and, the alert gone, «Listo» stays.
    onPost = (_) => _json(<String, Object?>{'ok': true, 'job': _job('%1', phase: 'cleaning', seq: 8)}, 202);
    await tester.tap(find.byKey(const ValueKey<String>('handoff-strip-retry')));
    await tester.pump();
    await tester.pump();
    expect(posts.single['action'], 'retry');
    expect(posts.single['jobId'], 'job-%1');
    expect(find.text('Handoff · Limpiando procesos'), findsOneWidget);
    controller.mergeFeed(<Object?>[_job('%1', phase: 'done', seq: 12)]);
    setInfo(() => info = null);
    await tester.pump();
    expect(find.text('Handoff · Listo'), findsOneWidget);
    expect(tester.getRect(find.byKey(const ValueKey<String>('body'))), idle);
    // The desktop stops listing it: the strip goes by itself.
    controller.mergeFeed(const <Object?>[]);
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('handoff-strip')), findsNothing);
    // Pane 2's job is asked about, the desktop has none: nothing left to poll.
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    expect(controller.isPolling, isFalse);
    expect(controller.entryCount, 1, reason: 'only the pane on screen keeps a (jobless) listenable');
    expect(mounts, 1, reason: 'the body was never remounted');
    expect(tester.takeException(), isNull);
  });

  testWidgets('a chat body is pushed, not covered; a long cause fits 900x600 and a narrow split',
      (WidgetTester tester) async {
    final String long = List<String>.filled(30, 'no se pudo cerrar el proceso hijo').join(' ');
    for (final Size size in <Size>[const Size(900, 600), const Size(300, 260)]) {
      await tester.pumpWidget(desktop(
        ContextGuardBanner(
          key: ValueKey<String>('g-${size.width}'),
          info: _info('%1', urgent: size.width < 400),
          handoff: controller,
          child: const SizedBox.expand(key: ValueKey<String>('body')),
        ),
        size: size,
      ));
      controller.mergeFeed(<Object?>[
        _job(
          '%1',
          phase: 'error',
          seq: 3,
          error: <String, Object?>{'code': 'agent_stuck', 'message': long, 'phase': 'cleaning'},
          actions: <String>['retry', 'force_close', 'dismiss'],
        ),
      ]);
      await tester.pump();
      expect(tester.takeException(), isNull, reason: 'overflow at $size');
      expect(find.byKey(const ValueKey<String>('handoff-strip')), findsOneWidget);
      controller.mergeFeed(<Object?>[_job('%1', phase: 'done', seq: 9)]);
      controller.mergeFeed(const <Object?>[]);
      await tester.pump();
    }
    // Folded over a chat: the strip takes its room above the body.
    await tester.pumpWidget(desktop(
      ContextGuardBanner(info: null, session: 'local', pane: '%1', handoff: controller, child: const SizedBox.expand(key: ValueKey<String>('body'))),
    ));
    final double top = tester.getRect(find.byKey(const ValueKey<String>('body'))).top;
    controller.mergeFeed(<Object?>[_job('%1', phase: 'saving', seq: 20)]);
    await tester.pump();
    expect(tester.getRect(find.byKey(const ValueKey<String>('body'))).top, greaterThan(top));
    expect(tester.takeException(), isNull);
    controller.dispose();
  });

  testWidgets('phone: the pane guard goes through the same job; a foreign 409 is literal, never «Forzar» (H17)',
      (WidgetTester tester) async {
    onPost = (_) => _json(<String, Object?>{'ok': false, 'code': 'agent_not_foreground', 'error': 'Hay otro programa al frente'}, 409);
    int mounts = 0;
    String pane = '%1';
    late StateSetter setPane;
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(),
      home: Scaffold(
        body: SizedBox(
          width: 360,
          child: StatefulBuilder(
            builder: (BuildContext _, StateSetter set) {
              setPane = set;
              return PaneGuardOverlay(
                info: _info(pane),
                session: 'local',
                pane: pane,
                api: api,
                handoff: controller,
                child: _Body(onMount: () => mounts++),
              );
            },
          ),
        ),
      ),
    ));
    await tester.tap(find.byKey(const ValueKey<String>('pane-guard-bar-handoff')));
    await tester.pump();
    await tester.pump();
    expect(posts.single['async'], isTrue);
    expect(find.text('Hay otro programa al frente'), findsWidgets, reason: 'the server text, not a generic «ocupado»');
    expect(find.textContaining('Forzar'), findsNothing);
    expect(find.byKey(const ValueKey<String>('pane-guard-feedback')), findsOneWidget);

    // Another pane does not inherit pane 1's result.
    setPane(() => pane = '%2');
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('pane-guard-feedback')), findsNothing);
    // Nor does it inherit a job of pane 1 that is running.
    controller.mergeFeed(<Object?>[_job('%1', phase: 'closing', seq: 5)]);
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('handoff-strip')), findsNothing);
    setPane(() => pane = '%1');
    await tester.pump();
    expect(find.text('Handoff · Cerrando sesión anterior'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('pane-guard-bar-handoff')), warnIfMissed: false);
    await tester.pump();
    expect(posts, hasLength(1), reason: 'locked while the job runs');

    // No alert left: the strip still shows the job, and the chat was never remounted.
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(),
      home: Scaffold(
        body: SizedBox(
          width: 360,
          child: StatefulBuilder(
            builder: (BuildContext _, StateSetter set) => PaneGuardOverlay(
              info: null,
              session: 'local',
              pane: '%1',
              api: api,
              handoff: controller,
              child: _Body(onMount: () => mounts++),
            ),
          ),
        ),
      ),
    ));
    expect(find.text('Handoff · Cerrando sesión anterior'), findsOneWidget);
    expect(mounts, 1);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 4));
  });

  testWidgets('desktop splits: a pane whose alert the server withdrew keeps its strip inside its own rectangle',
      (WidgetTester tester) async {
    DesktopPaletteController.instance.resetForTest();
    addTearDown(DesktopPaletteController.instance.resetForTest);
    final StreamController<Uint8List> ptyOut = StreamController<Uint8List>.broadcast();
    final Completer<int> ptyExit = Completer<int>();
    addTearDown(ptyOut.close);
    sl.register<HandoffController>(controller);

    Widget pane(List<TmuxPaneGeometry> geometry, {String session = 'local'}) => MaterialApp(
          theme: DesktopPalette.noche.toThemeData(),
          home: Scaffold(
            body: SizedBox(
              width: 1000,
              height: 500,
              child: NativeTerminalPane(
                session: session,
                pane: '%108',
                label: session,
                ptyStarter: ({required String session, required int rows, required int cols}) =>
                    _FakePty(ptyOut.stream, ptyExit.future),
                paneGeometryLoader: (String _) async => geometry,
                splitPaneCount: 2,
                // A handoff is on: the server lists no alert for either pane.
                splitGuards: const <String, PaneGuardInfo>{},
              ),
            ),
          ),
        );

    // The pane that is NOT the active one failed its handoff.
    controller.mergeFeed(<Object?>[
      _job('%0', phase: 'error', seq: 4, error: _stuck, actions: <String>['retry', 'dismiss']),
    ]);
    await tester.pumpWidget(pane(const <TmuxPaneGeometry>[
      TmuxPaneGeometry(id: '%0', left: 0, top: 1, width: 60, height: 24, active: false),
      TmuxPaneGeometry(id: '%108', left: 61, top: 1, width: 60, height: 24, active: true),
    ]));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final Finder left = find.byKey(const ValueKey<String>('desktop-split-guard-pos:%0'));
    final Finder right = find.byKey(const ValueKey<String>('desktop-split-guard-pos:%108'));
    expect(left, findsOneWidget, reason: 'an overlay for a pane with a job and no alert');
    expect(right, findsOneWidget);
    final Finder strip = find.byKey(const ValueKey<String>('handoff-strip'));
    expect(strip, findsOneWidget, reason: 'drawn once, by its own pane');
    expect(find.descendant(of: left, matching: strip), findsOneWidget);
    expect(find.text('Handoff · Error'), findsOneWidget);
    expect(find.text('El agente no cerró tras /exit, SIGTERM y SIGKILL (pid 4242).'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('handoff-strip-retry')), findsOneWidget);
    Rect at = tester.getRect(strip);
    expect(at.width, lessThan(600), reason: 'not across the whole terminal');
    expect(at.right, lessThanOrEqualTo(tester.getRect(right).left + 2), reason: 'it does not reach over its neighbour');
    expect(find.byKey(const ValueKey<String>('desktop-split-handoff-unanchored')).evaluate().isEmpty ||
        find.descendant(
          of: find.byKey(const ValueKey<String>('desktop-split-handoff-unanchored')),
          matching: strip,
        ).evaluate().isEmpty, isTrue);

    // The active pane fails too: each strip in its own rectangle.
    controller.mergeFeed(<Object?>[
      _job('%0', phase: 'error', seq: 4, error: _stuck, actions: <String>['retry', 'dismiss']),
      _job('%108', phase: 'error', seq: 2, error: 'No se pudo iniciar la sesión nueva', actions: <String>['dismiss']),
    ]);
    await tester.pump();
    expect(strip, findsNWidgets(2));
    expect(find.descendant(of: right, matching: strip), findsOneWidget);
    at = tester.getRect(find.descendant(of: right, matching: strip));
    expect(at.left, greaterThanOrEqualTo(tester.getRect(left).right - 2));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();

    // No geometry to anchor to: the active pane's strip names its pane.
    await tester.pumpWidget(pane(const <TmuxPaneGeometry>[], session: 'local'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(strip, findsOneWidget);
    expect(
      find.descendant(of: find.byKey(const ValueKey<String>('desktop-split-handoff-unanchored')), matching: strip),
      findsOneWidget,
    );
    expect(find.text('Handoff · %108 · Error'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('desktop: the × of a split is off, and says why, while its pane has a job running',
      (WidgetTester tester) async {
    final Completer<http.Response> answer = Completer<http.Response>();
    onPost = (_) => answer.future;
    int closed = 0;
    await tester.pumpWidget(desktop(
      Row(
        children: <Widget>[
          SplitCloseKey(session: 'local', pane: '%1', color: Colors.white, controller: controller, onClose: () => closed++),
          SplitCloseKey(session: 'local', pane: '%2', color: Colors.white, controller: controller, onClose: () => closed += 10),
        ],
      ),
    ));
    final Finder x1 = find.byKey(const ValueKey<String>('desktop-subtab-close-%1'));
    final Finder x2 = find.byKey(const ValueKey<String>('desktop-subtab-close-%2'));
    await tester.tap(x1);
    expect(closed, 1);

    final Future<HandoffStartResult> started = controller.start('local', '%1');
    await tester.pump();
    expect(tester.widget<InkWell>(x1).onTap, isNull);
    expect(find.byTooltip(SplitCloseKey.busyTip), findsOneWidget);
    await tester.tap(x1, warnIfMissed: false);
    expect(closed, 1, reason: 'closing the split now would kill the pane in the middle of the handoff');
    // Its neighbour is free.
    await tester.tap(x2);
    expect(closed, 11);

    // Refused: nothing runs there any more, the × is back.
    answer.complete(_json(<String, Object?>{'ok': false, 'code': 'pane_moved', 'error': 'El pane cambió'}, 409));
    await tester.pump();
    await started;
    await tester.pump();
    expect(tester.widget<InkWell>(x1).onTap, isNotNull);
    expect(find.byTooltip(SplitCloseKey.busyTip), findsNothing);
    await tester.tap(x1);
    expect(closed, 12);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('phone chat: the strip fits a short pane (keyboard open, landscape) at 360x260',
      (WidgetTester tester) async {
    final String long = List<String>.filled(30, 'el agente no soltó la terminal (pid 4242)').join('. ');
    controller.mergeFeed(<Object?>[
      _job('%1', phase: 'error', seq: 3, error: <String, Object?>{'code': 'agent_stuck', 'message': long, 'phase': 'cleaning'},
          actions: <String>['retry', 'force_close', 'dismiss']),
    ]);
    int mounts = 0;
    Widget phone(double height) => MaterialApp(
          theme: buildTheme(),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 360,
                height: height,
                child: PaneGuardOverlay(
                  info: _info('%1'),
                  session: 'local',
                  pane: '%1',
                  api: api,
                  handoff: controller,
                  child: _Body(onMount: () => mounts++),
                ),
              ),
            ),
          ),
        );
    await tester.pumpWidget(phone(260));
    expect(tester.takeException(), isNull, reason: 'no RenderFlex overflow');
    expect(find.byKey(const ValueKey<String>('pane-guard-bar')), findsOneWidget);
    final Rect strip = tester.getRect(find.byKey(const ValueKey<String>('handoff-strip')));
    expect(strip.height, lessThanOrEqualTo((260 - PaneGuardOverlay.slimBarHeight) * 0.6 + 0.01));
    expect(strip.bottom, lessThanOrEqualTo(260));
    expect(tester.getSize(find.byKey(const ValueKey<String>('body'))).height, greaterThan(40),
        reason: 'the chat keeps room');
    // Still room for a pane as tall as a phone: the strip is not shrunk there.
    await tester.pumpWidget(phone(700));
    expect(tester.takeException(), isNull);
    expect(tester.getSize(find.byKey(const ValueKey<String>('handoff-strip'))).height, lessThanOrEqualTo(240));
    // A sliver: no strip rather than an overflow.
    await tester.pumpWidget(phone(70));
    expect(tester.takeException(), isNull);
    expect(mounts, 1, reason: 'the chat under it never remounts');
    await tester.pumpWidget(const SizedBox());
  });

  group('phone, Terminal mode', () {
    final SessionHarness h = SessionHarness();
    setUp(h.setUp);
    tearDown(h.tearDown);

    testWidgets('the pane\'s job is painted over the terminal, which is neither resized nor remounted',
        (WidgetTester tester) async {
      final HandoffController shared = HandoffController(() => api);
      sl.register<HandoffController>(shared);
      await h.pumpView(tester, terminal: true);
      final Finder over = find.byType(HandoffStripOver);
      expect(over, findsOneWidget);
      final Finder term = find.descendant(
        of: over,
        matching: find.byWidgetPredicate((Widget w) => w is SizedBox && w.width == double.infinity && w.height == double.infinity),
      );
      expect(term, findsOneWidget);
      final Rect before = tester.getRect(term);
      final Element mounted = tester.element(term);
      expect(find.byKey(const ValueKey<String>('handoff-strip')), findsNothing);

      shared.mergeFeed(<Object?>[
        <String, Object?>{
          ..._job('%1', phase: 'error', seq: 3, error: _stuck, actions: <String>['retry', 'dismiss']),
          'session': 'term-r1',
        },
      ]);
      await tester.pump();
      expect(find.text('Handoff · Error'), findsOneWidget, reason: 'a failed job is seen from Terminal too');
      expect(find.byKey(const ValueKey<String>('handoff-strip-retry')), findsOneWidget);
      expect(tester.getRect(term), before, reason: 'the terminal keeps its size');
      expect(identical(tester.element(term), mounted), isTrue, reason: 'and its state');
      final Rect strip = tester.getRect(find.byKey(const ValueKey<String>('handoff-strip')));
      expect(strip.top, before.top);
      expect(strip.height, lessThanOrEqualTo(before.height * 0.6 + 0.01));
      expect(tester.takeException(), isNull);
      await h.leave(tester);
      shared.dispose();
    });
  });
}
