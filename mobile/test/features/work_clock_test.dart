import 'package:comandos_mobile/core/locator.dart';
import 'package:comandos_mobile/core/models/session_feed.dart';
import 'package:comandos_mobile/features/chat/pane_rows.dart';
import 'package:comandos_mobile/features/projects/project_icons.dart';
import 'package:comandos_mobile/features/sessions/feed_row.dart';
import 'package:comandos_mobile/features/sessions/sections.dart';
import 'package:comandos_mobile/features/shell/nav_bar.dart';
import 'package:comandos_mobile/features/shell/tabs_controller.dart';
import 'package:comandos_mobile/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

// Synthetic data only. «F · Anillo del color + cuánto lleva»: a working session's
// mark is the spinning ring in its project's color and, 4 px after it, how long it
// has been working, in the same color; one group that never shrinks or wraps.

const Color _mono = Color(0xFF8D3835);
const Color _tint = Color(0xFF39752E);

const ProjectLook _relotto = ProjectLook(project: 'Relotto', letters: 'RE', mono: _mono, tint: _tint);
const ProjectLook _plain = ProjectLook(project: 'Pagos', letters: 'PA', mono: _mono);

final Finder _ring = find.byKey(const ValueKey<String>('work-ring'));
final Finder _time = find.byKey(const ValueKey<String>('work-time'));

Widget _host(Widget child, {bool still = false}) => MaterialApp(
      theme: buildTheme(),
      home: Builder(
        builder: (BuildContext context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: still),
          child: Scaffold(body: Center(child: child)),
        ),
      ),
    );

void _icons(Map<String, ProjectLook> looks) {
  final ProjectIcons icons = ProjectIcons(() => null)..seed(tint: false, looks: looks);
  sl.register<ProjectIcons>(icons);
  addTearDown(() {
    sl.unregister<ProjectIcons>();
    icons.dispose();
  });
}

TabChip _chip({FeedMark mark = FeedMark.working, String? workFor, bool on = false, String? detail}) => TabChip(
      tab: const TabEntry(session: 's', label: 'Tienda'),
      mark: mark,
      on: on,
      detail: detail,
      agent: 'claude',
      workFor: workFor,
      onTap: () {},
      onClose: () {},
      onLongPress: () {},
    );

SessionSummary _session({SessionState state = SessionState.work, double? since, List<PaneSummary> panes = const []}) =>
    SessionSummary(
      session: 's',
      label: 'Tienda',
      state: state,
      unread: false,
      ts: 100,
      pane: '%1',
      agent: 'claude',
      model: 'opus-5',
      workSince: since,
      paneList: panes,
    );

void main() {
  setUp(() {
    savedPanes.clear();
    sl.unregister<ProjectIcons>();
  });

  group('data', () {
    test('workSince parses on the session and on each pane; null when not working', () {
      final SessionFeed feed = SessionFeed.tryParse(<String, Object?>{
        'now': 2000.0,
        'sessions': <Object?>[
          <String, Object?>{
            'session': 'a', 'state': 'work', 'ts': 1990.0, 'workSince': 1500.5,
            'paneList': <Object?>[
              <String, Object?>{'pane': '%1', 'state': 'work', 'ts': 1990.0, 'workSince': 1600},
              <String, Object?>{'pane': '%2', 'state': 'idle', 'ts': 1200.0, 'workSince': null},
            ],
          },
          <String, Object?>{'session': 'b', 'state': 'idle', 'ts': 1000.0, 'workSince': null},
          // An older server: no field at all.
          <String, Object?>{'session': 'c', 'state': 'work', 'ts': 1000.0, 'workSince': 'x'},
        ],
      })!;
      final SessionSummary a = feed.sessions[0];
      expect(a.workSince, 1500.5);
      expect(a.paneList[0].workSince, 1600.0);
      expect(a.paneList[1].workSince, isNull);
      expect(feed.sessions[1].workSince, isNull);
      expect(feed.sessions[2].workSince, isNull);
    });

    test('elapsed: <1 min, N min up to 59, then N h MM', () {
      expect(feedWorkFor(1000, 1000), '<1 min');
      expect(feedWorkFor(1000, 941), '<1 min');
      expect(feedWorkFor(1000, 1100), '<1 min', reason: 'a start ahead of the clock is «just now»');
      expect(feedWorkFor(1000, 1000 - 7 * 60 - 30), '7 min');
      expect(feedWorkFor(1000, 1000 - 59 * 60 - 59), '59 min');
      expect(feedWorkFor(10000, 10000 - 65 * 60), '1 h 05');
      expect(feedWorkFor(10000, 10000 - 150 * 60 - 20), '2 h 30');
    });

    test('a split counts from the pane it shows, else from the session', () {
      final SessionSummary e = _session(since: 1000, panes: const <PaneSummary>[
        PaneSummary(pane: '%1', state: SessionState.idle, ts: 0),
        PaneSummary(pane: '%2', state: SessionState.work, ts: 0, workSince: 1720),
      ]);
      expect(splitWorkFor(e, '%2', 1900), '3 min');
      // The pane shown is idle: the session's own count.
      expect(splitWorkFor(e, '%1', 1900), '15 min');
      expect(splitWorkFor(_session(since: 1000), null, 1900), '15 min');
      expect(splitWorkFor(_session(state: SessionState.idle), null, 1900), isNull);
      expect(splitWorkFor(_session(), null, 1900), isNull, reason: 'the server did not say since when');
    });
  });

  group('tab chip', () {
    testWidgets('working: the ring and the time in the project color, mono 10.5 with tabular figures',
        (WidgetTester tester) async {
      _icons(<String, ProjectLook>{'s': _relotto});
      await tester.pumpWidget(_host(_chip(workFor: '12 min')));
      expect(tester.widget<WorkRing>(_ring).color, _tint);
      expect(tester.widget<WorkRing>(_ring).size, 9);
      final Text t = tester.widget<Text>(_time);
      expect(t.data, '12 min');
      expect(t.style!.color, _tint);
      expect(t.style!.fontSize, 10.5);
      expect(t.style!.fontFamily, Orbita.mono);
      expect(t.style!.fontFeatures, contains(const FontFeature.tabularFigures()));
      expect(t.maxLines, 1);
      expect(t.softWrap, isFalse);
      // Ring, then 4 px, then the time.
      expect(tester.getRect(_time).left - tester.getRect(_ring).right, 4);
      // The time sits right after the ring and the ring keeps spinning.
      expect(tester.binding.hasScheduledFrame, isTrue);
    });

    testWidgets('the color is the tint, else mono, else the brand', (WidgetTester tester) async {
      _icons(<String, ProjectLook>{'s': _plain});
      await tester.pumpWidget(_host(_chip(workFor: '<1 min')));
      expect(tester.widget<WorkRing>(_ring).color, _mono);
      expect(tester.widget<Text>(_time).style!.color, _mono);
      sl.unregister<ProjectIcons>();
      await tester.pumpWidget(_host(_chip(workFor: '<1 min')));
      expect(tester.widget<WorkRing>(_ring).color, Orbita.brand);
    });

    testWidgets('the time has a stable width: the chip does not jitter as minutes change',
        (WidgetTester tester) async {
      _icons(<String, ProjectLook>{'s': _relotto});
      final Map<String, double> widths = <String, double>{};
      for (final String t in <String>['<1 min', '7 min', '59 min', '1 h 05']) {
        await tester.pumpWidget(_host(_chip(workFor: t)));
        widths[t] = tester.getSize(find.byType(TabChip)).width;
      }
      expect(widths.values.toSet(), hasLength(1), reason: '$widths');
    });

    testWidgets('a narrow chip: the model gives way, the name stays, the time never wraps',
        (WidgetTester tester) async {
      _icons(<String, ProjectLook>{'s': _relotto});
      const String detail = '2 · Claude · opus-5.5-con-un-nombre-muy-largo';
      await tester.pumpWidget(_host(SizedBox(
        width: 260,
        child: _chip(on: true, detail: detail, workFor: '1 h 05'),
      )));
      expect(tester.takeException(), isNull, reason: 'no overflow');
      final Rect chip = tester.getRect(find.byType(TabChip));
      final Rect time = tester.getRect(_time);
      final Rect ring = tester.getRect(_ring);
      expect(chip.width, 260);
      // One line of 10.5 px text, inside the chip, 4 px after the ring.
      expect(time.height, lessThan(10.5 * 2));
      expect(time.right, lessThanOrEqualTo(chip.right));
      expect(time.left - ring.right, 4);
      expect(tester.renderObject<RenderParagraph>(_time).didExceedMaxLines, isFalse);
      // The model ellipsizes, 6 px or more before the ring; the name is whole.
      expect(tester.renderObject<RenderParagraph>(find.text(detail)).didExceedMaxLines, isTrue);
      expect(tester.getRect(find.text(detail)).right, lessThanOrEqualTo(ring.left - 6));
      expect(tester.renderObject<RenderParagraph>(find.text('Tienda')).didExceedMaxLines, isFalse);
    });

    testWidgets('an idle chip shows neither ring nor time', (WidgetTester tester) async {
      _icons(<String, ProjectLook>{'s': _relotto});
      for (final FeedMark m in <FeedMark>[FeedMark.none, FeedMark.unread, FeedMark.waiting]) {
        await tester.pumpWidget(_host(_chip(mark: m, workFor: '12 min')));
        expect(_ring, findsNothing, reason: m.name);
        expect(_time, findsNothing, reason: m.name);
        expect(find.byType(WorkRing), findsNothing, reason: m.name);
      }
    });

    testWidgets('with animations off the ring stands still; the time still shows', (WidgetTester tester) async {
      _icons(<String, ProjectLook>{'s': _relotto});
      await tester.pumpWidget(_host(_chip(workFor: '7 min'), still: true));
      await tester.pump();
      expect(_ring, findsOneWidget);
      expect(find.text('7 min'), findsOneWidget);
      expect(tester.binding.hasScheduledFrame, isFalse, reason: 'no ticker at all');
    });

    testWidgets('the strip counts each chip from its own split against the feed clock', (WidgetTester tester) async {
      _icons(<String, ProjectLook>{'busy': _relotto, 'idle': _relotto});
      final SessionFeed feed = SessionFeed.tryParse(<String, Object?>{
        'now': 10000.0,
        'sessions': <Object?>[
          <String, Object?>{
            'session': 'busy', 'label': 'Busy', 'state': 'work', 'ts': 9990.0, 'pane': '%1',
            'workSince': 10000.0 - 65 * 60,
            'paneList': <Object?>[
              <String, Object?>{'pane': '%1', 'state': 'work', 'ts': 9990.0, 'workSince': 10000.0 - 65 * 60},
              <String, Object?>{'pane': '%2', 'state': 'work', 'ts': 9990.0, 'workSince': 10000.0 - 7 * 60},
            ],
          },
          <String, Object?>{'session': 'idle', 'label': 'Idle', 'state': 'idle', 'ts': 9000.0},
        ],
      })!;
      Widget strip() => _host(TabChips(
            tabs: const <TabEntry>[TabEntry(session: 'busy', label: 'Busy'), TabEntry(session: 'idle', label: 'Idle')],
            feed: feed,
            active: 'idle',
            onTap: (_) {},
            onClose: (_) {},
            onLongPress: (_) {},
          ));
      await tester.pumpWidget(strip());
      expect(find.text('1 h 05'), findsOneWidget);
      expect(_time, findsOneWidget, reason: 'only the working chip');
      savePane('busy', '%2');
      await tester.pumpWidget(strip());
      expect(find.text('7 min'), findsOneWidget);
    });
  });

  group('row', () {
    testWidgets('working: the elapsed time takes the place of the time-ago, after the project ring',
        (WidgetTester tester) async {
      _icons(<String, ProjectLook>{'s': _relotto});
      final SessionSummary e = _session(since: 1000);
      await tester.pumpWidget(_host(SizedBox(
        width: 360,
        child: FeedRow(entry: e, ago: 'ahora', workFor: splitWorkFor(e, e.pane, 1000 + 12 * 60), onTap: () {}),
      )));
      expect(find.text('12 min'), findsOneWidget);
      expect(find.text('ahora'), findsNothing);
      expect(tester.widget<WorkRing>(_ring).color, _tint);
      expect(tester.widget<Text>(_time).style!.color, _tint);
      expect(tester.getRect(_time).left - tester.getRect(_ring).right, 4);
      expect(tester.getRect(_time).right, lessThanOrEqualTo(tester.getRect(find.byType(FeedRow)).right));
      expect(tester.takeException(), isNull);
    });

    testWidgets('an idle row keeps its time-ago, with neither ring nor time', (WidgetTester tester) async {
      _icons(<String, ProjectLook>{'s': _relotto});
      await tester.pumpWidget(_host(SizedBox(
        width: 360,
        child: FeedRow(entry: _session(state: SessionState.idle), ago: '5 min', onTap: () {}),
      )));
      expect(find.text('5 min'), findsOneWidget);
      expect(_ring, findsNothing);
      expect(_time, findsNothing);
    });

    testWidgets('working without a start from the server: the time-ago and the project ring',
        (WidgetTester tester) async {
      _icons(<String, ProjectLook>{'s': _relotto});
      await tester.pumpWidget(_host(SizedBox(
        width: 360,
        child: FeedRow(entry: _session(), ago: 'ahora', onTap: () {}),
      )));
      expect(find.text('ahora'), findsOneWidget);
      expect(_time, findsNothing);
      expect(tester.widget<WorkRing>(_ring).color, _tint);
    });
  });
}
