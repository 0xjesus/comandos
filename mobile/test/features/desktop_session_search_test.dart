import 'dart:convert';

import 'package:comandos_mobile/core/api/api_client.dart';
import 'package:comandos_mobile/core/config/credential_store.dart';
import 'package:comandos_mobile/core/config/paired_server.dart';
import 'package:comandos_mobile/core/connection.dart';
import 'package:comandos_mobile/core/locator.dart';
import 'package:comandos_mobile/core/models/session_feed.dart';
import 'package:comandos_mobile/core/polling/app_visibility.dart';
import 'package:comandos_mobile/features/desktop/desktop_api.dart';
import 'package:comandos_mobile/features/desktop/desktop_sidebar.dart';
import 'package:comandos_mobile/features/desktop/quick_switcher_dialog.dart';
import 'package:comandos_mobile/features/sessions/sessions_controller.dart';
import 'package:comandos_mobile/ui/palettes.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _MemCredentialStore implements CredentialStore {
  _MemCredentialStore(this._server);
  PairedServer? _server;

  @override
  Future<PairedServer?> load() async => _server;

  @override
  Future<void> save(PairedServer server) async => _server = server;

  @override
  Future<void> clear() async => _server = null;
}

const PairedServer _kLocalServer = PairedServer(
  host: '127.0.0.1',
  port: 4777,
  scheme: 'http',
  token: 'tok',
);

SessionSummary _makeSession({
  required String session,
  required String label,
  String reply = 'Listo.',
  String prompt = 'hola',
  double ts = 1798600000,
}) =>
    SessionSummary(
      session: session,
      pane: '%1',
      label: label,
      agent: 'claude',
      model: 'claude-opus-5-6',
      reply: reply,
      prompt: prompt,
      state: SessionState.idle,
      ts: ts,
      unread: false,
      ask: null,
      panes: 1,
    );

http.Response _jsonOk(Object body) => http.Response.bytes(
      utf8.encode(jsonEncode(body)),
      200,
      headers: const <String, String>{'content-type': 'application/json; charset=utf-8'},
    );

void main() {
  tearDown(() {
    sl.reset();
    DesktopPaletteController.instance.resetForTest();
  });

  test('foldSessionSearch folds Spanish diacritics and case', () {
    expect(foldSessionSearch('Cotización N° 42 — Ñandú ÁÉÍÓÚ ü'), 'cotizacion n° 42 — nandu aeiou u');
  });

  test('buildHighlightedSnippet highlights accent-insensitive multi-term matches', () {
    const TextStyle base = TextStyle(fontWeight: FontWeight.w400);
    const TextStyle hl = TextStyle(fontWeight: FontWeight.w700);
    final TextSpan span = buildHighlightedSnippet(
      snippet: 'Revisar la Cotización final con Santi hoy',
      query: 'cotizacion santi',
      baseStyle: base,
      highlightStyle: hl,
    );
    final List<TextSpan> parts = (span.children ?? const <InlineSpan>[]).whereType<TextSpan>().toList();
    final List<String> highlighted = parts
        .where((TextSpan p) => p.style?.fontWeight == FontWeight.w700)
        .map((TextSpan p) => p.text ?? '')
        .toList();
    expect(highlighted, <String>['Cotización', 'Santi']);
    expect(parts.map((TextSpan p) => p.text ?? '').join(), 'Revisar la Cotización final con Santi hoy');
  });

  test('DesktopApi.searchChats posts /chat/search and parses hits', () async {
    final List<Map<String, Object?>> bodies = <Map<String, Object?>>[];
    final MockClient client = MockClient((http.Request req) async {
      expect(req.method, 'POST');
      expect(req.url.path, '/chat/search');
      bodies.add(jsonDecode(req.body) as Map<String, Object?>);
      return _jsonOk(<String, Object?>{
        'ok': true,
        'q': 'keycap',
        'matches': <Object?>[
          <String, Object?>{
            'session': 'sava',
            'pane': '%4',
            'role': 'assistant',
            'snippet': '…generamos el logo Command Keycap 3D…',
            'count': 3,
            'ts': 1798600500,
          },
        ],
      });
    });
    final ComandosApi raw = ComandosApi(_kLocalServer, client: client);
    final DesktopApi api = DesktopApi(raw);

    // 1-char query skips network call.
    expect(await api.searchChats('k'), isEmpty);
    expect(bodies, isEmpty);

    final List<ChatSearchHit> hits = await api.searchChats('keycap', limit: 25);
    expect(bodies, hasLength(1));
    expect(bodies.single['q'], 'keycap');
    expect(bodies.single['limit'], 25);
    expect(hits, hasLength(1));
    expect(hits.single.session, 'sava');
    expect(hits.single.snippet, contains('Keycap'));
    expect(hits.single.count, 3);
  });

  testWidgets('DesktopSidebar surfaces sessions matched only inside conversation text', (WidgetTester tester) async {
    final MockClient client = MockClient((http.Request req) async {
      if (req.url.path == '/session-feed') {
        return _jsonOk(<String, Object?>{
          'ok': true,
          'now': 1798600900,
          'sessions': <Object?>[
            <String, Object?>{
              'session': 'comandos',
              'pane': '%1',
              'label': 'ComandOS',
              'agent': 'claude',
              'model': 'claude-opus-5-6',
              'reply': 'Todo listo en develop.',
              'prompt': 'haz commit',
              'state': 'idle',
              'ts': 1798600800,
            },
            <String, Object?>{
              'session': 'sava',
              'pane': '%2',
              'label': 'SAVA',
              'agent': 'claude',
              'model': 'claude-opus-5-6',
              'reply': 'Sin cambios.',
              'prompt': 'status',
              'state': 'idle',
              'ts': 1798600700,
            },
          ],
        });
      }
      if (req.url.path == '/chat/search') {
        return _jsonOk(<String, Object?>{
          'ok': true,
          'q': 'keycap',
          'matches': <Object?>[
            <String, Object?>{
              'session': 'comandos',
              'pane': '%1',
              'role': 'user',
              'snippet': '…el logo Keycap está de poca madre…',
              'count': 3,
            },
          ],
        });
      }
      return _jsonOk(<String, Object?>{'ok': true});
    });

    final _MemCredentialStore cred = _MemCredentialStore(_kLocalServer);
    final Connection conn = Connection(cred, apiFactory: (PairedServer s) => ComandosApi(s, client: client));
    await tester.runAsync(conn.load);
    final AppVisibility vis = AppVisibility();
    sl
      ..register<AppVisibility>(vis)
      ..register<Connection>(conn);

    final SessionsController feed = SessionsController(conn);
    await tester.runAsync(feed.refresh);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 280,
            height: 600,
            child: DesktopSidebar(
              feed: feed,
              activeSession: 'sava',
              activePane: '%2',
              tab: DesktopSidebarTab.sesiones,
              onTabChanged: (_) {},
              onSelectSession: (_) {},
              onOpenSshSession: (_, {String? note}) {},
              onNewSession: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // Both sessions initially visible.
    expect(find.byKey(const ValueKey<String>('desktop-row-comandos')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('desktop-row-sava')), findsOneWidget);

    // Type text that only exists in ComandOS transcript, NOT in title/reply/prompt.
    await tester.enterText(find.byKey(const ValueKey<String>('desktop-session-search')), 'keycap');
    await tester.pump(); // applies _query to _SesionesPane -> schedules 220ms debounce
    await tester.pump(const Duration(milliseconds: 260)); // fires debounce + /chat/search
    await tester.pump(); // paints remote hits & snippet

    expect(find.byKey(const ValueKey<String>('desktop-row-comandos')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('desktop-row-sava')), findsNothing);
    expect(find.text('×3'), findsOneWidget);
    expect(find.textContaining('Keycap', findRichText: true), findsOneWidget);

    feed.dispose();
  });

  testWidgets('QuickSwitcherDialog surfaces full-text transcript matches with snippet', (WidgetTester tester) async {
    final MockClient client = MockClient((http.Request req) async {
      if (req.url.path == '/chat/search') {
        return _jsonOk(<String, Object?>{
          'ok': true,
          'q': 'cotizacion',
          'matches': <Object?>[
            <String, Object?>{
              'session': 'cura',
              'pane': '%9',
              'role': 'assistant',
              'snippet': '…enviamos la Cotización final por WhatsApp…',
              'count': 2,
            },
          ],
        });
      }
      return _jsonOk(<String, Object?>{'ok': true});
    });

    final _MemCredentialStore cred = _MemCredentialStore(_kLocalServer);
    final Connection conn = Connection(cred, apiFactory: (PairedServer s) => ComandosApi(s, client: client));
    await tester.runAsync(conn.load);
    sl
      ..register<AppVisibility>(AppVisibility())
      ..register<Connection>(conn);

    SessionSummary? picked;
    final List<SessionSummary> sessions = <SessionSummary>[
      _makeSession(session: 'cura', label: 'PropuestaCura'),
      _makeSession(session: 'sava', label: 'SAVA'),
    ];

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 520,
            height: 480,
            child: QuickSwitcherDialog(
              sessions: sessions,
              activeSession: 'sava',
              onSelect: (SessionSummary s) => picked = s,
              onCloseSession: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    await tester.enterText(find.byKey(const ValueKey<String>('quick-switcher-input')), 'cotizacion');
    await tester.pump(const Duration(milliseconds: 260));
    await tester.pump();

    expect(find.byKey(const ValueKey<String>('qs-item-cura')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('qs-item-sava')), findsNothing);
    expect(find.text('×2'), findsOneWidget);
    expect(find.textContaining('Cotización', findRichText: true), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('qs-item-cura')));
    await tester.pump();
    expect(picked?.session, 'cura');
  });
}
