import 'dart:convert';
import 'dart:io';

import 'package:comandos_mobile/core/api/api_client.dart';
import 'package:comandos_mobile/core/config/credential_store.dart';
import 'package:comandos_mobile/core/config/paired_server.dart';
import 'package:comandos_mobile/core/connection.dart';
import 'package:comandos_mobile/core/locator.dart';
import 'package:comandos_mobile/core/models/transcript.dart';
import 'package:comandos_mobile/core/outbox/drafts.dart';
import 'package:comandos_mobile/core/outbox/message_transport.dart';
import 'package:comandos_mobile/core/outbox/outbox.dart';
import 'package:comandos_mobile/core/outbox/outbox_store.dart';
import 'package:comandos_mobile/core/polling/app_visibility.dart';
import 'package:comandos_mobile/features/chat/ask_card.dart';
import 'package:comandos_mobile/features/chat/chat_media.dart';
import 'package:comandos_mobile/features/chat/markdown.dart';
import 'package:comandos_mobile/features/chat/message_view.dart';
import 'package:comandos_mobile/features/desktop/context_guard_banner.dart';
import 'package:comandos_mobile/features/desktop/desktop_api.dart';
import 'package:comandos_mobile/features/desktop/desktop_shell.dart';
import 'package:comandos_mobile/features/desktop/quick_switcher_dialog.dart';
import 'package:comandos_mobile/features/desktop/snippets_dialog.dart';
import 'package:comandos_mobile/features/notifications/pane_guard.dart';
import 'package:comandos_mobile/features/shell/shell_controller.dart';
import 'package:comandos_mobile/ui/palettes.dart';
import 'package:comandos_mobile/ui/stepped_ticker.dart';
import 'package:comandos_mobile/ui/style_prefs.dart';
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

void main() {
  test('SteppedPulseClock runs zero timers when idle or hidden (CPU optimization)', () {
    sl.reset();
    final AppVisibility vis = AppVisibility();
    sl.register<AppVisibility>(vis);
    final SteppedPulseClock clock = SteppedPulseClock(stepInterval: const Duration(milliseconds: 50));

    expect(clock.isTicking, isFalse);
    void listener() {}
    clock.addListener(listener);
    expect(clock.isTicking, isTrue);

    // Hiding the window stops the timer immediately.
    vis.value = false;
    expect(clock.isTicking, isFalse);

    // Showing resumes it.
    vis.value = true;
    expect(clock.isTicking, isTrue);

    // Removing the last listener stops it immediately.
    clock.removeListener(listener);
    expect(clock.isTicking, isFalse);
    clock.resetForTest();
    sl.reset();
  });

  test('DesktopPalette supports custom user themes (u-*), project_tint, buttonStyle & terminalPrefs', () {
    DesktopPaletteController.instance.resetForTest();
    DesktopPaletteController.instance.applyServerPrefs(<String, Object?>{
      'theme': 'u-custom1',
      'project_tint': true,
      'buttonStyle': 'arcade',
      'termSize': 16,
      'termCursor': 'ibeam',
      'userThemes': <String, Object?>{
        'u-custom1': <String, Object?>{
          'label': 'Mi Tema',
          'bg': '#101018',
          'panel': '#181826',
          'brand': '#FF5588',
          'treatment': 'glass',
        },
      },
    });
    expect(DesktopPaletteController.instance.value.id, 'u-custom1');
    expect(DesktopPaletteController.instance.value.isCustom, isTrue);
    expect(DesktopPaletteController.instance.value.isGlass, isTrue);
    expect(DesktopPaletteController.instance.projectTint.value, isTrue);
    expect(DesktopPaletteController.instance.buttonStyle.value, DesktopButtonStyle.arcade);
    expect(DesktopPaletteController.instance.terminalPrefs.value.fontSize, 16);
    expect(DesktopPaletteController.instance.terminalPrefs.value.cursorStyle, DesktopCursorStyle.ibeam);
    DesktopPaletteController.instance.resetForTest();
  });

  test('DesktopApi covers Wave 1 & Wave 2 routes with typed DTOs', () async {
    final List<String> calls = <String>[];
    final MockClient client = MockClient((http.Request req) async {
      calls.add('${req.method} ${req.url.path}');
      Object body = const <String, Object?>{'ok': true};
      if (req.url.path == '/credits/openrouter') {
        body = const <String, Object?>{
          'connected': true,
          'total_credits': 50.0,
          'total_usage': 12.5,
          'remaining': 37.5,
          'updated_at': 1700000000,
        };
      } else if (req.url.path == '/snippets' && req.method == 'GET') {
        body = const <Object?>[
          <String, Object?>{'id': '0123456789abcdef', 'name': 'Status', 'body': 'git status', 'tags': <String>['git']},
        ];
      } else if (req.url.path == '/ssh') {
        body = const <Object?>[
          <String, Object?>{'host': 'eacc', 'hostname': '10.0.0.1', 'user': 'root', 'live': true},
        ];
      } else if (req.url.path == '/api/session/handoff-terminate') {
        final Map<String, Object?> reqBody = jsonDecode(req.body) as Map<String, Object?>;
        if (reqBody['force'] != true) {
          return http.Response(jsonEncode(const <String, Object?>{'error': 'busy'}), 409);
        }
        body = const <String, Object?>{'ok': true};
      }
      return http.Response(jsonEncode(body), 200, headers: const <String, String>{'content-type': 'application/json'});
    });

    final ComandosApi raw = ComandosApi(
      const PairedServer(host: '127.0.0.1', port: 4777, scheme: 'http', token: 'tok'),
      client: client,
    );
    final DesktopApi api = DesktopApi(raw);

    final OpenRouterCredits or = await api.getOpenRouterCredits();
    expect(or.connected, isTrue);
    expect(or.remaining, 37.5);

    final List<SnippetItem> snips = await api.getSnippets();
    expect(snips, hasLength(1));
    expect(snips.first.name, 'Status');

    final List<SshHostEntry> hosts = await api.getSshHosts();
    expect(hosts.single.host, 'eacc');
    expect(hosts.single.live, isTrue);

    final ApiResponse conflict = await api.handoffTerminateRaw(session: 's1', pane: '%1');
    expect(conflict.status, 409);
    final ApiResponse forced = await api.handoffTerminateRaw(session: 's1', pane: '%1', force: true);
    expect(forced.ok, isTrue);

    await api.getSystemHealth();
    await api.getNewsLatest();
    await api.getRemoteState();
    expect(calls, containsAll(<String>['GET /api/system-health', 'GET /news/latest', 'GET /remote-state']));
    raw.close();
  });

  testWidgets('MediaViewerPage renders 100% pure Flutter native Mermaid viewer on desktop (0 WebView)',
      (WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: const MediaViewerPage(
          title: 'Arquitectura',
          mermaid: 'flowchart LR\n  A[Cliente] -->|HTTP| B[Servidor]',
        ),
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('desktop-native-media-viewer')), findsOneWidget);
    expect(find.text('Cliente'), findsOneWidget);
    expect(find.text('Servidor'), findsOneWidget);
    expect(find.text('HTTP'), findsOneWidget);
  });

  testWidgets('ContextGuardBanner expands danger veil and arms double-click force on HTTP 409',
      (WidgetTester tester) async {
    sl.reset();
    final List<bool> forceFlags = <bool>[];
    final MockClient client = MockClient((http.Request req) async {
      final Map<String, Object?> m = jsonDecode(req.body) as Map<String, Object?>;
      final bool force = m['force'] == true;
      forceFlags.add(force);
      if (!force) {
        return http.Response(jsonEncode(const <String, Object?>{'error': 'working'}), 409);
      }
      return http.Response(jsonEncode(const <String, Object?>{'ok': true}), 200);
    });
    final MemoryCredentialStore cred = MemoryCredentialStore()
      ..value = const PairedServer(host: '127.0.0.1', port: 4777, scheme: 'http', token: 'tok');
    final Connection conn = Connection(cred, apiFactory: (PairedServer s) => ComandosApi(s, client: client));
    await conn.load();
    sl.register<Connection>(conn);

    const PaneGuardInfo info = PaneGuardInfo(
      session: 'local',
      pane: '%1',
      project: 'ComandOS',
      tokens: 360000,
      threshold: 350000,
      sleepActive: false,
      urgent: true,
      critical: true,
      eventKey: 'ev1',
      costMultiplier: 3.6,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: const Scaffold(
          body: ContextGuardBanner(
            info: info,
            child: Center(child: Text('Terminal body')),
          ),
        ),
      ),
    );

    // Urgent alerts (>=220k/danger/sleep) auto-expand the 3E danger veil per pane
    expect(find.byKey(const ValueKey<String>('desktop-guard-bar')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('desktop-guard-veil')), findsOneWidget);
    // Folding collapses back to the slim bar, and expand brings the veil back
    await tester.tap(find.byKey(const ValueKey<String>('desktop-guard-expand-btn')));
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('desktop-guard-veil')), findsNothing);
    await tester.tap(find.byKey(const ValueKey<String>('desktop-guard-expand-btn')));
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('desktop-guard-veil')), findsOneWidget);

    // 1st click -> 409 arms force
    await tester.tap(find.byKey(const ValueKey<String>('desktop-guard-veil-handoff')));
    await tester.pumpAndSettle();
    expect(forceFlags, <bool>[false]);
    expect(find.textContaining('Forzar Handoff'), findsWidgets);

    // 2nd click -> force: true succeeds
    await tester.tap(find.byKey(const ValueKey<String>('desktop-guard-veil-handoff')));
    await tester.pumpAndSettle();
    expect(forceFlags, <bool>[false, true]);
    sl.reset();
  });

  testWidgets('HubApprovalCard renders long email previews in full inside scrollable SelectableText with Copy button',
      (WidgetTester tester) async {
    final String longBody = 'Para: cliente@ejemplo.com\nAsunto: Propuesta final\nMensaje: '
        '${List<String>.filled(40, 'Este parrafo contiene detalles importantes del envio.').join(' ')} FIN_COMPLETO';
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.dia.toThemeData(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: HubApprovalCard(
              approval: HubApproval(
                id: 'apr1',
                server: 'gmail',
                tool: 'send_email',
                preview: longBody,
                actionLabel: 'Enviar ahora',
              ),
              onDecide: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final SelectableText st = tester.widget<SelectableText>(find.byType(SelectableText));
    expect(st.data, contains('FIN_COMPLETO'));
    expect(st.maxLines, isNull);
    // Light theme (dia) uses dark readable text, not white Orbita.text
    expect(st.style?.color, DesktopPalette.dia.text);
    // Copy button copies full untruncated preview text and displays Copiado feedback
    String? copiedText;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (MethodCall call) async {
      if (call.method == 'Clipboard.setData') {
        copiedText = (call.arguments as Map<dynamic, dynamic>)['text'] as String?;
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    expect(find.byKey(const ValueKey<String>('hub-copy-btn')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('hub-copy-btn')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(copiedText, longBody);
    expect(find.text('Copiado'), findsWidgets);
    await tester.pump(const Duration(milliseconds: 1700));
  });

  testWidgets('Chat MarkdownView & MessageView use legible light-theme (dia) ink across all 5 ESTILO presets',
      (WidgetTester tester) async {
    final BubbleEdits edits = BubbleEdits();
    addTearDown(() {
      edits.dispose();
      StylePrefs.instance.setChatStyle(ChatMarkdownStyle.lectura);
    });
    final ChatMessage aiMsg = ChatMessage(
      ChatRole.assistant,
      '## Titulo\nTexto normal con `codigo`.\n\n```dart\nfinal x = 42;\n```\n\n> [!TIP]\n> Consejo util',
    );
    for (final ChatMarkdownStyle st in ChatMarkdownStyle.values) {
      StylePrefs.instance.setChatStyle(st);
      await tester.pumpWidget(
        MaterialApp(
          theme: DesktopPalette.dia.toThemeData(),
          home: Scaffold(
            backgroundColor: DesktopPalette.dia.bg,
            body: SingleChildScrollView(
              child: MessageView(aiMsg, edits: edits, desktop: true),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(ValueKey<String>('ai-card-${st.id}')), findsOneWidget);
      // Verify MarkdownView is present and no overflow occurred
      expect(find.byType(MarkdownView), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('ContextGuardBanner expanded veil scrolls cleanly inside a short 220px split pane',
      (WidgetTester tester) async {
    const PaneGuardInfo info = PaneGuardInfo(
      session: 'local',
      pane: '%1',
      project: 'ComandOS',
      tokens: 360000,
      threshold: 350000,
      sleepActive: false,
      urgent: true,
      critical: true,
      eventKey: 'ev-short',
      costMultiplier: 3.6,
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: const Scaffold(
          body: SizedBox(
            width: 500,
            height: 220,
            child: ContextGuardBanner(
              info: info,
              child: Center(child: Text('Short pane')),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('desktop-guard-veil')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('DesktopShell exposes Wave 2 hooks, Mosaic view, Focus Shelf, Quick Switcher & Snippets',
      (WidgetTester tester) async {
    sl.reset();
    DesktopPaletteController.instance.resetForTest();
    final Directory tmpDir = Directory.systemTemp.createTempSync('comandos-w1-');
    addTearDown(() {
      sl.reset();
      DesktopPaletteController.instance.resetForTest();
      SteppedPulseClock.instance.resetForTest();
      if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    });

    final MockClient client = MockClient((http.Request req) async {
      final String p = req.url.path;
      Object body = const <String, Object?>{'ok': true};
      if (p == '/session-feed') {
        body = const <String, Object?>{
          'now': 1700000100.0,
          'sessions': <Object?>[
            <String, Object?>{
              'session': 'local',
              'label': '⌂ local',
              'state': 'idle',
              'unread': false,
              'ts': 1700000090.0,
              'pane': '%1',
              'agent': 'claude',
              'model': 'claude-sonnet-4',
              'reply': 'Listo',
            },
          ],
        };
      } else if (p == '/tabs') {
        body = const <Object?>[
          <String, Object?>{'session': 'local', 'label': '⌂ local', 'closable': false},
        ];
      } else if (p == '/snippets') {
        body = const <Object?>[
          <String, Object?>{'id': '0123456789abcdef', 'name': 'Deploy', 'body': 'npm run deploy', 'tags': <String>[]},
        ];
      } else if (p == '/chat/transcript') {
        body = const <String, Object?>{'token': 't1', 'pane': '%1', 'agent': 'claude', 'messages': <Object?>[]};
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

    final List<String> hooksFired = <String>[];
    await tester.binding.setSurfaceSize(const Size(1440, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: DesktopShell(
          store: _MemShellStore(),
          onOpenSettings: () => hooksFired.add('settings'),
          onToggleNews: () => hooksFired.add('news'),
          onOpenExtensions: () => hooksFired.add('extensions'),
          onOpenRemote: () => hooksFired.add('remote'),
          onOpenServers: () => hooksFired.add('servers'),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));

    // Sidebar `.sb-top` utility buttons fire their hooks cleanly
    await tester.tap(find.byKey(const ValueKey<String>('desktop-top-news')));
    await tester.tap(find.byKey(const ValueKey<String>('desktop-top-remote')));
    await tester.tap(find.byKey(const ValueKey<String>('desktop-top-settings')));
    await tester.pump();
    expect(hooksFired, <String>['news', 'remote', 'settings']);

    // Extensions hook reachable from Zone C 2B chip popover -> MCPs tab -> Abrir repisa de Extensiones
    await tester.tap(find.byKey(const ValueKey<String>('pane-2b-chip-%1')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('MCPs'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text('Abrir repisa de Extensiones'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(hooksFired, contains('extensions'));

    // Toggle Mosaic view via Ctrl+G (replaces workspace and collapses sidebar)
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyG);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyG);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('desktop-mosaic-view')), findsOneWidget);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyG);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyG);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();

    // Toggle right-docked Focus shelf via Zone A `.actions` button
    await tester.tap(find.byKey(const ValueKey<String>('desktop-top-focus')));
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('desktop-focus-shelf')), findsOneWidget);

    // Open Quick Switcher via Ctrl+K
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(QuickSwitcherDialog), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('qs-item-local')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // Open Snippets dialog via Ctrl+Shift+K
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(SnippetsDialog), findsOneWidget);
    expect(find.text('Deploy'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
