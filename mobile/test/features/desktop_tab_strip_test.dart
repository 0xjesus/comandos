import 'dart:convert';
import 'dart:io';

import 'package:comandos_mobile/core/api/api_client.dart';
import 'package:comandos_mobile/core/config/credential_store.dart';
import 'package:comandos_mobile/core/config/paired_server.dart';
import 'package:comandos_mobile/core/connection.dart';
import 'package:comandos_mobile/core/locator.dart';
import 'package:comandos_mobile/core/outbox/drafts.dart';
import 'package:comandos_mobile/core/outbox/message_transport.dart';
import 'package:comandos_mobile/core/outbox/outbox.dart';
import 'package:comandos_mobile/core/outbox/outbox_store.dart';
import 'package:comandos_mobile/core/polling/app_visibility.dart';
import 'package:comandos_mobile/features/desktop/desktop_shell.dart';
import 'package:comandos_mobile/features/desktop/project_avatar.dart';
import 'package:comandos_mobile/features/desktop/quick_switcher_dialog.dart';
import 'package:comandos_mobile/features/shell/shell_controller.dart';
import 'package:comandos_mobile/ui/palettes.dart';
import 'package:comandos_mobile/ui/stepped_ticker.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

// Synthetic data only. The workspace tab strip is one compact row (36 px + its
// border) whatever the number of tabs: it scrolls sideways (mouse wheel
// included), fades at the end where tabs hide, keeps the active tab whole in
// view (also when the row narrows under it), and «▾ N» opens the quick switcher
// and says when tabs wait or are unread. A chip is as wide as its name: its one
// signal and its × share a slot of fixed width, and every control shows its ink.

class _MemShellStore implements ShellStore {
  Map<String, Object?>? data;
  @override
  Future<Map<String, Object?>?> read() async => data;
  @override
  Future<void> write(Map<String, Object?> value) async => data = value;
}

const ValueKey<String> _strip = ValueKey<String>('desktop-workspace-tabstrip');
const ValueKey<String> _scroller = ValueKey<String>('desktop-tab-scroller');
const ValueKey<String> _fadeLeft = ValueKey<String>('desktop-tab-fade-left');
const ValueKey<String> _fadeRight = ValueKey<String>('desktop-tab-fade-right');
const ValueKey<String> _switcher = ValueKey<String>('desktop-tab-switcher');
const ValueKey<String> _alert = ValueKey<String>('desktop-tab-switcher-alert');

/// What the fake server answers; a test changes it between two polls.
class _Server {
  /// By tab index: `work`, `ask`, `unread` or `idle`. Unset, the default cast:
  /// `s1` works, `s2` waits on a permission, `s3` is unread, the rest are idle.
  final Map<int, String> marks = <int, String>{};

  /// Tabs driven by another AI.
  final Set<int> ai = <int>{};

  /// Tabs closed since the shell opened.
  final Set<int> closed = <int>{};

  /// Names other than the default ones, by tab index.
  final Map<int, String> labels = <int, String>{};

  String markOf(int i) => marks[i] ?? (i == 1 ? 'work' : (i == 2 ? 'ask' : (i == 3 ? 'unread' : 'idle')));
}

Finder _tab(String session) => find.byKey(ValueKey<String>('desktop-tab-$session'));

String _name(int i) => i == 0 ? 'local' : 's$i';

/// [count] tabs: `local` (not closable), then `s1`…; `s1` works, `s2` waits on
/// a permission, `s3` is unread, and `s4` has a name far longer than a chip.
Future<void> _pumpShell(
  WidgetTester tester, {
  required int count,
  Size size = const Size(1440, 900),
  _Server? server,
}) async {
  final _Server srv = server ?? _Server();
  sl.reset();
  DesktopPaletteController.instance.resetForTest();
  final Directory tmpDir = Directory.systemTemp.createTempSync('comandos-strip-');
  addTearDown(() {
    sl.reset();
    DesktopPaletteController.instance.resetForTest();
    SteppedPulseClock.instance.resetForTest();
    if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
  });

  String label(int i) => srv.labels[i] ?? switch (i) {
        0 => '⌂ local',
        4 => 'Un proyecto con un nombre larguísimo que no cabe en ninguna pestaña 🚀',
        _ => 'Sesión $i',
      };

  final MockClient client = MockClient((http.Request req) async {
    final String p = req.url.path;
    Object body = const <String, Object?>{'ok': true};
    if (p == '/session-feed') {
      body = <String, Object?>{
        'now': 1700000100.0,
        'sessions': <Object?>[
          for (int i = 0; i < count; i++)
            if (!srv.closed.contains(i))
              <String, Object?>{
                'session': _name(i),
                'label': label(i),
                'state': switch (srv.markOf(i)) { 'work' => 'work', 'ask' => 'ask', _ => 'idle' },
                'unread': srv.markOf(i) == 'unread',
                'ts': 1700000090.0,
                'pane': '%1',
                'agent': 'claude',
                'model': 'claude-sonnet-4',
                'reply': 'Listo',
                if (srv.ai.contains(i)) 'aiControl': const <String, Object?>{'by': 'agy', 'pane': '%1'},
              },
        ],
      };
    } else if (p == '/tabs') {
      body = <Object?>[
        for (int i = 0; i < count; i++)
          if (!srv.closed.contains(i))
            <String, Object?>{'session': _name(i), 'label': label(i), 'closable': i != 0},
      ];
    } else if (p == '/chat/transcript') {
      body = const <String, Object?>{'token': 't1', 'pane': '%1', 'agent': 'claude', 'messages': <Object?>[]};
    }
    return http.Response(jsonEncode(body), 200, headers: const <String, String>{'content-type': 'application/json'});
  });

  final MemoryCredentialStore cred = MemoryCredentialStore()
    ..value = const PairedServer(host: '127.0.0.1', port: 4777, scheme: 'http', token: 'tok');
  final Connection conn = Connection(cred, apiFactory: (PairedServer s) => ComandosApi(s, client: client));
  await tester.runAsync(() async {
    await conn.load();
    final Outbox outbox = Outbox(
      store: FileOutboxStore('${tmpDir.path}/outbox.json'),
      transport: ApiMessageTransport(() => conn.api),
    );
    await outbox.load();
    final DraftStore drafts = DraftStore('${tmpDir.path}/drafts.json');
    await drafts.load();
    sl
      ..register<AppVisibility>(AppVisibility())
      ..register<Connection>(conn)
      ..register<Outbox>(outbox)
      ..register<DraftStore>(drafts);
  });

  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));

  await tester.pumpWidget(
    MaterialApp(
      theme: DesktopPalette.noche.toThemeData(),
      home: DesktopShell(store: _MemShellStore()),
    ),
  );
  await _settle(tester);
}

/// Lets the first answers land and the row's own 160 ms scroll finish.
Future<void> _settle(WidgetTester tester) async {
  for (int i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

/// Past the next poll of the feed (2.5 s) and of the tabs (5 s), and their
/// answers.
Future<void> _nextPoll(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 5100));
  await _settle(tester);
}

Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}

double _offset(WidgetTester tester) =>
    tester.widget<SingleChildScrollView>(find.byKey(_scroller)).controller!.offset;

double _maxOffset(WidgetTester tester) =>
    tester.widget<SingleChildScrollView>(find.byKey(_scroller)).controller!.position.maxScrollExtent;

/// A mouse wheel notch over the tab row.
Future<void> _wheel(WidgetTester tester, Offset delta) async {
  final TestPointer mouse = TestPointer(1, PointerDeviceKind.mouse);
  final Offset at = tester.getCenter(find.byKey(_scroller));
  await tester.sendEventToBinding(mouse.hover(at));
  await tester.sendEventToBinding(mouse.scroll(delta));
  await tester.pump();
  await tester.pump();
}

/// The fills of the rounded boxes [material] paints, in order: the faces and
/// buttons drawn as ink first, then the ink over them (hover, focus), then
/// whatever its children draw.
List<Color> _fills(RenderObject material) {
  final TestRecordingCanvas canvas = TestRecordingCanvas();
  try {
    material.paint(TestRecordingPaintingContext(canvas), Offset.zero);
  } on TypeError {
    // A child the recording canvas cannot paint (a color filter). The ink is
    // drawn before any child, so it is all recorded by then.
  }
  return <Color>[
    for (final RecordedInvocation call in canvas.invocations)
      if (call.invocation.memberName == #drawRRect)
        if (call.invocation.positionalArguments[1] case final Paint paint when paint.style == PaintingStyle.fill)
          paint.color,
  ];
}

/// The ink's alpha is animated in 8 bits: the same color within one step of it.
bool _near(Color a, Color b) =>
    (a.r - b.r).abs() < 0.01 && (a.g - b.g).abs() < 0.01 && (a.b - b.b).abs() < 0.01 && (a.a - b.a).abs() < 0.012;

/// The Material that takes the ink of the InkWell found by [inkWell].
RenderObject _inkOf(WidgetTester tester, Finder inkWell) => Material.of(tester.element(inkWell)) as RenderObject;

/// The InkWell of a strip button, which carries its key on the button itself.
Finder _inkWellOf(String key) =>
    find.descendant(of: find.byKey(ValueKey<String>(key)), matching: find.byType(InkWell), matchRoot: true);

String _tipOf(WidgetTester tester, Finder target) =>
    tester.widget<Tooltip>(find.ancestor(of: target, matching: find.byType(Tooltip)).first).message!;

/// The tooltip of «▾ N», which carries its key on the button itself.
String _switcherTip(WidgetTester tester) => tester
    .widget<Tooltip>(find.descendant(of: find.byKey(_switcher), matching: find.byType(Tooltip)))
    .message!;

/// The chip of [session] lies whole inside the scrolling row.
void _expectWhole(WidgetTester tester, String session) {
  final Rect row = tester.getRect(find.byKey(_scroller));
  final Rect chip = tester.getRect(_tab(session));
  expect(chip.left, greaterThanOrEqualTo(row.left), reason: '$session cut on the left');
  expect(chip.right, lessThanOrEqualTo(row.right), reason: '$session cut on the right');
}

void main() {
  testWidgets('24 tabs: one row of 37 px, never a grid of cut rows', (WidgetTester tester) async {
    await _pumpShell(tester, count: 24);

    expect(tester.getSize(find.byKey(_strip)).height, 37);
    expect(find.byKey(const ValueKey<String>('desktop-tabs-grid')), findsNothing);
    expect(find.byKey(const ValueKey<String>('desktop-tabs-layout-toggle')), findsOneWidget);

    // Every chip is one line of the same height on the same row.
    final Rect row = tester.getRect(find.byKey(_scroller));
    for (int i = 0; i < 24; i++) {
      final Rect chip = tester.getRect(_tab(_name(i)));
      expect(chip.height, 28, reason: _name(i));
      expect(chip.center.dy, closeTo(row.center.dy, 0.5), reason: _name(i));
      expect(chip.width, inInclusiveRange(92, 176), reason: _name(i));
    }
    // A name far longer than a chip is cut with an ellipsis, not the layout.
    expect(tester.getRect(_tab('s4')).width, 176);
    expect(tester.takeException(), isNull);

    // The three groups of actions keep their keys.
    for (final String k in <String>[
      'desktop-tab-prev',
      'desktop-tab-next',
      'desktop-tab-switcher',
      'desktop-top-catchup',
      'desktop-mode-toggle',
      'desktop-top-new-tab',
      'desktop-close-empty-shells',
      'desktop-top-focus',
      'desktop-toggle-sidebar',
    ]) {
      expect(find.byKey(ValueKey<String>(k)), findsOneWidget, reason: k);
      expect(tester.getRect(find.byKey(ValueKey<String>(k))).bottom, lessThanOrEqualTo(tester.getRect(find.byKey(_strip)).bottom),
          reason: '$k fits the 36 px row');
    }
    await _unmount(tester);
  });

  testWidgets('the gradients show only at the end where tabs hide', (WidgetTester tester) async {
    await _pumpShell(tester, count: 24);

    // Opened on the first tab: more to the right only.
    expect(_offset(tester), 0);
    expect(_maxOffset(tester), greaterThan(0));
    expect(find.byKey(_fadeLeft), findsNothing);
    expect(find.byKey(_fadeRight), findsOneWidget);

    await _wheel(tester, const Offset(0, 240));
    expect(find.byKey(_fadeLeft), findsOneWidget);
    expect(find.byKey(_fadeRight), findsOneWidget);

    await _wheel(tester, const Offset(0, 100000));
    expect(_offset(tester), _maxOffset(tester));
    expect(find.byKey(_fadeLeft), findsOneWidget);
    expect(find.byKey(_fadeRight), findsNothing);
    await _unmount(tester);
  });

  testWidgets('the mouse wheel scrolls the row sideways', (WidgetTester tester) async {
    await _pumpShell(tester, count: 24);
    expect(_offset(tester), 0);

    await _wheel(tester, const Offset(0, 120));
    expect(_offset(tester), 120);

    await _wheel(tester, const Offset(0, -50));
    expect(_offset(tester), 70);

    // Never past either end.
    await _wheel(tester, const Offset(0, -9000));
    expect(_offset(tester), 0);
    await _unmount(tester);
  });

  testWidgets('a far tab comes whole into view when it becomes the active one', (WidgetTester tester) async {
    await _pumpShell(tester, count: 24);
    final Rect row = tester.getRect(find.byKey(_scroller));
    expect(tester.getRect(_tab('s23')).left, greaterThan(row.right), reason: 'starts out of view');

    // ‹ from the first tab wraps to the last one.
    await tester.tap(find.byKey(const ValueKey<String>('desktop-tab-prev')));
    await _settle(tester);
    _expectWhole(tester, 's23');
    expect(_offset(tester), _maxOffset(tester));

    // › wraps back to the first.
    await tester.tap(find.byKey(const ValueKey<String>('desktop-tab-next')));
    await _settle(tester);
    _expectWhole(tester, 'local');
    expect(_offset(tester), 0);

    // A tab in the middle stops clear of the gradients on both sides.
    for (int i = 0; i < 12; i++) {
      await tester.tap(find.byKey(const ValueKey<String>('desktop-tab-next')));
      await tester.pump();
    }
    await _settle(tester);
    _expectWhole(tester, 's12');
    final Rect chip = tester.getRect(_tab('s12'));
    expect(row.right - chip.right, greaterThanOrEqualTo(20 - 0.5), reason: 'clear of the right gradient');
    await _unmount(tester);
  });

  testWidgets('clicking a tab already whole on screen does not move the row', (WidgetTester tester) async {
    await _pumpShell(tester, count: 24);
    await _wheel(tester, const Offset(0, 300));
    final double before = _offset(tester);

    // A chip well inside the row.
    final Rect row = tester.getRect(find.byKey(_scroller));
    String? inside;
    for (int i = 0; i < 24; i++) {
      final Rect chip = tester.getRect(_tab(_name(i)));
      if (chip.left > row.left + 40 && chip.right < row.right - 40) {
        inside = _name(i);
        break;
      }
    }
    expect(inside, isNotNull);
    await tester.tap(_tab(inside!));
    await _settle(tester);
    expect(_offset(tester), before);
    await _unmount(tester);
  });

  testWidgets('«▾ N» shows how many tabs there are and opens the quick switcher', (WidgetTester tester) async {
    await _pumpShell(tester, count: 24);
    expect(find.descendant(of: find.byKey(_switcher), matching: find.text('24')), findsOneWidget);
    // Ctrl+K is tmux's while the terminal has focus: the tooltip names the
    // shell's other binding. One of the 24 tabs waits on a permission.
    expect(find.byTooltip('Todas las pestañas · 1 te espera (Ctrl+Shift+P)'), findsOneWidget);

    await tester.tap(find.byKey(_switcher));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(QuickSwitcherDialog), findsOneWidget);
    await _unmount(tester);
  });

  testWidgets('each chip carries one signal; model and state go to its tooltip', (WidgetTester tester) async {
    await _pumpShell(tester, count: 6);

    String tip(String session) => tester
        .widget<Tooltip>(find.ancestor(of: _tab(session), matching: find.byType(Tooltip)).first)
        .message!;
    expect(tip('s1'), contains('Sesión 1'));
    expect(tip('s1'), contains('trabajando'));
    expect(tip('s2'), contains('espera tu respuesta'));
    expect(tip('s3'), contains('sin leer'));
    expect(tip('s5'), isNot(contains('trabajando')));
    expect(tip('s4'), contains('que no cabe en ninguna pestaña'), reason: 'the whole name');

    // No model text inside the chips any more.
    expect(find.descendant(of: _tab('s5'), matching: find.textContaining('sonnet')), findsNothing);
    // The working tab shows its clock, the waiting one its mark.
    expect(find.descendant(of: _tab('s1'), matching: find.byKey(const ValueKey<String>('work-ring'))), findsOneWidget);
    expect(find.descendant(of: _tab('s2'), matching: find.byIcon(Icons.priority_high_rounded)), findsOneWidget);
    expect(find.descendant(of: _tab('s5'), matching: find.byKey(const ValueKey<String>('work-ring'))), findsNothing);
    await _unmount(tester);
  });

  testWidgets('hovering shows × without changing the chip width; `local` has none', (WidgetTester tester) async {
    await _pumpShell(tester, count: 6);
    final TestGesture mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);

    // A working tab, one waiting on a permission and an unread one.
    for (final String s in <String>['s1', 's2', 's3']) {
      final double before = tester.getSize(_tab(s)).width;
      expect(find.byKey(ValueKey<String>('desktop-tab-close-$s')), findsNothing);
      await mouse.moveTo(tester.getCenter(_tab(s)));
      await tester.pump();
      expect(find.byKey(ValueKey<String>('desktop-tab-close-$s')), findsOneWidget, reason: s);
      expect(
        tester.widget<Tooltip>(
          find.ancestor(of: find.byKey(ValueKey<String>('desktop-tab-close-$s')), matching: find.byType(Tooltip)).first,
        ).message,
        'Cerrar pestaña',
      );
      expect(tester.getSize(_tab(s)).width, before, reason: '$s keeps its width under the pointer');
      final Rect chip = tester.getRect(_tab(s));
      final Rect close = tester.getRect(find.byKey(ValueKey<String>('desktop-tab-close-$s')));
      expect(close.right, lessThanOrEqualTo(chip.right));
      expect(close.left, greaterThanOrEqualTo(chip.left));
    }

    await mouse.moveTo(tester.getCenter(_tab('local')));
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('desktop-tab-close-local')), findsNothing);
    expect(find.byKey(const ValueKey<String>('desktop-tab-close-s3')), findsNothing, reason: 'the pointer left it');
    await _unmount(tester);
  });

  testWidgets('a chip is as wide as its name, whatever its state; the tabs after it never move',
      (WidgetTester tester) async {
    final _Server server = _Server();
    await _pumpShell(tester, count: 8, server: server);

    // Names of the same length: working, waiting, unread and with no signal.
    final double plain = tester.getSize(_tab('s5')).width;
    expect(plain, greaterThan(92), reason: 'not the minimum width doing it');
    expect(plain, lessThan(176), reason: 'nor the maximum');
    for (final String s in <String>['s1', 's2', 's3']) {
      expect(tester.getSize(_tab(s)).width, plain, reason: '$s is as wide as a tab with no signal');
    }

    // One tab through every state: neither it nor the next one moves.
    final Rect own = tester.getRect(_tab('s5'));
    final Rect next = tester.getRect(_tab('s6'));
    for (final MapEntry<String, String> m in const <String, String>{
      'work': 'trabajando',
      'ask': 'espera tu respuesta',
      'unread': 'sin leer',
      'idle': 'Sesión 5',
    }.entries) {
      server.marks[5] = m.key;
      await _nextPoll(tester);
      expect(_tipOf(tester, _tab('s5')), contains(m.value), reason: 'the poll brought «${m.key}»');
      expect(tester.getRect(_tab('s5')), own, reason: m.key);
      expect(tester.getRect(_tab('s6')), next, reason: 'after a tab that turned «${m.key}»');
    }

    // The working tab shows its ring alone: the time is in the tooltip.
    expect(find.descendant(of: _tab('s1'), matching: find.byKey(const ValueKey<String>('work-ring'))), findsOneWidget);
    expect(find.descendant(of: _tab('s1'), matching: find.byKey(const ValueKey<String>('work-time'))), findsNothing);
    expect(_tipOf(tester, _tab('s1')), contains('trabajando'));
    expect(tester.takeException(), isNull);
    await _unmount(tester);
  });

  testWidgets('the signal and × share one 18 px slot after the name: a click on the name selects',
      (WidgetTester tester) async {
    // A short name on the tab with the AI badge: its width is its own, not the
    // maximum's. A wide window: every chip touched here is in view.
    final _Server server = _Server()
      ..ai.add(6)
      ..labels[6] = 'Seis';
    await _pumpShell(tester, count: 8, server: server, size: const Size(1900, 900));
    final TestGesture mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);

    Finder slot(String s) => find.byKey(ValueKey<String>('desktop-tab-slot-$s'));
    Finder close(String s) => find.byKey(ValueKey<String>('desktop-tab-close-$s'));

    // Every chip keeps the slot, with or without a signal in it.
    for (final String s in <String>['local', 's1', 's2', 's3', 's4', 's5']) {
      final Rect chip = tester.getRect(_tab(s));
      final Rect room = tester.getRect(slot(s));
      expect(room.size, const Size(24, 24), reason: s);
      expect(chip.right - room.right, closeTo(5, 0.01), reason: '$s: the slot ends the chip');
    }
    expect(find.descendant(of: slot('s1'), matching: find.byKey(const ValueKey<String>('work-ring'))), findsOneWidget);
    expect(find.descendant(of: slot('s2'), matching: find.byIcon(Icons.priority_high_rounded)), findsOneWidget);

    // A tab with no signal: × takes the empty slot, clear of the name.
    final Rect name = tester.getRect(find.descendant(of: _tab('s5'), matching: find.text('Sesión 5')));
    final Rect room = tester.getRect(slot('s5'));
    expect(name.right, lessThanOrEqualTo(room.left), reason: 'the name ends before the slot');
    await mouse.moveTo(tester.getCenter(_tab('s5')));
    await tester.pump();
    expect(tester.getRect(close('s5')), room, reason: '× is the slot');
    expect(tester.getRect(find.descendant(of: _tab('s5'), matching: find.text('Sesión 5'))), name);

    // The last pixels of the name select the tab; they used to close it.
    await mouse.moveTo(Offset(name.right - 2, name.center.dy));
    await tester.pump();
    await tester.tapAt(Offset(name.right - 2, name.center.dy));
    await _settle(tester);
    expect(_tab('s5'), findsOneWidget);
    expect(
      tester.widget<ProjectAvatar>(find.descendant(of: _tab('s5'), matching: find.byType(ProjectAvatar))).active,
      isTrue,
      reason: 's5 became the active tab',
    );

    // A long name is cut before the slot, never under it.
    final Rect longName = tester.getRect(find.descendant(of: _tab('s4'), matching: find.textContaining('larguísimo')));
    expect(longName.right, lessThanOrEqualTo(tester.getRect(slot('s4')).left));

    // The AI badge keeps its key and its place before the slot, also under ×.
    final Finder badge = find.byKey(const ValueKey<String>('desktop-tab-ai-control-s6'));
    expect(badge, findsOneWidget);
    expect(tester.getRect(badge).right, lessThanOrEqualTo(tester.getRect(slot('s6')).left));
    final double withBadge = tester.getSize(_tab('s6')).width;
    expect(withBadge, inExclusiveRange(92, 176));
    await mouse.moveTo(tester.getCenter(_tab('s6')));
    await tester.pump();
    expect(close('s6'), findsOneWidget);
    expect(tester.getRect(badge).right, lessThanOrEqualTo(tester.getRect(close('s6')).left), reason: 'not under ×');
    // Nor does its width follow the state.
    server.marks[6] = 'ask';
    await _nextPoll(tester);
    expect(_tipOf(tester, _tab('s6')), contains('espera tu respuesta'));
    expect(tester.getSize(_tab('s6')).width, withBadge);
    expect(tester.takeException(), isNull);
    await _unmount(tester);
  });

  testWidgets('hover and keyboard focus show: the ink paints over the bar, the buttons and the chip faces',
      (WidgetTester tester) async {
    await _pumpShell(tester, count: 6, size: const Size(1900, 900));
    final DesktopPalette pal = DesktopPalette.noche;
    final TestGesture mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);

    // Every InkWell of the strip inks a transparent Material inside the strip
    // (above the bar's fill), and the chips one inside the scrolling row (so
    // the row clips it).
    final Finder wells = find.descendant(of: find.byKey(_strip), matching: find.byType(InkWell));
    expect(wells.evaluate().length, greaterThanOrEqualTo(9 + 6));
    for (final Element e in wells.evaluate()) {
      final Material m = e.findAncestorWidgetOfExactType<Material>()!;
      expect(m.type, MaterialType.transparency, reason: '${e.widget.key}');
      expect(find.descendant(of: find.byKey(_strip), matching: find.byWidget(m)), findsOneWidget,
          reason: '${e.widget.key}');
    }
    for (int i = 0; i < 6; i++) {
      final Material m = tester.element(_tab(_name(i))).findAncestorWidgetOfExactType<Material>()!;
      expect(find.descendant(of: find.byKey(_scroller), matching: find.byWidget(m)), findsOneWidget, reason: _name(i));
      expect(find.descendant(of: _tab(_name(i)), matching: find.byType(Ink)), findsOneWidget, reason: _name(i));
    }
    // A filled button is drawn as ink too: its fill would cover the hover.
    for (final String k in <String>[
      'desktop-tab-switcher',
      'desktop-top-catchup',
      'desktop-mode-toggle',
      'desktop-top-new-tab',
      'desktop-close-empty-shells',
      'desktop-top-focus',
    ]) {
      expect(find.descendant(of: find.byKey(ValueKey<String>(k)), matching: find.byType(Ink)), findsOneWidget,
          reason: k);
    }

    // A filled button: its hover is painted after the six fills of the bar.
    final Color hover = pal.text.withValues(alpha: 0.10);
    final RenderObject bar = _inkOf(tester, _inkWellOf('desktop-top-new-tab'));
    expect(_fills(bar).where((Color c) => _near(c, hover)), isEmpty, reason: 'nothing hovered yet');
    await mouse.moveTo(tester.getCenter(find.byKey(const ValueKey<String>('desktop-top-new-tab'))));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    List<Color> fills = _fills(bar);
    expect(fills.indexWhere((Color c) => _near(c, hover)), greaterThanOrEqualTo(6), reason: 'over the button fills');

    // A bare one (‹) and «▾ N».
    for (final String k in <String>['desktop-tab-prev', 'desktop-tab-switcher', 'desktop-toggle-sidebar']) {
      await mouse.moveTo(tester.getCenter(find.byKey(ValueKey<String>(k))));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(_fills(_inkOf(tester, _inkWellOf(k))).where((Color c) => _near(c, hover)), isNotEmpty, reason: k);
    }

    // The active chip: its hover comes right after its face, on its own Material.
    final RenderObject chip = _inkOf(tester, _tab('local'));
    final Color chipHover = pal.text.withValues(alpha: 0.08);
    expect(_fills(chip).where((Color c) => _near(c, chipHover)), isEmpty);
    await mouse.moveTo(tester.getCenter(_tab('local')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    fills = _fills(chip);
    expect(fills.indexWhere((Color c) => _near(c, chipHover)), 1, reason: 'face, then hover');

    // ×, on a Material of its own inside the chip.
    await mouse.moveTo(tester.getCenter(_tab('s5')));
    await tester.pump();
    final Finder close = find.byKey(const ValueKey<String>('desktop-tab-close-s5'));
    await mouse.moveTo(tester.getCenter(close));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(_fills(_inkOf(tester, close)).where((Color c) => _near(c, pal.dim.withValues(alpha: 0.16))), isNotEmpty);
    expect(_inkOf(tester, close), isNot(same(_inkOf(tester, _tab('s5')))));

    // Keyboard focus on a button of the bar.
    await mouse.moveTo(Offset.zero);
    await tester.pump();
    FocusManager.instance.highlightStrategy = FocusHighlightStrategy.alwaysTraditional;
    addTearDown(() => FocusManager.instance.highlightStrategy = FocusHighlightStrategy.automatic);
    final Finder next = _inkWellOf('desktop-tab-next');
    Focus.of(tester.element(find.descendant(of: next, matching: find.byType(Icon)))).requestFocus();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(_fills(_inkOf(tester, next)).where((Color c) => _near(c, pal.text.withValues(alpha: 0.16))), isNotEmpty,
        reason: 'the focus ring of ›');
    expect(tester.takeException(), isNull);
    await _unmount(tester);
  });

  testWidgets('«▾ N» says when tabs wait or are unread, also out of view', (WidgetTester tester) async {
    final _Server server = _Server()..marks.addAll(<int, String>{1: 'idle', 2: 'idle', 3: 'idle'});
    await _pumpShell(tester, count: 24, server: server);
    final DesktopPalette pal = DesktopPalette.noche;
    Color dot() => ((tester.widget<Container>(find.byKey(_alert)).decoration!) as BoxDecoration).color!;

    // Nothing pending: no dot.
    expect(find.byKey(_alert), findsNothing);
    expect(_switcherTip(tester), 'Todas las pestañas (Ctrl+Shift+P)');
    final Rect button = tester.getRect(find.byKey(_switcher));
    final Rect prev = tester.getRect(find.byKey(const ValueKey<String>('desktop-tab-prev')));

    // Unread tabs far to the right of the row: a faint dot.
    final Rect row = tester.getRect(find.byKey(_scroller));
    expect(tester.getRect(_tab('s20')).left, greaterThan(row.right), reason: 'out of view');
    server.marks.addAll(<int, String>{20: 'unread', 21: 'unread', 22: 'unread'});
    await _nextPoll(tester);
    expect(find.descendant(of: find.byKey(_switcher), matching: find.byKey(_alert)), findsOneWidget);
    expect(tester.getSize(find.byKey(_alert)), const Size(6, 6));
    expect(dot().a, lessThan(0.6), reason: 'fainter than the one for waiting tabs');
    expect(_switcherTip(tester), 'Todas las pestañas · 3 sin leer (Ctrl+Shift+P)');

    // One waits: the brand dot, and the tooltip counts those first.
    server.marks[23] = 'ask';
    await _nextPoll(tester);
    expect(dot(), pal.brand);
    expect(_switcherTip(tester), 'Todas las pestañas · 1 te espera (Ctrl+Shift+P)');
    server.marks[19] = 'ask';
    await _nextPoll(tester);
    expect(_switcherTip(tester), 'Todas las pestañas · 2 te esperan (Ctrl+Shift+P)');

    // The dot takes no room: the button and its neighbors stay put.
    expect(tester.getRect(find.byKey(_switcher)), button);
    expect(tester.getRect(find.byKey(const ValueKey<String>('desktop-tab-prev'))), prev);
    final Rect inside = tester.getRect(find.byKey(_alert));
    expect(button.contains(inside.topLeft) && button.contains(inside.bottomRight - const Offset(0.01, 0.01)), isTrue);

    // Read and answered again: the dot goes.
    server.marks.addAll(<int, String>{19: 'idle', 20: 'idle', 21: 'idle', 22: 'idle', 23: 'idle'});
    await _nextPoll(tester);
    expect(find.byKey(_alert), findsNothing);
    expect(tester.takeException(), isNull);
    await _unmount(tester);
  });

  testWidgets('a narrower row keeps the active tab in view: the window, the sidebar, tabs closed before it',
      (WidgetTester tester) async {
    final _Server server = _Server();
    await _pumpShell(tester, count: 24, server: server);

    // The window narrows with the active tab near the right end of the row.
    for (int i = 0; i < 4; i++) {
      await tester.tap(find.byKey(const ValueKey<String>('desktop-tab-next')));
      await tester.pump();
    }
    await _settle(tester);
    _expectWhole(tester, 's4');
    final double wide = _offset(tester);
    await tester.binding.setSurfaceSize(const Size(900, 600));
    await tester.pump();
    await tester.pump();
    expect(tester.getSize(find.byKey(_scroller)).width, greaterThanOrEqualTo(176), reason: 'room for the chip');
    _expectWhole(tester, 's4');
    expect(_offset(tester), greaterThan(wide), reason: 'the row followed the tab');
    // Nothing keeps moving once it is in view.
    final double rest = _offset(tester);
    await _settle(tester);
    expect(_offset(tester), rest);

    // Wide again, then the sidebar opens over a tab at the right end.
    await tester.binding.setSurfaceSize(const Size(1440, 900));
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey<String>('desktop-toggle-sidebar')));
    await _settle(tester);
    final double open = tester.getSize(find.byKey(_scroller)).width;
    for (int i = 0; i < 6; i++) {
      await tester.tap(find.byKey(const ValueKey<String>('desktop-tab-next')));
      await tester.pump();
    }
    await _settle(tester);
    _expectWhole(tester, 's10');
    await tester.tap(find.byKey(const ValueKey<String>('desktop-toggle-sidebar')));
    await tester.pump();
    await tester.pump();
    expect(tester.getSize(find.byKey(_scroller)).width, lessThan(open), reason: 'the sidebar took room');
    _expectWhole(tester, 's10');

    // Tabs closed before the active one pull it out through the left end.
    final Rect row = tester.getRect(find.byKey(_scroller));
    expect(tester.getRect(_tab('s10')).left, greaterThan(row.left + 300));
    server.closed.addAll(<int>{1, 2, 3, 5, 6, 7});
    await _nextPoll(tester);
    expect(_tab('s7'), findsNothing);
    _expectWhole(tester, 's10');
    final Rect chip = tester.getRect(_tab('s10'));
    expect(chip.left - row.left, greaterThanOrEqualTo(20 - 0.5), reason: 'clear of the left gradient');
    expect(tester.takeException(), isNull);
    await _unmount(tester);
  });

  testWidgets('a row scrolled away from the active tab by hand stays where it was left', (WidgetTester tester) async {
    await _pumpShell(tester, count: 24);
    await _wheel(tester, const Offset(0, 100000));
    final double far = _offset(tester);
    expect(far, _maxOffset(tester));
    expect(tester.getRect(_tab('local')).right, lessThan(tester.getRect(find.byKey(_scroller)).left));

    await tester.binding.setSurfaceSize(const Size(900, 600));
    await tester.pump();
    await tester.pump();
    await _settle(tester);
    expect(_offset(tester), far, reason: 'no jump back to the active tab');
    expect(tester.getRect(_tab('local')).right, lessThan(tester.getRect(find.byKey(_scroller)).left));
    await _unmount(tester);
  });

  testWidgets('a row too narrow for the gradients shows the active tab whole, centered in what is left',
      (WidgetTester tester) async {
    // Narrower than the app's own minimum, to leave the row less than a chip
    // plus both gradients.
    await _pumpShell(tester, count: 24);
    await tester.tap(find.byKey(const ValueKey<String>('desktop-toggle-sidebar')));
    await tester.pump();
    for (int i = 0; i < 4; i++) {
      await tester.tap(find.byKey(const ValueKey<String>('desktop-tab-next')));
      await tester.pump();
    }
    await _settle(tester);
    final double chipWidth = tester.getSize(_tab('s4')).width;
    final double rowWidth = tester.getSize(find.byKey(_scroller)).width;
    await tester.binding.setSurfaceSize(Size(1440 - (rowWidth - chipWidth - 24), 900));
    await tester.pump();
    await tester.pump();
    final Rect row = tester.getRect(find.byKey(_scroller));
    expect(row.width, closeTo(chipWidth + 24, 0.5));
    _expectWhole(tester, 's4');
    final Rect chip = tester.getRect(_tab('s4'));
    expect(chip.left - row.left, closeTo(12, 0.5));
    expect(row.right - chip.right, closeTo(12, 0.5));
    expect(tester.takeException(), isNull);
    await _unmount(tester);
  });

  testWidgets('a row narrower than the active tab shows the start of its name and stays still',
      (WidgetTester tester) async {
    await _pumpShell(tester, count: 24);
    await tester.tap(find.byKey(const ValueKey<String>('desktop-toggle-sidebar')));
    await tester.pump();
    for (int i = 0; i < 4; i++) {
      await tester.tap(find.byKey(const ValueKey<String>('desktop-tab-next')));
      await tester.pump();
    }
    await _settle(tester);
    final double chipWidth = tester.getSize(_tab('s4')).width;
    final double rowWidth = tester.getSize(find.byKey(_scroller)).width;
    await tester.binding.setSurfaceSize(Size(1440 - (rowWidth - chipWidth + 40), 900));
    await tester.pump();
    await tester.pump();
    final Rect row = tester.getRect(find.byKey(_scroller));
    expect(row.width, closeTo(chipWidth - 40, 0.5));
    expect(tester.getRect(_tab('s4')).left, closeTo(row.left, 0.5));
    final double rest = _offset(tester);
    await _settle(tester);
    expect(_offset(tester), rest, reason: 'it cannot fit: no chasing it');
    expect(tester.takeException(), isNull);
    await _unmount(tester);
  });

  testWidgets('few tabs: no scroll, no gradients, ‹ › still step', (WidgetTester tester) async {
    await _pumpShell(tester, count: 2);
    expect(tester.getSize(find.byKey(_strip)).height, 37);
    expect(_maxOffset(tester), 0);
    expect(find.byKey(_fadeLeft), findsNothing);
    expect(find.byKey(_fadeRight), findsNothing);

    // The wheel has nothing to move.
    await _wheel(tester, const Offset(0, 120));
    expect(_offset(tester), 0);

    await tester.tap(find.byKey(const ValueKey<String>('desktop-tab-next')));
    await _settle(tester);
    expect(find.descendant(of: find.byKey(_switcher), matching: find.text('2')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await _unmount(tester);
  });

  testWidgets('no tabs: an empty row of the same height', (WidgetTester tester) async {
    await _pumpShell(tester, count: 0);
    expect(tester.getSize(find.byKey(_strip)).height, 37);
    expect(find.byKey(_fadeLeft), findsNothing);
    expect(find.byKey(_fadeRight), findsNothing);
    expect(find.descendant(of: find.byKey(_switcher), matching: find.text('0')), findsOneWidget);

    // ‹ › with nothing to step through do nothing.
    await tester.tap(find.byKey(const ValueKey<String>('desktop-tab-next')));
    await tester.pump();
    expect(tester.takeException(), isNull);
    await _unmount(tester);
  });

  testWidgets('the minimum window (900×600): the actions keep their size and the row takes the rest',
      (WidgetTester tester) async {
    await _pumpShell(tester, count: 24, size: const Size(900, 600));
    expect(tester.takeException(), isNull);
    expect(tester.getSize(find.byKey(_strip)).height, 37);
    expect(tester.getSize(find.byKey(const ValueKey<String>('desktop-top-focus'))), const Size(28, 28));
    expect(tester.getSize(find.byKey(const ValueKey<String>('desktop-top-catchup'))).height, 28);
    // Room for at least one whole chip.
    expect(tester.getSize(find.byKey(_scroller)).width, greaterThanOrEqualTo(92));

    await tester.tap(find.byKey(const ValueKey<String>('desktop-tab-prev')));
    await _settle(tester);
    _expectWhole(tester, 's23');
    expect(tester.takeException(), isNull);
    await _unmount(tester);
  });

  testWidgets('Ctrl+Tab and Ctrl+Shift+Tab keep stepping even after focus drops to rootScope and on repeats',
      (WidgetTester tester) async {
    await _pumpShell(tester, count: 4, size: const Size(1400, 900));

    bool isActive(String session) => tester
        .widget<ProjectAvatar>(find.descendant(of: _tab(session), matching: find.byType(ProjectAvatar)))
        .active;

    expect(isActive('local'), isTrue);

    // Explicitly unfocus (simulating ExcludeFocus / tab switch dropping primaryFocus to rootScope).
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.tab);
    await _settle(tester);
    expect(isActive('s1'), isTrue, reason: 'Ctrl+Tab steps forward even with rootScope focus');

    // Second consecutive Ctrl+Tab + KeyRepeatEvent while Control stays held.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.tab);
    await _settle(tester);
    expect(isActive('s2'), isTrue);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.tab);
    await _settle(tester);
    expect(isActive('s3'), isTrue, reason: 'Ctrl+Tab repeat steps forward');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.tab);

    // Ctrl+Shift+Tab steps backward.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await _settle(tester);
    expect(isActive('s2'), isTrue, reason: 'Ctrl+Shift+Tab steps backward');

    // While Ctrl stays held after Ctrl+Tab, ArrowLeft / ArrowRight step tabs too.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowLeft);
    await _settle(tester);
    expect(isActive('s1'), isTrue, reason: 'ArrowLeft steps left while Ctrl is held after Ctrl+Tab');

    await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowRight);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await _settle(tester);
    expect(isActive('s3'), isTrue, reason: 'ArrowRight + repeat steps right while Ctrl is held after Ctrl+Tab');

    // After releasing Ctrl, plain Ctrl+ArrowLeft does NOT step tabs (stays free for terminal word-jump).
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await _settle(tester);
    expect(isActive('s3'), isTrue, reason: 'Plain Ctrl+ArrowLeft without prior Ctrl+Tab must not switch tabs');

    // Ctrl+1 jumps directly to local even when unfocused.
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.digit1);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.digit1);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await _settle(tester);
    expect(isActive('local'), isTrue, reason: 'Ctrl+1 jumps to first tab');

    expect(tester.takeException(), isNull);
    await _unmount(tester);
  });
}
