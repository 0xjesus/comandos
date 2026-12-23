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
}
