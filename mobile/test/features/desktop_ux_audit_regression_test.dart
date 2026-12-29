import 'dart:convert';
import 'dart:io';

import 'package:comandos_mobile/core/api/api_client.dart';
import 'package:comandos_mobile/core/config/credential_store.dart';
import 'package:comandos_mobile/core/config/paired_server.dart';
import 'package:comandos_mobile/core/connection.dart';
import 'package:comandos_mobile/core/locator.dart';
import 'package:comandos_mobile/core/models/ask_prompt.dart';
import 'package:comandos_mobile/core/models/session_feed.dart';
import 'package:comandos_mobile/core/outbox/drafts.dart';
import 'package:comandos_mobile/core/outbox/message_transport.dart';
import 'package:comandos_mobile/core/outbox/outbox.dart';
import 'package:comandos_mobile/core/outbox/outbox_store.dart';
import 'package:comandos_mobile/core/polling/app_visibility.dart';
import 'package:comandos_mobile/features/chat/ask_card.dart';
import 'package:comandos_mobile/features/chat/pane_rows.dart';
import 'package:comandos_mobile/features/desktop/desktop_shell.dart';
import 'package:comandos_mobile/features/desktop/modals/news_reader_pane.dart';
import 'package:comandos_mobile/features/desktop/pane_header_bar.dart';
import 'package:comandos_mobile/features/shell/shell_controller.dart';
import 'package:comandos_mobile/features/usage/usage_logos.dart';
import 'package:comandos_mobile/ui/palettes.dart';
import 'package:comandos_mobile/ui/stepped_ticker.dart';
import 'package:comandos_mobile/ui/web_kit.dart';
import 'package:comandos_mobile/ui/widgets/guard_health_pill.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _MemShellStore implements ShellStore {
  Map<String, Object?>? data;
  @override
  Future<Map<String, Object?>?> read() async => data;
  @override
  Future<void> write(Map<String, Object?> value) async => data = value;
}

double _contrast(Color a, Color b) {
  final double la = wcagRelativeLuminance(a);
  final double lb = wcagRelativeLuminance(b);
  final double hi = la > lb ? la : lb;
  final double lo = la > lb ? lb : la;
  return (hi + 0.05) / (lo + 0.05);
}

Future<Directory> _setupAuditEnv(
  WidgetTester tester, {
  int tabCount = 57,
  String tabsLayout = 'rows',
  String host = '127.0.0.1',
  int port = 4777,
}) async {
  sl.reset();
  DesktopPaletteController.instance.resetForTest();
  final Directory tmpDir = Directory.systemTemp.createTempSync('comandos-ux-reg-');
  final List<Map<String, Object?>> tabs = <Map<String, Object?>>[
    <String, Object?>{'session': 'local', 'label': 'local', 'closable': false},
    for (int i = 1; i < tabCount; i++)
      <String, Object?>{'session': 'term-r$i', 'label': 'Proyecto Largo $i', 'closable': true},
  ];
  final List<Map<String, Object?>> sessions = <Map<String, Object?>>[
    for (int i = 0; i < tabs.length; i++)
      <String, Object?>{
        'session': tabs[i]['session'],
        'label': tabs[i]['label'],
        'state': i == 0 ? 'idle' : (i % 7 == 0 ? 'waiting' : 'idle'),
        'unread': i % 5 == 0,
        'ts': 1700000090.0 - i,
        'pane': '%${i + 1}',
        'agent': 'claude',
        'model': 'claude-opus-4-6',
        'reply': 'Resumen $i',
      },
  ];
  final Map<String, Object?> edition = <String, Object?>{
    'edition': <String, Object?>{
      'id': '2026-12-28@21:00',
      'localDate': '2026-12-28',
      'slot': '21:00',
      'storyCount': 2,
      'sourceCount': 4,
      'model': 'agy',
    },
    'stories': <Map<String, Object?>>[
      <String, Object?>{
        'id': 1,
        'category': 'hot',
        'title': 'Historia de prueba 1',
        'summary': 'Resumen corto 1',
        'body': 'Cuerpo 1',
        'sources': const <Object?>[],
      },
    ],
  };

  final MockClient client = MockClient((http.Request req) async {
    Object body = const <String, Object?>{'ok': true};
    switch (req.url.path) {
      case '/session-feed':
        body = <String, Object?>{'now': 1700000100.0, 'sessions': sessions};
      case '/tabs':
        body = tabs;
      case '/chat/transcript':
        body = const <String, Object?>{'token': 't1', 'pane': '%1', 'agent': 'claude', 'messages': <Object?>[]};
      case '/prefs':
        body = <String, Object?>{'theme': 'superglass', 'tabs_layout': tabsLayout};
      case '/news/editions':
        body = <String, Object?>{'configured': true, 'latest': '2026-12-28@21:00', 'editions': <Object?>[edition['edition']]};
      case '/news/edition':
      case '/news/latest':
        body = edition;
      case '/remote-state':
        body = const <String, Object?>{'remoteOn': true, 'webtermOn': true, 'urls': <String, Object?>{'terminal': 'https://example.ts.net/term'}};
    }
    return http.Response(jsonEncode(body), 200, headers: const <String, String>{'content-type': 'application/json'});
  });

  final MemoryCredentialStore cred = MemoryCredentialStore()
    ..value = PairedServer(host: host, port: port, scheme: 'http', token: 'tok');
  final Connection conn = Connection(cred, apiFactory: (PairedServer s) => ComandosApi(s, client: client));
  await tester.runAsync(() async {
    await conn.load();
    final Outbox outbox = Outbox(store: FileOutboxStore('${tmpDir.path}/outbox.json'), transport: ApiMessageTransport(() => conn.api));
    await outbox.load();
    final DraftStore drafts = DraftStore('${tmpDir.path}/drafts.json');
    await drafts.load();
    sl
      ..register<AppVisibility>(AppVisibility())
      ..register<Connection>(conn)
      ..register<Outbox>(outbox)
      ..register<DraftStore>(drafts);
  });
  return tmpDir;
}

void main() {
  test('All 9 DesktopPalettes meet WCAG 2.2 AA (>=4.5:1) on bg and ubuntu brand/panel', () {
    for (final DesktopPalette p in DesktopPalette.all) {
      expect(_contrast(p.text, p.bg), greaterThanOrEqualTo(4.5), reason: '${p.id} text/bg');
      expect(_contrast(p.dim, p.bg), greaterThanOrEqualTo(4.5), reason: '${p.id} dim/bg');
      expect(_contrast(p.faint, p.bg), greaterThanOrEqualTo(4.5), reason: '${p.id} faint/bg');
      expect(_contrast(p.brand, p.bg), greaterThanOrEqualTo(4.5), reason: '${p.id} brand/bg');
      expect(_contrast(p.onBrand, p.brand), greaterThanOrEqualTo(4.5), reason: '${p.id} onBrand/brand');
      expect(_contrast(p.waiting, p.bg), greaterThanOrEqualTo(4.5), reason: '${p.id} waiting/bg');
      expect(_contrast(p.done, p.bg), greaterThanOrEqualTo(4.5), reason: '${p.id} done/bg');
      expect(_contrast(p.err, p.bg), greaterThanOrEqualTo(4.5), reason: '${p.id} err/bg');
    }
    expect(_contrast(DesktopPalette.ubuntu.brand, DesktopPalette.ubuntu.panel), greaterThanOrEqualTo(4.5));
    // GuardHealthPill adapts to light palette `dia` with >=4.5:1 contrast.
    final GuardVisual warnDia = GuardVisual.of(const GuardHealth(tokens: 280000, status: 'warn'), palette: DesktopPalette.dia);
    expect(_contrast(warnDia.color, DesktopPalette.dia.panel), greaterThanOrEqualTo(4.5));
  });

  testWidgets('57 tabs in rowsMode never overflow DesktopShell and leave full height for Resúmenes',
      (WidgetTester tester) async {
    final Directory tmpDir = await _setupAuditEnv(tester, tabCount: 57, tabsLayout: 'rows');
    addTearDown(() {
      sl.reset();
      DesktopPaletteController.instance.resetForTest();
      SteppedPulseClock.instance.resetForTest();
      if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    });

    for (final Size sz in const <Size>[Size(1440, 900), Size(1024, 700), Size(900, 600)]) {
      await tester.binding.setSurfaceSize(sz);
      await tester.pumpWidget(
        MaterialApp(
          theme: DesktopPalette.superglass.toThemeData(),
          home: DesktopShell(key: ValueKey<Size>(sz), store: _MemShellStore()),
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.takeException(), isNull, reason: 'initial layout at $sz');

      final Rect stripBefore = tester.getRect(find.byKey(const ValueKey<String>('desktop-workspace-tabstrip')));
      expect(stripBefore.height, lessThanOrEqualTo(180), reason: 'rowsMode tabStrip must stay capped at $sz');

      // Open Resúmenes: full-width reader collapses multi-row strip to single row.
      await tester.tap(find.byKey(const ValueKey<String>('desktop-top-news')));
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.takeException(), isNull, reason: 'Resúmenes open at $sz');

      final Rect newsRect = tester.getRect(find.byKey(const ValueKey<String>('desktop-news-reader-pane')));
      expect(newsRect.height, greaterThan(sz.height * 0.8), reason: 'Resúmenes gets full height at $sz');
      expect(newsRect.top, lessThanOrEqualTo(48), reason: 'Resúmenes top bar is not pushed down at $sz');

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }
    await tester.binding.setSurfaceSize(null);
  });

  testWidgets('NewsReaderPane header and slots wrap cleanly without right-edge clipping at 620..320px and 1.6x scale',
      (WidgetTester tester) async {
    final Directory tmpDir = await _setupAuditEnv(tester, tabCount: 2, tabsLayout: 'scroll');
    addTearDown(() {
      sl.reset();
      DesktopPaletteController.instance.resetForTest();
      SteppedPulseClock.instance.resetForTest();
      if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    });

    for (final Size sz in const <Size>[Size(620, 700), Size(440, 600), Size(320, 560)]) {
      for (final double scale in const <double>[1.0, 1.6]) {
        await tester.binding.setSurfaceSize(sz);
        await tester.pumpWidget(
          MediaQuery(
            data: MediaQueryData(size: sz, textScaler: TextScaler.linear(scale)),
            child: MaterialApp(
              theme: DesktopPalette.superglass.toThemeData(),
              home: Scaffold(
                body: NewsReaderPane(showTerminalSplit: true, onToggleTerminalSplit: () {}, onClose: () {}),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump(const Duration(milliseconds: 250));
        expect(tester.takeException(), isNull, reason: 'NewsReaderPane at $sz @${scale}x');

        final Rect pane = tester.getRect(find.byKey(const ValueKey<String>('desktop-news-reader-pane')));
        final Rect plus = tester.getRect(find.byKey(const ValueKey<String>('news-font-plus')));
        final Rect slot21 = tester.getRect(find.byKey(const ValueKey<String>('news-slot-21:00')));
        expect(plus.right, lessThanOrEqualTo(pane.right + 0.5), reason: 'A+ clipped at $sz @${scale}x');
        expect(slot21.right, lessThanOrEqualTo(pane.right + 0.5), reason: '21:00 clipped at $sz @${scale}x');
      }
    }
    await tester.binding.setSurfaceSize(null);
  });

  testWidgets('AskCard options and WebButton are keyboard focusable and activatable via Enter',
      (WidgetTester tester) async {
    int webTaps = 0;
    String? chosenKey;
    const AskPrompt prompt = AskPrompt(
      question: '¿Continuar?',
      options: <AskOption>[
        AskOption(key: '1', label: 'Sí, continuar', row: 0),
        AskOption(key: '2', label: 'No', row: 1),
      ],
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.dia.toThemeData(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: Column(
              children: <Widget>[
                WebButton(
                  key: const ValueKey<String>('test-web-btn'),
                  palette: DesktopPalette.dia,
                  onTap: () => webTaps++,
                  child: const Text('Enviar'),
                ),
                AskCard(
                  ask: prompt,
                  maxHeight: 400,
                  onAnswer: (AskOption o, String? _) => chosenKey = o.key,
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // Tab to WebButton and activate with Enter.
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(webTaps, 1);

    // Tab until the first AskCard option receives focus, then activate with Enter.
    for (int i = 0; i < 6 && chosenKey == null; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
    }
    expect(chosenKey, '1');
  });

  testWidgets('Remote-bound DesktopShell shows honest remote terminal notice instead of spawning local tmux',
      (WidgetTester tester) async {
    final Directory tmpDir = await _setupAuditEnv(tester, tabCount: 2, tabsLayout: 'scroll', host: 'remote.example.ts.net', port: 4777);
    addTearDown(() {
      sl.reset();
      DesktopPaletteController.instance.resetForTest();
      SteppedPulseClock.instance.resetForTest();
      if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    });

    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.superglass.toThemeData(),
        home: DesktopShell(store: _MemShellStore()),
      ),
    );
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump(const Duration(milliseconds: 250));
    await tester.tap(find.byKey(const ValueKey<String>('desktop-tab-local')));
    await tester.pump(const Duration(milliseconds: 200));
    if (find.byKey(const ValueKey<String>('desktop-remote-terminal-notice')).evaluate().isEmpty) {
      await tester.tap(find.byKey(const ValueKey<String>('desktop-mode-toggle')));
      await tester.pump(const Duration(milliseconds: 200));
    }

    expect(find.byKey(const ValueKey<String>('desktop-remote-terminal-notice')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('desktop-remote-back-to-chat')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('desktop-remote-back-to-chat')));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byKey(const ValueKey<String>('desktop-remote-terminal-notice')), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('PaneHeaderBar shows vector provider icon + effort pill without overflow (claude & agy)',
      (WidgetTester tester) async {
    const PaneRow claude = PaneRow(
      pane: '%1',
      agent: 'claude',
      model: 'claude-opus-5-6',
      effort: 'xhigh',
      account: 'main',
    );
    const PaneRow agy = PaneRow(
      pane: '%2',
      agent: 'agy',
      model: 'gemini-4-neon-xhigh',
      effort: '',
      account: 'main',
    );

    for (final DesktopPalette pal in <DesktopPalette>[DesktopPalette.noche, DesktopPalette.dia]) {
      for (final PaneRow row in <PaneRow>[claude, agy]) {
        for (final double width in <double>[220, 320, 480, 960]) {
          await tester.pumpWidget(
            MaterialApp(
              theme: pal.toThemeData(),
              home: Scaffold(
                body: Align(
                  alignment: Alignment.topLeft,
                  child: SizedBox(
                    width: width,
                    child: PaneHeaderBar(
                      session: 'term-1',
                      sessionTitle: 'ComandOS',
                      row: row,
                      guardHealth: const GuardHealth(tokens: 42000),
                      extSummary: const <String, Object?>{},
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(tester.takeException(), isNull, reason: '${pal.id} ${row.agent} @ $width px');
          expect(find.byType(UsageLogo), findsOneWidget);
        }
      }
    }

    // Wide Claude pane shows model + explicit xhigh effort pill + Claude logo.
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: const Scaffold(
          body: SizedBox(
            width: 960,
            child: PaneHeaderBar(
              session: 'term-1',
              sessionTitle: 'ComandOS',
              row: claude,
              guardHealth: GuardHealth(),
              extSummary: <String, Object?>{},
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('motor-logo-claude')), findsOneWidget);
    expect(find.text('claude-opus-5-6'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('pane-effort-pill-%1')), findsOneWidget);
    expect(find.text('xhigh'), findsOneWidget);

    // Wide Antigravity pane infers xhigh from gemini-4-neon-xhigh and avoids repeating the suffix.
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: const Scaffold(
          body: SizedBox(
            width: 960,
            child: PaneHeaderBar(
              session: 'term-1',
              sessionTitle: 'ComandOS',
              row: agy,
              guardHealth: GuardHealth(),
              extSummary: <String, Object?>{},
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('motor-logo-agy')), findsOneWidget);
    expect(find.text('gemini-4-neon'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('pane-effort-pill-%2')), findsOneWidget);
    expect(find.text('xhigh'), findsOneWidget);

    // Effort propagates through SessionSummary.tryParse, signature, and paneRowsFor.
    final SessionSummary s1 = SessionSummary.tryParse(const <String, Object?>{
      'session': 's1',
      'label': 'S1',
      'state': 'idle',
      'ts': 100.0,
      'agent': 'claude',
      'model': 'opus-5.6',
      'effort': 'high',
      'paneList': <Object?>[
        <String, Object?>{'pane': '%1', 'state': 'idle', 'ts': 100.0, 'agent': 'claude', 'model': 'opus-5.6', 'effort': 'high'},
      ],
    })!;
    final SessionSummary s2 = SessionSummary.tryParse(const <String, Object?>{
      'session': 's1',
      'label': 'S1',
      'state': 'idle',
      'ts': 100.0,
      'agent': 'claude',
      'model': 'opus-5.6',
      'effort': 'xhigh',
      'paneList': <Object?>[
        <String, Object?>{'pane': '%1', 'state': 'idle', 'ts': 100.0, 'agent': 'claude', 'model': 'opus-5.6', 'effort': 'xhigh'},
      ],
    })!;
    expect(s1.effort, 'high');
    expect(s1.paneList.first.effort, 'high');
    expect(s1.signature, isNot(s2.signature));

    final List<PaneRow> rows = paneRowsFor(const <Object?>[
      <String, Object?>{'session': 's1', 'pane': '%1', 'alive': true, 'agent': 'claude', 'model': 'claude-opus-5-6', 'effort': 'xhigh'},
    ], 's1');
    expect(rows.single.effort, 'xhigh');
  });
}
