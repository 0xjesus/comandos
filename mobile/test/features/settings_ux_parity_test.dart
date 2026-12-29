import 'dart:convert';

import 'package:comandos_mobile/core/api/api_client.dart';
import 'package:comandos_mobile/core/config/credential_store.dart';
import 'package:comandos_mobile/core/config/paired_server.dart';
import 'package:comandos_mobile/core/connection.dart';
import 'package:comandos_mobile/core/locator.dart';
import 'package:comandos_mobile/core/outbox/message_transport.dart';
import 'package:comandos_mobile/core/outbox/outbox.dart';
import 'package:comandos_mobile/core/outbox/outbox_store.dart';
import 'package:comandos_mobile/features/desktop/desktop_api.dart';
import 'package:comandos_mobile/features/desktop/modals/settings_dialog.dart';
import 'package:comandos_mobile/features/desktop/modals/settings_skills_tab.dart';
import 'package:comandos_mobile/features/settings/build_status_bar.dart';
import 'package:comandos_mobile/features/settings/settings_screen.dart';
import 'package:comandos_mobile/ui/palettes.dart';
import 'package:comandos_mobile/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  setUp(() async {
    sl.reset();
    final MockClient client = MockClient((http.Request req) async {
      Object body = <String, Object?>{'ok': true};
      if (req.url.path == '/prefs-get') {
        body = <String, Object?>{'ok': true, 'fonts': <String>['JetBrains Mono'], 'notif_pos': 'tr'};
      } else if (req.url.path == '/conf-get') {
        body = <String, Object?>{
          'ok': true,
          'conf': <String, Object?>{
            'VOLUME': '75',
            'NOTIFY_ON_DONE': '1',
            'NOTIFY_ON_ATTENTION': '1',
            'SOUND_ENABLED': '1',
            'DESKTOP_NOTIFY': '1',
            'SPEAK_DONE': '0',
            'SPEAK_ATTENTION': '0',
            'CC_LANG': 'es',
            'AUTO_WORKTREE': '1',
            'POLL_SECONDS': '3',
          },
        };
      } else if (req.url.path == '/notices/prefs') {
        body = <String, Object?>{'ok': true, 'muted': false};
      } else if (req.url.path == '/tmux-mouse') {
        body = <String, Object?>{'ok': true, 'enabled': true};
      } else if (req.url.path == '/api/system-health') {
        body = <String, Object?>{
          'ok': true,
          'doctor': <String, Object?>{'verdict': 'VERDE'},
          'guards': <String, Object?>{},
          'hub': <String, Object?>{'rules': <Object?>[], 'pending': <Object?>[]},
          'auditors': <String, Object?>{},
          'skillsAudit': <String, Object?>{
            'verdict': 'VERDE',
            'totals': <String, Object?>{'canonical': 12, 'budgetPct': 38, 'highCollisions': 0, 'collisions': 1, 'pendingCandidates': 1},
            'providers': <Object?>[
              <String, Object?>{'provider': 'claude', 'dir': '~/.claude/skills', 'ambient': 12, 'total': 12, 'headerChars': 4200, 'estTokens': 1100},
            ],
            'topCollisions': <Object?>[
              <String, Object?>{'a': 'flutter-ui', 'b': 'web-ui', 'score': 0.42, 'severity': 'med', 'sharedTerms': <String>['ui']},
            ],
            'demotionCandidates': <Object?>[
              <String, Object?>{'skill': 'legacy-skill', 'uses60d': 0, 'headerChars': 240, 'reasons': <String>['0 usos 60d']},
            ],
            'pendingCandidates': <Object?>[],
          },
        };
      } else if (req.url.path == '/usage/board') {
        body = <String, Object?>{'insights': <Object?>[], 'accounts': <Object?>[], 'projects': <Object?>[], 'free': <Object?>[]};
      }
      return http.Response.bytes(
        utf8.encode(jsonEncode(body)),
        200,
        headers: <String, String>{'content-type': 'application/json; charset=utf-8'},
      );
    });
    final MemoryCredentialStore creds = MemoryCredentialStore()
      ..value = const PairedServer(host: 'mi-equipo.mi-red.ts.net', token: 'TOKEN');
    final Connection conn = Connection(creds, apiFactory: (PairedServer s) => ComandosApi(s, client: client));
    await conn.load();
    final Outbox outbox = Outbox(
      store: MemoryOutboxStore(),
      transport: ApiMessageTransport(() => conn.api),
    );
    await outbox.load();
    sl
      ..register<Connection>(conn)
      ..register<Outbox>(outbox);
  });

  tearDown(() {
    DesktopPaletteController.instance.select(DesktopPalette.noche);
    sl.reset();
  });

  testWidgets('Bloque 4: Grouped desktop sidebar, instant search, human copy & build status in General',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1100, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: const Scaffold(body: SettingsDialog(initialTab: 5)),
      ),
    );
    await tester.pumpAndSettle();

    // Grouped sidebar + instant search present on wide desktop
    expect(find.byKey(const ValueKey<String>('settings-search-input')), findsOneWidget);
    expect(find.text('APARIENCIA'), findsOneWidget);
    expect(find.text('OPERACIÓN'), findsOneWidget);

    // Human copy: raw env key hidden from visible switch title; desktop build status shown
    expect(find.textContaining('AUTO_WORKTREE'), findsNothing);
    expect(find.textContaining('git worktree'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('app-build-status-tile')), findsOneWidget);

    // Instant search filters sidebar items by keyword
    await tester.enterText(find.byKey(const ValueKey<String>('settings-search-input')), 'forja');
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('settings-nav-skills')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('settings-nav-terminal')), findsNothing);

    // Clear search and jump Salud -> Skills via compact Card 6 button
    await tester.enterText(find.byKey(const ValueKey<String>('settings-search-input')), '');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey<String>('settings-nav-health')));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey<String>('health-open-skills-btn')),
      250,
      scrollable: find.descendant(of: find.byKey(const ValueKey<String>('settings-tab-health')), matching: find.byType(Scrollable)).first,
    );
    await tester.tap(find.byKey(const ValueKey<String>('health-open-skills-btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('settings-tab-skills')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Bloque 4: PhoneSettingsBody & MobileBuildFooter honor light theme (Día Mineral) at 360px + 200% zoom',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(360, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.dia.toThemeData(),
        home: MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(2.0)),
          child: const Scaffold(
            body: Column(
              children: <Widget>[
                Expanded(child: PhoneSettingsBody()),
                MobileBuildFooter(),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull, reason: 'Zero overflow at 360px + 200% zoom on Día Mineral');
    expect(find.text('CONEXIÓN EN ESTE TELÉFONO'), findsOneWidget);
    // MobileBuildFooter uses Día Mineral light bar color (not hardcoded dark Orbita.bar)
    final Material footerMat = tester.widget<Material>(
      find.descendant(of: find.byType(MobileBuildFooter), matching: find.byType(Material)).first,
    );
    expect(footerMat.color, DesktopPalette.dia.bar);
    expect(footerMat.color, isNot(Orbita.bar));
  });

  testWidgets('Bloque 4: SettingsSkillsTab search filters results cleanly at 380px + 200% zoom',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(380, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final DesktopApi api = DesktopApi(sl.get<Connection>().api!);
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.dia.toThemeData(),
        home: MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(2.0)),
          child: Scaffold(body: SettingsSkillsTab(api: api)),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    final Finder skillsScroll = find
        .descendant(of: find.byKey(const ValueKey<String>('settings-tab-skills')), matching: find.byType(Scrollable))
        .first;
    await tester.scrollUntilVisible(find.text('legacy-skill'), 250, scrollable: skillsScroll);
    expect(find.text('legacy-skill'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey<String>('skills-search-input')), 'inexistente');
    await tester.pump();
    expect(find.text('legacy-skill'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
