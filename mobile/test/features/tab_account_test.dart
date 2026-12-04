import 'package:comandos_mobile/core/models/session_feed.dart';
import 'package:comandos_mobile/features/chat/pane_rows.dart';
import 'package:comandos_mobile/features/sessions/sections.dart';
import 'package:comandos_mobile/features/shell/nav_bar.dart';
import 'package:comandos_mobile/features/shell/tabs_controller.dart';
import 'package:comandos_mobile/ui/theme.dart';
import 'package:comandos_mobile/ui/web_kit.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

// Synthetic data only. The account a split runs on shows after the active
// chip's detail («2 · Claude · opus-5.5  👤 signara»), as on the web and desktop.

final Finder _account = find.byKey(const ValueKey<String>('tab-account'));
final Finder _person = find.byWidgetPredicate((Widget w) => w is WebIcon && identical(w.data, WebIcons.user));

PaneSummary _pane(String pane, String label) =>
    PaneSummary(pane: pane, state: SessionState.idle, ts: 0, agent: 'claude', model: 'opus-5.5', accountLabel: label);

SessionSummary _session(String s, {List<PaneSummary> panes = const <PaneSummary>[], String label = ''}) =>
    SessionSummary(
      session: s,
      label: 'Sesión $s',
      state: SessionState.idle,
      unread: false,
      ts: 0,
      pane: '%1',
      agent: 'claude',
      model: 'opus-5.5',
      accountLabel: label,
      paneList: panes,
    );

TabChip _chip({String? detail, String? account}) => TabChip(
      tab: const TabEntry(session: 's', label: 'Tienda'),
      mark: FeedMark.none,
      on: true,
      detail: detail,
      account: account,
      agent: 'claude',
      onTap: () {},
      onClose: () {},
      onLongPress: () {},
    );

Widget _host(Widget child, {double width = 400}) => MaterialApp(
      theme: buildTheme(),
      home: MediaQuery(
        data: MediaQueryData(size: Size(width, 800)),
        child: Scaffold(body: Center(child: child)),
      ),
    );

void main() {
  test('splitAccount: the account of the split the phone talks to, else the session\'s', () {
    final SessionSummary mix = _session('mix', panes: <PaneSummary>[_pane('%1', 'main'), _pane('%2', 'signara')]);
    expect(splitAccount(mix, '%2'), 'signara');
    expect(splitAccount(mix, '%1'), 'main');
    expect(splitAccount(mix, null), 'main', reason: 'the feed\'s own pane');
    expect(splitAccount(_session('one', label: 'relotto'), null), 'relotto');
    expect(splitAccount(_session('none'), null), '');
  });

  testWidgets('the active chip: person mark and account right after the detail', (WidgetTester tester) async {
    await tester.pumpWidget(_host(_chip(detail: '2 · Claude · opus-5.5', account: 'signara')));
    expect(find.text('signara'), findsOneWidget);
    expect(_person, findsOneWidget);
    final Rect detail = tester.getRect(find.text('2 · Claude · opus-5.5'));
    final Rect person = tester.getRect(_person);
    final Rect account = tester.getRect(_account);
    expect(person.width, 10);
    expect(person.left, greaterThanOrEqualTo(detail.right));
    expect(account.left, greaterThan(person.right));
    expect(account.center.dy, closeTo(detail.center.dy, 1.5));
  });

  testWidgets('no account, or no detail: nothing new', (WidgetTester tester) async {
    await tester.pumpWidget(_host(_chip(detail: '2 · Claude · opus-5.5', account: '')));
    expect(_person, findsNothing);
    await tester.pumpWidget(_host(_chip(account: 'signara')));
    expect(_account, findsNothing, reason: 'an inactive chip shows only its name');
  });

  testWidgets('a narrow chip cuts the detail, never the account', (WidgetTester tester) async {
    const String detail = '2 · Claude · opus-5.5 con un nombre larguísimo de modelo';
    await tester.pumpWidget(_host(_chip(detail: detail, account: 'relotto'), width: 900));
    final double account = tester.getSize(_account).width;
    final double full = tester.getSize(find.text(detail)).width;
    await tester.pumpWidget(_host(_chip(detail: detail, account: 'relotto'), width: 220));
    expect(tester.takeException(), isNull);
    expect(tester.getSize(find.text(detail)).width, lessThan(full), reason: 'the detail gives way');
    expect(tester.getSize(_account).width, account, reason: 'the account keeps its width');
  });

  testWidgets('the strip passes the account to the active chip only', (WidgetTester tester) async {
    final SessionFeed feed = SessionFeed(now: 0, sessions: <SessionSummary>[
      _session('a', panes: <PaneSummary>[_pane('%1', 'signara')], label: 'signara'),
      _session('b', panes: <PaneSummary>[_pane('%1', 'main')], label: 'main'),
    ]);
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(),
      home: Scaffold(
        body: TabChips(
          tabs: const <TabEntry>[TabEntry(session: 'a', label: 'A'), TabEntry(session: 'b', label: 'B')],
          feed: feed,
          active: 'a',
          activeDetail: 'Claude · opus-5.5',
          activeAccount: 'signara',
          onTap: (_) {},
          onClose: (_) {},
          onLongPress: (_) {},
        ),
      ),
    ));
    expect(find.text('signara'), findsOneWidget);
    expect(find.text('main'), findsNothing);
  });
}
