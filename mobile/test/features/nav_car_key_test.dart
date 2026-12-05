import 'dart:io';

import 'package:comandos_mobile/features/shell/nav_bar.dart';
import 'package:comandos_mobile/features/shell/top_bar.dart';
import 'package:comandos_mobile/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _bar({VoidCallback? onCar, VoidCallback? onNews, VoidCallback? onSettings}) =>
    MaterialApp(
      home: Scaffold(
        body: NavKeys(
          onNews: onNews,
          onSettings: onSettings,
          panelOpen: false,
          chatMode: false,
          onPanel: () {},
          onNew: () {},
          onChat: () {},
          onOpen: () {},
          onCar: onCar,
        ),
      ),
    );

void main() {
  // The clock is measured with its real font (the test default draws every
  // glyph one em wide).
  setUpAll(() async {
    final ByteData mono = ByteData.sublistView(File('assets/fonts/UbuntuSansMono.ttf').readAsBytesSync());
    await (FontLoader(Orbita.mono)..addFont(Future<ByteData>.value(mono))).load();
  });

  testWidgets('Modo auto has its own key in the top bar, one tap away', (WidgetTester tester) async {
    int opened = 0;
    await tester.pumpWidget(_bar(onCar: () => opened++));
    final Finder car = find.byKey(const ValueKey<String>('tab-car'));
    expect(car, findsOneWidget);
    expect(find.byTooltip('Modo auto'), findsOneWidget);
    await tester.tap(car);
    expect(opened, 1);
  });

  testWidgets('without Modo auto registered there is no key', (WidgetTester tester) async {
    await tester.pumpWidget(_bar());
    expect(find.byKey(const ValueKey<String>('tab-car')), findsNothing);
  });

  testWidgets('the clock, Resúmenes and Ajustes sit in the gap of the top row, keys as big as the rest',
      (WidgetTester tester) async {
    // The Moto G: 1080 px at 2.5 → 432 dp, with Ponerse al día and Modo auto.
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 2.5;
    addTearDown(tester.view.reset);
    final List<String> taps = <String>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: NavKeys(
          panelOpen: true,
          chatMode: true,
          onPanel: () {},
          onNew: () {},
          onChat: () {},
          onOpen: () {},
          onCar: () {},
          onCatchUp: () {},
          onNews: () => taps.add('news'),
          onSettings: () => taps.add('settings'),
        ),
      ),
    ));
    expect(tester.takeException(), isNull);
    for (final String k in <String>['btn-news', 'btn-settings']) {
      await tester.tap(find.byKey(ValueKey<String>(k)));
    }
    expect(taps, <String>['news', 'settings']);
    expect(find.byKey(const ValueKey<String>('btn-remote')), findsNothing);
    final Size plusKey = tester.getSize(find.byKey(const ValueKey<String>('tab-new')));
    expect(tester.getSize(find.byKey(const ValueKey<String>('btn-news'))), plusKey);
    expect(tester.getSize(find.byKey(const ValueKey<String>('btn-settings'))), plusKey);
    expect(find.byType(WebClock), findsOneWidget);
    // On one line: as tall as one line of its 12 px text.
    expect(tester.getSize(find.descendant(of: find.byType(WebClock), matching: find.byType(Text))).height,
        lessThan(16));
    // Between «+» and Ponerse al día, clear of both.
    final double plus = tester.getRect(find.byKey(const ValueKey<String>('tab-new'))).right;
    final double deck = tester.getRect(find.byKey(const ValueKey<String>('tab-catchup'))).left;
    expect(tester.getRect(find.byType(WebClock)).left, greaterThanOrEqualTo(plus + 4));
    expect(tester.getRect(find.byKey(const ValueKey<String>('btn-settings'))).right, lessThanOrEqualTo(deck - 4));
  });

  testWidgets('on a narrow phone the clock gives way first, Ajustes always stays', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3; // 360 dp
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_bar(onCar: () {}, onNews: () {}, onSettings: () {}));
    expect(tester.takeException(), isNull);
    expect(find.byType(WebClock), findsNothing);
    expect(find.byKey(const ValueKey<String>('btn-settings')), findsOneWidget);
  });
}
