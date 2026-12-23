import 'dart:async';

import 'package:comandos_mobile/features/desktop/desktop_toast_host.dart';
import 'package:comandos_mobile/features/notifications/notice.dart';
import 'package:comandos_mobile/ui/palettes.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'notifications/notice_watcher_test.dart' show FakeTimer, FakeTimers, FakeTransport, settle, w;

Notice notice(
  String id, {
  String kind = 'turn_completed',
  String category = 'done',
  bool needsHuman = false,
  String? session = 'term-a',
  String? pane = '%1',
  String? project = 'Alfa',
  String title = 'Listo',
  String excerpt = 'Cambios aplicados.',
  bool read = false,
}) =>
    Notice(
      eventId: id,
      sequence: 1,
      kind: kind,
      category: category,
      needsHuman: needsHuman,
      occurredAtMs: 1,
      sessionKey: session,
      paneId: pane,
      project: project,
      title: title,
      excerpt: excerpt,
      read: read,
    );

Finder card(String id) => find.byKey(ValueKey<String>('desktop-toast:$id'));
Finder closeOf(String id) => find.byKey(ValueKey<String>('desktop-toast-close:$id'));
Finder get cards => find.byWidgetPredicate(
    (Widget x) => x.key is ValueKey<String> && (x.key! as ValueKey<String>).value.startsWith('desktop-toast:'));

void fire(FakeTimer t) {
  t.cancel();
  t.cb();
}

void main() {
  late StreamController<List<Notice>> source;
  late FakeTimers timers;
  late ValueNotifier<bool> focused;
  late ValueNotifier<String?> onScreen;
  late List<(String, String?)> opened;
  int underTaps = 0;
  int nowMs = 0;

  setUp(() {
    source = StreamController<List<Notice>>.broadcast(sync: true);
    timers = FakeTimers();
    focused = ValueNotifier<bool>(true);
    onScreen = ValueNotifier<String?>(null);
    opened = <(String, String?)>[];
    underTaps = 0;
    nowMs = 0;
  });

  tearDown(() async {
    await source.close();
    focused.dispose();
    onScreen.dispose();
  });

  Future<void> mount(
    WidgetTester tester, {
    bool motion = false,
    Size size = const Size(1000, 700),
    DesktopPalette palette = DesktopPalette.noche,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: palette.toThemeData(),
      builder: (BuildContext context, Widget? child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: !motion),
        child: child!,
      ),
      home: Scaffold(
        body: DesktopToastHost(
          notices: source.stream,
          focused: focused,
          visibleSession: onScreen,
          timer: timers.call,
          now: () => nowMs,
          onOpen: (String s, String? p) => opened.add((s, p)),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => underTaps++,
            child: const SizedBox.expand(),
          ),
        ),
      ),
    ));
  }

  testWidgets('a done notice shows project, title and the whole long text, scrolling inside', (WidgetTester tester) async {
    await mount(tester);
    expect(cards, findsNothing);
    expect(timers.all, isEmpty, reason: 'no timer at rest');

    final String long = List<String>.generate(80, (int i) => 'Línea $i del resumen del turno.').join('\n');
    source.add(<Notice>[notice('e1', title: 'Refactor terminado', excerpt: long)]);
    await tester.pump();

    expect(card('e1'), findsOneWidget);
    expect(find.textContaining('Alfa', findRichText: true), findsOneWidget);
    expect(find.textContaining('Terminó', findRichText: true), findsOneWidget);
    expect(find.text('Refactor terminado'), findsOneWidget);
    final Text body = tester.widget<Text>(find.text(long));
    expect(body.maxLines, isNull);
    expect(body.overflow, isNull);
    for (final Text t in tester.widgetList<Text>(find.descendant(of: card('e1'), matching: find.byType(Text)))) {
      expect(t.overflow, isNot(TextOverflow.ellipsis));
      expect(t.maxLines, isNull);
    }
    expect(find.textContaining('…'), findsNothing);

    // Bounded card, the rest reachable by scrolling.
    final Size size = tester.getSize(find.descendant(of: card('e1'), matching: find.byType(DecoratedBox)).first);
    expect(size.height, lessThanOrEqualTo(kToastMaxHeight));
    expect(size.width, kToastWidth);
    final ScrollableState scroll =
        tester.state<ScrollableState>(find.descendant(of: card('e1'), matching: find.byType(Scrollable)));
    expect(scroll.position.maxScrollExtent, greaterThan(0));

    // Top right, inside the margins.
    final Rect r = tester.getRect(find.descendant(of: card('e1'), matching: find.byType(DecoratedBox)).first);
    expect(r.right, 1000 - 16);
    expect(r.top, 46);

    // Announced to screen readers.
    expect(
      find.descendant(
        of: card('e1'),
        matching: find.byWidgetPredicate((Widget x) => x is Semantics && x.properties.liveRegion == true),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('at most three on screen; the rest wait and the queue is bounded', (WidgetTester tester) async {
    await mount(tester);
    source.add(<Notice>[for (int i = 0; i < 5; i++) notice('e$i', session: 's$i')]);
    await tester.pump();
    expect(cards, findsNWidgets(3));
    expect(card('e0'), findsOneWidget);
    expect(card('e2'), findsOneWidget);
    expect(card('e3'), findsNothing);
    expect(timers.active, hasLength(3), reason: 'only the ones on screen count down');

    // The oldest leaves first; the next one takes its place.
    fire(timers.active.first);
    await tester.pump();
    expect(card('e0'), findsNothing);
    expect(card('e3'), findsOneWidget);
    expect(cards, findsNWidgets(3));

    // A burst never grows past the cap: the oldest are dropped.
    source.add(<Notice>[for (int i = 10; i < 40; i++) notice('e$i', session: 's$i')]);
    await tester.pump();
    expect(cards, findsNWidgets(3));
    expect(card('e${40 - kToastMaxQueue}'), findsOneWidget);
    expect(timers.active, hasLength(3));
    int shown = 0;
    while (timers.active.isNotEmpty) {
      fire(timers.active.first);
      await tester.pump();
      shown++;
    }
    expect(shown, kToastMaxQueue);
    expect(cards, findsNothing);
  });

  testWidgets('three long toasts fit the minimum window', (WidgetTester tester) async {
    await mount(tester, size: const Size(520, 420));
    final String long = List<String>.filled(60, 'Texto largo del aviso.').join(' ');
    source.add(<Notice>[for (int i = 0; i < 3; i++) notice('e$i', session: 's$i', excerpt: long)]);
    await tester.pump();
    expect(cards, findsNWidgets(3));
    expect(tester.getRect(card('e2')).bottom, lessThanOrEqualTo(420));
    expect(tester.takeException(), isNull);
  });

  testWidgets('never wider than the room left', (WidgetTester tester) async {
    await mount(tester, size: const Size(300, 600));
    source.add(<Notice>[notice('e1')]);
    await tester.pump();
    expect(tester.getSize(card('e1')).width, 300 - 32);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the same eventId is shown once', (WidgetTester tester) async {
    await mount(tester);
    source.add(<Notice>[notice('e1'), notice('e1')]);
    await tester.pump();
    expect(cards, findsOneWidget);
    source.add(<Notice>[notice('e1')]);
    await tester.pump();
    expect(cards, findsOneWidget);

    // Not again after it closed either.
    fire(timers.active.single);
    await tester.pump();
    source.add(<Notice>[notice('e1')]);
    await tester.pump();
    expect(cards, findsNothing);
  });

  testWidgets('out of focus it shows nothing and does not listen', (WidgetTester tester) async {
    focused.value = false;
    await mount(tester);
    expect(source.hasListener, isFalse);
    source.add(<Notice>[notice('e1')]);
    await tester.pump();
    expect(cards, findsNothing);
    expect(timers.all, isEmpty);

    focused.value = true;
    expect(source.hasListener, isTrue);
    source.add(<Notice>[notice('e2')]);
    await tester.pump();
    expect(card('e2'), findsOneWidget);
    expect(card('e1'), findsNothing, reason: 'what came while unfocused belongs to notifyd');

    // Losing the focus clears the stack and its timers.
    focused.value = false;
    await tester.pump();
    expect(cards, findsNothing);
    expect(source.hasListener, isFalse);
    expect(timers.active, isEmpty);
  });

  testWidgets('without an injected focus it follows the app lifecycle', (WidgetTester tester) async {
    addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(MaterialApp(
      theme: DesktopPalette.noche.toThemeData(),
      home: DesktopToastHost(
        notices: source.stream,
        timer: timers.call,
        onOpen: (String _, String? _) {},
        child: const SizedBox.expand(),
      ),
    ));
    expect(source.hasListener, isTrue);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(source.hasListener, isFalse, reason: 'visible but not focused: notifyd shows it');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(source.hasListener, isTrue);
  });

  testWidgets('needs-a-human, context limit and read notices are not shown; error and news are',
      (WidgetTester tester) async {
    await mount(tester);
    source.add(<Notice>[
      notice('ask', kind: 'permission_requested', category: 'attention', needsHuman: true),
      notice('input', kind: 'input_requested', category: 'attention'),
      notice('ctx', kind: 'context_limit', category: 'usage', needsHuman: true),
      notice('seen', read: true),
    ]);
    await tester.pump();
    expect(cards, findsNothing);
    expect(timers.all, isEmpty);

    source.add(<Notice>[
      notice('err', kind: 'turn_failed', category: 'error', session: 's1', title: 'Error de red'),
      notice('news', kind: 'news_edition', category: 'news', session: null, pane: null, project: null, title: 'Edición'),
    ]);
    await tester.pump();
    expect(card('err'), findsOneWidget);
    expect(card('news'), findsOneWidget);
    expect(find.textContaining('Falló', findRichText: true), findsOneWidget);
    expect(find.textContaining('Noticias', findRichText: true), findsOneWidget);
    expect(timers.active.map((FakeTimer t) => t.delay), <Duration>[kToastErrorLife, kToastLife]);

    // A notice without a session is not a button: a click opens nothing.
    await tester.tap(find.text('Edición'));
    await tester.pump();
    expect(opened, isEmpty);
    expect(card('news'), findsOneWidget);
  });

  testWidgets('a done of the session on screen is skipped; its error is not', (WidgetTester tester) async {
    onScreen.value = 'term-a';
    await mount(tester);
    source.add(<Notice>[notice('d1'), notice('d2', session: 'term-b')]);
    await tester.pump();
    expect(card('d1'), findsNothing);
    expect(card('d2'), findsOneWidget);
    source.add(<Notice>[notice('x1', kind: 'turn_failed', category: 'error')]);
    await tester.pump();
    expect(card('x1'), findsOneWidget);
  });

  testWidgets('closes by itself; the pointer over it pauses the countdown', (WidgetTester tester) async {
    await mount(tester);
    source.add(<Notice>[notice('e1')]);
    await tester.pump();
    expect(timers.active.single.delay, kToastLife);

    final TestGesture mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(5, 690));
    addTearDown(mouse.removePointer);
    nowMs = 2000;
    await mouse.moveTo(tester.getCenter(card('e1')));
    await tester.pump();
    expect(timers.active, isEmpty, reason: 'paused while hovered');
    expect(card('e1'), findsOneWidget);

    nowMs = 60000;
    await mouse.moveTo(const Offset(5, 690));
    await tester.pump();
    expect(timers.active.single.delay, const Duration(seconds: 4), reason: 'resumes with what was left');
    expect(card('e1'), findsOneWidget);

    fire(timers.active.single);
    await tester.pump();
    expect(card('e1'), findsNothing);
    expect(timers.active, isEmpty);
  });

  testWidgets('a click opens the session and closes the toast; × only closes', (WidgetTester tester) async {
    await mount(tester);
    source.add(<Notice>[notice('e1', session: 'term-x', pane: '%7'), notice('e2', session: 'term-y')]);
    await tester.pump();

    await tester.tap(find.descendant(of: card('e1'), matching: find.text('Listo')));
    await tester.pump();
    expect(opened, <(String, String?)>[('term-x', '%7')]);
    expect(card('e1'), findsNothing);

    // Around the toasts the app below still gets the clicks.
    await tester.tapAt(const Offset(40, 60));
    await tester.tapAt(Offset(tester.getRect(card('e2')).left - 20, 60));
    await tester.tapAt(const Offset(900, 650));
    expect(underTaps, 3);
    await tester.tap(find.descendant(of: card('e2'), matching: find.textContaining('Alfa', findRichText: true)));
    expect(underTaps, 3, reason: 'the toast itself takes its clicks');
    expect(opened, <(String, String?)>[('term-x', '%7'), ('term-y', '%1')]);
    await tester.pump();
    source.add(<Notice>[notice('e3', session: 'term-z')]);
    await tester.pump();

    await tester.tap(closeOf('e3'));
    await tester.pump();
    expect(opened, hasLength(2));
    expect(card('e3'), findsNothing);
    expect(card('e2'), findsNothing);
    expect(timers.active, isEmpty);
  });

  testWidgets('comes and goes in at most 180 ms and leaves no ticker behind', (WidgetTester tester) async {
    await mount(tester, motion: true);
    expect(tester.binding.transientCallbackCount, 0);
    source.add(<Notice>[notice('e1')]);
    await tester.pump();
    expect(tester.binding.transientCallbackCount, greaterThan(0));
    await tester.pump(const Duration(milliseconds: 180));
    final FadeTransition fade =
        tester.widget<FadeTransition>(find.descendant(of: card('e1'), matching: find.byType(FadeTransition)).first);
    expect(fade.opacity.value, 1.0, reason: 'fully in within 180 ms');
    // (the scrollbar thumb of a long text has its own 300 ms fade, once)
    await tester.pump(const Duration(milliseconds: 320));
    await tester.pump();
    expect(tester.binding.transientCallbackCount, 0, reason: 'nothing animates once it is in');

    fire(timers.active.single);
    await tester.pump();
    expect(card('e1'), findsOneWidget, reason: 'on its way out');
    await tester.pump(const Duration(milliseconds: 180));
    await tester.pump();
    expect(card('e1'), findsNothing);
    expect(tester.binding.transientCallbackCount, 0);
    expect(timers.active, isEmpty);
  });

  testWidgets('the child is laid out as without the host and never remounted', (WidgetTester tester) async {
    int inits = 0;
    tester.view.physicalSize = const Size(1000, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: DesktopPalette.dia.toThemeData(),
      home: Column(
        children: <Widget>[
          const SizedBox(height: 100),
          Expanded(
            child: DesktopToastHost(
              notices: source.stream,
              focused: focused,
              timer: timers.call,
              onOpen: (String _, String? _) {},
              child: _Probe(onInit: () => inits++),
            ),
          ),
        ],
      ),
    ));
    expect(tester.getRect(find.byType(_Probe)), const Rect.fromLTWH(0, 100, 1000, 600));
    source.add(<Notice>[notice('e1')]);
    await tester.pump();
    expect(card('e1'), findsOneWidget);
    expect(tester.getRect(find.byType(_Probe)), const Rect.fromLTWH(0, 100, 1000, 600));
    await tester.pumpAndSettle();
    fire(timers.active.single);
    await tester.pumpAndSettle();
    expect(cards, findsNothing);
    expect(inits, 1);
  });

  testWidgets('unmounting cancels every timer and the subscription', (WidgetTester tester) async {
    await mount(tester, motion: true);
    source.add(<Notice>[for (int i = 0; i < 6; i++) notice('e$i', session: 's$i')]);
    await tester.pump();
    expect(timers.active, hasLength(3));
    expect(source.hasListener, isTrue);

    await tester.pumpWidget(const SizedBox.shrink());
    expect(timers.active, isEmpty);
    expect(source.hasListener, isFalse);
    expect(tester.binding.transientCallbackCount, 0);

    // Late notices and late timer callbacks touch nothing.
    source.add(<Notice>[notice('late')]);
    for (final FakeTimer t in timers.all) {
      t.cb();
    }
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('with real timers nothing stays pending after unmount', (WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: DesktopPalette.noche.toThemeData(),
      home: DesktopToastHost(
        notices: source.stream,
        focused: focused,
        onOpen: (String _, String? _) {},
        child: const SizedBox.expand(),
      ),
    ));
    source.add(<Notice>[notice('e1'), notice('e2', kind: 'turn_failed', category: 'error')]);
    await tester.pump();
    expect(cards, findsNWidgets(2));
    await tester.pumpWidget(const SizedBox.shrink());
    // flutter_test fails the test if a Timer is still pending here.
  });

  group('DesktopNoticeFeed', () {
    test('watches only while somebody listens and never replays', () async {
      final FakeTransport t = FakeTransport();
      final FakeTimers feedTimers = FakeTimers();
      final DesktopNoticeFeed feed = DesktopNoticeFeed(() => null, transport: t, timer: feedTimers.call);
      expect(t.calls, isEmpty);
      expect(feed.isWatching, isFalse);

      final List<List<String>> got = <List<String>>[];
      StreamSubscription<List<Notice>> sub =
          feed.notices.listen((List<Notice> ns) => got.add(<String>[for (final Notice n in ns) n.eventId]));
      expect(feed.isWatching, isTrue);
      expect(t.last.toString(), 'watch(,0)', reason: 'first learns the current position');
      t.last.ok(w('r1', 40));
      await settle();
      expect(t.last.toString(), 'watch(r1,25)');
      t.last.ok(w('r2', 41));
      await settle();
      expect(t.last.toString(), 'list(40)');
      t.last.ok(NoticePage(notices: <Notice>[notice('e41')], nextAfter: 41));
      await settle();
      expect(got, <List<String>>[
        <String>['e41'],
      ]);

      // Nobody listens: the open long-poll is aborted, no timer stays armed.
      await sub.cancel();
      await settle();
      expect(feed.isWatching, isFalse);
      expect(feedTimers.active, isEmpty);
      final int calls = t.calls.length;
      await settle();
      expect(t.calls, hasLength(calls));

      // Listening again starts from the server's position (no replay).
      sub = feed.notices.listen((List<Notice> _) {});
      expect(t.last.toString(), 'watch(,0)');
      await sub.cancel();
      feed.dispose();
      await settle();
      expect(feedTimers.active, isEmpty);
    });

    test('floatingOnly drops what the server says not to float', () {
      final Object? out = floatingOnly(<String, Object?>{
        'nextAfter': 9,
        'notices': <Object?>[
          <String, Object?>{'eventId': 'a', 'sequence': 1, 'float': <String, Object?>{'show': true}},
          <String, Object?>{'eventId': 'b', 'sequence': 2, 'float': <String, Object?>{'show': false}},
          <String, Object?>{'eventId': 'c', 'sequence': 3},
        ],
      });
      final NoticePage page = NoticePage.tryParse(out, after: 0)!;
      expect(<String>[for (final Notice n in page.notices) n.eventId], <String>['a', 'c']);
      expect(page.nextAfter, 9, reason: 'the cursor still moves past the dropped ones');
      expect(floatingOnly('x'), 'x');
    });
  });
}

class _Probe extends StatefulWidget {
  const _Probe({required this.onInit});
  final VoidCallback onInit;
  @override
  State<_Probe> createState() => _ProbeState();
}

class _ProbeState extends State<_Probe> {
  @override
  void initState() {
    super.initState();
    widget.onInit();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}
