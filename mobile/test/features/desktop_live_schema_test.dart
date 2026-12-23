import 'dart:convert';

import 'package:comandos_mobile/core/api/api_client.dart';
import 'package:comandos_mobile/core/config/credential_store.dart';
import 'package:comandos_mobile/core/config/paired_server.dart';
import 'package:comandos_mobile/core/connection.dart';
import 'package:comandos_mobile/core/locator.dart';
import 'package:comandos_mobile/core/models/session_feed.dart';
import 'package:comandos_mobile/core/polling/app_visibility.dart';
import 'package:comandos_mobile/features/chat/dock.dart';
import 'package:comandos_mobile/features/chat/pane_rows.dart';
import 'package:comandos_mobile/features/desktop/desktop_api.dart';
import 'package:comandos_mobile/features/desktop/modals/extensions_shelf.dart';
import 'package:comandos_mobile/features/desktop/modals/new_session_wizard.dart';
import 'package:comandos_mobile/features/desktop/modals/news_reader_pane.dart';
import 'package:comandos_mobile/features/desktop/modals/remote_qr_dialog.dart';
import 'package:comandos_mobile/features/desktop/modals/servers_manager_dialog.dart';
import 'package:comandos_mobile/features/desktop/modals/settings_dialog.dart';
import 'package:comandos_mobile/features/desktop/pane_header_bar.dart';
import 'package:comandos_mobile/ui/palettes.dart';
import 'package:comandos_mobile/ui/stepped_ticker.dart';
import 'package:comandos_mobile/ui/widgets/guard_health_pill.dart';
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _RecordedReq {
  _RecordedReq(this.method, this.path, this.query, this.body);
  final String method;
  final String path;
  final Map<String, String> query;
  final Map<String, Object?> body;
}

void main() {
  testWidgets('Live cc-dash JSON schemas render real data without blank fields or route mismatches',
      (WidgetTester tester) async {
    sl.reset();
    DesktopPaletteController.instance.resetForTest();
    SteppedPulseClock.instance.resetForTest();

    final List<_RecordedReq> recorded = <_RecordedReq>[];
    int extRev = 7;

    addTearDown(() {
      sl.reset();
      DesktopPaletteController.instance.resetForTest();
      SteppedPulseClock.instance.resetForTest();
    });

    final MockClient client = MockClient((http.Request req) async {
      final String rawBody = req.body;
      final Map<String, Object?> reqMap = rawBody.trim().isNotEmpty
          ? (jsonDecode(rawBody) as Map).cast<String, Object?>()
          : const <String, Object?>{};
      recorded.add(_RecordedReq(req.method, req.url.path, req.url.queryParameters, reqMap));

      Object body = const <String, Object?>{'ok': true};
      switch (req.url.path) {
        case '/prefs':
          body = const <String, Object?>{
            'theme': 'noche',
            'font_family': 'Ubuntu Sans Mono',
            'font_size': 15,
            'cursor_shape': 'ibeam',
            'cursor_blink': true,
            'terminal_padding': 12,
            'terminal_opacity': 88,
            'ligatures': true,
            'notif_pos': 'br',
            'button_style': 'tecla',
            'tabs_layout': 'rows',
            'project_tint': true,
            'user_themes': <Object?>[
              <String, Object?>{
                'id': 'u-live1',
                'label': 'Mi Tema Real',
                'base': 'noche',
                'treatment': 'neon',
                'button_style': 'arcade',
                'colors': <String, Object?>{
                  'bg': '#0A0D13',
                  'bar': '#0D1119',
                  'panel': '#121722',
                  'panel2': '#161C29',
                  'line': '#222A3A',
                  'line2': '#2E3852',
                  'text': '#EAF0FB',
                  'dim': '#9AA6BF',
                  'faint': '#5E6980',
                  'brand': '#28E7F2',
                  'fg': '#EAF0FB',
                  'cursor': '#28E7F2',
                  'pal': <String>[
                    '#000000', '#CC0000', '#4E9A06', '#C4A000',
                    '#3465A4', '#75507B', '#06989A', '#D3D7CF',
                    '#555753', '#EF2929', '#8AE234', '#FCE94F',
                    '#729FCF', '#AD7FA8', '#34E2E2', '#EEEEEC',
                  ],
                },
              },
            ],
          };
        case '/conf':
          body = const <String, Object?>{
            'AUTO_WORKTREE': '0',
            'CC_LANG': 'es',
            'DESKTOP_NOTIFY': '0',
            'NOTIFY_ON_ATTENTION': '0',
            'NOTIFY_ON_DONE': '0',
            'SOUND_ENABLED': '0',
            'SPEAK_ATTENTION': '0',
            'SPEAK_DONE': '0',
            'VOLUME': '42',
          };
        case '/tmux-mouse':
          body = const <String, Object?>{'mouse': 'on'};
        case '/usage/board':
          body = const <String, Object?>{
            'now': 1798039722.855,
            'days': <Object?>[],
            'accounts': <Object?>[
              <String, Object?>{
                'id': 'claude:main',
                'alias': 'main',
                'cli': 'Claude',
                'color': '#8B7CFF',
                'week': <String, Object?>{
                  'percent': 13.0,
                  'stale': false,
                  'resetLabel': <String, Object?>{'es': 'sáb 26 dic 02:00', 'en': 'Sat Dec 26 02:00'},
                  'curve': <Object?>[<Object?>[1797667200.0, 0.0], <Object?>[1797670800.0, 13.0]],
                  'estimated': true,
                  'atReset': 19.4,
                },
                'h5': <String, Object?>{'percent': 8.0},
              },
            ],
            'projects': <Object?>[
              <String, Object?>{
                'name': 'PropuestaCura',
                'newTokens': 27921183,
                'turns': 117,
                'hours': 4.1,
                'sessions': 11,
                'share': <String, Object?>{'claude:main': 5.2},
                'spark': <int>[100, 200, 500],
                'rows': <Object?>[
                  <String, Object?>{
                    'id': '7b18106b-dee1',
                    'account': 'claude:main',
                    'model': 'claude-opus-5-6',
                    'newTokens': 1836099,
                    'turns': 222,
                    'hours': 1.2,
                    'lastLabel': <String, Object?>{'es': 'mié 23 dic 09:29'},
                    'share': <String, Object?>{'claude:main': 0.6},
                    'spark': <int>[0, 1836099],
                    'byHour': <int>[10, 25, 40],
                  },
                ],
              },
            ],
            'free': <Object?>[
              <String, Object?>{
                'account': 'claude:main',
                'left': 87.0,
                'blocked': false,
                'resetLabel': <String, Object?>{'es': 'sáb 26 dic 02:00'},
              },
            ],
            'insights': <Object?>[
              <String, Object?>{
                'kind': 'runout',
                'level': 'good',
                'es': <String, Object?>{
                  'title': 'Ninguna cuenta se agota antes de reiniciar',
                  'text': 'La más usada es «main» (Claude) con 13 %.',
                },
              },
            ],
          };
        case '/news/editions':
          body = const <String, Object?>{
            'latest': '2026-12-23@09:00',
            'editions': <Object?>[
              <String, Object?>{'id': '2026-12-23@09:00', 'localDate': '2026-12-23', 'slot': '09:00'},
            ],
          };
        case '/news/edition':
          body = const <String, Object?>{
            'edition': <String, Object?>{
              'id': '2026-12-23@09:00',
              'sourceCount': 12,
              'model': 'opencode:longcat-free',
              'models': <String, Object?>{'opencode:longcat-free': 6},
              'job': <String, Object?>{'startedAt': 1798038059000, 'finishedAt': 1798038124000},
              'notes': <String>['1 fuente lenta'],
            },
            'stories': <Object?>[
              <String, Object?>{
                'id': 1523,
                'category': 'oficial',
                'title': 'Claude Opus 5.6 llega con retención clara',
                'summary': 'Resumen real de la noticia.',
                'body': 'Cuerpo técnico completo.',
                'opportunity': 'Adoptar el nuevo modelo en flujos críticos.',
                'counts': <String, Object?>{'notes': 0, 'chat': 0, 'saved': true},
                'sources': <Object?>[
                  <String, Object?>{'id': 2891, 'title': 'Changelog oficial', 'url': 'https://claude.com/changelog'},
                ],
              },
            ],
          };
        case '/news/source':
          body = const <String, Object?>{
            'id': 2891,
            'title': 'Changelog oficial',
            'url': 'https://claude.com/changelog',
            'capture': <String, Object?>{
              'blocks': <Object?>[
                <String, Object?>{'type': 'p', 'text': 'Bloque capturado offline real.'},
              ],
            },
          };
        case '/news/chat':
          body = const <String, Object?>{'messages': <Object?>[]};
        case '/news/notes':
          body = const <String, Object?>{
            'notes': <Object?>[
              <String, Object?>{'id': 1, 'storyId': 1523, 'storyTitle': 'Título real de nota', 'text': 'Mi apunte'},
            ],
          };
        case '/providers':
          body = const <String, Object?>{
            'version': 2,
            'harnesses': <String, Object?>{
              'claude': <String, Object?>{'label': 'Claude Code', 'available': true, 'accounts': <Object?>[]},
            },
            'motors': <String, Object?>{
              'claude': <String, Object?>{
                'label': 'Claude',
                'models': <Object?>[
                  <String, Object?>{'id': 'claude-opus-5-6', 'name': 'Opus 5.6', 'efforts': <String>['high']},
                ],
              },
            },
            'matrix': <Object?>[
              <String, Object?>{'id': 'claude:claude', 'harness': 'claude', 'motor': 'claude', 'selectable': true},
            ],
          };
        case '/opencode/models':
          body = const <String, Object?>{
            'providers': <Object?>[
              <String, Object?>{
                'provider': 'cerebras',
                'models': <Object?>[
                  <String, Object?>{'id': 'cerebras/llama-4', 'name': 'Llama 4 Free'},
                ],
              },
            ],
          };
        case '/fs/dirs':
          body = const <String, Object?>{'path': '/home/u', 'home': '/home/u', 'exists': true, 'dirs': <Object?>[]};
        case '/fs/find':
          body = const <String, Object?>{
            'q': 'ComandOS',
            'results': <Object?>[
              <String, Object?>{'path': '/home/u/ComandOS', 'short': '~/ComandOS', 'name': 'ComandOS', 'repo': true},
            ],
          };
        case '/pane-extensions':
          if (req.method == 'POST') {
            extRev++;
            body = <String, Object?>{'ok': true, 'revision': extRev, 'conversationId': 'conv-live'};
          } else {
            body = <String, Object?>{
              'ok': true,
              'revision': extRev,
              'conversationId': 'conv-live',
              'inventory': <String, Object?>{
                'mcps': <Object?>[
                  <String, Object?>{
                    'id': 'comandos',
                    'name': 'comandos',
                    'enabled': true,
                    'origin': <String, Object?>{'id': 'user', 'label': 'Claude usuario', 'kind': 'user'},
                    'size': <String, Object?>{'tokens': 300},
                  },
                  <String, Object?>{
                    'id': 'zero-mcp',
                    'name': 'zero-mcp',
                    'enabled': true,
                    'origin': <String, Object?>{'id': 'proj', 'label': 'Proyecto', 'kind': 'project'},
                    'size': <String, Object?>{'tokens': 500},
                  },
                ],
                'skills': <Object?>[],
              },
              'desired': <String, Object?>{
                'mcps': <String, Object?>{'comandos': true, 'zero-mcp': true},
                'skills': <String, Object?>{},
              },
              'usage': <String, Object?>{
                'counts': <String, Object?>{
                  'mcps': <String, Object?>{'comandos': null, 'zero-mcp': 0},
                  'skills': <String, Object?>{},
                },
              },
            };
          }
        case '/pane-extensions/apply':
          body = const <String, Object?>{'ok': true};
        case '/model/status':
          body = const <String, Object?>{'ok': true, 'busy': false, 'effort': 'high'};
        case '/analytics/week':
          body = const <String, Object?>{'accounts': <Object?>[], 'limitsAt': 1798039555, 'limitsAge': 167};
        default:
          body = const <String, Object?>{'ok': true};
      }
      return http.Response(jsonEncode(body), 200, headers: const <String, String>{'content-type': 'application/json'});
    });

    final MemoryCredentialStore cred = MemoryCredentialStore()
      ..value = const PairedServer(host: '127.0.0.1', port: 4777, scheme: 'http', token: 'tok');
    final Connection conn = Connection(cred, apiFactory: (PairedServer s) => ComandosApi(s, client: client));
    await tester.runAsync(() => conn.load());
    sl.register<Connection>(conn);
    sl.register<AppVisibility>(AppVisibility());
    final DesktopApi api = DesktopApi(conn.api!);

    await tester.binding.setSurfaceSize(const Size(1360, 860));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    // 1. Live /prefs snake_case + user_themes List + /usage/board live fields
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: const Scaffold(body: SettingsDialog(initialTab: 0, activeSession: 'term-1')),
      ),
    );
    await tester.pumpAndSettle();

    expect(DesktopPaletteController.instance.terminalPrefs.value.fontFamily, 'Ubuntu Sans Mono');
    expect(DesktopPaletteController.instance.terminalPrefs.value.fontSize, 15.0);
    expect(DesktopPaletteController.instance.terminalPrefs.value.cursorStyle, DesktopCursorStyle.ibeam);
    expect(DesktopPaletteController.instance.customThemes.containsKey('u-live1'), isTrue);
    expect(find.text('Ninguna cuenta se agota antes de reiniciar'), findsOneWidget);
    expect(find.text('87% libre'), findsOneWidget);
    expect(find.text('27.9M'), findsOneWidget);
    expect(find.text('13%'), findsOneWidget);
    expect(find.text('Al reinicio: ≈19%'), findsOneWidget);

    // Verify /tmux-mouse sent `?session=term-1`
    expect(
      recorded.any((_RecordedReq r) => r.method == 'GET' && r.path == '/tmux-mouse' && r.query['session'] == 'term-1'),
      isTrue,
    );

    // 2. Live /news/edition + capture.blocks + opportunity + counts.saved + storyTitle
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: Scaffold(
          body: NewsReaderPane(showTerminalSplit: false, onToggleTerminalSplit: () {}, onClose: () {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('12 fuentes'), findsOneWidget);
    expect(find.textContaining('opencode:longcat-free'), findsOneWidget);
    expect(find.text('Guardado'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('news-open-story-1523')));
    await tester.pumpAndSettle();
    expect(find.text('Adoptar el nuevo modelo en flujos críticos.'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('news-story-tab-1')));
    await tester.pumpAndSettle();
    expect(find.text('Bloque capturado offline real.'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('news-view-notes')));
    await tester.pumpAndSettle();
    expect(find.text('Título real de nota'), findsOneWidget);

    // 3. Live /fs/find `results` in New Session Wizard
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: const Scaffold(body: DesktopNewSessionWizard()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey<String>('wizard-folder-input')), 'ComandOS');
    await tester.pumpAndSettle();
    expect(find.text('~/ComandOS'), findsOneWidget);

    // 4. Live /pane-extensions Map origin + null vs 0 usage + fresh revision & requestId on Apply
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: const Scaffold(body: ExtensionsShelfDialog(session: 'term-1', pane: '%2')),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('CLAUDE USUARIO'), findsOneWidget);
    expect(find.text('Quitar 1 con cero usos'), findsOneWidget); // ONLY zero-mcp (0), NOT comandos (null)!
    await tester.tap(find.byKey(const ValueKey<String>('ext-apply-btn')));
    await tester.pumpAndSettle();
    final _RecordedReq applyReq = recorded.lastWhere((_RecordedReq r) => r.path == '/pane-extensions/apply');
    expect(applyReq.body['expectedRevision'], 8); // fresh incremented revision from Save!
    expect(applyReq.body['expectedConversationId'], 'conv-live');
    expect(applyReq.body['requestId'], isA<String>());

    // 5. Live /providers models + /model/status operationKey in PaneHeaderBar
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: const Scaffold(
          body: PaneHeaderBar(
            session: 'term-1',
            row: PaneRow(pane: '%2', agent: 'claude', model: 'claude-opus-5-6', account: 'main'),
            guardHealth: GuardHealth(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('pane-model-switcher-%2')));
    await tester.pumpAndSettle();
    expect(find.text('claude-opus-5-6'), findsWidgets);
    expect(
      recorded.any((_RecordedReq r) => r.path == '/model/status' && r.query['operationKey'] == 'term-1|%2'),
      isTrue,
    );

    // 6. Verify DesktopApi live route contracts: /conf-set {key, value}, /analytics/week limitsAt, /tab-register, /terminal-panes
    await api.setConf(const <String, Object?>{'VOLUME': '55'});
    final _RecordedReq confReq = recorded.lastWhere((_RecordedReq r) => r.path == '/conf-set');
    expect(confReq.body, const <String, Object?>{'key': 'VOLUME', 'value': '55'});

    final AnalyticsWeekData wk = await api.getAnalyticsWeek();
    expect(wk.fetchedAtEpochSec, 1798039555);

    await api.renameTab(session: 'term-1', label: 'Nuevo Nombre');
    expect(recorded.any((_RecordedReq r) => r.path == '/tab-register' && r.body['label'] == 'Nuevo Nombre'), isTrue);

    await api.splitPane(session: 'term-1', pane: '%2', horizontal: true);
    expect(
      recorded.any((_RecordedReq r) => r.path == '/terminal-panes' && r.body['action'] == 'split' && r.body['direction'] == 'right'),
      isTrue,
    );

    // 7. Verify M6 DockKeys includes Espacio + ↵ and M1 GuardHealthPill renders SVG shield
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: Scaffold(
          body: Column(
            children: <Widget>[
              const GuardHealthPill(health: GuardHealth(), compact: true, shieldSvg: true),
              DockKeys(onKey: (_) {}),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(SvgPicture), findsOneWidget);
    expect(DockKey.values, containsAll(<DockKey>[DockKey.space, DockKey.enter]));
    expect(dockKeyLabel(DockKey.space), 'Espacio');
    expect(dockKeyLabel(DockKey.enter), '↵');
  });

  testWidgets('Sections 5-7 QA regressions: dia contrast, Health 1-click MCP, News async+jump, Shelf 320px, Servers ok-only reset',
      (WidgetTester tester) async {
    sl.reset();
    DesktopPaletteController.instance.resetForTest();
    SteppedPulseClock.instance.resetForTest();
    addTearDown(() {
      sl.reset();
      DesktopPaletteController.instance.resetForTest();
      SteppedPulseClock.instance.resetForTest();
      tester.binding.setSurfaceSize(null);
    });

    // 1. All 9 themes + dia light-theme WCAG AA contrast + palette live edit notification
    expect(DesktopPalette.all.length, 9);
    expect(wcagContrastRatio(DesktopPalette.dia.text, DesktopPalette.dia.panel), greaterThanOrEqualTo(7.0));
    expect(wcagContrastRatio(DesktopPalette.dia.dim, DesktopPalette.dia.panel2), greaterThanOrEqualTo(4.5));
    expect(wcagContrastRatio(DesktopPalette.dia.faint, DesktopPalette.dia.panel2), greaterThanOrEqualTo(4.5));

    int paletteNotifies = 0;
    void onPal() => paletteNotifies++;
    DesktopPaletteController.instance.addListener(onPal);
    DesktopPaletteController.instance.select(DesktopPalette.noche.copyWith(panel: const Color(0xFF1A2233)));
    DesktopPaletteController.instance.removeListener(onPal);
    expect(paletteNotifies, 1);
    DesktopPaletteController.instance.resetForTest();

    final List<_RecordedReq> recorded = <_RecordedReq>[];
    int translatePolls = 0;
    int chatPolls = 0;
    int extPolls = 0;
    bool sshAddShouldFail = true;

    final MockClient client = MockClient((http.Request req) async {
      final Map<String, Object?> reqMap = req.body.trim().isNotEmpty
          ? (jsonDecode(req.body) as Map).cast<String, Object?>()
          : const <String, Object?>{};
      recorded.add(_RecordedReq(req.method, req.url.path, req.url.queryParameters, reqMap));

      if (req.url.path == '/remote-qr.png') {
        final List<int> tinyPng = base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
        );
        return http.Response.bytes(tinyPng, 200, headers: const <String, String>{'content-type': 'image/png'});
      }

      Object body = const <String, Object?>{'ok': true};
      switch (req.url.path) {
        case '/prefs':
          body = const <String, Object?>{
            'theme': 'dia',
            'font_family': 'Ubuntu Sans Mono',
            'font_size': 28,
            'fonts': <Object?>[
              <String, Object?>{'family': 'Ubuntu Sans Mono', 'label': 'Ubuntu Sans Mono'},
              <String, Object?>{'family': 'Iosevka Term', 'label': 'Iosevka Term'},
            ],
          };
        case '/conf':
          body = const <String, Object?>{'CC_LANG': 'es', 'VOLUME': '50'};
        case '/notices/prefs':
          body = const <String, Object?>{'muted': false};
        case '/tmux-mouse':
          body = const <String, Object?>{'mouse': 'on'};
        case '/api/system-health':
          body = <String, Object?>{
            'ok': true,
            'doctor': const <String, Object?>{
              'timestamp': '2026-12-23T12:16:30',
              'startup': <String, Object?>{'summary': <String, Object?>{'claude_24h_n': 2, 'claude_24h_median': 48000}},
              'skills': <String, Object?>{'summary': <String, Object?>{'count': 10, 'est_tokens': 2500}},
              'runtime': <String, Object?>{'summary': <String, Object?>{'sqlite_mb': 23.6, 'top_procs': <Object?>[]}},
              'mcps': <String, Object?>{'issues': <Object?>[]},
              'issues': <Object?>[],
              'performance': <String, Object?>{
                'ok': true,
                'issues': <Object?>[],
                'summary': <String, Object?>{
                  'cc_app_rss_mb': 511.5,
                  'cc_app_pss_mb': 291.9,
                  'cc_app_cpu': 0.0,
                  'dash_rss_mb': 139.5,
                  'dash_cpu': 1.5,
                  'webkit_web_count': 0,
                  'webkit_net_count': 0,
                  'cache_total_mb': 0.6,
                  'lag_log_mb': 0.3,
                },
              },
            },
            'guards': const <String, Object?>{
              'warnTokens': 220000,
              'popupTokens': 350000,
              'criticalTokens': 420000,
              'coldCacheMinTokens': 150000,
              'coldCacheIdleSecs': 300,
              'sleepGuardEnabled': false,
              'spill': <String, Object?>{'enabled': true, 'thresholdBytes': 8192, 'fileCount': 2, 'totalBytes': 12000},
              'handoffs': <Object?>[],
            },
            'hubApproval': <String, Object?>{
              'protectedRules': const <Object?>[
                <String, Object?>{'scope': 'Mensajería', 'patterns': 'send_*'},
              ],
              'live': <String, Object?>{
                'pending': <Object?>[
                  for (int i = 1; i <= 10; i++)
                    <String, Object?>{
                      'id': 'ha-pend-$i',
                      'server': 'whatsapp',
                      'tool': 'send_message_$i',
                      'argsPreview': 'to=contacto_$i',
                      'status': 'pending',
                    },
                ],
                'history': const <Object?>[],
              },
            },
            'auditors': const <String, Object?>{
              'last7d': <String, Object?>{'runs': 10, 'ok_pct': 90.0, 'tokens_total': 15000},
              'last30d': <String, Object?>{'runs': 40, 'ok_pct': 92.0, 'tokens_total': 55000},
              'timers': <Object?>[],
              'history': <Object?>[],
            },
          };
        case '/api/hub/approval-decide':
          body = const <String, Object?>{'ok': true};
        case '/news/editions':
          body = const <String, Object?>{
            'latest': '2026-12-23@09:00',
            'editions': <Object?>[
              <String, Object?>{'id': '2026-12-23@09:00'},
            ],
          };
        case '/news/edition':
          body = const <String, Object?>{
            'edition': <String, Object?>{'id': '2026-12-23@09:00', 'sourceCount': 2},
            'stories': <Object?>[
              <String, Object?>{
                'id': 501,
                'title': 'Noticia de prueba QA',
                'summary': 'Resumen corto.',
                'sources': <Object?>[
                  <String, Object?>{'id': 77, 'title': 'Fuente original', 'url': 'https://example.com'},
                ],
              },
            ],
          };
        case '/news/source':
          translatePolls++;
          body = <String, Object?>{
            'id': 77,
            'title': 'Fuente original',
            'capture': const <String, Object?>{
              'blocks': <Object?>[<String, Object?>{'text': 'Original English text'}],
            },
            if (translatePolls >= 3)
              'translation': const <String, Object?>{'state': 'done', 'text': 'Texto traducido completo'}
            else if (translatePolls == 2)
              'translation': const <String, Object?>{'state': 'running'},
          };
        case '/news/translate':
          body = const <String, Object?>{'translation': <String, Object?>{'state': 'running'}};
        case '/news/chat':
          if (req.method == 'POST') {
            body = const <String, Object?>{
              'messages': <Object?>[
                <String, Object?>{'id': 1, 'role': 'user', 'text': 'Pregunta'},
                <String, Object?>{'id': 2, 'role': 'assistant', 'state': 'pending', 'text': ''},
              ],
            };
          } else {
            chatPolls++;
            body = <String, Object?>{
              'messages': chatPolls >= 2
                  ? const <Object?>[
                      <String, Object?>{'id': 1, 'role': 'user', 'text': 'Pregunta'},
                      <String, Object?>{'id': 2, 'role': 'assistant', 'state': 'done', 'text': 'Respuesta lista tras polling.'},
                    ]
                  : const <Object?>[],
            };
          }
        case '/news/notes':
          body = const <String, Object?>{
            'notes': <Object?>[
              <String, Object?>{
                'id': 9,
                'storyId': 501,
                'editionId': '2026-12-23@09:00',
                'storyTitle': 'Noticia de prueba QA',
                'text': 'Recordar probar salto',
              },
            ],
          };
        case '/pane-extensions':
          extPolls++;
          body = <String, Object?>{
            'ok': true,
            'revision': 4,
            'conversationId': 'c-1',
            'busy': true,
            'operation': <String, Object?>{'operationId': 'op-1', 'pending': extPolls < 2},
            'templates': const <Object?>[<String, Object?>{'id': 't1', 'name': 'Minimal'}],
            'inventory': const <String, Object?>{
              'mcps': <Object?>[
                <String, Object?>{'id': 'm1', 'name': 'comandos', 'enabled': true, 'size': <String, Object?>{'tokens': 200}},
              ],
              'skills': <Object?>[],
            },
            'desired': const <String, Object?>{'mcps': <String, Object?>{'m1': true}, 'skills': <String, Object?>{}},
            'usage': const <String, Object?>{'counts': <String, Object?>{'mcps': <String, Object?>{'m1': null}, 'skills': <String, Object?>{}}},
          };
        case '/ssh':
          body = const <Object?>[
            <String, Object?>{'host': 'vps1', 'hostname': '10.0.0.1', 'user': 'root', 'port': 2222},
          ];
        case '/ssh-add':
          body = sshAddShouldFail
              ? const <String, Object?>{'ok': false, 'error': 'Alias duplicado'}
              : const <String, Object?>{'ok': true};
        case '/remote-state':
          body = const <String, Object?>{
            'remoteOn': true,
            'webtermOn': true,
            'host': 'nodo-01.ts.net',
            'urls': <String, Object?>{'dashboard': 'https://nodo-01.ts.net/?token=xyz'},
          };
      }
      return http.Response(jsonEncode(body), 200, headers: const <String, String>{'content-type': 'application/json'});
    });

    final MemoryCredentialStore cred = MemoryCredentialStore()
      ..value = const PairedServer(host: '127.0.0.1', port: 4777, scheme: 'http', token: 'tok');
    final Connection conn = Connection(cred, apiFactory: (PairedServer s) => ComandosApi(s, client: client));
    await tester.runAsync(() => conn.load());
    sl.register<Connection>(conn);
    sl.register<AppVisibility>(AppVisibility());

    // 2. Settings Tab 3 (Terminal) narrow stacked layout with 28px font (zero overflow)
    await tester.binding.setSurfaceSize(const Size(640, 720));
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.dia.toThemeData(),
        home: const Scaffold(body: SettingsDialog(initialTab: 2)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('term-live-preview')), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 3. Settings Tab 5 (Health): Card 2 Flutter Nativo + Card 4 untruncated 10 pending MCP approvals + Approve/Deny
    await tester.binding.setSurfaceSize(const Size(1280, 840));
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: const Scaffold(body: SettingsDialog(initialTab: 4)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Cliente activo: Flutter Nativo (0 WebKit)'), findsOneWidget);
    final Finder healthScroll = find
        .descendant(of: find.byKey(const ValueKey<String>('settings-tab-health')), matching: find.byType(Scrollable))
        .first;
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey<String>('health-mcp-pending-list')),
      250,
      scrollable: healthScroll,
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('health-mcp-approve-ha-pend-1')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('health-mcp-deny-ha-pend-1')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('health-mcp-approve-ha-pend-1')));
    await tester.pumpAndSettle();
    final _RecordedReq approveReq = recorded.lastWhere((_RecordedReq r) => r.path == '/api/hub/approval-decide');
    expect(approveReq.body, const <String, Object?>{'id': 'ha-pend-1', 'decision': 'approve'});

    // Scroll inner pending list to verify item #10 is NOT truncated
    final Finder pendingScroll = find
        .descendant(of: find.byKey(const ValueKey<String>('health-mcp-pending-list')), matching: find.byType(Scrollable))
        .first;
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey<String>('health-mcp-deny-ha-pend-10')),
      180,
      scrollable: pendingScroll,
    );
    await tester.ensureVisible(find.byKey(const ValueKey<String>('health-mcp-deny-ha-pend-10')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('health-mcp-deny-ha-pend-10')));
    await tester.pumpAndSettle();
    final _RecordedReq denyReq = recorded.lastWhere((_RecordedReq r) => r.path == '/api/hub/approval-decide');
    expect(denyReq.body, const <String, Object?>{'id': 'ha-pend-10', 'decision': 'deny'});

    // 4. News Reader narrow split (480px) + Ir a la noticia + async translate & chat polling
    await tester.binding.setSurfaceSize(const Size(480, 760));
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: Scaffold(
          body: NewsReaderPane(showTerminalSplit: true, onToggleTerminalSplit: () {}, onClose: () {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('news-view-notes')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('news-note-goto-9')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('news-note-goto-9')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('news-story-panel')), findsOneWidget);
    // Translate async running -> done via polling
    await tester.tap(find.byKey(const ValueKey<String>('news-story-tab-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('news-translate-src-77')));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Texto traducido completo'), findsOneWidget);
    // Chat async pending -> done via polling
    await tester.tap(find.byKey(const ValueKey<String>('news-story-tab-2')));
    await tester.pump();
    await tester.enterText(find.byKey(const ValueKey<String>('news-chat-input')), 'Pregunta');
    await tester.tap(find.byKey(const ValueKey<String>('news-chat-send')));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Respuesta lista tras polling.'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // 5. Extensions Shelf docked at 320px height + Plantillas form open + op.pending poll resolves
    await tester.binding.setSurfaceSize(const Size(900, 320));
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: const Scaffold(
          body: ExtensionsShelfDialog(session: 'term-1', pane: '%1', docked: true),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.byKey(const ValueKey<String>('ext-template-toggle')));
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('ext-template-name-input')), findsOneWidget);
    // Wait for op.pending poll to resolve
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Aplicando…'), findsNothing);
    expect(tester.takeException(), isNull);

    // 6. Servers Manager: integer port parsed + form reset ONLY on ok:true
    await tester.binding.setSurfaceSize(const Size(800, 640));
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: const Scaffold(body: ServersManagerDialog()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('root@10.0.0.1:2222'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('servers-add-btn')));
    await tester.pump();
    await tester.enterText(find.byKey(const ValueKey<String>('server-host-input')), 'dup');
    await tester.enterText(find.byKey(const ValueKey<String>('server-hostname-input')), '10.0.0.9');
    await tester.tap(find.byKey(const ValueKey<String>('server-save-btn')));
    await tester.pumpAndSettle();
    // Form MUST stay open and preserve entered fields when ok:false
    expect(find.byKey(const ValueKey<String>('servers-form')), findsOneWidget);
    expect(find.text('Alias duplicado'), findsOneWidget);
    expect(find.text('10.0.0.9'), findsOneWidget);
    // Retry with ok:true -> closes form
    sshAddShouldFail = false;
    await tester.tap(find.byKey(const ValueKey<String>('server-save-btn')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('servers-form')), findsNothing);
    expect(find.text('Servidor «dup» guardado.'), findsOneWidget);

    // 7. Remote/QR copy toast
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: const Scaffold(body: RemoteQrDialog()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Host Tailscale: nodo-01.ts.net'), findsOneWidget);
    await tester.tap(find.byTooltip('Copiar URL Tablero'));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('Copiado: URL Tablero'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
  });
}
