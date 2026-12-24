import 'dart:convert';

import 'package:comandos_mobile/core/api/api_client.dart';
import 'package:comandos_mobile/core/config/credential_store.dart';
import 'package:comandos_mobile/core/config/paired_server.dart';
import 'package:comandos_mobile/core/connection.dart';
import 'package:comandos_mobile/core/locator.dart';
import 'package:comandos_mobile/features/desktop/desktop_sidebar.dart';
import 'package:comandos_mobile/features/sessions/sessions_controller.dart';
import 'package:comandos_mobile/ui/palettes.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const ValueKey<String> _tabKey = ValueKey<String>('desktop-sb-sesiones');
const ValueKey<String> _totalKey = ValueKey<String>('desktop-sb-sesiones-total');
const ValueKey<String> _alertKey = ValueKey<String>('desktop-sb-sesiones-alert');

Map<String, Object?> _session(int i, {String state = 'idle', bool unread = false, String reply = 'ok'}) =>
    <String, Object?>{
      'session': 'term-$i',
      'label': 'sesión $i',
      'state': state,
      'unread': unread,
      'ts': 1700000000.0 + i,
      'pane': '%$i',
      'agent': 'claude',
      'reply': reply,
    };

void main() {
  late List<Map<String, Object?>> sessions;
  late bool feedUp;
  late SessionsController feed;

  setUp(() async {
    sl.reset();
    DesktopPaletteController.instance.resetForTest();
    sessions = <Map<String, Object?>>[];
    feedUp = true;
    final http.Client mockHttp = MockClient((http.Request req) async {
      if (req.url.path == '/session-feed') {
        if (!feedUp) return http.Response('{}', 500);
        return http.Response(
          jsonEncode(<String, Object?>{'now': 1700000100.0, 'sessions': sessions}),
          200,
          headers: const <String, String>{'content-type': 'application/json; charset=utf-8'},
        );
      }
      return http.Response('{"ok":true}', 200, headers: const <String, String>{'content-type': 'application/json'});
    });
    final MemoryCredentialStore cred = MemoryCredentialStore()
      ..value = const PairedServer(host: '127.0.0.1', port: 4777, scheme: 'http', token: 'tok');
    final Connection connection =
        Connection(cred, apiFactory: (PairedServer s) => ComandosApi(s, client: mockHttp));
    await connection.load();
    sl.register<Connection>(connection);
    feed = SessionsController(connection);
  });

  tearDown(() {
    feed.dispose();
    sl.reset();
    DesktopPaletteController.instance.resetForTest();
  });

  Future<void> mount(
    WidgetTester tester, {
    double width = 380,
    bool load = true,
    DesktopSidebarTab tab = DesktopSidebarTab.sesiones,
  }) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    if (load) await tester.runAsync(() => feed.refresh());
    final DesktopPalette pal = DesktopPaletteController.instance.value;
    await tester.pumpWidget(
      MaterialApp(
        theme: pal.toThemeData(),
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: width,
              height: 700,
              child: DesktopSidebar(
                feed: feed,
                activeSession: null,
                activePane: null,
                tab: tab,
                onTabChanged: (DesktopSidebarTab _) {},
                onSelectSession: (_) {},
                onOpenSshSession: (String _, {String? note}) {},
                onNewSession: () {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  }

  String textOf(WidgetTester tester, Finder f) =>
      tester.widget<Text>(find.descendant(of: f, matching: find.byType(Text), matchRoot: true)).data!;

  TextStyle styleOf(WidgetTester tester, Finder f) =>
      tester.widget<Text>(find.descendant(of: f, matching: find.byType(Text), matchRoot: true)).style!;

  testWidgets('20 sesiones con 4 sin leer: «Sesiones», el total 20 y una píldora aparte con 4', (
    WidgetTester tester,
  ) async {
    sessions = <Map<String, Object?>>[for (int i = 0; i < 20; i++) _session(i, unread: i < 4)];
    await mount(tester);

    expect(find.descendant(of: find.byKey(_tabKey), matching: find.text('Sesiones')), findsOneWidget);
    expect(find.textContaining('Sesiones ('), findsNothing);
    expect(textOf(tester, find.byKey(_totalKey)), '20');
    expect(textOf(tester, find.byKey(_alertKey)), '4');
    expect(find.byTooltip('4 sin leer'), findsOneWidget);
    // «Sin leer» is an outline of the brand colour, never its fill (that is
    // «espera», as in the chips and rows below).
    final DesktopPalette pal = DesktopPaletteController.instance.value;
    final BoxDecoration pill = tester.widget<Container>(find.byKey(_alertKey)).decoration! as BoxDecoration;
    expect(pill.color, pal.panel2);
    expect(pill.border, Border.all(color: pal.brand));
    expect(styleOf(tester, find.byKey(_alertKey)).color, pal.text);
    // The total is the number of the «Todas» chip.
    expect(
      find.descendant(of: find.byKey(const ValueKey<String>('desktop-chip-all')), matching: find.text('20')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    await unmount(tester);
  });

  testWidgets('con sesiones que esperan a la persona, la píldora cuenta esas y no las sin leer', (
    WidgetTester tester,
  ) async {
    sessions = <Map<String, Object?>>[
      for (int i = 0; i < 6; i++) _session(i, unread: i < 4),
      _session(6, state: 'ask', unread: true),
      _session(7, state: 'limit'),
    ];
    // Wide: the test font makes «llegó al límite de uso» far wider than it is.
    await mount(tester, width: 432);

    expect(textOf(tester, find.byKey(_totalKey)), '8');
    expect(textOf(tester, find.byKey(_alertKey)), '2');
    expect(find.byTooltip('2 sesiones te esperan'), findsOneWidget);
    // «Espera» is the filled brand colour everywhere: chip, row and this pill.
    final DesktopPalette pal = DesktopPaletteController.instance.value;
    final BoxDecoration pill = tester.widget<Container>(find.byKey(_alertKey)).decoration! as BoxDecoration;
    expect(pill.color, pal.brand);
    expect(pill.border, isNull);
    expect(styleOf(tester, find.byKey(_alertKey)).color, pal.onBrand);
    await unmount(tester);
  });

  testWidgets('las dos píldoras miden lo mismo: el borde de «sin leer» no la ensancha', (WidgetTester tester) async {
    sessions = <Map<String, Object?>>[for (int i = 0; i < 12; i++) _session(i, unread: true)];
    await mount(tester, width: 432);
    final Size unread = tester.getSize(find.byKey(_alertKey));
    await unmount(tester);

    sessions = <Map<String, Object?>>[for (int i = 0; i < 12; i++) _session(i, state: 'ask')];
    await tester.runAsync(() => feed.refresh());
    await mount(tester, width: 432, load: false);
    expect(textOf(tester, find.byKey(_alertKey)), '12');
    expect(tester.getSize(find.byKey(_alertKey)), unread);
    await unmount(tester);
  });

  testWidgets('pestaña seleccionada: el total va en el color del texto y comparte línea base con «Sesiones»', (
    WidgetTester tester,
  ) async {
    sessions = <Map<String, Object?>>[for (int i = 0; i < 20; i++) _session(i)];
    for (final DesktopPalette pal in <DesktopPalette>[DesktopPalette.noche, DesktopPalette.dia]) {
      DesktopPaletteController.instance.value = pal;
      await mount(tester, width: 432);
      expect(styleOf(tester, find.byKey(_totalKey)).color, pal.text, reason: pal.id);

      final Row row = tester.widget<Row>(find.ancestor(of: find.byKey(_totalKey), matching: find.byType(Row)).first);
      expect(row.crossAxisAlignment, CrossAxisAlignment.baseline);
      expect(row.textBaseline, TextBaseline.alphabetic);
      expect(
        find.descendant(of: find.byWidget(row), matching: find.text('Sesiones')),
        findsOneWidget,
        reason: 'the name is in that same row',
      );
      // Same baseline: the 10.5 px total starts lower than the 12 px name
      // by the difference of their ascents (0.75 em or more in the test
      // font, so over 1 px; centred it would be 0.75 px) and ends above it.
      final Rect name = tester.getRect(find.descendant(of: find.byKey(_tabKey), matching: find.text('Sesiones')));
      final Rect total = tester.getRect(find.byKey(_totalKey));
      expect(total.top - name.top, greaterThan(1.0), reason: pal.id);
      expect(total.bottom, lessThan(name.bottom), reason: pal.id);
      await unmount(tester);
    }
  });

  testWidgets('pestaña sin seleccionar: el total va apagado', (WidgetTester tester) async {
    sessions = <Map<String, Object?>>[for (int i = 0; i < 20; i++) _session(i)];
    await mount(tester, width: 432, tab: DesktopSidebarTab.consumos);
    final DesktopPalette pal = DesktopPaletteController.instance.value;
    expect(styleOf(tester, find.byKey(_totalKey)).color, pal.faint);
    await unmount(tester);
  });

  testWidgets('una sola que espera: tooltip en singular', (WidgetTester tester) async {
    sessions = <Map<String, Object?>>[_session(0), _session(1, state: 'ask')];
    await mount(tester);
    expect(textOf(tester, find.byKey(_alertKey)), '1');
    expect(find.byTooltip('1 sesión te espera'), findsOneWidget);
    await unmount(tester);
  });

  testWidgets('trabajando no es algo que atender: total sin píldora', (WidgetTester tester) async {
    sessions = <Map<String, Object?>>[for (int i = 0; i < 3; i++) _session(i, state: 'work')];
    await mount(tester);
    expect(textOf(tester, find.byKey(_totalKey)), '3');
    expect(find.byKey(_alertKey), findsNothing);
    await unmount(tester);
  });

  testWidgets('0 sesiones: «Sesiones 0» sin píldora', (WidgetTester tester) async {
    await mount(tester);
    expect(textOf(tester, find.byKey(_totalKey)), '0');
    expect(find.byKey(_alertKey), findsNothing);
    expect(tester.takeException(), isNull);
    await unmount(tester);
  });

  testWidgets('sin feed todavía: solo «Sesiones», sin números', (WidgetTester tester) async {
    await mount(tester, load: false);
    expect(find.descendant(of: find.byKey(_tabKey), matching: find.text('Sesiones')), findsOneWidget);
    expect(find.byKey(_totalKey), findsNothing);
    expect(find.byKey(_alertKey), findsNothing);
    await unmount(tester);
  });

  testWidgets('sidebar angosto (300): cae primero el total, la píldora queda y nada desborda', (
    WidgetTester tester,
  ) async {
    sessions = <Map<String, Object?>>[for (int i = 0; i < 20; i++) _session(i, unread: i < 4)];
    await mount(tester, width: 300);
    expect(find.byKey(_totalKey), findsNothing);
    expect(textOf(tester, find.byKey(_alertKey)), '4');
    expect(tester.takeException(), isNull);
    await unmount(tester);
  });

  testWidgets('sidebar angosto (300) con píldora de 2 y de 3 cifras: la píldora entera y nada desborda', (
    WidgetTester tester,
  ) async {
    for (final (int n, String shown) in <(int, String)>[(12, '12'), (99, '99'), (120, '99+')]) {
      sessions = <Map<String, Object?>>[for (int i = 0; i < n; i++) _session(i, state: 'ask')];
      await tester.runAsync(() => feed.refresh());
      await mount(tester, width: 300, load: false);
      expect(find.byKey(_totalKey), findsNothing, reason: '$n');
      expect(textOf(tester, find.byKey(_alertKey)), shown);
      final Rect tab = tester.getRect(find.byKey(_tabKey));
      final Rect pill = tester.getRect(find.byKey(_alertKey));
      // The button's 4 px of padding and its 1 px border stay around it.
      expect(pill.right, lessThanOrEqualTo(tab.right - 5), reason: '$n');
      expect(pill.left, greaterThanOrEqualTo(tab.left + 5), reason: '$n');
      expect(tester.takeException(), isNull, reason: '$n');
      await unmount(tester);
    }
  });

  testWidgets('más de 99: «99+» en total y píldora, sin desbordes', (WidgetTester tester) async {
    sessions = <Map<String, Object?>>[for (int i = 0; i < 120; i++) _session(i, unread: true)];
    await mount(tester, width: 432);
    expect(textOf(tester, find.byKey(_alertKey)), '99+');
    expect(find.byTooltip('120 sin leer'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await unmount(tester);
  });

  testWidgets('el preview de la fila sale sin markdown crudo', (WidgetTester tester) async {
    sessions = <Map<String, Object?>>[
      _session(0, reply: '1. [LOL-VIS-TAQ_9×16.mp4](file:///home/someguy/Videos/LOL-VIS-TAQ_9×16.mp4)'),
    ];
    await mount(tester);
    expect(find.text('1. LOL-VIS-TAQ_9×16.mp4'), findsOneWidget);
    expect(find.textContaining('file://'), findsNothing);
    await unmount(tester);
  });
}
