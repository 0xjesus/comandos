import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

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
import 'package:comandos_mobile/features/chat/session_view.dart';
import 'package:comandos_mobile/features/desktop/desktop_shell.dart';
import 'package:comandos_mobile/features/desktop/native_terminal_pane.dart';
import 'package:comandos_mobile/features/shell/shell_controller.dart';
import 'package:comandos_mobile/ui/palettes.dart';
import 'package:comandos_mobile/ui/style_prefs.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
// ignore: implementation_imports
import 'package:xterm/src/ui/painter.dart';
import 'package:xterm/xterm.dart';

class _MemShellStore implements ShellStore {
  Map<String, Object?>? data;

  @override
  Future<Map<String, Object?>?> read() async => data;

  @override
  Future<void> write(Map<String, Object?> value) async => data = value;
}

class _MemStyleStore implements StylePrefsStore {
  Map<String, Object?>? saved;

  @override
  Future<Map<String, Object?>?> read() async => saved;

  @override
  Future<void> write(Map<String, Object?> value) async => saved = value;
}

class _FakePty implements DesktopPtyHandle {
  final StreamController<Uint8List> _out = StreamController<Uint8List>.broadcast(sync: true);
  final Completer<int> _exit = Completer<int>();
  bool killed = false;

  void emit(String text) {
    if (!_out.isClosed) _out.add(Uint8List.fromList(utf8.encode(text)));
  }

  @override
  Stream<Uint8List> get output => _out.stream;

  @override
  Future<int> get exitCode => _exit.future;

  @override
  void write(Uint8List data) {}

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
  group('Multi-pane Focus vs Ver todos (Markdown + Terminal)', () {
    late Directory tmpDir;
    late Connection connection;
    late Outbox outbox;
    late DraftStore drafts;
    late List<Map<String, Object?>> terminalPaneRequests;
    late List<_FakePty> spawnedPtys;

    setUp(() async {
      sl.reset();
      DesktopPaletteController.instance.resetForTest();
      StylePrefs.resetForTest(store: _MemStyleStore());
      tmpDir = await Directory.systemTemp.createTemp('comandos-multi-pane-');
      terminalPaneRequests = <Map<String, Object?>>[];
      spawnedPtys = <_FakePty>[];

      final http.Client mockHttp = MockClient((http.Request req) async {
        final String p = req.url.path;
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
                'panes': 2,
                'agent': 'claude',
                'model': 'claude-sonnet-4',
                'reply': 'Trabajando en %1',
                'paneList': <Object?>[
                  <String, Object?>{
                    'pane': '%1',
                    'state': 'work',
                    'ts': 1700000090.0,
                    'agent': 'claude',
                    'model': 'claude-sonnet-4',
                    'accountLabel': 'main',
                    'reply': 'Respuesta en panel 1',
                  },
                  <String, Object?>{
                    'pane': '%2',
                    'state': 'idle',
                    'ts': 1700000080.0,
                    'agent': 'codex',
                    'model': 'gpt-5.3-codex',
                    'accountLabel': 'work',
                    'reply': 'Respuesta en panel 2',
                  },
                ],
              },
            ],
          };
        } else if (p == '/tabs') {
          body = <Object?>[
            <String, Object?>{'session': 'local', 'label': '⌂ local', 'closable': false},
          ];
        } else if (p == '/prefs') {
          body = <String, Object?>{'favorites': <String>[]};
        } else if (p == '/panes') {
          body = <Object?>[
            <String, Object?>{'pane': '%1', 'agent': 'claude', 'model': 'claude-sonnet-4', 'active': true},
            <String, Object?>{'pane': '%2', 'agent': 'codex', 'model': 'gpt-5.3-codex', 'active': false},
          ];
        } else if (p == '/chat/transcript') {
          final String pane = req.url.queryParameters['pane'] ?? '%1';
          body = <String, Object?>{
            'token': 'tok-$pane',
            'pane': pane,
            'agent': pane == '%2' ? 'codex' : 'claude',
            'messages': <Object?>[
              <String, Object?>{'role': 'user', 'text': 'Pregunta en $pane'},
              <String, Object?>{'role': 'assistant', 'text': 'Contenido exclusivo de $pane'},
            ],
          };
        } else if (p == '/terminal-panes') {
          final Map<String, Object?> decoded = (jsonDecode(req.body) as Map<String, Object?>);
          terminalPaneRequests.add(decoded);
          final String action = (decoded['action'] as String?) ?? 'list';
          body = <String, Object?>{
            'ok': true,
            if (action == 'select' && decoded.containsKey('zoom')) 'zoomed': decoded['zoom'],
            if (action == 'zoom') 'zoomed': true,
            if (action == 'unzoom') 'zoomed': false,
            'panes': <Object?>[
              <String, Object?>{'id': '%1', 'identity': 'id-1', 'active': true, 'left': 0, 'top': 0, 'width': 60, 'height': 30},
              <String, Object?>{'id': '%2', 'identity': 'id-2', 'active': false, 'left': 61, 'top': 0, 'width': 60, 'height': 30},
            ],
          };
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
      StylePrefs.resetForTest(store: _MemStyleStore());
      await tmpDir.delete(recursive: true);
    });

    Widget wrapShell() {
      return ValueListenableBuilder<DesktopPalette>(
        valueListenable: DesktopPaletteController.instance,
        builder: (BuildContext _, DesktopPalette pal, Widget? _) => MaterialApp(
          theme: pal.toThemeData(),
          home: DesktopShell(
            store: _MemShellStore(),
            ptyStarter: ({required String session, required int rows, required int cols}) {
              final _FakePty pty = _FakePty();
              spawnedPtys.add(pty);
              return pty;
            },
          ),
        ),
      );
    }

    testWidgets('Markdown defaults to Focus mode (1 pane) and toggles Ver todos side-by-side with locked panes',
        (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1440, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(wrapShell());
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 250));

      // Focus mode by default: sub-tabs + «Ver todos (2)» button, 1 SessionView, no multi-grid.
      expect(find.byKey(const ValueKey<String>('desktop-pane-subtabs')), findsOneWidget);
      final Finder toggle = find.byKey(const ValueKey<String>('desktop-panes-all-toggle'));
      expect(toggle, findsOneWidget);
      expect(find.text('Ver todos (2)'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('desktop-md-multi-grid')), findsNothing);
      expect(find.byType(SessionView), findsOneWidget);

      // Toggle «Ver todos» ON -> side-by-side locked Markdown cells for %1 and %2.
      await tester.tap(toggle);
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.text('Solo uno'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('desktop-md-multi-grid')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('desktop-md-multi-cell-%1')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('desktop-md-multi-cell-%2')), findsOneWidget);
      final List<SessionView> views = tester.widgetList<SessionView>(find.byType(SessionView)).toList();
      expect(views, hasLength(2));
      expect(views.every((SessionView v) => v.lockToInitialPane), isTrue);
      expect(views.map((SessionView v) => v.initialPane).toSet(), <String>{'%1', '%2'});
      expect(tester.takeException(), isNull);

      // Toggle back to Focus mode («Solo uno» -> «Ver todos (2)»).
      await tester.tap(toggle);
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.byKey(const ValueKey<String>('desktop-md-multi-grid')), findsNothing);
      expect(find.text('Ver todos (2)'), findsOneWidget);
      expect(find.byType(SessionView), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('Terminal defaults to Focus mode (tmux zoom: true), switches zoomed pane, and unzooms on Ver todos',
        (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1440, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(wrapShell());
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 250));

      // Switch to Terminal mode while Focus mode is active.
      await tester.tap(find.byKey(const ValueKey<String>('desktop-mode-toggle')));
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 250));

      final NativeTerminalPane termPane = tester.widget<NativeTerminalPane>(find.byType(NativeTerminalPane));
      expect(termPane.showAllPanes, isFalse);
      expect(find.text('Ver todos (2)'), findsOneWidget);

      List<Map<String, Object?>> selectCalls() =>
          terminalPaneRequests.where((Map<String, Object?> r) => r['action'] == 'select').toList();

      expect(selectCalls(), isNotEmpty);
      expect(selectCalls().last['pane'], '%1');
      expect(selectCalls().last['zoom'], isTrue);

      // Click sub-tab %2 while in Terminal Focus mode -> focuses %2 and keeps tmux zoomed.
      terminalPaneRequests.clear();
      await tester.tap(find.byKey(const ValueKey<String>('desktop-subtab-%2')));
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 250));

      expect(selectCalls(), isNotEmpty);
      expect(selectCalls().last['pane'], '%2');
      expect(selectCalls().last['zoom'], isTrue);

      // Click «Ver todos (2)» -> showAllPanes becomes true and tmux unzooms (`zoom: false`).
      terminalPaneRequests.clear();
      await tester.tap(find.byKey(const ValueKey<String>('desktop-panes-all-toggle')));
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 250));

      expect(tester.widget<NativeTerminalPane>(find.byType(NativeTerminalPane)).showAllPanes, isTrue);
      expect(find.text('Solo uno'), findsOneWidget);
      expect(selectCalls(), isNotEmpty);
      expect(selectCalls().last['zoom'], isFalse);

      // Click «Solo uno» -> back to Focus mode (`zoom: true`).
      terminalPaneRequests.clear();
      await tester.tap(find.byKey(const ValueKey<String>('desktop-panes-all-toggle')));
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 250));

      expect(tester.widget<NativeTerminalPane>(find.byType(NativeTerminalPane)).showAllPanes, isFalse);
      expect(selectCalls(), isNotEmpty);
      expect(selectCalls().last['zoom'], isTrue);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });

  group('Turbo xterm (ligatures, run-batching painter & PTY frame coalescing)', () {
    setUp(() {
      sl.reset();
      DesktopPaletteController.instance.resetForTest();
      StylePrefs.resetForTest(store: _MemStyleStore());
    });

    tearDown(() {
      sl.reset();
      DesktopPaletteController.instance.resetForTest();
      StylePrefs.resetForTest(store: _MemStyleStore());
    });

    test('TerminalStyle exposes hasLigatures and compares fontFeatures in equality/hashCode', () {
      const TerminalStyle on = TerminalStyle(
        fontSize: 13,
        fontFeatures: <ui.FontFeature>[ui.FontFeature('liga', 1), ui.FontFeature('calt', 1)],
      );
      const TerminalStyle off = TerminalStyle(
        fontSize: 13,
        fontFeatures: <ui.FontFeature>[ui.FontFeature('liga', 0), ui.FontFeature('calt', 0)],
      );
      const TerminalStyle onCopy = TerminalStyle(
        fontSize: 13,
        fontFeatures: <ui.FontFeature>[ui.FontFeature('liga', 1), ui.FontFeature('calt', 1)],
      );

      expect(on.hasLigatures, isTrue);
      expect(off.hasLigatures, isFalse);
      expect(on, equals(onCopy));
      expect(on.hashCode, equals(onCopy.hashCode));
      expect(on, isNot(equals(off)));
    });

    test('TerminalPainter batches ASCII/bg/underline runs, ligatures, box-drawing, and wide glyphs cleanly', () {
      final Terminal term = Terminal(maxLines: 50);
      term.resize(80, 10);
      // Plain ASCII + ligature operators + colored bg run + underline + box drawing + CJK/emoji
      term.write('const fn = (a, b) => a !== b && a <= b; \x1b[44m\x1b[4mBG_UNDERLINE\x1b[0m ┌─┐ 漢字 🚀\r\n');

      for (final bool lig in <bool>[true, false]) {
        final TerminalPainter painter = TerminalPainter(
          theme: DesktopPalette.noche.toTerminalTheme(),
          textStyle: TerminalStyle(
            fontSize: 13,
            fontFeatures: <ui.FontFeature>[
              ui.FontFeature('liga', lig ? 1 : 0),
              ui.FontFeature('calt', lig ? 1 : 0),
            ],
          ),
          textScaler: TextScaler.noScaling,
        );
        final ui.PictureRecorder rec = ui.PictureRecorder();
        final Canvas canvas = Canvas(rec);
        painter.paintLine(canvas, Offset.zero, term.buffer.lines[0]);
        final ui.Picture pic = rec.endRecording();
        expect(pic, isNotNull);
        pic.dispose();
      }
    });

    testWidgets('NativeTerminalPane forwards ligatures pref and coalesces rapid PTY bursts onto the frame',
        (WidgetTester tester) async {
      final List<_FakePty> ptys = <_FakePty>[];
      await tester.binding.setSurfaceSize(const Size(1000, 500));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          theme: DesktopPalette.noche.toThemeData(),
          home: Scaffold(
            body: NativeTerminalPane(
              session: 'local',
              label: 'local',
              ptyStarter: ({required String session, required int rows, required int cols}) {
                final _FakePty p = _FakePty();
                ptys.add(p);
                return p;
              },
            ),
          ),
        ),
      );
      await tester.pump();
      expect(ptys, hasLength(1));

      // Default DesktopTerminalPrefs.ligatures == true -> FontFeature('liga', 1)
      TerminalView view = tester.widget<TerminalView>(find.byType(TerminalView));
      expect(view.textStyle.hasLigatures, isTrue);

      // Toggle ligatures OFF in DesktopPaletteController -> TerminalView updates fontFeatures live.
      DesktopPaletteController.instance.setTerminalPrefs(
        DesktopPaletteController.instance.terminalPrefs.value.copyWith(ligatures: false),
      );
      await tester.pump();
      view = tester.widget<TerminalView>(find.byType(TerminalView));
      expect(view.textStyle.hasLigatures, isFalse);

      // Burst 10 rapid PTY chunks in one tick; after the vsync frame all text is rendered cleanly.
      for (int i = 0; i < 10; i++) {
        ptys.single.emit('chunk-$i ');
      }
      await tester.pump();
      final String rendered =
          '${view.terminal.buffer.lines[0].getText()} ${view.terminal.buffer.lines[1].getText()}';
      expect(rendered, contains('chunk-0'));
      expect(rendered, contains('chunk-9'));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });
}
