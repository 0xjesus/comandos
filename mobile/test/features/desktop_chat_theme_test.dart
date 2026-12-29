import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:comandos_mobile/app_navigator.dart';
import 'package:comandos_mobile/core/api/api_client.dart';
import 'package:comandos_mobile/core/config/credential_store.dart';
import 'package:comandos_mobile/core/config/paired_server.dart';
import 'package:comandos_mobile/core/connection.dart';
import 'package:comandos_mobile/core/error_reporter.dart';
import 'package:comandos_mobile/core/locator.dart';
import 'package:comandos_mobile/core/outbox/drafts.dart';
import 'package:comandos_mobile/core/outbox/message_transport.dart';
import 'package:comandos_mobile/core/outbox/outbox.dart';
import 'package:comandos_mobile/core/outbox/outbox_store.dart';
import 'package:comandos_mobile/core/polling/app_visibility.dart';
import 'package:comandos_mobile/features/chat/code_tokens.dart';
import 'package:comandos_mobile/features/chat/dock.dart';
import 'package:comandos_mobile/features/chat/pane_rows.dart';
import 'package:comandos_mobile/features/chat/session_view.dart';
import 'package:comandos_mobile/features/chat/term_keys.dart';
import 'package:comandos_mobile/ui/palettes.dart';
import 'package:comandos_mobile/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _NoTimer implements Timer {
  @override
  void cancel() {}
  @override
  bool get isActive => false;
  @override
  int get tick => 0;
}

class _FakeTermInput implements TermInput {
  @override
  Future<String?> type({required String session, String? pane, required bool split, required String bytes}) async => null;

  @override
  void close() {}
}

http.Response _json(Object body, [int status = 200]) => http.Response.bytes(utf8.encode(jsonEncode(body)), status,
    headers: <String, String>{'content-type': 'application/json; charset=utf-8'});

void main() {
  const TextStyle mono = TextStyle(fontFamily: Orbita.mono, fontSize: 13, color: Orbita.text);

  group('code syntax follows the desktop theme', () {
    test('without a palette the phone keeps its fixed Noche colours', () {
      expect(codeTokenStyle(Tok.plain, mono), mono);
      expect(codeTokenStyle(Tok.keyword, mono), mono.copyWith(color: Orbita.brand, fontWeight: FontWeight.w600));
      expect(codeTokenStyle(Tok.string, mono), mono.copyWith(color: Orbita.done));
      expect(codeTokenStyle(Tok.number, mono), mono.copyWith(color: Orbita.waiting));
      expect(codeTokenStyle(Tok.comment, mono), mono.copyWith(color: Orbita.faint, fontStyle: FontStyle.italic));
      expect(codeTokenStyle(Tok.function, mono), mono.copyWith(color: Orbita.working));
      expect(codeTokenStyle(Tok.kind, mono), mono.copyWith(color: const Color(0xFF56C3CC)));
      expect(codeTokenStyle(Tok.meta, mono), mono.copyWith(color: Orbita.working));
      expect(codeTokenStyle(Tok.added, mono), mono.copyWith(color: Orbita.done, backgroundColor: const Color(0x202EE59D)));
      expect(codeTokenStyle(Tok.removed, mono), mono.copyWith(color: Orbita.err, backgroundColor: const Color(0x20FF7580)));
      expect(codeBlockSurface(null), Orbita.bg);

      const String code = '// saludo\nfn main() { let x = 42; }';
      final List<InlineSpan> spans = codeSpans('rust', code, mono);
      expect(spans, <InlineSpan>[
        for (final (Tok kind, String piece) in codeTokens('rust', code))
          TextSpan(text: piece, style: codeTokenStyle(kind, mono)),
      ]);
      final TextSpan comment = spans.whereType<TextSpan>().firstWhere((TextSpan s) => s.text == '// saludo');
      expect(comment.style?.color, Orbita.faint);
    });

    test('a light palette keeps the light-surface colours', () {
      for (final Tok kind in Tok.values) {
        expect(codeTokenStyle(kind, mono, palette: DesktopPalette.dia), codeTokenStyle(kind, mono, light: true));
      }
      // Recessed well (`panel2`) distinct from `panel` cards while keeping all tokens >=5.5:1.
      expect(codeBlockSurface(DesktopPalette.dia), DesktopPalette.dia.panel2);
    });

    test('Ubuntu: the comment comes from the palette and reads at 4.5:1 on the code block', () {
      const DesktopPalette ubuntu = DesktopPalette.ubuntu;
      final Color surface = codeBlockSurface(ubuntu);
      expect(surface, ubuntu.bg);
      final TextStyle comment = codeTokenStyle(Tok.comment, mono, palette: ubuntu);
      expect(comment.fontStyle, FontStyle.italic);
      expect(comment.color, ubuntu.faint);
      expect(wcagContrastRatio(comment.color!, surface), greaterThanOrEqualTo(4.5));

      final TextSpan span = codeSpans('rust', '// saludo\nfn main() {}', mono, palette: ubuntu)
          .whereType<TextSpan>()
          .firstWhere((TextSpan s) => s.text == '// saludo');
      expect(span.style?.color, comment.color);
      expect(codeTokenStyle(Tok.keyword, mono, palette: ubuntu).color, ubuntu.brand);
      expect(codeTokenStyle(Tok.string, mono, palette: ubuntu).color, ubuntu.done);
      expect(codeTokenStyle(Tok.kind, mono, palette: ubuntu).color, ubuntu.code);
    });

    test('a faint too dark for its code block is lifted towards the text colour, no further than needed', () {
      // The comment grey the fixed colours used: 3.1:1 on the Ubuntu aubergine.
      const Color dull = Color(0xFF5E6980);
      final DesktopPalette p = DesktopPalette.ubuntu.copyWith(faint: dull);
      final Color surface = codeBlockSurface(p);
      expect(wcagContrastRatio(dull, surface), lessThan(4.5));
      final Color comment = codeTokenStyle(Tok.comment, mono, palette: p).color!;
      expect(wcagContrastRatio(comment, surface), greaterThanOrEqualTo(4.5));
      expect(wcagContrastRatio(comment, surface), lessThan(wcagContrastRatio(p.dim, surface)),
          reason: 'still quieter than secondary text');
      // The other palette's inks are not served from the previous one.
      expect(codeTokenStyle(Tok.comment, mono, palette: DesktopPalette.ubuntu).color, DesktopPalette.ubuntu.faint);
    });

    test('every dark built-in theme: every token ink reads at 4.5:1 on its code block', () {
      for (final DesktopPalette p in DesktopPalette.all.where((DesktopPalette p) => !p.isLight)) {
        final Color surface = codeBlockSurface(p);
        final TextStyle base = mono.copyWith(color: p.text);
        for (final Tok kind in Tok.values) {
          final Color ink = codeTokenStyle(kind, base, palette: p).color!;
          expect(wcagContrastRatio(ink, surface), greaterThanOrEqualTo(4.5), reason: '${p.id} · ${kind.name}');
        }
      }
    });
  });

  group('SessionView on the desktop', () {
    late Directory dir;
    final List<String> calls = <String>[];
    int exitStatus = 404;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('desktop_chat_theme');
      calls.clear();
      savedPanes.clear();
      exitStatus = 404;
      TermKeys.debugInput = (Connection _) => _FakeTermInput();
      sl.reset();
      final MockClient client = MockClient((http.Request r) async {
        final Map<String, Object?> body = r.body.isEmpty ? <String, Object?>{} : jsonDecode(r.body) as Map<String, Object?>;
        calls.add(r.url.path);
        switch (r.url.path) {
          case '/state':
            return _json(<Map<String, Object?>>[
              <String, Object?>{'session': 'term-r1', 'pane': '%1', 'agent': 'claude', 'status': 'waiting', 'alive': true, 'paneActive': true},
              <String, Object?>{'session': 'term-r1', 'pane': '%2', 'agent': 'claude', 'status': 'waiting', 'alive': true},
            ]);
          case '/chat/transcript':
            return _json(<String, Object?>{
              'ok': true, 'agent': 'claude', 'pane': body['pane'] ?? '%1', 'token': 't-1', 'age': 500,
              'messages': <Map<String, Object?>>[
                <String, Object?>{'r': 'u', 't': 'hola'},
                <String, Object?>{'r': 'a', 't': 'Respuesta'},
              ],
            });
          case '/session-seen' || '/key':
            return _json(<String, Object?>{'ok': true});
          case '/api/session/exit-pane':
            if (exitStatus == 0) throw const SocketException('sin red');
            return http.Response('{"error":"gone"}', exitStatus);
        }
        return http.Response('{"error":"Not found"}', 404);
      });
      final MemoryCredentialStore creds = MemoryCredentialStore()
        ..value = const PairedServer(host: 'mi-equipo.mi-red.ts.net', token: 'TOKEN');
      final Connection connection = Connection(creds, apiFactory: (PairedServer s) => ComandosApi(s, client: client));
      await connection.load();
      final Outbox outbox = Outbox(
        store: MemoryOutboxStore(),
        transport: ApiMessageTransport(() => connection.api),
        timer: (Duration d, void Function() cb) => _NoTimer(),
      );
      await outbox.load();
      outbox.setHost('mi-equipo.mi-red.ts.net');
      sl
        ..register<ErrorReporter>(ErrorReporter())
        ..register<AppVisibility>(AppVisibility())
        ..register<Connection>(connection)
        ..register<Outbox>(outbox)
        ..register<DraftStore>(DraftStore('${dir.path}/drafts.json'));
    });

    tearDown(() async {
      TermKeys.debugInput = null;
      sl.reset();
      await dir.delete(recursive: true);
    });

    Future<void> settle(WidgetTester tester) async {
      for (int i = 0; i < 4; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
    }

    Future<void> pumpView(WidgetTester tester, {DesktopPalette? palette, bool terminal = false, Size size = const Size(412, 915)}) async {
      tester.view.physicalSize = size * 2;
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        theme: palette?.toThemeData() ?? buildTheme(),
        navigatorKey: AppNavigator.key,
        navigatorObservers: <NavigatorObserver>[AppNavigator.routes],
        home: Scaffold(
          body: SafeArea(
            child: SessionView(
              session: 'term-r1',
              title: 'Tienda',
              terminal: terminal,
              desktopPalette: palette,
              terminalBuilder: (BuildContext _, String _, String? _, String _) => const SizedBox.expand(),
            ),
          ),
        ),
      ));
      await settle(tester);
    }

    Future<void> leave(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 6));
    }

    Color surfaceOf(WidgetTester tester) => tester
        .widget<ColoredBox>(find.descendant(of: find.byType(SessionView), matching: find.byType(ColoredBox)).first)
        .color;

    testWidgets('the phone dock keeps its pane chips; the desktop one never draws them', (WidgetTester tester) async {
      await pumpView(tester, terminal: true);
      expect(find.byType(PaneChips), findsOneWidget);
      expect(find.text('×'), findsWidgets);
      await leave(tester);

      // Same dock, now inside the desktop shell (it has its own pane sub-tabs).
      await pumpView(tester, palette: DesktopPalette.noche, terminal: true, size: const Size(1200, 800));
      expect(find.byType(PaneChips), findsNothing);
      expect(find.text('×'), findsNothing);
      expect(tester.takeException(), isNull);
      await leave(tester);

      await pumpView(tester, palette: DesktopPalette.noche, size: const Size(1200, 800));
      expect(find.byKey(const ValueKey<String>('desktop-chat-box')), findsOneWidget);
      expect(find.byType(PaneChips), findsNothing);
      await leave(tester);
    });

    testWidgets('Día reads the desktop chat on panel; dark themes stay on bg', (WidgetTester tester) async {
      const DesktopPalette dia = DesktopPalette.dia;
      await pumpView(tester, palette: dia, size: const Size(1200, 800));
      expect(surfaceOf(tester), dia.panel);
      final ColoredBox dock = tester.widget<ColoredBox>(
        find.ancestor(of: find.byKey(const ValueKey<String>('desktop-chat-box')), matching: find.byType(ColoredBox)).first,
      );
      expect(dock.color, dia.panel);
      await leave(tester);

      await pumpView(tester, palette: DesktopPalette.ubuntu, size: const Size(1200, 800));
      expect(surfaceOf(tester), DesktopPalette.ubuntu.bg);
      await leave(tester);

      await pumpView(tester);
      expect(surfaceOf(tester), Orbita.bg);
      await leave(tester);
    });

    for (final (int status, String what) in <(int, String)>[(404, 'the server refuses'), (0, 'the request never arrives')]) {
      testWidgets('closing a split says so when $what, instead of failing in silence', (WidgetTester tester) async {
        exitStatus = status;
        await pumpView(tester);
        await tester.tap(find.text('×').first);
        await tester.pumpAndSettle();
        // The phone dialog keeps its fixed colours.
        expect(tester.widget<AlertDialog>(find.byType(AlertDialog)).backgroundColor, Orbita.panel);
        expect(tester.widget<AlertDialog>(find.byType(AlertDialog)).shape, isNull);
        expect(tester.widget<Text>(find.text('Cerrar split')).style?.color, const Color(0xFFF85149));
        await tester.tap(find.text('Cerrar split'));
        await tester.pump();
        await settle(tester);
        expect(calls, contains('/api/session/exit-pane'));
        expect(find.textContaining('No se pudo cerrar el split'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pump(const Duration(seconds: 4));
        await leave(tester);
      });
    }
  });
}
