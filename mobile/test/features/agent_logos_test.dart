import 'dart:convert';
import 'dart:typed_data';

import 'package:comandos_mobile/core/api/api_client.dart';
import 'package:comandos_mobile/core/config/paired_server.dart';
import 'package:comandos_mobile/core/locator.dart';
import 'package:comandos_mobile/core/models/session_feed.dart';
import 'package:comandos_mobile/features/chat/dock.dart';
import 'package:comandos_mobile/features/chat/pane_rows.dart';
import 'package:comandos_mobile/features/projects/project_badge.dart';
import 'package:comandos_mobile/features/projects/project_icons.dart';
import 'package:comandos_mobile/features/sessions/feed_row.dart';
import 'package:comandos_mobile/features/sessions/sections.dart';
import 'package:comandos_mobile/features/shell/nav_bar.dart';
import 'package:comandos_mobile/features/shell/tabs_controller.dart';
import 'package:comandos_mobile/features/usage/usage_logos.dart';
import 'package:comandos_mobile/ui/stepped_ticker.dart';
import 'package:comandos_mobile/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

// Synthetic data only. Design «A · Protagonista»: the project's icon leads tabs
// and rows; the tool's logo is a discreet greyscale mark. «En sombra»: the icon
// (and the tint) shows its full color only on the open tab/row or a working
// session; otherwise its colors in shade. «Halo que respira»: a working session's icon
// stays still while a halo of its project's color breathes around it, in the
// steps of the one shared clock (no frame ticker), never fully off.

/// The six tools with a logo.
const List<String> _agents = <String>['claude', 'codex', 'opencode', 'omp', 'agy', 'grok'];

/// A 1×1 PNG.
const String _png =
    'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';
final String _svg =
    'data:image/svg+xml;base64,${base64Encode(utf8.encode('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 4 4"><rect width="4" height="4" fill="#39752e"/></svg>'))}';

const Color _mono = Color(0xFF8D3835);
const Color _tint = Color(0xFF39752E);

/// Relotto with an icon file, and Pagos without one.
const ProjectLook _relotto = ProjectLook(key: 'k1', project: 'Relotto', letters: 'RE', mono: _mono, tint: _tint);
const ProjectLook _pagos = ProjectLook(project: 'Pagos', letters: 'PA', mono: _mono, tint: _mono);

Finder _logo(String agent) => find.byWidgetPredicate((Widget w) => w is UsageLogo && w.provider == agent);

final Finder _anyLogo = find.byType(UsageLogo);

Widget _host(Widget child) => MaterialApp(theme: buildTheme(), home: Scaffold(body: Center(child: child)));

SessionSummary _session(String s, String agent,
        {String pane = '%1', List<PaneSummary> panes = const <PaneSummary>[], SessionState state = SessionState.idle}) =>
    SessionSummary(
      session: s,
      label: 'Sesión $s',
      state: state,
      unread: false,
      ts: 0,
      pane: pane,
      agent: agent,
      model: 'm-1',
      paneList: panes,
    );

PaneSummary _pane(String pane, String agent) =>
    PaneSummary(pane: pane, state: SessionState.idle, ts: 0, agent: agent, model: 'm-1');

/// Registers seeded project icons, as a poll would have left them.
ProjectIcons _icons({bool tint = false, Map<String, ProjectLook> looks = const <String, ProjectLook>{}}) {
  final ProjectIcons icons = ProjectIcons(() => null)
    ..seed(tint: tint, looks: looks, images: <String, ProjectImage>{'k1': ProjectImage.fromDataUrl(_png)!});
  sl.register<ProjectIcons>(icons);
  addTearDown(() {
    sl.unregister<ProjectIcons>();
    icons.dispose();
  });
  return icons;
}

TabChip _chip(
        {String session = 's', String agent = 'claude', bool on = false, String? detail, FeedMark mark = FeedMark.none}) =>
    TabChip(
      tab: TabEntry(session: session, label: 'Tienda'),
      mark: mark,
      on: on,
      detail: detail,
      agent: agent,
      onTap: () {},
      onClose: () {},
      onLongPress: () {},
    );

/// The discreet mark: greyscale and 55 % opacity in one filter, at [size].
void _expectQuiet(WidgetTester tester, Finder logo, double size) {
  expect(find.ancestor(of: logo, matching: find.byType(QuietLogo)), findsOneWidget);
  final ColorFiltered f = tester.widget(find.ancestor(of: logo, matching: find.byType(ColorFiltered)).first);
  expect(f.colorFilter, quietLogoFilter);
  expect(tester.getSize(logo).width, size);
}

/// The project icon's filter inside [scope]: calm, lit or on the way.
ColorFilter _iconFilter(WidgetTester tester, [Finder? scope]) {
  final Finder f = find.byKey(const ValueKey<String>('proj-calm'));
  return tester.widget<ColorFiltered>(scope == null ? f : find.descendant(of: scope, matching: f)).colorFilter;
}

final Finder _haloBox = find.byKey(const ValueKey<String>('proj-halo'));

/// The project icon's halo inside [scope]: null when there is none.
BoxShadow? _halo(WidgetTester tester, [Finder? scope]) {
  final DecoratedBox box = tester.widget(scope == null ? _haloBox : find.descendant(of: scope, matching: _haloBox));
  final List<BoxShadow>? shadows = (box.decoration as BoxDecoration).boxShadow;
  if (shadows == null) return null;
  expect(shadows, hasLength(1));
  return shadows.single;
}

/// How far the halo is to its peak: 0 (none) to 1 (55 %, blur 10, spread 2).
double _haloLevel(WidgetTester tester, [Finder? scope]) {
  final BoxShadow? h = _halo(tester, scope);
  if (h == null) return 0;
  final double level = h.color.a / projectHaloAlpha;
  expect(h.blurRadius, closeTo(projectHaloBlur * level, 1e-6));
  expect(h.spreadRadius, closeTo(projectHaloSpread * level, 1e-6));
  expect(h.offset, Offset.zero);
  return level;
}

/// The icon never moves or grows: no Transform in the badge, same rect, same
/// full color.
void _expectStill(WidgetTester tester, Rect rect, [Finder? scope]) {
  final Finder badge = scope == null ? find.byType(ProjectBadge) : find.descendant(of: scope, matching: find.byType(ProjectBadge));
  expect(find.descendant(of: badge, matching: find.byType(Transform)), findsNothing);
  final Finder icon = find.descendant(of: badge, matching: find.byKey(const ValueKey<String>('proj-calm')));
  expect(tester.getRect(icon), rect);
  expect(tester.widget<ColorFiltered>(icon).colorFilter, litProjectFilter);
}

/// The stepped breath (`SteppedPulseClock.haloBreath`): six levels from the
/// floor up to the peak and back down. Never 0 while the session works.
const List<double> _wave = <double>[.12, .38, .70, 1, .70, .38];
const double _haloFloor = .12;

/// One step of the shared clock, and how long the halo holds a level: two steps.
Duration get _step => SteppedPulseClock.instance.stepInterval;
Duration get _hold => _step * 2;

/// One whole breath: every level of [_wave] once.
Duration get _breathTime => _hold * _wave.length;

/// [_breath] takes this many samples of each level.
const int _samplesPerHold = 8;

/// The halo levels of one full breath and a level more, [_samplesPerHold]
/// samples a level; the icon stays still all along.
Future<List<double>> _breath(WidgetTester tester, [Finder? scope]) async {
  final Finder badge = scope == null ? find.byType(ProjectBadge) : find.descendant(of: scope, matching: find.byType(ProjectBadge));
  final Rect rect = tester.getRect(badge);
  final Duration sample = _hold ~/ _samplesPerHold;
  final List<double> out = <double>[_haloLevel(tester, scope)];
  for (Duration t = Duration.zero; t < _breathTime + _hold; t += sample) {
    await tester.pump(sample);
    out.add(_haloLevel(tester, scope));
    expect(tester.getRect(badge), rect, reason: 'the layout never changes');
  }
  return out;
}

/// A breath, as [_breath] sampled it: only the levels of [_wave] (stepped,
/// nothing in between), in their order, each held two steps of the clock; up to
/// the peak and never under the floor.
void _expectBreathes(List<double> levels) {
  int? at(double v) {
    for (int i = 0; i < _wave.length; i++) {
      if ((v - _wave[i]).abs() < 1e-6) return i;
    }
    return null;
  }

  expect(levels.every((double v) => at(v) != null), isTrue, reason: 'a level outside the wave: $levels');
  expect(levels.reduce((double a, double b) => a > b ? a : b), closeTo(1, 1e-6));
  expect(levels.reduce((double a, double b) => a < b ? a : b), closeTo(_haloFloor, 1e-6), reason: 'never off');
  // Runs of one same level.
  final List<double> runs = <double>[];
  final List<int> lengths = <int>[];
  for (final double v in levels) {
    if (runs.isNotEmpty && (runs.last - v).abs() < 1e-6) {
      lengths.last++;
    } else {
      runs.add(v);
      lengths.add(1);
    }
  }
  expect(runs.length, greaterThanOrEqualTo(_wave.length), reason: 'a whole breath: $runs');
  // The wave's order, from wherever the shared clock was.
  bool follows(int from) {
    for (int i = 0; i < runs.length; i++) {
      if ((runs[i] - _wave[(from + i) % _wave.length]).abs() >= 1e-6) return false;
    }
    return true;
  }

  expect(<int>[for (int i = 0; i < _wave.length; i++) i].any(follows), isTrue, reason: 'out of order: $runs');
  // Each level whole in the sample (not the first nor the last) held two steps.
  expect(lengths.sublist(1, lengths.length - 1).every((int n) => n == _samplesPerHold), isTrue,
      reason: 'levels $runs held $lengths samples');
}

Finder _chipOf(String label) => find.ancestor(of: find.text(label), matching: find.byType(TabChip));

BoxDecoration _chipFace(WidgetTester tester) => tester
    .widget<Container>(find.descendant(of: find.byType(TabChip), matching: find.byType(Container)).first)
    .decoration! as BoxDecoration;

BoxDecoration? _rowFace(WidgetTester tester) => tester
    .widget<Container>(find.descendant(of: find.byType(FeedRow), matching: find.byType(Container)).first)
    .decoration as BoxDecoration?;

void main() {
  setUp(() {
    savedPanes.clear();
    sl.unregister<ProjectIcons>();
  });

  group('tab chip', () {
    for (final String agent in _agents) {
      testWidgets('the $agent logo is a discreet 10 px greyscale mark after the name', (WidgetTester tester) async {
        await tester.pumpWidget(_host(_chip(agent: agent)));
        expect(_logo(agent), findsOneWidget);
        _expectQuiet(tester, _logo(agent), 10);
        final Rect logo = tester.getRect(_logo(agent));
        final Rect name = tester.getRect(find.text('Tienda'));
        expect(logo.left, greaterThanOrEqualTo(name.right), reason: 'the name comes first');
        expect(logo.center.dy, closeTo(name.center.dy, 1.5));
      });
    }

    testWidgets('on the active chip the mark sits right before the model text', (WidgetTester tester) async {
      await tester.pumpWidget(_host(_chip(agent: 'codex', on: true, detail: '2 · Codex · gpt-6')));
      _expectQuiet(tester, _logo('codex'), 10);
      final Rect logo = tester.getRect(_logo('codex'));
      final Rect model = tester.getRect(find.text('2 · Codex · gpt-6'));
      expect(logo.right, lessThanOrEqualTo(model.left));
      expect(model.left - logo.right, lessThan(8));
      expect(logo.center.dy, closeTo(model.center.dy, 1.5));
    });

    testWidgets('the project icon leads the name: 20 px, radius 6 (30 %)', (WidgetTester tester) async {
      _icons(looks: <String, ProjectLook>{'s': _relotto});
      await tester.pumpWidget(_host(_chip()));
      final Finder badge = find.byType(ProjectBadge);
      expect(badge, findsOneWidget);
      expect(tester.widget<ProjectBadge>(badge).size, 20);
      expect(find.descendant(of: badge, matching: find.byType(Image)), findsOneWidget);
      final ClipRRect clip = tester.widget(find.descendant(of: badge, matching: find.byType(ClipRRect)));
      expect(clip.borderRadius, BorderRadius.circular(6));
      final Rect icon = tester.getRect(badge);
      final Rect name = tester.getRect(find.text('Tienda'));
      expect(icon.size, const Size(20, 20));
      expect(icon.right, lessThanOrEqualTo(name.left), reason: 'the icon leads the name');
      expect(icon.center.dy, closeTo(name.center.dy, 1.5));
      expect(tester.getRect(_logo('claude')).left, greaterThan(name.right), reason: 'the tool is only a mark');
    });

    testWidgets('without an icon: its two letters in white bold on its mono color', (WidgetTester tester) async {
      _icons(looks: <String, ProjectLook>{'s': _pagos});
      await tester.pumpWidget(_host(_chip()));
      final Finder badge = find.byType(ProjectBadge);
      expect(find.descendant(of: badge, matching: find.byType(Image)), findsNothing);
      final Finder letters = find.descendant(of: badge, matching: find.text('PA'));
      expect(letters, findsOneWidget);
      final Text t = tester.widget(letters);
      expect(t.style!.color, Colors.white);
      expect(t.style!.fontWeight, FontWeight.w700);
      final Container box = tester.widget(find.byKey(const ValueKey<String>('proj-letters')));
      final BoxDecoration d = box.decoration! as BoxDecoration;
      expect(d.color, _mono);
      expect(d.borderRadius, BorderRadius.circular(6));
      expect(tester.getSize(badge), const Size(20, 20));
    });

    testWidgets('before the desktop names a project: the initials, never blank', (WidgetTester tester) async {
      await tester.pumpWidget(_host(_chip()));
      expect(find.descendant(of: find.byType(ProjectBadge), matching: find.text('TI')), findsOneWidget);
    });

    testWidgets('a plain terminal has a project icon and no mark', (WidgetTester tester) async {
      _icons(looks: <String, ProjectLook>{'s': _relotto});
      await tester.pumpWidget(_host(_chip(agent: '', on: true, detail: 'Terminal')));
      expect(_anyLogo, findsNothing);
      expect(find.byType(ProjectBadge), findsOneWidget);
    });

    testWidgets('on a working chip the tint shows only when Ajustes turns it on', (WidgetTester tester) async {
      final ProjectIcons icons = _icons(looks: <String, ProjectLook>{'s': _relotto});
      await tester.pumpWidget(_host(_chip(mark: FeedMark.working)));
      BoxDecoration face() => tester
          .widget<Container>(find.descendant(of: find.byType(TabChip), matching: find.byType(Container)).first)
          .decoration! as BoxDecoration;
      expect(find.byKey(const ValueKey<String>('tab-tint')), findsNothing);
      expect(face().color, Colors.transparent);
      expect(_iconFilter(tester), litProjectFilter);

      icons.seed(tint: true, looks: <String, ProjectLook>{'s': _relotto});
      await tester.pump();
      expect(face().color, Color.alphaBlend(_tint.withValues(alpha: .13), Colors.transparent));
      final DecoratedBox ring = tester.widget(find.byKey(const ValueKey<String>('tab-tint')));
      expect(((ring.decoration as BoxDecoration).border! as Border).top.color, _tint.withValues(alpha: .30));
      // The ring is inside the chip's own border.
      final Rect chip = tester.getRect(find.descendant(of: find.byType(TabChip), matching: find.byType(Container)).first);
      expect(tester.getRect(find.byKey(const ValueKey<String>('tab-tint'))), chip.deflate(1));

      icons.seed(looks: <String, ProjectLook>{'s': _relotto});
      await tester.pump();
      expect(find.byKey(const ValueKey<String>('tab-tint')), findsNothing);
      expect(face().color, Colors.transparent);
    });

    testWidgets('the strip takes each tool from the feed, and the active one from the shell', (WidgetTester tester) async {
      final List<TabEntry> tabs = <TabEntry>[
        for (final String a in _agents) TabEntry(session: a, label: 'Tab $a'),
        const TabEntry(session: 'term', label: 'Tab term'),
      ];
      final SessionFeed feed = SessionFeed(now: 0, sessions: <SessionSummary>[
        for (final String a in _agents) _session(a, a),
        _session('term', ''),
        // A split: the phone last picked the Codex pane of «mix».
        _session('mix', 'claude', panes: <PaneSummary>[_pane('%1', 'claude'), _pane('%2', 'codex')]),
      ]);
      Widget strip({String? active, String? activeAgent, List<TabEntry>? only}) => MaterialApp(
            home: Scaffold(
              body: TabChips(
                tabs: only ?? tabs,
                feed: feed,
                active: active,
                activeAgent: activeAgent,
                onTap: (_) {},
                onClose: (_) {},
                onLongPress: (_) {},
              ),
            ),
          );
      await tester.pumpWidget(strip());
      for (final String a in _agents) {
        expect(
            find.descendant(
                of: find.ancestor(of: find.text('Tab $a'), matching: find.byType(TabChip)), matching: _logo(a)),
            findsOneWidget,
            reason: a);
      }
      expect(find.descendant(of: find.ancestor(of: find.text('Tab term'), matching: find.byType(TabChip)), matching: _anyLogo),
          findsNothing);
      expect(find.byType(ProjectBadge), findsNWidgets(tabs.length), reason: 'every chip leads with its project');

      savedPanes['mix'] = '%2';
      await tester.pumpWidget(strip(only: const <TabEntry>[TabEntry(session: 'mix', label: 'Mix')]));
      expect(_logo('codex'), findsOneWidget, reason: 'the pane the phone talks to');
      expect(_logo('claude'), findsNothing);

      await tester.pumpWidget(
          strip(only: const <TabEntry>[TabEntry(session: 'mix', label: 'Mix')], active: 'mix', activeAgent: 'omp'));
      expect(_logo('omp'), findsOneWidget, reason: 'the shell names the active split');
    });
  });

  group('«Sesiones» row', () {
    for (final String agent in _agents) {
      testWidgets('a $agent session shows its project icon and no tool logo', (WidgetTester tester) async {
        _icons(looks: <String, ProjectLook>{'s': _relotto});
        await tester.pumpWidget(_host(FeedRow(entry: _session('s', agent), ago: 'ahora', onTap: () {})));
        expect(_anyLogo, findsNothing);
        expect(find.byType(FeedAvatar), findsNothing);
        final Finder badge = find.byType(ProjectBadge);
        expect(tester.getSize(badge), const Size(32, 32));
        expect(find.descendant(of: badge, matching: find.byType(Image)), findsOneWidget);
        final ClipRRect clip = tester.widget(find.descendant(of: badge, matching: find.byType(ClipRRect)));
        expect(clip.borderRadius, BorderRadius.circular(10));
        expect(tester.getRect(badge).right, lessThan(tester.getRect(find.textContaining('Sesión s', findRichText: true)).left));
      });
    }

    testWidgets('without an icon: the letters on the mono color, 32 px', (WidgetTester tester) async {
      _icons(looks: <String, ProjectLook>{'s': _pagos});
      await tester.pumpWidget(_host(FeedRow(entry: _session('s', 'claude'), ago: 'ahora', onTap: () {})));
      final Container box = tester.widget(find.byKey(const ValueKey<String>('proj-letters')));
      expect((box.decoration! as BoxDecoration).color, _mono);
      expect(tester.getSize(find.byKey(const ValueKey<String>('proj-letters'))), const Size(32, 32));
      final Text t = tester.widget(find.text('PA'));
      expect(t.style!.color, Colors.white);
      expect(t.style!.fontWeight, FontWeight.w700);
    });

    testWidgets('before the desktop names a project: the old avatar, no logo', (WidgetTester tester) async {
      await tester.pumpWidget(_host(FeedRow(entry: _session('s', 'claude'), ago: 'ahora', onTap: () {})));
      expect(find.byType(FeedAvatar), findsOneWidget);
      expect(find.text('✻'), findsOneWidget, reason: 'the letter badge');
      expect(_anyLogo, findsNothing);
    });

    testWidgets('on a working row the tint fades from the left only when Ajustes turns it on',
        (WidgetTester tester) async {
      final ProjectIcons icons = _icons(looks: <String, ProjectLook>{'s': _relotto});
      await tester.pumpWidget(_host(
          FeedRow(entry: _session('s', 'claude', state: SessionState.work), ago: 'ahora', onTap: () {})));
      BoxDecoration? face() => tester
          .widget<Container>(find.descendant(of: find.byType(FeedRow), matching: find.byType(Container)).first)
          .decoration as BoxDecoration?;
      expect(face(), isNull);

      icons.seed(tint: true, looks: <String, ProjectLook>{'s': _relotto});
      await tester.pump();
      final LinearGradient g = face()!.gradient! as LinearGradient;
      expect(g.colors.first, Color.alphaBlend(_tint.withValues(alpha: .18), Colors.transparent));
      expect(g.colors.last.a, 0);
      expect(g.stops, <double>[0, .65]);
      expect(g.begin, Alignment.centerLeft);

      icons.seed(looks: <String, ProjectLook>{'s': _relotto});
      await tester.pump();
      expect(face(), isNull);
    });

    testWidgets('an open, tinted row keeps its highlight under the gradient', (WidgetTester tester) async {
      _icons(tint: true, looks: <String, ProjectLook>{'s': _relotto});
      await tester.pumpWidget(_host(FeedRow(entry: _session('s', 'claude'), ago: 'ahora', active: true, onTap: () {})));
      final BoxDecoration d = tester
          .widget<Container>(find.descendant(of: find.byType(FeedRow), matching: find.byType(Container)).first)
          .decoration! as BoxDecoration;
      expect((d.gradient! as LinearGradient).colors.last, Orbita.text.withValues(alpha: .05));
    });
  });

  group('«En sombra»', () {
    testWidgets('an inactive idle tab: the icon in shade, not grey', (WidgetTester tester) async {
      _icons(looks: <String, ProjectLook>{'s': _relotto});
      await tester.pumpWidget(_host(_chip()));
      expect(_iconFilter(tester), calmProjectFilter);
      expect(find.descendant(of: find.byKey(const ValueKey<String>('proj-calm')), matching: find.byType(Image)),
          findsOneWidget);
      // At rest: no halo, nothing ticking.
      expect(_halo(tester), isNull);
      expect(tester.hasRunningAnimations, isFalse);
    });

    testWidgets('an inactive idle tab without an icon: the letters in shade too', (WidgetTester tester) async {
      _icons(looks: <String, ProjectLook>{'s': _pagos});
      await tester.pumpWidget(_host(_chip()));
      expect(_iconFilter(tester), calmProjectFilter);
      expect(
          find.descendant(
              of: find.byKey(const ValueKey<String>('proj-calm')),
              matching: find.byKey(const ValueKey<String>('proj-letters'))),
          findsOneWidget);
      // The mono square keeps its color under the filter.
      final Container box = tester.widget(find.byKey(const ValueKey<String>('proj-letters')));
      expect((box.decoration! as BoxDecoration).color, _mono);
    });

    testWidgets('an inactive idle row: the icon in shade, not grey', (WidgetTester tester) async {
      _icons(looks: <String, ProjectLook>{'s': _relotto});
      await tester.pumpWidget(_host(FeedRow(entry: _session('s', 'claude'), ago: 'ahora', onTap: () {})));
      expect(_iconFilter(tester), calmProjectFilter);
      expect(_halo(tester), isNull);
      expect(tester.hasRunningAnimations, isFalse);
    });

    testWidgets('the active tab and the open row: full color', (WidgetTester tester) async {
      _icons(looks: <String, ProjectLook>{'s': _relotto});
      await tester.pumpWidget(_host(_chip(on: true)));
      expect(_iconFilter(tester), litProjectFilter);
      await tester.pumpWidget(_host(FeedRow(entry: _session('s', 'claude'), ago: 'ahora', active: true, onTap: () {})));
      expect(_iconFilter(tester), litProjectFilter);
    });

    testWidgets('a session waiting or unread stays calm; only work lights it', (WidgetTester tester) async {
      _icons(looks: <String, ProjectLook>{'s': _relotto});
      for (final FeedMark m in <FeedMark>[FeedMark.waiting, FeedMark.unread, FeedMark.none]) {
        await tester.pumpWidget(_host(_chip(mark: m)));
        expect(_iconFilter(tester), calmProjectFilter, reason: m.name);
      }
      await tester.pumpWidget(_host(_chip(mark: FeedMark.working)));
      // The fade's ticker starts on the next frame; then it runs its 150 ms.
      await tester.pump();
      await tester.pump(projectLitDuration);
      expect(_iconFilter(tester), litProjectFilter);
    });

    testWidgets('a working session with the flag on: color and tint on its tab', (WidgetTester tester) async {
      _icons(tint: true, looks: <String, ProjectLook>{'s': _relotto});
      await tester.pumpWidget(_host(_chip(mark: FeedMark.working)));
      expect(_iconFilter(tester), litProjectFilter);
      expect(_chipFace(tester).color, Color.alphaBlend(_tint.withValues(alpha: .13), Colors.transparent));
      expect(find.byKey(const ValueKey<String>('tab-tint')), findsOneWidget);
    });

    testWidgets('a working session with the flag on: color and tint on its row', (WidgetTester tester) async {
      _icons(tint: true, looks: <String, ProjectLook>{'s': _relotto});
      await tester.pumpWidget(_host(
          FeedRow(entry: _session('s', 'claude', state: SessionState.work), ago: 'ahora', onTap: () {})));
      expect(_iconFilter(tester), litProjectFilter);
      final LinearGradient g = _rowFace(tester)!.gradient! as LinearGradient;
      expect(g.colors.first, Color.alphaBlend(_tint.withValues(alpha: .18), Colors.transparent));
    });

    testWidgets('the active tab with the flag on: color and tint', (WidgetTester tester) async {
      _icons(tint: true, looks: <String, ProjectLook>{'s': _relotto});
      await tester.pumpWidget(_host(_chip(on: true)));
      expect(_iconFilter(tester), litProjectFilter);
      expect(find.byKey(const ValueKey<String>('tab-tint')), findsOneWidget);
    });

    testWidgets('an idle inactive tab and row stay neutral even with the flag on', (WidgetTester tester) async {
      _icons(tint: true, looks: <String, ProjectLook>{'s': _relotto});
      await tester.pumpWidget(_host(_chip()));
      expect(_iconFilter(tester), calmProjectFilter);
      expect(find.byKey(const ValueKey<String>('tab-tint')), findsNothing);
      expect(_chipFace(tester).color, Colors.transparent);

      await tester.pumpWidget(_host(FeedRow(entry: _session('s', 'claude'), ago: 'ahora', onTap: () {})));
      expect(_iconFilter(tester), calmProjectFilter);
      expect(_rowFace(tester), isNull);
    });

    testWidgets('lighting up fades in ~150 ms', (WidgetTester tester) async {
      _icons(looks: <String, ProjectLook>{'s': _relotto});
      await tester.pumpWidget(_host(_chip()));
      expect(_iconFilter(tester), calmProjectFilter);
      await tester.pumpWidget(_host(_chip(on: true)));
      await tester.pump(const Duration(milliseconds: 60));
      final ColorFilter mid = _iconFilter(tester);
      expect(mid, isNot(calmProjectFilter));
      expect(mid, isNot(litProjectFilter));
      await tester.pump(projectLitDuration);
      expect(_iconFilter(tester), litProjectFilter);
      expect(projectLitDuration, const Duration(milliseconds: 150));

      await tester.pumpWidget(_host(_chip()));
      await tester.pumpAndSettle();
      expect(_iconFilter(tester), calmProjectFilter);
    });

    testWidgets('the strip: the active tab and the working one in color, the rest calm', (WidgetTester tester) async {
      _icons(tint: true, looks: <String, ProjectLook>{
        'open': _relotto,
        'busy': _relotto,
        'idle': _relotto,
        'asks': _pagos,
      });
      final SessionFeed feed = SessionFeed(now: 0, sessions: <SessionSummary>[
        _session('open', 'claude'),
        _session('busy', 'codex', state: SessionState.work),
        _session('idle', 'claude'),
        _session('asks', 'claude', state: SessionState.ask),
      ]);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: TabChips(
            tabs: const <TabEntry>[
              TabEntry(session: 'open', label: 'Open'),
              TabEntry(session: 'busy', label: 'Busy'),
              TabEntry(session: 'idle', label: 'Idle'),
              TabEntry(session: 'asks', label: 'Asks'),
            ],
            feed: feed,
            active: 'open',
            onTap: (_) {},
            onClose: (_) {},
            onLongPress: (_) {},
          ),
        ),
      ));
      expect(_iconFilter(tester, _chipOf('Open')), litProjectFilter);
      expect(_iconFilter(tester, _chipOf('Busy')), litProjectFilter);
      expect(_iconFilter(tester, _chipOf('Idle')), calmProjectFilter);
      expect(_iconFilter(tester, _chipOf('Asks')), calmProjectFilter);
      Finder tintOf(String l) => find.descendant(of: _chipOf(l), matching: find.byKey(const ValueKey<String>('tab-tint')));
      expect(tintOf('Open'), findsOneWidget);
      expect(tintOf('Busy'), findsOneWidget);
      expect(tintOf('Idle'), findsNothing);
      expect(tintOf('Asks'), findsNothing);
      // The tool mark stays as it was: grey at 55 %, whatever the icon does.
      _expectQuiet(tester, find.descendant(of: _chipOf('Busy'), matching: _logo('codex')), 10);
      _expectQuiet(tester, find.descendant(of: _chipOf('Idle'), matching: _logo('claude')), 10);
    });

    test('calm is CSS brightness(.62) saturate(.8) at full opacity; lit is the identity', () {
      // saturate(s), Filter Effects spec; then every color channel times .62.
      const double s = .8, b = .62;
      final List<double> saturate = <double>[
        .213 + .787 * s, .715 - .715 * s, .072 - .072 * s, //
        .213 - .213 * s, .715 + .285 * s, .072 - .072 * s, //
        .213 - .213 * s, .715 - .715 * s, .072 + .928 * s,
      ];
      expect(calmProjectFilter, ColorFilter.matrix(<double>[
        b * saturate[0], b * saturate[1], b * saturate[2], 0, 0, //
        b * saturate[3], b * saturate[4], b * saturate[5], 0, 0, //
        b * saturate[6], b * saturate[7], b * saturate[8], 0, 0, //
        0, 0, 0, 1, 0,
      ]));
      // Not grey: red stays mostly red (R' ≈ .52 R, G' ≈ .03 R).
      expect(b * saturate[0], closeTo(.5224, 1e-4));
      expect(b * saturate[3], closeTo(.0264, 1e-4));
      expect(projectFaceFilter(0), calmProjectFilter);
      expect(projectFaceFilter(1), litProjectFilter);
      expect(projectLit(open: false, mark: FeedMark.none), isFalse);
      expect(projectLit(open: false, mark: FeedMark.unread), isFalse);
      expect(projectLit(open: false, mark: FeedMark.waiting), isFalse);
      expect(projectLit(open: false, mark: FeedMark.working), isTrue);
      expect(projectLit(open: true, mark: FeedMark.none), isTrue);
      // The halo: CSS `box-shadow: 0 0 10px 2px <color 55 %>` at its peak,
      // nothing at the ends, a 2.4 s breath.
      expect(projectHalo(_tint, 0), isNull);
      expect(projectHalo(_tint, 1), <BoxShadow>[
        BoxShadow(color: _tint.withValues(alpha: .55), blurRadius: 10, spreadRadius: 2),
      ]);
      expect(projectHalo(_tint, .5), <BoxShadow>[
        BoxShadow(color: _tint.withValues(alpha: .275), blurRadius: 5, spreadRadius: 1),
      ]);
      expect(projectHaloPeriod, const Duration(milliseconds: 2400));
    });
  });

  group('«Halo que respira»', () {
    // The clock is one for the whole app and keeps its count: every test from step 0.
    setUp(SteppedPulseClock.instance.resetForTest);
    tearDown(SteppedPulseClock.instance.resetForTest);

    testWidgets('the open idle tab: full color, still, no halo', (WidgetTester tester) async {
      _icons(looks: <String, ProjectLook>{'s': _relotto});
      await tester.pumpWidget(_host(_chip(on: true)));
      await tester.pump(projectLitDuration);
      expect(_iconFilter(tester), litProjectFilter);
      expect(tester.hasRunningAnimations, isFalse);
      final List<double> levels = await _breath(tester);
      expect(levels.every((double v) => v == 0), isTrue, reason: '$levels');
      expect(_halo(tester), isNull);
    });

    testWidgets('the open idle row: full color, still, no halo', (WidgetTester tester) async {
      _icons(looks: <String, ProjectLook>{'s': _relotto});
      await tester.pumpWidget(_host(FeedRow(entry: _session('s', 'claude'), ago: 'ahora', active: true, onTap: () {})));
      await tester.pump(projectLitDuration);
      expect(tester.hasRunningAnimations, isFalse);
      expect(_halo(tester), isNull);
    });

    testWidgets('a working session\'s tab: the icon still, its halo breathes in the tint, in steps and never off',
        (WidgetTester tester) async {
      _icons(looks: <String, ProjectLook>{'s': _relotto});
      await tester.pumpWidget(_host(_chip(mark: FeedMark.working)));
      // The breath is the shared clock's, not a frame ticker of this icon.
      expect(SteppedPulseClock.instance.isTicking, isTrue);
      final Rect rect = tester.getRect(find.byKey(const ValueKey<String>('proj-calm')));
      expect(rect.size, const Size(20, 20));
      // At the start: already there, at the floor (12 % of the peak), in the tint.
      final BoxShadow floor = _halo(tester)!;
      expect(floor.color, _tint.withValues(alpha: .55 * _haloFloor));
      expect(floor.blurRadius, closeTo(10 * _haloFloor, 1e-9));
      expect(floor.spreadRadius, closeTo(2 * _haloFloor, 1e-9));
      expect(floor.offset, Offset.zero);
      // Stepped: it holds the level until the clock's second step, then jumps.
      await tester.pump(_step + _step ~/ 2);
      expect(_haloLevel(tester), closeTo(_haloFloor, 1e-9), reason: 'one step in: the same level');
      await tester.pump(_step);
      expect(_haloLevel(tester), closeTo(.38, 1e-9), reason: 'two steps in: the next level, nothing in between');
      // Half a breath (here well inside the level): the peak, `0 0 10px 2px` in the tint at 55 %.
      await tester.pump(_breathTime ~/ 2 - _hold);
      final BoxShadow peak = _halo(tester)!;
      expect(peak.color, _tint.withValues(alpha: .55));
      expect(peak.blurRadius, closeTo(10, 1e-9));
      expect(peak.spreadRadius, closeTo(2, 1e-9));
      expect(peak.offset, Offset.zero);
      _expectStill(tester, rect);
      // A full breath: back at the floor, not at nothing.
      await tester.pump(_breathTime ~/ 2);
      expect(_haloLevel(tester), closeTo(_haloFloor, 1e-9));
      expect(_halo(tester), isNotNull);
      _expectStill(tester, rect);
      _expectBreathes(await _breath(tester));
      _expectStill(tester, rect);
    });

    testWidgets('the halo breathes on the one shared clock: no frame ticker of its own, and none left when the work ends',
        (WidgetTester tester) async {
      Widget badge({required bool working}) =>
          _host(ProjectBadge(size: 20, look: _relotto, lit: true, working: working));
      // Not at work: no halo, and nobody asks the clock for anything.
      await tester.pumpWidget(badge(working: false));
      expect(_halo(tester), isNull);
      expect(SteppedPulseClock.instance.isTicking, isFalse);
      expect(tester.hasRunningAnimations, isFalse);

      // At work: the clock steps (some 4,5 times a second) and no ticker runs per frame.
      await tester.pumpWidget(badge(working: true));
      expect(SteppedPulseClock.instance.isTicking, isTrue);
      expect(tester.hasRunningAnimations, isFalse, reason: 'no 60 fps ticker behind the halo');
      final int from = SteppedPulseClock.instance.tick;
      _expectBreathes(await _breath(tester));
      expect(tester.hasRunningAnimations, isFalse);
      // A whole breath and a level more went by: two steps of the clock a level.
      expect(SteppedPulseClock.instance.tick - from, (_wave.length + 1) * 2);

      // The work ends: no halo, and the clock stops with its last listener.
      await tester.pumpWidget(badge(working: false));
      expect(_halo(tester), isNull);
      expect(SteppedPulseClock.instance.isTicking, isFalse);
      expect((await _breath(tester)).every((double v) => v == 0), isTrue);
    });

    testWidgets('the halo paints behind the icon and nothing in the chip clips it', (WidgetTester tester) async {
      _icons(looks: <String, ProjectLook>{'s': _relotto});
      await tester.pumpWidget(_host(_chip(mark: FeedMark.working)));
      // Behind: the halo box wraps the icon (its shadow paints before its child).
      expect(find.descendant(of: _haloBox, matching: find.byKey(const ValueKey<String>('proj-calm'))), findsOneWidget);
      expect(tester.widget<DecoratedBox>(_haloBox).position, DecorationPosition.background);
      // No clip between the chip and the halo.
      final Finder clips = find.ancestor(
          of: _haloBox,
          matching: find.byWidgetPredicate((Widget w) => w is ClipRect || w is ClipRRect || w is ClipPath || w is ClipOval));
      expect(find.descendant(of: find.byType(TabChip), matching: clips), findsNothing);
      // And the chip has room for it: the peak reaches blur + spread past the icon.
      final Rect chip = tester.getRect(find.byType(TabChip));
      final Rect icon = tester.getRect(_haloBox);
      expect(icon.top - chip.top, greaterThanOrEqualTo(projectHaloBlur + projectHaloSpread));
      expect(chip.bottom - icon.bottom, greaterThanOrEqualTo(projectHaloBlur + projectHaloSpread));
    });

    testWidgets('a working session\'s row: its halo breathes, in mono without a tint', (WidgetTester tester) async {
      const ProjectLook plain = ProjectLook(project: 'Plano', letters: 'PL', mono: _mono);
      _icons(looks: <String, ProjectLook>{'s': plain});
      await tester.pumpWidget(_host(
          FeedRow(entry: _session('s', 'claude', state: SessionState.work), ago: 'ahora', onTap: () {})));
      expect(SteppedPulseClock.instance.isTicking, isTrue);
      // The letters square has its halo too.
      expect(find.descendant(of: _haloBox, matching: find.byKey(const ValueKey<String>('proj-letters'))),
          findsOneWidget);
      final Rect rect = tester.getRect(find.byKey(const ValueKey<String>('proj-calm')));
      expect(rect.size, const Size(32, 32));
      // From the first frame, at the floor, in the mono.
      expect(_halo(tester)!.color, _mono.withValues(alpha: .55 * _haloFloor));
      // Half a breath (and half a step, well inside the level): the peak.
      await tester.pump(_breathTime ~/ 2 + _step ~/ 2);
      expect(_halo(tester)!.color, _mono.withValues(alpha: .55));
      _expectStill(tester, rect);
      _expectBreathes(await _breath(tester));
    });

    testWidgets('the strip: only the working tab has a halo, not the open one', (WidgetTester tester) async {
      _icons(looks: <String, ProjectLook>{'open': _relotto, 'busy': _relotto, 'idle': _relotto});
      final SessionFeed feed = SessionFeed(now: 0, sessions: <SessionSummary>[
        _session('open', 'claude'),
        _session('busy', 'codex', state: SessionState.work),
        _session('idle', 'claude'),
      ]);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: TabChips(
            tabs: const <TabEntry>[
              TabEntry(session: 'open', label: 'Open'),
              TabEntry(session: 'busy', label: 'Busy'),
              TabEntry(session: 'idle', label: 'Idle'),
            ],
            feed: feed,
            active: 'open',
            onTap: (_) {},
            onClose: (_) {},
            onLongPress: (_) {},
          ),
        ),
      ));
      // From the first frame the working tab has its halo (the floor); the others none.
      expect(_haloLevel(tester, _chipOf('Busy')), closeTo(_haloFloor, 1e-9));
      expect(_halo(tester, _chipOf('Open')), isNull);
      expect(_halo(tester, _chipOf('Idle')), isNull);
      // Half a breath (and half a step, well inside the level): its peak; still none on the others.
      await tester.pump(_breathTime ~/ 2 + _step ~/ 2);
      expect(_haloLevel(tester, _chipOf('Busy')), closeTo(1, 1e-9));
      expect(_halo(tester, _chipOf('Open')), isNull);
      expect(_halo(tester, _chipOf('Idle')), isNull);
      expect(_iconFilter(tester, _chipOf('Open')), litProjectFilter);
      expect(_iconFilter(tester, _chipOf('Busy')), litProjectFilter);
      expect(_iconFilter(tester, _chipOf('Idle')), calmProjectFilter);
    });

    testWidgets('when the work ends the halo goes, and nothing keeps ticking', (WidgetTester tester) async {
      _icons(looks: <String, ProjectLook>{'s': _relotto});
      await tester.pumpWidget(_host(_chip(mark: FeedMark.working)));
      await tester.pump(projectHaloPeriod ~/ 4);
      expect(_haloLevel(tester), greaterThan(0));
      await tester.pumpWidget(_host(_chip()));
      expect(_halo(tester), isNull);
      // The 150 ms fade back to shade, plus a frame for its ticker to stop.
      await tester.pump(projectLitDuration * 2);
      await tester.pump(const Duration(milliseconds: 16));
      expect(tester.hasRunningAnimations, isFalse);
      expect(_iconFilter(tester), calmProjectFilter);
    });

    testWidgets('no halo with animations turned off (MediaQuery)', (WidgetTester tester) async {
      _icons(looks: <String, ProjectLook>{'s': _relotto});
      Widget still(Widget child) => _host(Builder(
          builder: (BuildContext context) => MediaQuery(
                data: MediaQuery.of(context).copyWith(disableAnimations: true),
                child: child,
              )));
      await tester.pumpWidget(still(_chip(mark: FeedMark.working)));
      expect(tester.hasRunningAnimations, isFalse);
      expect((await _breath(tester)).every((double v) => v == 0), isTrue);
      expect(_iconFilter(tester), litProjectFilter, reason: 'still lit: it is at work');

      await tester.pumpWidget(still(
          FeedRow(entry: _session('s', 'claude', state: SessionState.work), ago: 'ahora', onTap: () {})));
      expect(tester.hasRunningAnimations, isFalse);
      expect((await _breath(tester)).every((double v) => v == 0), isTrue);
    });

    testWidgets('no halo with the platform\'s «remove animations»', (WidgetTester tester) async {
      _icons(looks: <String, ProjectLook>{'s': _relotto});
      tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      await tester.pumpWidget(_host(_chip(mark: FeedMark.working)));
      expect(tester.hasRunningAnimations, isFalse);
      expect(SteppedPulseClock.instance.isTicking, isFalse, reason: 'nobody listens to the shared clock');
      // Not even the floor: no shadow at all, for a whole breath.
      expect(_halo(tester), isNull);
      expect((await _breath(tester)).every((double v) => v == 0), isTrue);
      expect(_halo(tester), isNull);
      expect(_iconFilter(tester), litProjectFilter, reason: 'still lit: it is at work');

      // Turned back on: the halo breathes again, from the floor.
      tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures();
      await tester.pump();
      expect(SteppedPulseClock.instance.isTicking, isTrue);
      expect(_haloLevel(tester), closeTo(_haloFloor, 1e-9));
      _expectBreathes(await _breath(tester));
    });
  });

  group('pane chips', () {
    for (final String agent in _agents) {
      testWidgets('a $agent pane shows its discreet mark', (WidgetTester tester) async {
        await tester.pumpWidget(_host(PaneChips(
          rows: <PaneRow>[
            PaneRow(pane: '%1', agent: agent, model: 'm-1'),
            const PaneRow(pane: '%2'),
          ],
          pane: '%1',
          onSelect: (_) {},
        )));
        final Finder logo =
            find.descendant(of: find.byWidgetPredicate((Widget w) => w is PaneChip && w.number == 1), matching: _logo(agent));
        expect(logo, findsOneWidget);
        _expectQuiet(tester, logo, 12);
        expect(find.descendant(of: find.byWidgetPredicate((Widget w) => w is PaneChip && w.number == 2), matching: _anyLogo),
            findsNothing, reason: 'a terminal pane');
      });
    }
  });

  test('splitAgent follows splitLabel', () {
    final SessionSummary e = _session('s', 'claude', panes: <PaneSummary>[_pane('%2', 'codex'), _pane('%1', 'claude')]);
    expect(splitAgent(e, '%2'), 'codex');
    expect(splitAgent(e, null), 'claude', reason: 'the feed pane when none was picked');
    expect(splitAgent(e, '%9'), 'claude');
    expect(splitAgent(_session('t', 'omp'), null), 'omp', reason: 'no pane list');
    expect(splitAgent(_session('t', ''), null), '');
  });

  test('every tool has a discreet mark; a terminal has none', () {
    for (final String a in _agents) {
      expect(agentMark(a), isA<QuietLogo>(), reason: a);
    }
    expect(agentMark(''), isNull);
    expect(agentMark('gemini'), isNull);
  });

  group('project images', () {
    test('PNG, ICO and SVG data URLs; anything else is no image', () {
      expect(ProjectImage.fromDataUrl(_png)!.svg, isFalse);
      expect(ProjectImage.fromDataUrl(_svg)!.svg, isTrue);
      final ProjectImage ico = ProjectImage.fromDataUrl('data:image/x-icon;base64,${base64Encode(<int>[0, 0, 1, 0])}')!;
      expect(ico.svg, isFalse);
      expect(ico.bytes, <int>[0, 0, 1, 0]);
      expect(ProjectImage.fromDataUrl('javascript:alert(1)'), isNull);
      expect(ProjectImage.fromDataUrl('data:text/html;base64,AAAA'), isNull);
      expect(ProjectImage.fromDataUrl(null), isNull);
    });

    test('looks parse the server colors; a bad one falls back', () {
      final ProjectLook l = ProjectLook.tryParse(<String, Object?>{
        'k': null,
        'project': 'Relotto',
        'letters': 'RE',
        'mono': '#8d3835',
        'tint': 'red;x',
      })!;
      expect(l.key, isNull);
      expect(l.mono, _mono);
      expect(l.tint, isNull);
      expect(ProjectLook.tryParse(<String, Object?>{'mono': 'x'})!.mono, ProjectLook.fallbackMono);
      expect(ProjectLook.tryParse('x'), isNull);
    });

    testWidgets('an SVG icon renders with SvgPicture', (WidgetTester tester) async {
      await tester.pumpWidget(_host(ProjectBadge(size: 32, look: _relotto, image: ProjectImage.fromDataUrl(_svg))));
      expect(find.byType(SvgPicture), findsOneWidget);
    });

    testWidgets('an icon that does not decode shows the letters', (WidgetTester tester) async {
      await tester.runAsync(() async {
        await tester.pumpWidget(_host(ProjectBadge(
            size: 32, look: _relotto, image: ProjectImage(Uint8List.fromList(<int>[1, 2, 3, 4]), svg: false))));
        for (int i = 0; i < 50 && find.text('RE').evaluate().isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump();
        }
      });
      expect(find.text('RE'), findsOneWidget);
    });
  });

  group('project icons controller', () {
    test('polls the looks, fetches each key once, keeps it on disk and forgets a gone one', () async {
      int gets = 0;
      final List<String> posts = <String>[];
      final MockClient client = MockClient((http.Request r) async {
        expect(r.headers['X-Comandos-Token'], 'TOKEN');
        switch (r.url.path) {
          case '/project-icons':
            gets++;
            return http.Response(
                jsonEncode(<String, Object?>{
                  'tint': true,
                  'icons': <String, Object?>{
                    'relotto': <String, Object?>{'k': 'k1', 'project': 'Relotto', 'letters': 'RE', 'mono': '#8d3835', 'tint': '#39752e'},
                    'logo': <String, Object?>{'k': 'k2', 'project': 'Logo', 'letters': 'LO', 'mono': '#8d3835', 'tint': '#8d3835'},
                    'gone': <String, Object?>{'k': 'k3', 'project': 'Gone', 'letters': 'GO', 'mono': '#8d3835', 'tint': '#8d3835'},
                    'pagos': <String, Object?>{'k': null, 'project': 'Pagos', 'letters': 'PA', 'mono': '#8d3835', 'tint': '#8d3835'},
                  },
                }),
                200);
          case '/project-icon':
            final String k = (jsonDecode(r.body) as Map<String, Object?>)['k']! as String;
            posts.add(k);
            return switch (k) {
              'k1' => http.Response(jsonEncode(<String, Object?>{'src': _png, 'file': 'favicon.png'}), 200),
              'k2' => http.Response(jsonEncode(<String, Object?>{'src': _svg, 'file': 'logo.svg'}), 200),
              _ => http.Response('{"error":"Icon gone"}', 404),
            };
        }
        return http.Response('{"error":"Not found"}', 404);
      });
      final ComandosApi api = ComandosApi(const PairedServer(host: 'mi-equipo.mi-red.ts.net', token: 'TOKEN'), client: client);
      final _MemoryDisk disk = _MemoryDisk();
      final ProjectIcons icons = ProjectIcons(() => api, disk: disk);
      int notified = 0;
      icons.addListener(() => notified++);

      icons.setVisible(true);
      await pumpEventQueue();
      expect(gets, 1);
      expect(icons.tint, isTrue);
      expect(icons.look('relotto')!.tint, _tint);
      expect(icons.tintOf(icons.look('relotto')), _tint);
      expect(icons.look('pagos')!.key, isNull);
      expect(icons.image(icons.look('relotto'))!.svg, isFalse);
      expect(icons.image(icons.look('logo'))!.svg, isTrue);
      expect(icons.image(icons.look('gone')), isNull);
      expect(icons.image(icons.look('pagos')), isNull);
      expect(posts..sort(), <String>['k1', 'k2', 'k3']);
      expect(disk.files.keys.toSet(), <String>{'k1', 'k2'});
      final int afterFirst = notified;
      expect(afterFirst, greaterThan(0));

      // Same answer: nothing fetched again, nobody notified.
      icons.poke();
      await pumpEventQueue();
      expect(gets, 2);
      expect(posts, hasLength(3));
      expect(notified, afterFirst);

      // A new run of the app reads the kept images from disk.
      icons.setVisible(false);
      final ProjectIcons again = ProjectIcons(() => api, disk: disk);
      posts.clear();
      again.setVisible(true);
      await pumpEventQueue();
      expect(again.image(again.look('relotto')), isNotNull);
      expect(posts, <String>['k3'], reason: 'only the one the disk does not have');
      again.dispose();
      icons.dispose();
    });

    test('a desktop without the route leaves everything as it was', () async {
      final ComandosApi api = ComandosApi(const PairedServer(host: 'h.ts.net', token: 'T'),
          client: MockClient((http.Request r) async => http.Response('{"error":"Not found"}', 404)));
      final ProjectIcons icons = ProjectIcons(() => api);
      int notified = 0;
      icons.addListener(() => notified++);
      icons.setVisible(true);
      await pumpEventQueue();
      expect(notified, 0);
      expect(icons.tint, isFalse);
      expect(icons.look('x'), isNull);
      icons.dispose();
    });
  });
}

class _MemoryDisk implements ProjectIconDisk {
  final Map<String, ProjectImage> files = <String, ProjectImage>{};

  @override
  Future<ProjectImage?> read(String key) async => files[key];

  @override
  Future<void> write(String key, ProjectImage image) async => files[key] = image;
}
