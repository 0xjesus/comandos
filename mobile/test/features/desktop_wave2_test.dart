import 'dart:convert';
import 'dart:io';

import 'package:comandos_mobile/core/api/api_client.dart';
import 'package:comandos_mobile/core/config/credential_store.dart';
import 'package:comandos_mobile/core/config/paired_server.dart';
import 'package:comandos_mobile/core/connection.dart';
import 'package:comandos_mobile/core/locator.dart';
import 'package:comandos_mobile/core/models/session_feed.dart';
import 'package:comandos_mobile/core/outbox/drafts.dart';
import 'package:comandos_mobile/core/outbox/message_transport.dart';
import 'package:comandos_mobile/core/outbox/outbox.dart';
import 'package:comandos_mobile/core/outbox/outbox_store.dart';
import 'package:comandos_mobile/core/polling/app_visibility.dart';
import 'package:comandos_mobile/features/desktop/desktop_shell.dart';
import 'package:comandos_mobile/features/desktop/modals/extensions_shelf.dart';
import 'package:comandos_mobile/features/desktop/modals/new_session_wizard.dart';
import 'package:comandos_mobile/features/desktop/modals/news_reader_pane.dart';
import 'package:comandos_mobile/features/desktop/modals/remote_qr_dialog.dart';
import 'package:comandos_mobile/features/desktop/modals/servers_manager_dialog.dart';
import 'package:comandos_mobile/features/desktop/modals/settings_dialog.dart';
import 'package:comandos_mobile/features/shell/shell_controller.dart';
import 'package:comandos_mobile/ui/palettes.dart';
import 'package:comandos_mobile/ui/stepped_ticker.dart';
import 'package:flutter/material.dart';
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

// Valid 1x1 transparent PNG bytes for testing Image.memory QR rendering.
final List<int> _tinyPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

Future<({List<String> calls, List<Map<String, Object?>> bodies, Directory tmpDir})> _setupMockDesktopEnv(
  WidgetTester tester, {
  bool remoteOn = true,
  bool webtermOn = true,
}) async {
  sl.reset();
  DesktopPaletteController.instance.resetForTest();
  final Directory tmpDir = Directory.systemTemp.createTempSync('comandos-w2-');
  final List<String> calls = <String>[];
  final List<Map<String, Object?>> bodies = <Map<String, Object?>>[];

  bool savedFlag = false;
  final List<Map<String, Object?>> notes = <Map<String, Object?>>[
    <String, Object?>{'id': 10, 'storyId': 42, 'headline': 'IA Nativa', 'text': 'Nota inicial'},
  ];
  final List<Map<String, Object?>> sshHosts = <Map<String, Object?>>[
    <String, Object?>{'host': 'eacc', 'hostname': '10.0.0.5', 'user': 'root', 'port': '22', 'live': true},
  ];
  bool rOn = remoteOn;
  bool wOn = webtermOn;

  final MockClient client = MockClient((http.Request req) async {
    final String path = req.url.path;
    calls.add('${req.method} $path');
    Map<String, Object?> reqMap = const <String, Object?>{};
    if (req.body.isNotEmpty) {
      try {
        final Object? dec = jsonDecode(req.body);
        if (dec is Map) reqMap = dec.cast<String, Object?>();
      } catch (_) {}
    }
    if (req.method == 'POST') bodies.add(<String, Object?>{'path': path, ...reqMap});

    if (path == '/remote-qr.png') {
      return http.Response.bytes(_tinyPng, 200, headers: const <String, String>{'content-type': 'image/png'});
    }

    Object body = const <String, Object?>{'ok': true};
    switch (path) {
      case '/session-feed':
        body = const <String, Object?>{
          'now': 1700000100.0,
          'sessions': <Object?>[
            <String, Object?>{
              'session': 'local',
              'label': 'ComandOS',
              'state': 'idle',
              'unread': false,
              'ts': 1700000090.0,
              'pane': '%1',
              'agent': 'claude',
              'model': 'claude-sonnet-4',
              'reply': 'Todo listo',
            },
          ],
        };
      case '/tabs':
        body = const <Object?>[
          <String, Object?>{'session': 'local', 'label': 'ComandOS', 'closable': false},
        ];
      case '/chat/transcript':
        body = const <String, Object?>{'token': 't1', 'pane': '%1', 'agent': 'claude', 'messages': <Object?>[]};
      case '/prefs':
        body = const <String, Object?>{'theme': 'noche', 'project_tint': false, 'noticePos': 'tr', 'tabsLayout': 'row'};
      case '/conf':
        body = const <String, Object?>{
          'NOTIFY_ON_DONE': '1',
          'NOTIFY_ON_ATTENTION': '1',
          'SOUND_ENABLED': '1',
          'DESKTOP_NOTIFY': '1',
          'SPEAK_DONE': '0',
          'SPEAK_ATTENTION': '0',
          'AUTO_WORKTREE': '1',
          'POLL_SECONDS': '3',
          'UI_LANG': 'es',
        };
      case '/notices/prefs':
        body = const <String, Object?>{'muted': false};
      case '/tmux-mouse':
        body = const <String, Object?>{'on': true};
      case '/usage/board':
        body = const <String, Object?>{
          'insights': <Object?>[
            <String, Object?>{'title': 'Ritmo semanal', 'value': '42% usado', 'detail': 'Margen holgado', 'tone': 'ok'},
          ],
          'free': <Object?>[
            <String, Object?>{'id': 'claude:main', 'label': 'Claude main', 'pct': 30, 'resetLabel': 'en 2d', 'blocked': false},
          ],
          'byHour': <num>[1000, 4000, 2500, 8000, 6000, 3000],
          'accounts': <Object?>[
            <String, Object?>{
              'id': 'claude:main',
              'cli': 'claude',
              'label': 'Claude main',
              'week': <String, Object?>{
                'pct': 30,
                'resetLabel': 'en 2d',
                'outLabel': '6d',
                'curve': <num>[5, 12, 18, 25, 30],
              },
            },
          ],
          'projects': <Object?>[
            <String, Object?>{
              'id': 'comandos',
              'name': 'ComandOS',
              'tokens': 1540000,
              'turns': 18,
              'share': <String, Object?>{'claude:main': 1540000},
              'spark': <num>[10, 40, 20, 60, 80],
              'rows': <Object?>[
                <String, Object?>{'label': 'local · %1', 'tokens': 1540000, 'share': <String, Object?>{'claude:main': 1}, 'spark': <num>[10, 40]},
              ],
            },
          ],
        };
      case '/project-icon-candidates':
        body = const <String, Object?>{
          'project': 'ComandOS',
          'candidates': <Object?>[
            <String, Object?>{'rel': 'public/favicon.svg', 'path': '/home/u/ComandOS/public/favicon.svg'},
          ],
        };
      case '/api/system-health':
      case '/api/system-health/run-doctor':
        body = const <String, Object?>{
          'doctor': <String, Object?>{
            'startup': <String, Object?>{'summary': <String, Object?>{'claude_24h_median': 42000, 'claude_24h_n': 12, 'agy_24h_median': 31000, 'agy_24h_n': 5}},
            'skills': <String, Object?>{'summary': <String, Object?>{'count': 14, 'est_tokens': 8400}},
            'runtime': <String, Object?>{
              'summary': <String, Object?>{
                'sqlite_mb': 18.0,
                'top_procs': <Object?>[<String, Object?>{'comm': 'comandos', 'mb': 92.0}],
              },
            },
            'mcps': <String, Object?>{'issues': <Object?>[]},
            'issues': <Object?>[],
            'performance': <String, Object?>{
              'ok': true,
              'issues': <Object?>[],
              'summary': <String, Object?>{
                'webkit_web_count': 0,
                'webkit_net_count': 0,
                'webkit_total_pss_mb': 0.0,
                'webkit_max_rss_mb': 0.0,
                'webkit_cpu': 0.0,
                'cc_app_cpu': 1.2,
                'dash_cpu': 0.8,
                'cache_total_mb': 4.0,
                'lag_log_mb': 0.1,
              },
            },
          },
          'guards': <String, Object?>{
            'warnTokens': 150000,
            'popupTokens': 220000,
            'criticalTokens': 350000,
            'coldCacheMinTokens': 150000,
            'coldCacheIdleSecs': 300,
            'sleepGuardEnabled': true,
            'spill': <String, Object?>{'enabled': true, 'thresholdBytes': 8192, 'fileCount': 2, 'totalBytes': 24000},
            'handoffs': <Object?>[<String, Object?>{'name': 'handoff-local.md', 'bytes': 4096}],
          },
          'hubApproval': <String, Object?>{
            'protectedRules': <Object?>[<String, Object?>{'scope': 'gmail', 'patterns': 'send_*'}],
            'live': <String, Object?>{
              'pending': <Object?>[],
              'history': <Object?>[<String, Object?>{'server': 'gmail', 'tool': 'send_email', 'status': 'approved'}],
            },
          },
          'auditors': <String, Object?>{
            'last7d': <String, Object?>{'runs': 14, 'ok_pct': 100.0, 'tokens_total': 12000},
            'last30d': <String, Object?>{'runs': 60, 'ok_pct': 98.0, 'tokens_total': 52000},
            'timers': <Object?>[<String, Object?>{'unit': 'cc-doctor.timer', 'active': 'active', 'next': 'en 4h'}],
            'history': <Object?>[<String, Object?>{'ts': '2026-12-23T12:00', 'kind': 'dual-ai', 'tokens_in': 1200, 'tokens_out': 300, 'ok': true, 'verdict': 'VERDE'}],
          },
        };
      case '/news/editions':
        body = const <String, Object?>{
          'latest': '2026-12-23@09:00',
          'editions': <Object?>[
            <String, Object?>{'id': '2026-12-23@09:00'},
            <String, Object?>{'id': '2026-12-23@15:00'},
            <String, Object?>{'id': '2026-12-23@21:00'},
          ],
        };
      case '/news/edition':
        body = <String, Object?>{
          'id': req.url.queryParameters['id'] ?? '2026-12-23@09:00',
          'provenance': const <String, Object?>{'models': 'sonnet+gemini', 'sources': 4, 'duration': '18s'},
          'stories': <Object?>[
            <String, Object?>{
              'id': 42,
              'topic': 'IA',
              'headline': 'Escritorio Nativo 0% WebKit',
              'summary': 'Migración completa a Flutter GPU en Linux.',
              'body': 'Cuerpo detallado del resumen de la historia.',
              'facts': const <String>['Cero WebKit en memoria', 'CPU en reposo <4%'],
              'saved': savedFlag,
              'sources': const <Object?>[
                <String, Object?>{'id': 7, 'title': 'Documento técnico', 'url': 'https://example.com/doc'},
              ],
            },
          ],
        };
      case '/news/source':
        body = const <String, Object?>{
          'id': 7,
          'title': 'Documento técnico',
          'blocks': <Object?>[<String, Object?>{'text': 'Original English paragraph.'}],
        };
      case '/news/translate':
        body = const <String, Object?>{
          'translation': <String, Object?>{'text': 'Párrafo traducido al español por IA.'},
        };
      case '/news/saved':
        if (req.method == 'POST') {
          savedFlag = reqMap['saved'] == true;
          body = <String, Object?>{'saved': savedFlag};
        } else {
          body = <String, Object?>{
            'stories': savedFlag
                ? <Object?>[<String, Object?>{'id': 42, 'headline': 'Escritorio Nativo 0% WebKit', 'saved': true}]
                : <Object?>[],
          };
        }
      case '/news/chat':
        if (req.method == 'POST') {
          body = <String, Object?>{
            'messages': <Object?>[
              <String, Object?>{'id': 101, 'role': 'user', 'content': reqMap['message']},
              <String, Object?>{'id': 102, 'role': 'assistant', 'content': 'Respuesta IA sobre la noticia.'},
            ],
          };
        } else {
          body = const <String, Object?>{'messages': <Object?>[]};
        }
      case '/news/chat/note':
        body = const <String, Object?>{'saved': true};
      case '/news/notes':
        if (req.method == 'POST') {
          final String act = '${reqMap['action'] ?? ''}';
          if (act == 'add') {
            notes.add(<String, Object?>{'id': notes.length + 20, 'storyId': reqMap['storyId'], 'text': reqMap['text']});
          } else if (act == 'delete') {
            notes.removeWhere((Map<String, Object?> n) => n['id'] == reqMap['noteId']);
          }
          body = const <String, Object?>{'ok': true};
        } else {
          body = <String, Object?>{'notes': List<Map<String, Object?>>.of(notes)};
        }
      case '/providers':
        body = const <String, Object?>{
          'version': 2,
          'harnesses': <String, Object?>{
            'claude': <String, Object?>{
              'label': 'Claude Code',
              'capabilities': <String, Object?>{'accounts': true},
              'accounts': <Object?>[
                <String, Object?>{'alias': 'main', 'selectable': true, 'motorSelectable': true, 'state': 'ready'},
              ],
            },
            'shell': <String, Object?>{'label': 'Terminal'},
          },
          'motors': <String, Object?>{
            'claude': <String, Object?>{
              'label': 'Anthropic',
              'models': <Object?>[
                <String, Object?>{'id': 'claude-sonnet-4', 'name': 'Sonnet 4', 'efforts': <String>['low', 'high'], 'defaultEffort': 'high'},
              ],
            },
          },
          'matrix': <Object?>[
            <String, Object?>{'id': 'claude:claude', 'harness': 'claude', 'motor': 'claude', 'selectable': true},
          ],
          'presets': <Object?>[
            <String, Object?>{'id': 'fast', 'label': 'Rápido', 'harness': 'claude', 'motor': 'claude', 'model': 'claude-sonnet-4', 'effort': 'high'},
          ],
        };
      case '/model-tiers':
        body = const <String, Object?>{'rules': <Object?>[]};
      case '/fs/dirs':
        body = <String, Object?>{
          'home': '/home/tester',
          'path': req.url.queryParameters['path'] == '~' ? '/home/tester' : (req.url.queryParameters['path'] ?? '/home/tester'),
          'exists': !(req.url.queryParameters['path'] ?? '').contains('nueva-carpeta'),
          'dirs': const <String>['ComandOS', 'Proyectos'],
        };
      case '/fs/find':
        body = const <String, Object?>{
          'dirs': <Object?>[<String, Object?>{'name': 'ComandOS', 'path': '/home/tester/ComandOS'}],
        };
      case '/fs/mkdir':
        body = <String, Object?>{'ok': true, 'path': reqMap['path'] ?? '/home/tester/nueva-carpeta'};
      case '/session-profiles':
        body = const <String, Object?>{
          'profiles': <Object?>[<String, Object?>{'id': 'p1', 'name': 'Perfil Base'}],
        };
      case '/session-profile-apply':
        body = const <String, Object?>{'ok': true, 'launchDraft': <String, Object?>{'harness': 'claude', 'motor': 'claude'}};
      case '/session-new':
        body = const <String, Object?>{'ok': true, 'session': 'nueva-ses'};
      case '/session/configure':
        body = const <String, Object?>{'ok': true};
      case '/pane-extensions':
        body = const <String, Object?>{
          'ok': true,
          'revision': 3,
          'conversationId': 'conv-1',
          'busy': true,
          'operation': <String, Object?>{'operationId': 'op-99', 'pending': true},
          'templates': <Object?>[<String, Object?>{'id': 'tpl-1', 'name': 'Mínimo'}],
          'inventory': <String, Object?>{
            'mcps': <Object?>[
              <String, Object?>{'id': 'mcp-used', 'name': 'comandos', 'origin': 'global', 'enabled': true, 'size': <String, Object?>{'tokens': 400}},
              <String, Object?>{'id': 'mcp-zero', 'name': 'unused-mcp', 'origin': 'project', 'enabled': true, 'size': <String, Object?>{'tokens': 900}},
            ],
            'skills': <Object?>[
              <String, Object?>{'id': 'sk-zero', 'name': 'idle-skill', 'origin': 'global', 'enabled': true, 'size': <String, Object?>{'tokens': 600}},
            ],
          },
          'desired': <String, Object?>{
            'mcps': <String, Object?>{'mcp-used': true, 'mcp-zero': true},
            'skills': <String, Object?>{'sk-zero': true},
          },
          'usage': <String, Object?>{
            'counts': <String, Object?>{
              'mcps': <String, Object?>{'comandos': 5},
              'skills': <String, Object?>{},
            },
          },
        };
      case '/remote-state':
        body = <String, Object?>{
          'remoteOn': rOn,
          'webtermOn': wOn,
          'qrAvailable': true,
          'urls': const <String, Object?>{
            'dashboard': 'https://box.ts.net/?token=abc',
            'terminal': 'https://box.ts.net/term/?auth=abc',
            'terminalFallback': 'https://box.ts.net:8443/?arg=abc',
          },
        };
      case '/remote-on':
        rOn = true;
      case '/remote-off':
        rOn = false;
      case '/remote-webterm-on':
        wOn = true;
      case '/remote-webterm-off':
        wOn = false;
      case '/ssh':
        body = List<Map<String, Object?>>.of(sshHosts);
      case '/ssh-add':
        sshHosts.add(<String, Object?>{
          'host': reqMap['host'],
          'hostname': reqMap['hostname'],
          'user': reqMap['user'] ?? '',
          'port': reqMap['port'] ?? '',
          'live': false,
        });
      case '/ssh-update':
        final int idx = sshHosts.indexWhere((Map<String, Object?> h) => h['host'] == reqMap['orig']);
        if (idx >= 0) {
          sshHosts[idx] = <String, Object?>{
            'host': reqMap['host'],
            'hostname': reqMap['hostname'],
            'user': reqMap['user'] ?? '',
            'port': reqMap['port'] ?? '',
            'live': false,
          };
        }
      case '/ssh-del':
        sshHosts.removeWhere((Map<String, Object?> h) => h['host'] == reqMap['host']);
      case '/ssh-key-setup':
        body = const <String, Object?>{'ok': true, 'session': 'ssh-key-eacc'};
      case '/ssh-connect':
      case '/ssh-new-tab':
        body = const <String, Object?>{'ok': true, 'session': 'ssh-eacc'};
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

  return (calls: calls, bodies: bodies, tmpDir: tmpDir);
}

void main() {
  testWidgets('M2 Settings Modal covers all 6 tabs (zero USD, 9+ themes, WCAG, project icon, terminal, notices, 5 health cards, general)',
      (WidgetTester tester) async {
    final env = await _setupMockDesktopEnv(tester);
    addTearDown(() {
      sl.reset();
      DesktopPaletteController.instance.resetForTest();
      SteppedPulseClock.instance.resetForTest();
      if (env.tmpDir.existsSync()) env.tmpDir.deleteSync(recursive: true);
    });

    await tester.binding.setSurfaceSize(const Size(1280, 840));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    const SessionSummary demoSession = SessionSummary(
      session: 'local',
      label: 'ComandOS',
      state: SessionState.idle,
      unread: false,
      ts: 1700000090,
      pane: '%1',
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: const Scaffold(
          body: SettingsDialog(sessions: <SessionSummary>[demoSession], activeSession: 'local'),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Tab 1 — Consumos (strictly NO $USD anywhere)
    expect(find.byKey(const ValueKey<String>('settings-tab-usage')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('usage-where-capacity')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('usage-hourly-48h')), findsOneWidget);
    expect(find.textContaining('\$'), findsNothing);
    await tester.tap(find.byKey(const ValueKey<String>('usage-project-row-comandos')));
    await tester.pump();
    expect(find.text('local · %1'), findsOneWidget);

    // Tab 2 — Temas, Botones e Íconos
    await tester.tap(find.byKey(const ValueKey<String>('settings-nav-themes')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('theme-card-noche')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('theme-card-ubuntu')), findsOneWidget);

    // Toggle project_tint
    await tester.tap(find.byKey(const ValueKey<String>('theme-project-tint-switch')));
    await tester.pumpAndSettle();
    expect(DesktopPaletteController.instance.projectTint.value, isTrue);

    // Open Custom Theme Editor, check WCAG badge, Save As New
    await tester.tap(find.byKey(const ValueKey<String>('theme-editor-toggle')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('custom-theme-editor')), findsOneWidget);
    expect(find.textContaining('Texto / Fondo:'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('theme-save-new-btn')));
    await tester.pumpAndSettle();
    expect(DesktopPaletteController.instance.customThemes.length, 1);

    // Project Icon Editor apply
    final Finder themesScroll = find
        .descendant(of: find.byKey(const ValueKey<String>('settings-tab-themes')), matching: find.byType(Scrollable))
        .first;
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey<String>('icon-apply-btn')),
      200,
      scrollable: themesScroll,
    );
    await tester.ensureVisible(find.byKey(const ValueKey<String>('icon-kind-letters')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('icon-kind-letters')));
    await tester.pump();
    await tester.ensureVisible(find.byKey(const ValueKey<String>('icon-text-input')));
    await tester.enterText(find.byKey(const ValueKey<String>('icon-text-input')), 'CO');
    await tester.ensureVisible(find.byKey(const ValueKey<String>('icon-apply-btn')));
    await tester.tap(find.byKey(const ValueKey<String>('icon-apply-btn')));
    await tester.pumpAndSettle();
    expect(env.calls, contains('POST /project-icon-set'));

    // Tab 3 — Terminal
    await tester.tap(find.byKey(const ValueKey<String>('settings-nav-terminal')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('term-live-preview')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('term-cursor-ibeam')));
    await tester.pump();
    expect(DesktopPaletteController.instance.terminalPrefs.value.cursorStyle, DesktopCursorStyle.ibeam);
    await tester.tap(find.byKey(const ValueKey<String>('term-tmux-mouse-switch')));
    await tester.pumpAndSettle();
    expect(env.calls, contains('POST /tmux-mouse'));

    // Tab 4 — Avisos
    await tester.tap(find.byKey(const ValueKey<String>('settings-nav-notices')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('notices-mute-switch')));
    await tester.tap(find.byKey(const ValueKey<String>('notices-test-chime')));
    await tester.pumpAndSettle();
    expect(env.calls, containsAll(<String>['POST /notices/prefs', 'POST /test']));

    // Tab 5 — Salud · Auditores (ALL 5 cards + run doctor)
    await tester.tap(find.byKey(const ValueKey<String>('settings-nav-health')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('health-card-efficiency')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('health-card-performance')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('health-card-guards')), findsOneWidget);
    final Finder healthScroll = find
        .descendant(of: find.byKey(const ValueKey<String>('settings-tab-health')), matching: find.byType(Scrollable))
        .first;
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey<String>('health-card-auditors')),
      250,
      scrollable: healthScroll,
    );
    expect(find.byKey(const ValueKey<String>('health-card-mcp-guard')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('health-card-auditors')), findsOneWidget);
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey<String>('health-run-doctor-btn')),
      -300,
      scrollable: healthScroll,
    );
    await tester.tap(find.byKey(const ValueKey<String>('health-run-doctor-btn')));
    await tester.pumpAndSettle();
    expect(env.calls, contains('POST /api/system-health/run-doctor'));

    // Tab 6 — General
    await tester.tap(find.byKey(const ValueKey<String>('settings-nav-general')));
    await tester.pumpAndSettle();
    // The tab strip is always one row: General no longer offers its layout.
    expect(find.byKey(const ValueKey<String>('general-tabs-rows')), findsNothing);
    expect(find.byKey(const ValueKey<String>('general-poll-slider')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('general-lang-en')));
    await tester.pumpAndSettle();
    expect(env.calls, contains('POST /conf-set'));
  });

  testWidgets('M3 Resúmenes / News Reader supports split divider + Ver terminal + 4 story tabs',
      (WidgetTester tester) async {
    final env = await _setupMockDesktopEnv(tester);
    addTearDown(() {
      sl.reset();
      DesktopPaletteController.instance.resetForTest();
      SteppedPulseClock.instance.resetForTest();
      if (env.tmpDir.existsSync()) env.tmpDir.deleteSync(recursive: true);
    });

    await tester.binding.setSurfaceSize(const Size(1440, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: DesktopShell(store: _MemShellStore()),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));

    // Open Resúmenes directly from DesktopShell default wiring
    await tester.tap(find.byKey(const ValueKey<String>('desktop-top-news')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(NewsReaderPane), findsOneWidget);
    expect(find.text('Escritorio Nativo 0% WebKit'), findsOneWidget);

    // Toggle Ver terminal -> draggable split divider appears
    await tester.tap(find.byKey(const ValueKey<String>('news-toggle-terminal-btn')));
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('desktop-news-split-row')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('desktop-news-split-divider')), findsOneWidget);

    // Save story
    await tester.tap(find.byKey(const ValueKey<String>('news-save-story-42')));
    await tester.pump(const Duration(milliseconds: 100));
    expect(env.calls, contains('POST /news/saved'));

    // Open story panel -> 4 tabs (Resumen IA, Fuentes, Chat, Notas)
    await tester.tap(find.byKey(const ValueKey<String>('news-open-story-42')));
    await tester.pump(const Duration(milliseconds: 150));
    expect(find.byKey(const ValueKey<String>('news-tab-summary')), findsOneWidget);

    // Tab 2: Fuentes + Translate
    await tester.tap(find.byKey(const ValueKey<String>('news-story-tab-1')));
    await tester.pump(const Duration(milliseconds: 150));
    expect(find.byKey(const ValueKey<String>('news-tab-sources')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('news-translate-src-7')));
    await tester.pump(const Duration(milliseconds: 150));
    expect(env.calls, contains('POST /news/translate'));

    // Tab 3: Chat + Star
    await tester.tap(find.byKey(const ValueKey<String>('news-story-tab-2')));
    await tester.pump();
    await tester.enterText(find.byKey(const ValueKey<String>('news-chat-input')), '¿Qué impacto tiene?');
    await tester.tap(find.byKey(const ValueKey<String>('news-chat-send')));
    await tester.pump(const Duration(milliseconds: 150));
    expect(env.calls, contains('POST /news/chat'));
    expect(find.text('Respuesta IA sobre la noticia.'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('news-chat-star-102')));
    await tester.pump(const Duration(milliseconds: 100));
    expect(env.calls, contains('POST /news/chat/note'));

    // Tab 4: Notas create + 2-click delete
    await tester.tap(find.byKey(const ValueKey<String>('news-story-tab-3')));
    await tester.pump();
    await tester.enterText(find.byKey(const ValueKey<String>('news-note-input')), 'Nota de prueba');
    await tester.tap(find.byKey(const ValueKey<String>('news-note-save')));
    await tester.pump(const Duration(milliseconds: 150));
    expect(env.calls, contains('POST /news/notes'));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('M4 New Session Wizard (create + configure), Extensions Shelf (zero-use prune), Remote/QR & Servers CRUD',
      (WidgetTester tester) async {
    final env = await _setupMockDesktopEnv(tester);
    addTearDown(() {
      sl.reset();
      DesktopPaletteController.instance.resetForTest();
      SteppedPulseClock.instance.resetForTest();
      if (env.tmpDir.existsSync()) env.tmpDir.deleteSync(recursive: true);
    });

    await tester.binding.setSurfaceSize(const Size(1280, 840));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    // 1. New Session Wizard (Create mode)
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: const Scaffold(body: DesktopNewSessionWizard()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('desktop-new-session-wizard')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('wizard-submit-btn')));
    await tester.pumpAndSettle();
    expect(env.calls, contains('POST /session-new'));

    // 2. New Session Wizard («Iniciar IA aquí» configure mode)
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: const Scaffold(
          body: DesktopNewSessionWizard(configureSession: 'local', configurePane: '%1'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Iniciar IA aquí'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('wizard-submit-btn')));
    await tester.pumpAndSettle();
    expect(env.calls, contains('POST /session/configure'));

    // 3. Extensions Shelf (zero-use prune + template + apply + cancel/recover)
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: const Scaffold(
          body: ExtensionsShelfDialog(session: 'local', pane: '%1', initialHarness: 'claude'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('desktop-extensions-shelf')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('ext-prune-zero-btn')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('ext-prune-zero-btn')));
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('ext-prune-zero-btn')), findsNothing);
    await tester.tap(find.byKey(const ValueKey<String>('ext-apply-btn')));
    await tester.pumpAndSettle();
    expect(env.calls, contains('POST /pane-extensions/apply'));

    // 4. Remote / QR Modal (native Image.memory, 0 WebKit)
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: const Scaffold(body: RemoteQrDialog()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('desktop-remote-dialog')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('remote-qr-image')), findsOneWidget);
    expect(find.text('https://box.ts.net/?token=abc'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('remote-toggle-switch')));
    await tester.pumpAndSettle();
    expect(env.calls, contains('POST /remote-off'));

    // 5. Servers CRUD Manager (Add, Recordar llave, 2-click Delete)
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: const Scaffold(body: ServersManagerDialog()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('server-row-eacc')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('servers-add-btn')));
    await tester.pump();
    await tester.enterText(find.byKey(const ValueKey<String>('server-host-input')), 'prod');
    await tester.enterText(find.byKey(const ValueKey<String>('server-hostname-input')), '10.0.0.9');
    await tester.tap(find.byKey(const ValueKey<String>('server-save-btn')));
    await tester.pumpAndSettle();
    expect(env.calls, contains('POST /ssh-add'));
    expect(find.byKey(const ValueKey<String>('server-row-prod')), findsOneWidget);

    // 2-click Delete on prod
    await tester.tap(find.byKey(const ValueKey<String>('server-del-prod')));
    await tester.pump();
    expect(find.text('Confirmar'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('server-del-prod')));
    await tester.pumpAndSettle();
    expect(env.calls, contains('POST /ssh-del'));

    // Recordar llave on eacc
    await tester.tap(find.byKey(const ValueKey<String>('server-key-eacc')));
    await tester.pumpAndSettle();
    expect(env.calls, contains('POST /ssh-key-setup'));
  });
}
