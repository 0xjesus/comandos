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
import 'package:comandos_mobile/core/models/transcript.dart';
import 'package:comandos_mobile/core/outbox/drafts.dart';
import 'package:comandos_mobile/core/outbox/message_transport.dart';
import 'package:comandos_mobile/core/outbox/outbox.dart';
import 'package:comandos_mobile/core/outbox/outbox_item.dart';
import 'package:comandos_mobile/core/outbox/outbox_store.dart';
import 'package:comandos_mobile/core/polling/app_visibility.dart';
import 'package:comandos_mobile/features/chat/message_view.dart';
import 'package:comandos_mobile/features/chat/outbox_bubble.dart';
import 'package:comandos_mobile/features/chat/pane_rows.dart';
import 'package:comandos_mobile/features/chat/session_view.dart';
import 'package:comandos_mobile/features/chat/term_keys.dart';
import 'package:comandos_mobile/ui/palettes.dart';
import 'package:comandos_mobile/ui/style_prefs.dart';
import 'package:comandos_mobile/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

// Synthetic data only. Sending a message on the desktop must not move the
// screen: what the reader sees stays, and the conversation grows downwards.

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

Map<String, Object?> m(String role, String text, String id) => <String, Object?>{'r': role, 't': text, 'id': id};

const Key feed = ValueKey<String>('cv-feed');

void main() {
  late Directory dir;
  late List<Map<String, Object?>> transcript;
  late int token;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('send_stability');
    savedPanes.clear();
    token = 0;
    TermKeys.debugInput = (Connection _) => _FakeTermInput();
    StylePrefs.instance.chatStyle.value = ChatMarkdownStyle.lectura;
    sl.reset();
    final MockClient client = MockClient((http.Request r) async {
      Object body = <String, Object?>{'ok': true};
      if (r.url.path == '/chat/transcript') {
        final Object? since = (jsonDecode(r.body) as Map<String, Object?>)['since'];
        body = since == 't$token'
            ? <String, Object?>{'ok': true, 'unchanged': true, 'token': 't$token', 'pane': '%1', 'age': 500}
            : <String, Object?>{'ok': true, 'agent': 'claude', 'pane': '%1', 'token': 't$token', 'age': 500, 'messages': transcript};
      } else if (r.url.path == '/state') {
        body = <Object?>[];
      } else if (r.url.path == '/session/message') {
        body = <String, Object?>{'ok': true, 'status': 'delivered'};
      }
      return http.Response.bytes(utf8.encode(jsonEncode(body)), 200,
          headers: <String, String>{'content-type': 'application/json; charset=utf-8'});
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

  Future<void> open(WidgetTester tester, {DesktopPalette? palette}) async {
    final Size size = palette == null ? const Size(412, 915) : const Size(1200, 800);
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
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
            terminal: false,
            desktopPalette: palette,
            terminalBuilder: (BuildContext _, String _, String? _, String _) => const SizedBox.expand(),
          ),
        ),
      ),
    ));
    await tester.pump();
    await tester.pump();
  }

  /// The next poll brings [next].
  Future<void> poll(WidgetTester tester, List<Map<String, Object?>> next) async {
    transcript = next;
    token++;
    await tester.pump(const Duration(milliseconds: 2100));
    await tester.pump();
    await tester.pump();
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 6));
  }

  /// Texts of the messages mounted in the feed, top to bottom.
  List<String> drawn(WidgetTester tester) {
    final List<(double, String)> rows = <(double, String)>[
      for (final Element e in find.byType(MessageView, skipOffstage: false).evaluate())
        (
          tester.getTopLeft(find.byElementPredicate((Element x) => identical(x, e), skipOffstage: false)).dy,
          (e.widget as MessageView).message.text,
        ),
    ]..sort(((double, String) a, (double, String) b) => a.$1.compareTo(b.$1));
    return <String>[for (final (double, String) r in rows) r.$2];
  }

  final List<Map<String, Object?>> first = <Map<String, Object?>>[
    m('u', 'primera pregunta', 'm1'),
    m('a', 'Respuesta uno', 'm2'),
  ];

  testWidgets('desktop: the next answer folds nothing the reader already sees', (WidgetTester tester) async {
    transcript = first;
    await open(tester, palette: DesktopPalette.noche);
    await poll(tester, first);
    expect(drawn(tester), <String>['Respuesta uno'], reason: 'a fresh chat opens folded at the last answer');
    expect(find.text('Ver 1 mensaje anterior'), findsOneWidget);

    // The prompt arrives in the transcript, then the agent starts answering.
    final List<Map<String, Object?>> asked = <Map<String, Object?>>[...first, m('u', 'segunda pregunta', 'm3')];
    await poll(tester, asked);
    expect(drawn(tester), <String>['Respuesta uno', 'segunda pregunta']);

    final List<Map<String, Object?>> answering = <Map<String, Object?>>[...asked, m('a', 'Empiezo la respuesta dos', 'm4')];
    await poll(tester, answering);
    expect(drawn(tester), <String>['Respuesta uno', 'segunda pregunta', 'Empiezo la respuesta dos'],
        reason: 'the answer before and the prompt just sent stay on screen');
    expect(find.text('Ver 1 mensaje anterior'), findsOneWidget, reason: 'the pill keeps counting what is above');

    // Tools and more answers: still nothing folds.
    final List<Map<String, Object?>> more = <Map<String, Object?>>[
      ...answering,
      m('t', 'Bash · ls', 'm5'),
      m('a', 'Listo, respuesta dos completa', 'm6'),
    ];
    await poll(tester, more);
    expect(drawn(tester).first, 'Respuesta uno');
    expect(drawn(tester).last, 'Listo, respuesta dos completa');
    expect(tester.takeException(), isNull);

    // Two prompts in a row and their answer: the same floor, in order.
    final List<Map<String, Object?>> again = <Map<String, Object?>>[
      ...more,
      m('u', 'tercera pregunta', 'm7'),
      m('u', 'y una cuarta', 'm8'),
      m('a', 'Respuesta a las dos', 'm9'),
    ];
    await poll(tester, again);
    expect(drawn(tester).first, 'Respuesta uno');
    expect(drawn(tester).sublist(drawn(tester).length - 3), <String>['tercera pregunta', 'y una cuarta', 'Respuesta a las dos']);
    // The feed is taller than the view by now: the pill is at its top.
    await tester.drag(find.byKey(feed), const Offset(0, 3000));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Ver 1 mensaje anterior'), findsOneWidget);

    // Unfold and fold again on purpose: back to the last answer, as a fresh chat.
    await tester.tap(find.text('Ver 1 mensaje anterior'));
    await tester.pump();
    await tester.pump();
    expect(drawn(tester).first, 'primera pregunta');
    // Unfolding moved nothing: what opened is above the view.
    await tester.drag(find.byKey(feed), const Offset(0, 3000));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('Ocultar mensajes anteriores'));
    await tester.pump();
    await tester.pump();
    expect(drawn(tester), <String>['Respuesta a las dos']);
    expect(find.text('Ver 8 mensajes anteriores'), findsOneWidget);
    await close(tester);
  });

  testWidgets('desktop: a conversation replaced by another folds as a fresh one', (WidgetTester tester) async {
    transcript = first;
    await open(tester, palette: DesktopPalette.noche);
    await poll(tester, <Map<String, Object?>>[...first, m('u', 'segunda pregunta', 'm3')]);
    expect(drawn(tester), <String>['Respuesta uno', 'segunda pregunta']);
    // `/clear` in the agent: none of the old messages is in the new list.
    await poll(tester, <Map<String, Object?>>[
      m('u', 'otra conversación', 'n1'),
      m('a', 'Hola de nuevo', 'n2'),
      m('u', 'sigue', 'n3'),
    ]);
    expect(drawn(tester), <String>['Hola de nuevo', 'sigue']);
    expect(tester.takeException(), isNull);
    await close(tester);
  });

  testWidgets('phone: the feed still folds at the newest answer', (WidgetTester tester) async {
    transcript = first;
    await open(tester);
    await poll(tester, first);
    final List<Map<String, Object?>> answering = <Map<String, Object?>>[
      ...first,
      m('u', 'segunda pregunta', 'm3'),
      m('a', 'Empiezo la respuesta dos', 'm4'),
    ];
    await poll(tester, answering);
    expect(drawn(tester), <String>['Empiezo la respuesta dos']);
    expect(find.text('Ver 3 mensajes anteriores'), findsOneWidget);
    await close(tester);
  });

  testWidgets('desktop: the end of the feed stays at the bottom while a long answer grows', (WidgetTester tester) async {
    final String long = List<String>.filled(40, 'Una línea de la respuesta.').join('\n\n');
    transcript = <Map<String, Object?>>[m('u', 'hazlo', 'm1'), m('a', long, 'm2')];
    await open(tester, palette: DesktopPalette.noche);
    await poll(tester, transcript);
    final ScrollPosition p = Scrollable.of(tester.element(find.byType(MessageView).first)).position;
    expect(p.maxScrollExtent, greaterThan(300));
    expect(p.pixels, closeTo(p.maxScrollExtent, 0.5));

    final List<Map<String, Object?>> asked = <Map<String, Object?>>[...transcript, m('u', 'ahora lo otro', 'm3')];
    await poll(tester, asked);
    expect(p.pixels, closeTo(p.maxScrollExtent, 0.5), reason: 'follows the prompt');
    final double before = p.maxScrollExtent;

    await poll(tester, <Map<String, Object?>>[...asked, m('a', 'Voy.\n\n$long', 'm4')]);
    expect(p.maxScrollExtent, greaterThan(before), reason: 'the feed grew: nothing was folded away');
    expect(p.pixels, closeTo(p.maxScrollExtent, 0.5), reason: 'and its end is still in view');
    final Rect view = tester.getRect(find.byKey(feed));
    expect(tester.getRect(find.byType(MessageView).last).bottom, lessThanOrEqualTo(view.bottom));
    await close(tester);
  });

  testWidgets('desktop: Enter shows the message at the bottom at once and keeps what was on screen',
      (WidgetTester tester) async {
    transcript = first;
    await open(tester, palette: DesktopPalette.noche);
    await poll(tester, first);
    await tester.enterText(find.byType(TextField), 'mensaje nuevo');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await tester.pump();
    expect(find.byType(OutboxBubble), findsOneWidget);
    expect(find.descendant(of: find.byType(OutboxBubble), matching: find.text('mensaje nuevo')), findsOneWidget);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, isEmpty);
    expect(drawn(tester), <String>['Respuesta uno'], reason: 'the answer above stays');
    final Rect view = tester.getRect(find.byKey(feed));
    expect(tester.getRect(find.byType(OutboxBubble)).bottom, lessThanOrEqualTo(view.bottom));
    expect(tester.takeException(), isNull);
    await close(tester);
  });

  testWidgets('Lectura: a message on its way and the delivered one share place, shape and height',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(900, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const String text = 'abreme una sesion en el path donde tenemos la app\ny dime que ves';
    Future<(Rect, Rect)> show(Widget child) async {
      await tester.pumpWidget(MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(width: 730, child: KeyedSubtree(key: const ValueKey<String>('probe'), child: child)),
          ),
        ),
      ));
      await tester.pump();
      return (
        tester.getRect(find.byKey(const ValueKey<String>('probe'))),
        tester.getRect(find.textContaining('abreme una sesion')),
      );
    }

    final (Rect pendingBox, Rect pendingText) = await show(OutboxBubble(
      item: OutboxItem(id: 'x', host: 'h', session: 's', text: text, createdAtMs: 1, state: OutboxState.sending),
      blocked: false,
      palette: DesktopPalette.noche,
      onRetry: () {},
      onEdit: () {},
      onDiscard: () {},
      onArrived: () {},
    ));
    expect(find.text('TÚ'), findsOneWidget);
    expect(find.text('Enviando…'), findsOneWidget);

    final BubbleEdits edits = BubbleEdits();
    addTearDown(edits.dispose);
    final (Rect sentBox, Rect sentText) = await show(
      MessageView(ChatMessage(ChatRole.user, text, id: 'm1'), edits: edits, desktop: true),
    );
    expect(find.text('TÚ'), findsOneWidget);
    expect(find.text('Copiar'), findsOneWidget);

    expect((sentText.left - pendingText.left).abs(), lessThanOrEqualTo(1));
    expect((sentText.top - pendingText.top).abs(), lessThanOrEqualTo(1));
    expect((sentBox.height - pendingBox.height).abs(), lessThanOrEqualTo(1),
        reason: 'the state line and the copy pills take the same room');
  });

  testWidgets('Lectura: the prompt is an upright «TÚ» surface, never the rule and italics of a quote',
      (WidgetTester tester) async {
    final BubbleEdits edits = BubbleEdits();
    addTearDown(edits.dispose);
    for (final bool desktop in <bool>[true, false]) {
      await tester.pumpWidget(MaterialApp(
        theme: desktop ? DesktopPalette.noche.toThemeData() : buildTheme(),
        home: Scaffold(
          body: MessageView(ChatMessage(ChatRole.user, 'hola, revisa esto', id: 'm1'), edits: edits, desktop: desktop),
        ),
      ));
      await tester.pump();
      expect(find.text('TÚ'), findsOneWidget, reason: 'desktop=$desktop');
      final Container surface = tester.widget<Container>(find.byKey(const ValueKey<String>('cv-me-surface')));
      final BoxDecoration box = surface.decoration! as BoxDecoration;
      final Border border = box.border! as Border;
      expect(border.isUniform, isTrue, reason: 'a full hairline, not a rule on the left');
      expect(box.borderRadius, BorderRadius.circular(10));
      for (final Element e in find.descendant(of: find.byType(MessageView), matching: find.byType(RichText)).evaluate()) {
        final RichText rt = e.widget as RichText;
        rt.text.visitChildren((InlineSpan span) {
          expect(span.style?.fontStyle, isNot(FontStyle.italic), reason: 'desktop=$desktop');
          return true;
        });
      }
    }
  });

  test('«TÚ» and the prompt text read on the surface in every built-in theme', () {
    for (final DesktopPalette p in DesktopPalette.all) {
      final Color fill = MeSurface.fill(p);
      expect(wcagContrastRatio(MeSurface.labelInk(p), fill), greaterThanOrEqualTo(4.5), reason: '${p.id} · TÚ');
      expect(wcagContrastRatio(p.text, fill), greaterThanOrEqualTo(7), reason: '${p.id} · texto');
      // A message on its way is fainter, never under what reads.
      final Color pending = MeSurface.fill(p, faded: true);
      expect(wcagContrastRatio(MeSurface.textStyle(p, faded: true).color!, pending), greaterThanOrEqualTo(4.5),
          reason: '${p.id} · pendiente');
    }
    // The phone keeps its fixed Noche colours.
    expect(wcagContrastRatio(MeSurface.labelInk(null), MeSurface.fill(null)), greaterThanOrEqualTo(4.5));
  });

  testWidgets('non-Lectura views anchor short feeds right above composer and align flush on desktop',
      (WidgetTester tester) async {
    transcript = first;
    for (final ChatMarkdownStyle st in const <ChatMarkdownStyle>[
      ChatMarkdownStyle.documento,
      ChatMarkdownStyle.terminal,
      ChatMarkdownStyle.tarjetas,
      ChatMarkdownStyle.denso,
    ]) {
      StylePrefs.instance.setChatStyle(st);
      await open(tester, palette: DesktopPalette.noche);
      await poll(tester, first);
      final Rect lastMsg = tester.getRect(find.byType(MessageView).last);
      final Rect box = tester.getRect(find.byKey(const ValueKey<String>('desktop-chat-box')));
      final double verticalGap = box.top - lastMsg.bottom;
      expect(verticalGap, greaterThanOrEqualTo(0), reason: '${st.id} must not overlap composer');
      expect(verticalGap, lessThanOrEqualTo(32),
          reason: '${st.id} must not leave a giant gap between content and composer (got $verticalGap)');
      expect((box.left - lastMsg.left).abs(), lessThanOrEqualTo(1.5),
          reason: '${st.id} left edge must align flush with composer');
      expect((box.right - lastMsg.right).abs(), lessThanOrEqualTo(1.5),
          reason: '${st.id} right edge must align flush with composer');
      await close(tester);
    }
  });
}
