import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:comandos_mobile/core/api/api_client.dart';
import 'package:comandos_mobile/core/config/credential_store.dart';
import 'package:comandos_mobile/core/config/paired_server.dart';
import 'package:comandos_mobile/core/connection.dart';
import 'package:comandos_mobile/core/locator.dart';
import 'package:comandos_mobile/core/outbox/drafts.dart';
import 'package:comandos_mobile/core/outbox/message_transport.dart';
import 'package:comandos_mobile/core/outbox/outbox.dart';
import 'package:comandos_mobile/core/outbox/outbox_store.dart';
import 'package:comandos_mobile/core/platform/desktop_env.dart';
import 'package:comandos_mobile/core/polling/app_visibility.dart';
import 'package:comandos_mobile/features/chat/session_view.dart';
import 'package:comandos_mobile/features/desktop/desktop_shell.dart';
import 'package:comandos_mobile/features/desktop/native_terminal_pane.dart';
import 'package:comandos_mobile/features/shell/shell_controller.dart';
import 'package:comandos_mobile/ui/palettes.dart';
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

class _FakePty implements DesktopPtyHandle {
  final StreamController<Uint8List> _out = StreamController<Uint8List>.broadcast();
  final Completer<int> _exit = Completer<int>();
  final List<String> written = <String>[];
  bool killed = false;

  void emit(String text) {
    if (!_out.isClosed) _out.add(Uint8List.fromList(utf8.encode(text)));
  }

  void completeExit(int code) {
    if (!_out.isClosed) unawaited(_out.close());
    if (!_exit.isCompleted) _exit.complete(code);
  }

  @override
  Stream<Uint8List> get output => _out.stream;

  @override
  Future<int> get exitCode => _exit.future;

  @override
  void write(Uint8List data) {
    written.add(utf8.decode(data));
  }

  @override
  void resize(int rows, int cols) {}

  @override
  void kill() {
    killed = true;
    if (!_out.isClosed) unawaited(_out.close());
    if (!_exit.isCompleted) _exit.complete(0);
  }
}

void main() {
  test('LocalDesktopCredentialStore auto-reads dash-token and targets http://127.0.0.1:4777', () async {
    final Directory tmp = await Directory.systemTemp.createTemp('comandos-desk-token-');
    try {
      final File tokenFile = File('${tmp.path}/dash-token');
      await tokenFile.writeAsString('secret-local-token-42\n');
      final LocalDesktopCredentialStore store = LocalDesktopCredentialStore(tokenFilePath: tokenFile.path);
      final PairedServer? server = await store.load();
      expect(server, isNotNull);
      expect(server!.baseUri.toString(), 'http://127.0.0.1:4777');
      expect(server.token, 'secret-local-token-42');
      expect(server.toString(), isNot(contains('secret-local-token-42')));
    } finally {
      await tmp.delete(recursive: true);
    }
  });

  test('DesktopPalette includes all 9 palettes (including Ubuntu) with valid Material, xterm & WCAG helpers', () {
    expect(DesktopPalette.all.length, 9);
    expect(
      DesktopPalette.all.map((DesktopPalette p) => p.id).toList(),
      <String>['noche', 'dia', 'calido', 'termius', 'bruno', 'superglass', 'neon', 'contraste', 'ubuntu'],
    );
    for (final DesktopPalette p in DesktopPalette.all) {
      final ThemeData theme = p.toThemeData();
      expect(theme.extension<DesktopPalette>()?.id, p.id);
      expect(theme.brightness, p.brightness);
      final termTheme = p.toTerminalTheme();
      expect(termTheme.cursor, p.brand);
      expect(wcagContrastRatio(p.text, p.bg), greaterThanOrEqualTo(4.5));
    }
    expect(wcagBadge(7.5), 'AAA');
    expect(wcagBadge(4.6), 'AA');
    expect(wcagBadge(3.2), 'AA Grande');
    expect(wcagBadge(1.8), 'Bajo');
  });

  group('DesktopShell widget', () {
    late Directory tmpDir;
    late Connection connection;
    late Outbox outbox;
    late DraftStore drafts;
    late List<String> postedPaths;
    late List<_FakePty> spawnedPtys;
    late bool termPermAlive;

    setUp(() async {
      sl.reset();
      DesktopPaletteController.instance.resetForTest();
      tmpDir = await Directory.systemTemp.createTemp('comandos-desk-shell-');
      postedPaths = <String>[];
      spawnedPtys = <_FakePty>[];
      termPermAlive = true;

      final http.Client mockHttp = MockClient((http.Request req) async {
        final String p = req.url.path;
        if (req.method == 'POST') postedPaths.add(p);
        Object body = const <String, Object?>{'ok': true};
        if (p == '/session-feed') {
          body = <String, Object?>{
            'now': 1700000100.0,
            'sessions': <Object?>[
              <String, Object?>{
                'session': 'local',
                'label': '⌂ local',
                'state': 'work',
                'unread': false,
                'ts': 1700000090.0,
                'pane': '%1',
                'agent': 'claude',
                'model': 'claude-sonnet-4',
                'reply': 'Compilando Flutter desktop…',
                'workSince': 1700000040.0,
              },
              if (termPermAlive)
                <String, Object?>{
                  'session': 'term-perm',
                  'label': 'pagos',
                  'state': 'ask',
                  'unread': true,
                  'ts': 1700000050.0,
                  'pane': '%2',
                  'agent': 'claude',
                  'model': 'claude-opus-4',
                  'reply': '¿Ejecutar migración?',
                  'ask': <String, Object?>{
                    'sig': 'sig1',
                    'question': '¿Permitir comando?',
                    'options': <Object?>[
                      <String, Object?>{'row': 0, 'key': '1', 'label': 'Sí, continuar'},
                    ],
                  },
                },
            ],
          };
        } else if (p == '/tabs') {
          body = <Object?>[
            <String, Object?>{'session': 'local', 'label': '⌂ local', 'closable': false},
            if (termPermAlive) <String, Object?>{'session': 'term-perm', 'label': 'pagos', 'closable': true},
          ];
        } else if (p == '/prefs') {
          body = <String, Object?>{'favorites': <String>[]};
        } else if (p == '/chat/transcript') {
          body = <String, Object?>{
            'token': 't1',
            'pane': '%1',
            'agent': 'claude',
            'messages': <Object?>[
              <String, Object?>{'role': 'user', 'text': 'Hola escritorio'},
              <String, Object?>{'role': 'assistant', 'text': 'Todo listo en **Flutter Desktop**.'},
            ],
          };
        } else if (p == '/panes') {
          body = <Object?>[
            <String, Object?>{'pane': '%1', 'agent': 'claude', 'model': 'claude-sonnet-4'},
          ];
        } else if (p == '/usage/state') {
          body = <String, Object?>{
            'totals': <String, Object?>{'total_tokens': 18500000000},
            'providers': <Object?>[
              <String, Object?>{'provider': 'claude', 'total_tokens': 17000000000, 'active_panes': 4},
              <String, Object?>{'provider': 'agy', 'total_tokens': 1500000000, 'active_panes': 2},
            ],
          };
        } else if (p == '/analytics/week') {
          body = <String, Object?>{
            'accounts': <Object?>[
              <String, Object?>{
                'id': 'claude:main',
                'provider': 'claude',
                'cli': 'Claude',
                'alias': 'main',
                'color': '#8B7CFF',
                'week': 12,
                'left': '3d 2h',
              },
            ],
          };
        } else if (p == '/accounts') {
          body = <String, Object?>{
            'harness': 'claude',
            'accounts': <Object?>[
              <String, Object?>{
                'alias': 'main',
                'identity': 'dev@example.com',
                'selectable': true,
                'limits': <Object?>[
                  <String, Object?>{'label': 'semana', 'percent': 12},
                ],
              },
            ],
          };
        } else if (p == '/ssh') {
          body = <Object?>[
            <String, Object?>{'host': 'dev-box', 'hostname': '10.0.0.2', 'user': 'root'},
            <String, Object?>{'host': 'eacc', 'hostname': '10.0.0.3', 'user': 'root'},
          ];
        } else if (p == '/ssh-connect') {
          body = <String, Object?>{'ok': true, 'session': 'ssh-dev-box', 'connected': true};
        }
        return http.Response(
          jsonEncode(body),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      });

      final MemoryCredentialStore cred = MemoryCredentialStore()
        ..value = const PairedServer(host: '127.0.0.1', port: 4777, scheme: 'http', token: 'tok');
      connection = Connection(cred, apiFactory: (PairedServer s) => ComandosApi(s, client: mockHttp));
      await connection.load();
      outbox = Outbox(
        store: FileOutboxStore('${tmpDir.path}/outbox.json'),
        transport: ApiMessageTransport(() => connection.api),
      );
      await outbox.load();
      drafts = DraftStore('${tmpDir.path}/drafts.json');
      await drafts.load();

      sl
        ..register<AppVisibility>(AppVisibility())
        ..register<Connection>(connection)
        ..register<Outbox>(outbox)
        ..register<DraftStore>(drafts);
    });

    tearDown(() async {
      sl.reset();
      DesktopPaletteController.instance.resetForTest();
      await tmpDir.delete(recursive: true);
    });

    Widget wrapShell({int liveSurfaceCap = 4}) {
      return ValueListenableBuilder<DesktopPalette>(
        valueListenable: DesktopPaletteController.instance,
        builder: (BuildContext context, DesktopPalette pal, Widget? _) => MaterialApp(
          theme: pal.toThemeData(),
          home: DesktopShell(
            store: _MemShellStore(),
            liveSurfaceCap: liveSurfaceCap,
            ptyStarter: ({required String session, required int rows, required int cols}) {
              final _FakePty pty = _FakePty();
              spawnedPtys.add(pty);
              return pty;
            },
          ),
        ),
      );
    }

    testWidgets('renders live sessions, switches palettes, tabs, consumos, servidores & native PTY terminal',
        (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1440, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(wrapShell());
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump(const Duration(milliseconds: 200));

      // Top bar + pinned Te espera + sessions loaded
      expect(find.text('TE ESPERA · 1'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('desktop-row-local')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('desktop-row-term-perm')), findsOneWidget);

      // Search filters session rows
      await tester.enterText(find.byKey(const ValueKey<String>('desktop-session-search')), 'pagos');
      await tester.pump();
      expect(find.byKey(const ValueKey<String>('desktop-row-term-perm')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('desktop-row-local')), findsNothing);
      await tester.enterText(find.byKey(const ValueKey<String>('desktop-session-search')), '');
      await tester.pump();

      // Switch palette ("paletitas") via Ajustes › Temas (no invented top-bar theme dropdown)
      await tester.tap(find.byKey(const ValueKey<String>('desktop-top-settings')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byKey(const ValueKey<String>('settings-nav-themes')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.byKey(const ValueKey<String>('theme-card-dia')));
      await tester.pump();
      expect(DesktopPaletteController.instance.value.id, 'dia');

      await tester.tap(find.byKey(const ValueKey<String>('theme-card-superglass')));
      await tester.pump();
      expect(DesktopPaletteController.instance.value.id, 'superglass');

      await tester.tap(find.byKey(const ValueKey<String>('settings-close-btn')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      // Consumos tab shows live /usage/state + quota bar + /accounts switcher
      await tester.tap(find.byKey(const ValueKey<String>('desktop-sb-consumos')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('USO VIVO · TOKENS'), findsOneWidget);
      expect(find.text('18.5B'), findsOneWidget);
      expect(find.textContaining('Claude · main'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('desktop-switch-acc-main')), findsOneWidget);

      // Servidores tab shows live /ssh hosts
      await tester.tap(find.byKey(const ValueKey<String>('desktop-sb-servidores')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey<String>('desktop-ssh-dev-box')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('desktop-ssh-eacc')), findsOneWidget);

      // The tabs are one compact row: ‹ › and the «▾ N» switcher sit next to
      // it, and the old rows/row layout toggle is gone.
      expect(find.byKey(const ValueKey<String>('desktop-tab-prev')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('desktop-tab-next')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('desktop-tab-switcher')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('desktop-tabs-layout-toggle')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('desktop-tabs-grid')), findsNothing);

      // Toggle to Native Terminal mode via Zone A action button (pure Flutter/GPU xterm + PTY, zero WebView!)
      await tester.tap(find.byKey(const ValueKey<String>('desktop-mode-toggle')));
      await tester.pump(const Duration(milliseconds: 150));
      expect(find.byType(NativeTerminalPane), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('desktop-term-vista')), findsOneWidget);
      expect(spawnedPtys, hasLength(1));

      // Live terminal prefs & palette changes immediately update NativeTerminalPane
      DesktopPaletteController.instance.setTerminalPrefs(
        DesktopPaletteController.instance.terminalPrefs.value.copyWith(fontSize: 16, opacity: 0.9),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);

      // Stream live ANSI output into xterm and switch VISTA preset
      spawnedPtys.first.emit('\x1b[32mhello-pty\x1b[0m\r\n');
      await tester.pump(const Duration(milliseconds: 100));
      // VISTA is one compact control in the pane header row: open its menu, pick a preset.
      await tester.tap(find.byKey(const ValueKey<String>('desktop-term-vista')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.byKey(const ValueKey<String>('desktop-vista-studio')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      // Back to Chat: the terminal is a recent surface, so it stays mounted
      // (hidden) with its PTY attached instead of being torn down.
      await tester.tap(find.byKey(const ValueKey<String>('desktop-mode-toggle')));
      await tester.pump(const Duration(milliseconds: 150));
      expect(spawnedPtys.first.killed, isFalse);
      expect(find.byType(NativeTerminalPane), findsNothing);
      expect(find.byType(NativeTerminalPane, skipOffstage: false), findsOneWidget);

      // …and Terminal again shows that same pane: no second attach.
      await tester.tap(find.byKey(const ValueKey<String>('desktop-mode-toggle')));
      await tester.pump(const Duration(milliseconds: 150));
      expect(find.byType(NativeTerminalPane), findsOneWidget);
      expect(spawnedPtys, hasLength(1));
      expect(spawnedPtys.first.killed, isFalse);

      // Clean unmount: the kept surfaces are disposed, PTY included.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(spawnedPtys.first.killed, isTrue);
    });

    testWidgets('keeps recent surfaces alive under a strict LRU cap and disposes the evicted PTY',
        (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1440, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(wrapShell(liveSurfaceCap: 2));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump(const Duration(milliseconds: 200));

      // Chat of the first session, then its terminal: two surfaces, at the cap.
      await tester.tap(find.byKey(const ValueKey<String>('desktop-mode-toggle')));
      await tester.pump(const Duration(milliseconds: 150));
      expect(spawnedPtys, hasLength(1));
      expect(find.byType(NativeTerminalPane), findsOneWidget);

      // Another session in terminal mode: a third surface. The least recent
      // one (the first chat) goes; both terminals stay attached.
      await tester.tap(find.byKey(const ValueKey<String>('desktop-row-term-perm')));
      await tester.pump(const Duration(milliseconds: 150));
      expect(spawnedPtys, hasLength(2));
      expect(spawnedPtys[0].killed, isFalse);
      expect(spawnedPtys[1].killed, isFalse);
      expect(find.byType(NativeTerminalPane), findsOneWidget);
      expect(find.byType(NativeTerminalPane, skipOffstage: false), findsNWidgets(2));
      expect(find.byType(SessionView, skipOffstage: false), findsNothing);

      // Its chat: a third surface again. Now the first terminal is the least
      // recent: it is unmounted and its PTY killed, for real.
      await tester.tap(find.byKey(const ValueKey<String>('desktop-mode-toggle')));
      await tester.pump(const Duration(milliseconds: 150));
      expect(spawnedPtys, hasLength(2));
      expect(spawnedPtys[0].killed, isTrue);
      expect(spawnedPtys[1].killed, isFalse);
      expect(find.byType(NativeTerminalPane, skipOffstage: false), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(spawnedPtys[1].killed, isTrue);
    });

    testWidgets('auto-closes terminated terminal tab when session disappears, but keeps detached live session',
        (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1440, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(wrapShell(liveSurfaceCap: 4));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump(const Duration(milliseconds: 200));

      // Switch to terminal mode and open term-perm.
      await tester.tap(find.byKey(const ValueKey<String>('desktop-mode-toggle')));
      await tester.pump(const Duration(milliseconds: 150));
      await tester.tap(find.byKey(const ValueKey<String>('desktop-row-term-perm')));
      await tester.pump(const Duration(milliseconds: 150));
      expect(spawnedPtys, hasLength(2));

      // 1) Detach (Ctrl+B d): PTY exits 0, but session is STILL alive in /tabs & /session-feed.
      spawnedPtys[1].completeExit(0);
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('Sesión desacoplada (exit 0)'), findsOneWidget);
      expect(find.text('Reconectar'), findsOneWidget);

      // 2) Reconnect, then terminate session (disappears from /tabs & /session-feed) + PTY exits 0.
      await tester.tap(find.text('Reconectar'));
      await tester.pump(const Duration(milliseconds: 150));
      expect(spawnedPtys, hasLength(3));

      termPermAlive = false;
      spawnedPtys[2].completeExit(0);
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 250));

      // Dead tab must be evicted cleanly and focus returned to `local` (no stuck `[exited]` screen).
      expect(find.text('Sesión desacoplada (exit 0)'), findsNothing);
      expect(find.byKey(const ValueKey<String>('desktop-term:term-perm'), skipOffstage: false), findsNothing);
      expect(find.byKey(const ValueKey<String>('desktop-term:local')), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('NativeTerminalPane syncs active tmux split back to host so /exit targets the focused pane',
        (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1000, 600));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final List<String> syncedPanes = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: NativeTerminalPane(
              session: 'split-sess',
              pane: '%10',
              splitPaneCount: 2,
              canCloseSplit: true,
              ptyStarter: ({required String session, required int rows, required int cols}) => _FakePty(),
              paneGeometryLoader: (String _) async => const <TmuxPaneGeometry>[
                TmuxPaneGeometry(id: '%10', left: 0, top: 0, width: 50, height: 24, active: false),
                TmuxPaneGeometry(id: '%11', left: 51, top: 0, width: 50, height: 24, active: true),
              ],
              onTmuxActivePaneChanged: syncedPanes.add,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 2700));

      expect(syncedPanes, <String>['%11']);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });
}
