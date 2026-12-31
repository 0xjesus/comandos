import 'dart:async';

import 'package:comandos_mobile/core/api/api_client.dart';
import 'package:comandos_mobile/core/locator.dart';
import 'package:comandos_mobile/core/models/ask_prompt.dart';
import 'package:comandos_mobile/core/models/transcript.dart';
import 'package:comandos_mobile/core/outbox/outbox.dart';
import 'package:comandos_mobile/features/chat/ask_card.dart';
import 'package:comandos_mobile/features/chat/ask_dock.dart';
import 'package:comandos_mobile/features/chat/composer.dart';
import 'package:comandos_mobile/features/desktop/context_guard_banner.dart';
import 'package:comandos_mobile/features/notifications/pane_guard.dart';
import 'package:comandos_mobile/ui/palettes.dart';
import 'package:flutter/foundation.dart' show FlutterExceptionHandler;
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'session_harness.dart';

Map<String, Object?> _opt(String key, String label, {bool on = false, String? kind, bool? checked, String? value}) =>
    <String, Object?>{'key': key, 'label': label, 'on': on, 'kind': ?kind, 'checked': ?checked, 'value': ?value};

/// A yes/no permission, answered by row over `POST /chat/answer`.
Map<String, Object?> _permission({String sig = 'sig-1'}) => <String, Object?>{
  'question': 'Do you want to proceed?',
  'detail': <Object?>['Bash command', 'git push'],
  'sig': sig,
  'options': <Object?>[_opt('1', 'Yes', on: true), _opt('2', 'No')],
};

/// A question with a «Type something» row.
Map<String, Object?> _withFree({String sig = 'sig-free'}) => <String, Object?>{
  'question': 'Cuánto tiempo necesitas?',
  'sig': sig,
  'options': <Object?>[
    _opt('1', 'Un día', on: true),
    _opt('2', 'Una semana'),
    _opt('3', 'Type something', kind: 'free'),
  ],
};

void main() {
  final SessionHarness h = SessionHarness();
  setUp(h.setUp);
  tearDown(h.tearDown);

  const ValueKey<String> dock = ValueKey<String>('ask-dock');
  const String blocked = 'Responde primero la pregunta de arriba';

  testWidgets('the question stays on screen, out of the feed, wherever the reader is', (WidgetTester tester) async {
    h.messages = <Map<String, Object?>>[
      for (int i = 0; i < 30; i++) ...<Map<String, Object?>>[
        <String, Object?>{'r': 'u', 't': 'pregunta $i'},
        <String, Object?>{'r': 'a', 't': 'respuesta larga $i\n\n${'línea de relleno\n\n' * 6}'},
      ],
    ];
    h.ask = _permission();
    await h.pumpView(tester);

    final Finder yes = find.byTooltip('1. Yes');
    expect(yes.hitTestable(), findsOneWidget);
    // Not a row of the feed: no scrollable of the conversation holds it.
    expect(find.ancestor(of: find.byKey(dock), matching: find.byType(CustomScrollView)), findsNothing);
    final Rect before = tester.getRect(find.byKey(dock));
    final Rect composer = tester.getRect(find.byType(Composer));
    expect(before.bottom, lessThanOrEqualTo(composer.top + .5), reason: 'over the composer');

    // The reader goes far up the conversation: the card does not move.
    await tester.drag(find.byType(CustomScrollView).first, const Offset(0, 900));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(yes.hitTestable(), findsOneWidget);
    expect(tester.getRect(find.byKey(dock)), before);
    await h.leave(tester);
  });

  testWidgets('a very long question takes at most its share of the chat and scrolls inside', (
    WidgetTester tester,
  ) async {
    h.ask = <String, Object?>{
      'question': 'Elige una',
      'sig': 'sig-long',
      'detail': <Object?>[for (int i = 0; i < 60; i++) 'línea $i del plan propuesto'],
      'options': <Object?>[for (int i = 1; i <= 9; i++) _opt('$i', 'Opción $i', on: i == 1)],
    };
    await h.pumpView(tester, palette: DesktopPalette.noche);
    final Rect card = tester.getRect(find.byKey(dock));
    expect(card.height, lessThan(800 * .66 + 1), reason: 'at most 65 % of the chat by default');
    expect(find.textContaining('línea 59 del plan propuesto'), findsOneWidget, reason: 'no cut at 10 lines');
    // The feed keeps real room above it.
    expect(tester.getRect(find.byType(CustomScrollView).first).height, greaterThan(140));
    // Tapping «Más espacio» expands the dock up to its upper ceiling and toggles back.
    final Finder expandBtn = find.byKey(const ValueKey<String>('ask-dock-expand'));
    expect(expandBtn, findsOneWidget);
    await tester.tap(expandBtn);
    await tester.pump();
    final Rect expanded = tester.getRect(find.byKey(dock));
    expect(expanded.height, greaterThan(card.height + 40), reason: 'expanded mode gives noticeably more room');
    expect(find.text('Compactar'), findsOneWidget);
    await tester.tap(expandBtn);
    await tester.pump();
    expect(tester.getRect(find.byKey(dock)).height, closeTo(card.height, 2.0));
    expect(tester.takeException(), isNull);
    await h.leave(tester);
  });

  testWidgets('multi-option AI prompt shows all 5 options without clipping on desktop', (WidgetTester tester) async {
    h.ask = <String, Object?>{
      'question': '¿Qué arquitectura prefieres para la integración?',
      'sig': 'sig-5-opts',
      'options': <Object?>[
        for (int i = 1; i <= 5; i++)
          <String, Object?>{
            'key': '$i',
            'label': 'Opción $i · Estrategia completa',
            'desc': <Object?>['Descripción breve de la opción $i con contexto técnico'],
            'on': i == 1,
          },
      ],
    };
    await h.pumpView(tester, palette: DesktopPalette.noche);
    final Rect area = tester.getRect(find.byKey(dock));
    for (int i = 1; i <= 5; i++) {
      final Finder opt = find.byTooltip('$i. Opción $i · Estrategia completa');
      final Rect r = tester.getRect(opt);
      expect(r.top, greaterThanOrEqualTo(area.top - .5), reason: 'option $i starts visible');
      expect(r.bottom, lessThanOrEqualTo(area.bottom + .5), reason: 'option $i ends visible without scrolling');
      expect(opt.hitTestable(), findsOneWidget, reason: 'option $i is immediately clickable');
    }
    expect(tester.takeException(), isNull);
    await h.leave(tester);
  });

  testWidgets('short 2-option card hides redundant Más espacio button; tall card shows Más opciones below cue', (
    WidgetTester tester,
  ) async {
    h.ask = _permission();
    await h.pumpView(tester, palette: DesktopPalette.noche);
    expect(find.byKey(const ValueKey<String>('ask-dock-expand')), findsNothing,
        reason: 'no dead no-op expand button on tiny 2-option card');
    expect(find.byKey(const ValueKey<String>('ask-dock-more-below')), findsNothing);

    // Switch to a 9-option tall card with long descriptions that overflows default height.
    h.ask = <String, Object?>{
      'question': 'Elige la mejor estrategia para los 9 módulos',
      'sig': 'sig-9-tall',
      'options': <Object?>[
        for (int i = 1; i <= 9; i++)
          <String, Object?>{
            'key': '$i',
            'label': 'Opción $i · Plan detallado de migración',
            'desc': <Object?>['Incluye pruebas de regresión, documentación y despliegue verificado #$i'],
            'on': i == 1,
          },
      ],
    };
    await h.poll(tester);
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('ask-dock-expand')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('ask-dock-more-below')), findsOneWidget,
        reason: 'overflow cue alerts user that more options exist below');
    // Tapping the cue scrolls further down.
    await tester.tap(find.byKey(const ValueKey<String>('ask-dock-more-below')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await h.leave(tester);
  });

  testWidgets('360px phone at 2.0x text scale & reduced motion renders AskDock with zero overflow and no desktop drag bar', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final List<FlutterErrorDetails> errors = <FlutterErrorDetails>[];
    final FlutterExceptionHandler? prev = FlutterError.onError;
    FlutterError.onError = (FlutterErrorDetails d) => errors.add(d);
    addTearDown(() => FlutterError.onError = prev);

    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(
          size: Size(360, 740),
          textScaler: TextScaler.linear(2.0),
          disableAnimations: true,
        ),
        child: MaterialApp(
          theme: DesktopPalette.dia.toThemeData(),
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: AskDock(
                ask: AskPrompt.tryParse(<String, Object?>{
                  'question': '¿Confirmas aplicar esta migración de base de datos con respaldo automático?',
                  'sig': 'sig-a11y-360',
                  'options': <Object?>[
                    for (int i = 1; i <= 5; i++)
                      <String, Object?>{
                        'key': '$i',
                        'label': 'Opción $i con etiqueta larga para 200% zoom',
                        'desc': <Object?>['Descripción extendida para verificar ajuste de texto sin overflow'],
                        'on': i == 1,
                      },
                  ],
                }),
                hubApproval: null,
                busy: false,
                maxHeight: 420,
                expandedMaxHeight: 600,
                desktop: false,
                onAnswer: (_, _, _) {},
                onDecideHub: (_, _) {},
                onKey: (_) {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    FlutterError.onError = prev;

    expect(
      errors,
      isEmpty,
      reason: errors.isEmpty
          ? 'zero RenderFlex overflow or layout errors at 360px + 2.0x text scale'
          : errors.map((FlutterErrorDetails e) => e.exceptionAsString()).join('\n'),
    );
    expect(find.byKey(const ValueKey<String>('ask-options-grid')), findsNothing,
        reason: '360px phone at 2.0x zoom stays single-column');
    expect(find.byKey(const ValueKey<String>('ask-dock-resize-handle')), findsNothing,
        reason: 'desktop mouse splitter bar hidden on phone');
    expect(find.byKey(const ValueKey<String>('ask-dock-expand')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('ask-cancel-esc')), findsOneWidget);
  });

  testWidgets('wide desktop pane lays out 6 options in a balanced 2-column grid with zero scroll and busy feedback', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1024, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    Widget buildDock({required bool busy}) => MaterialApp(
          theme: DesktopPalette.noche.toThemeData(),
          home: Scaffold(
            body: Column(
              mainAxisAlignment: MainAxisAlignment.end,
              children: <Widget>[
                SizedBox(
                  width: 900,
                  child: AskDock(
                    ask: AskPrompt.tryParse(<String, Object?>{
                      'question': 'Elige el enfoque para la arquitectura',
                      'sig': 'sig-6-grid',
                      'options': <Object?>[
                        for (int i = 1; i <= 6; i++)
                          <String, Object?>{
                            'key': '$i',
                            'label': 'Opción $i',
                            'desc': <Object?>['Resumen corto de la opción $i'],
                            'on': i == 1,
                          },
                      ],
                    }),
                    hubApproval: null,
                    busy: busy,
                    maxHeight: 500,
                    expandedMaxHeight: 680,
                    maxWidth: 860,
                    desktop: true,
                    onAnswer: (_, _, _) {},
                    onDecideHub: (_, _) {},
                    onKey: (_) {},
                  ),
                ),
              ],
            ),
          ),
        );

    await tester.pumpWidget(buildDock(busy: false));
    await tester.pump();
    await tester.pump();

    expect(find.byKey(const ValueKey<String>('ask-options-grid')), findsOneWidget,
        reason: 'wide desktop pane renders 6 concise options in 2 columns');
    expect(find.text('6 opciones'), findsOneWidget);
    final Rect opt1 = tester.getRect(find.byTooltip('1. Opción 1'));
    final Rect opt2 = tester.getRect(find.byTooltip('2. Opción 2'));
    final Rect area = tester.getRect(find.byKey(dock));
    expect((opt1.top - opt2.top).abs(), lessThan(2.0), reason: 'options 1 and 2 sit side by side');
    expect(opt2.left, greaterThan(opt1.right), reason: 'option 2 is in the right column');
    for (int i = 1; i <= 6; i++) {
      final Rect r = tester.getRect(find.byTooltip('$i. Opción $i'));
      expect(r.bottom, lessThanOrEqualTo(area.bottom + .5), reason: 'option $i visible without scroll');
    }

    // Busy state gives immediate progress bar + status feedback.
    await tester.pumpWidget(buildDock(busy: true));
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('ask-busy-bar')), findsOneWidget);
    expect(find.text('Enviando…'), findsOneWidget);
  });

  testWidgets('desktop drag handle resizes AskDock and double-tap resets; HubApprovalCard has expand parity', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: SizedBox(
              width: 720,
              child: AskDock(
                ask: null,
                hubApproval: HubApproval.tryParse(<String, Object?>{
                  'id': 'hub-long-1',
                  'server': 'gmail',
                  'tool': 'send_email',
                  'actionLabel': 'Enviar ahora',
                  'preview': List<String>.generate(25, (int i) => 'Línea $i del correo pendiente de aprobación').join('\n'),
                }),
                busy: false,
                maxHeight: 280,
                expandedMaxHeight: 540,
                desktop: true,
                onAnswer: (_, _, _) {},
                onDecideHub: (_, _) {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    final double initialH = tester.getRect(find.byKey(dock)).height;
    expect(find.byKey(const ValueKey<String>('hub-dock-expand')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('ask-dock-resize-handle')), findsOneWidget);

    // Drag up 160 px to give the approval card more room.
    await tester.drag(find.byKey(const ValueKey<String>('ask-dock-resize-handle')), const Offset(0, -160));
    await tester.pump();
    final double draggedH = tester.getRect(find.byKey(dock)).height;
    expect(draggedH, greaterThan(initialH + 80));

    // Double-tap resets back to default height.
    await tester.tap(find.byKey(const ValueKey<String>('ask-dock-resize-handle')));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.byKey(const ValueKey<String>('ask-dock-resize-handle')));
    await tester.pumpAndSettle();
    expect(tester.getRect(find.byKey(dock)).height, closeTo(initialH, 4.0));
  });

  testWidgets('a tick in a multiple choice repaints though the menu is the same', (WidgetTester tester) async {
    Map<String, Object?> menu({required bool first}) => <String, Object?>{
      'question': 'Qué incluyo?',
      'sig': 'sig-multi',
      'multi': true,
      'options': <Object?>[
        _opt('1', 'Pruebas', on: true, checked: first),
        _opt('2', 'Docs', checked: false),
        <String, Object?>{'key': '', 'label': 'Submit', 'kind': 'submit'},
      ],
    };
    h.ask = menu(first: false);
    await h.pumpView(tester);
    final Finder tick = find.descendant(of: find.byKey(dock), matching: find.byIcon(Icons.check_rounded));
    expect(tick, findsNothing);
    h.ask = menu(first: true);
    await h.poll(tester);
    expect(tick, findsOneWidget);
    await h.leave(tester);
  });

  testWidgets('an answer without the ask key keeps the card; ask: null clears it', (WidgetTester tester) async {
    h.ask = _permission();
    await h.pumpView(tester);
    expect(find.byTooltip('1. Yes'), findsOneWidget);

    // The screen could not be read this time: the card is not taken away.
    h.askKey = false;
    await h.poll(tester);
    expect(find.byTooltip('1. Yes'), findsOneWidget);

    // Read, and nothing is asked: gone.
    h.askKey = true;
    h.ask = null;
    await h.poll(tester);
    expect(find.byTooltip('1. Yes'), findsNothing);
    expect(find.byKey(dock), findsNothing);
    await h.leave(tester);
  });

  testWidgets('a card nobody can confirm is not kept for ever', (WidgetTester tester) async {
    h.ask = _permission();
    await h.pumpView(tester);
    h.askKey = false;
    for (int i = 0; i < 4; i++) {
      await h.poll(tester);
    }
    expect(find.byTooltip('1. Yes'), findsNothing);
    await h.leave(tester);
  });

  group('desktop box', () {
    Future<void> type(WidgetTester tester, String text) async {
      await tester.tap(h.box);
      await tester.pump();
      await tester.enterText(h.box, text);
      await tester.pump();
    }

    testWidgets('one digit and Enter picks that row; the digit alone never answers', (WidgetTester tester) async {
      h.ask = _permission();
      await h.pumpView(tester, palette: DesktopPalette.noche);
      expect(find.byKey(const ValueKey<String>('desktop-chat-blocked')), findsOneWidget);
      expect(find.text(blocked), findsOneWidget, reason: 'said for as long as it holds, not only as a toast');

      await type(tester, '2');
      expect(find.text('Enter para elegir'), findsOneWidget);
      await h.settle(tester);
      await tester.pump(const Duration(seconds: 1));
      expect(h.callsTo('/chat/answer'), isEmpty, reason: 'the digit alone answers nothing');

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await h.settle(tester);
      final Map<String, Object?> sent = h.callsTo('/chat/answer').single;
      expect(sent['row'], 1);
      expect(sent['sig'], 'sig-1');
      expect(sent.containsKey('text'), isFalse);
      expect(h.callsTo('/session/message'), isEmpty);
      expect(sl.get<Outbox>().items, isEmpty);
      expect(h.controllerOf(tester).text, isEmpty);
      await h.leave(tester);
    });

    testWidgets('a digit with no row is not an answer', (WidgetTester tester) async {
      h.ask = _permission();
      await h.pumpView(tester, palette: DesktopPalette.noche);
      await type(tester, '7');
      expect(find.text('Enter para elegir'), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await h.settle(tester);
      expect(h.callsTo('/chat/answer'), isEmpty);
      expect(h.callsTo('/session/message'), isEmpty);
      expect(h.controllerOf(tester).text, '7', reason: 'kept: sending waits for the question');
      await h.leave(tester);
    });

    testWidgets('«3 días» and Enter goes as the free text, not as row 3', (WidgetTester tester) async {
      h.ask = _withFree();
      await h.pumpView(tester, palette: DesktopPalette.noche);
      expect(find.byKey(const ValueKey<String>('desktop-chat-blocked')), findsNothing);
      await type(tester, '3 días');
      expect(find.text('Enter para elegir'), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await h.settle(tester);
      final Map<String, Object?> sent = h
          .callsTo('/chat/answer')
          .where((Map<String, Object?> b) => b['fill'] != true)
          .single;
      expect(sent['row'], 2);
      expect(sent['text'], '3 días');
      expect(h.callsTo('/session/message'), isEmpty);
      await h.leave(tester);
    });

    testWidgets('Alt+2 picks row 2 at once', (WidgetTester tester) async {
      h.ask = _permission();
      await h.pumpView(tester, palette: DesktopPalette.noche);
      await type(tester, 'a medio escribir');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.digit2);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await h.settle(tester);
      expect(h.callsTo('/chat/answer').single['row'], 1);
      expect(h.controllerOf(tester).text, 'a medio escribir', reason: 'the draft is not touched');
      await h.leave(tester);
    });

    testWidgets('a plain 2 while typing a message is just text', (WidgetTester tester) async {
      await h.pumpView(tester, palette: DesktopPalette.noche);
      await type(tester, '2');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await tester.pump();
      expect(h.callsTo('/chat/answer'), isEmpty);
      expect(sl.get<Outbox>().items.single.text, '2', reason: 'no question open: «2» is a message');
      await h.leave(tester);
    });

    testWidgets('two Enters in a row queue the message once', (WidgetTester tester) async {
      await h.pumpView(tester, palette: DesktopPalette.noche);
      await type(tester, 'un solo mensaje');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await tester.pump();
      expect(sl.get<Outbox>().items.where((item) => item.text == 'un solo mensaje'), hasLength(1));
      await h.leave(tester);
    });
  });

  testWidgets('the raw screen: its keys answer it, the composer sends nothing, and the terminal is one tap away', (
    WidgetTester tester,
  ) async {
    int opened = 0;
    h.ask = <String, Object?>{
      'question': 'La IA espera una respuesta',
      'source': 'raw',
      'answerable': false,
      'sig': 'sig-raw',
      'options': <Object?>[],
      'panel': <Object?>[for (int i = 0; i < 20; i++) 'línea $i de la pantalla', 'Overwrite config.toml? [y/N]'],
    };
    await h.pumpView(tester, onOpenTerminal: () => opened++);
    // The end of the screen is what shows: the prompt is there.
    final Rect screen = tester.getRect(find.byKey(const ValueKey<String>('ask-context')));
    final Rect shown = tester.getRect(find.textContaining('Overwrite config.toml? [y/N]'));
    expect(shown.bottom, closeTo(screen.bottom - 9, 1.5), reason: 'scrolled to its last line');
    expect(screen.height, greaterThan(40));
    expect(find.byKey(const ValueKey<String>('ask-key-row')), findsOneWidget);
    // Text typed now would be pasted in the real menu and its Enter would
    // accept the row under the cursor: held, and said.
    expect(
      find.text('Responde con las teclas de arriba o en Terminal'),
      findsOneWidget,
      reason: 'no row to tap: the notice says where the way out is',
    );
    expect(find.text(blocked), findsNothing);
    await tester.enterText(h.box, 'no');
    await tester.pump();
    h.calls.clear();
    await tester.runAsync(() async {
      await tester.tap(find.byTooltip('Enviar; vacío envía Enter'));
      await Future<void>.delayed(const Duration(milliseconds: 80));
    });
    await tester.pump();
    expect(sl.get<Outbox>().items, isEmpty);
    expect(h.callsTo('/session/message'), isEmpty);
    expect(h.callsTo('/key'), isEmpty, reason: 'no Enter either');
    expect(h.controllerOf(tester).text, 'no', reason: 'kept for later');
    ScaffoldMessenger.of(tester.element(h.box)).clearSnackBars();
    await tester.pump();

    // Every key is on screen (they wrap; none hides off to the side).
    for (final String k in <String>['Up', 'Escape', '9', 'y', 'n']) {
      await tester.ensureVisible(find.byKey(ValueKey<String>('ask-key-$k')));
      await tester.pump();
      expect(find.byKey(ValueKey<String>('ask-key-$k')).hitTestable(), findsOneWidget, reason: k);
    }
    expect(
      tester.getSize(find.byKey(const ValueKey<String>('ask-key-y'))).width,
      lessThan(60),
      reason: 'a chip is as wide as its label',
    );

    h.calls.clear();
    await tester.tap(find.byKey(const ValueKey<String>('ask-key-y')));
    await h.settle(tester);
    expect(h.callsTo('/key').single, <String, Object?>{'session': 'term-r1', 'pane': '%1', 'key': 'y'});
    expect(h.callsTo('/chat/answer'), isEmpty);

    h.calls.clear();
    await tester.ensureVisible(find.byKey(const ValueKey<String>('ask-key-Escape')));
    await tester.tap(find.byKey(const ValueKey<String>('ask-key-Escape')));
    await h.settle(tester);
    expect(h.callsTo('/key').single['key'], 'Escape');

    await tester.ensureVisible(find.byKey(const ValueKey<String>('ask-open-terminal')));
    await tester.pump();
    expect(
      tester.getSize(find.byKey(const ValueKey<String>('ask-open-terminal'))).width,
      lessThan(tester.getSize(find.byKey(dock)).width * .7),
      reason: 'as wide as its label, not stretched to the whole row',
    );
    await tester.tap(find.byKey(const ValueKey<String>('ask-open-terminal')));
    await tester.pump();
    expect(opened, 1);
    await h.leave(tester);
  });

  testWidgets('desktop: with a raw screen open the box holds its text and says why', (WidgetTester tester) async {
    h.ask = <String, Object?>{
      'question': 'La IA espera una respuesta',
      'source': 'raw',
      'answerable': false,
      'sig': 'sig-raw',
      'options': <Object?>[],
      'panel': <Object?>['Continue? (y/n)'],
    };
    await h.pumpView(tester, palette: DesktopPalette.noche);
    expect(find.byKey(const ValueKey<String>('desktop-chat-blocked')), findsOneWidget);
    await tester.tap(h.box);
    await tester.enterText(h.box, 'no');
    await tester.pump();
    h.calls.clear();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
    await tester.pump();
    expect(sl.get<Outbox>().items, isEmpty);
    expect(h.callsTo('/session/message'), isEmpty);
    expect(h.callsTo('/key'), isEmpty);
    expect(h.controllerOf(tester).text, 'no');
    await h.leave(tester);
  });

  testWidgets('a question read from the transcript: rows answer, «Other» is said to be in the terminal', (
    WidgetTester tester,
  ) async {
    int opened = 0;
    h.ask = <String, Object?>{
      'question': 'Qué base de datos usamos?',
      'source': 'transcript',
      'sig': 'sig-tr',
      'options': <Object?>[_opt('1', 'Postgres', on: true), _opt('2', 'SQLite'), _opt('3', 'Other', kind: 'free')],
    };
    await h.pumpView(tester, palette: DesktopPalette.noche, onOpenTerminal: () => opened++);
    expect(find.text('Otra respuesta: en la terminal'), findsOneWidget);
    expect(
      find.descendant(of: find.byKey(dock), matching: find.byType(TextField)),
      findsNothing,
      reason: 'no field: the desktop refuses text for this card',
    );
    // The box does not write into «Other», nor answers with its text.
    expect(find.byKey(const ValueKey<String>('desktop-chat-blocked')), findsOneWidget);
    await tester.tap(h.box);
    await tester.enterText(h.box, 'MariaDB');
    await tester.pump(const Duration(seconds: 1));
    await h.settle(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await h.settle(tester);
    expect(h.callsTo('/chat/answer'), isEmpty, reason: 'neither fill nor text');
    expect(h.callsTo('/session/message'), isEmpty);
    expect(h.controllerOf(tester).text, 'MariaDB');

    await tester.tap(find.byKey(const ValueKey<String>('ask-open-terminal')));
    await tester.pump();
    expect(opened, 1);

    // A numbered row is answered from here.
    await tester.tap(find.byTooltip('2. SQLite'));
    await h.settle(tester);
    final Map<String, Object?> sent = h.callsTo('/chat/answer').single;
    expect(sent['row'], 1);
    expect(sent.containsKey('text'), isFalse);
    await h.leave(tester);
  });

  testWidgets('a question that cannot be answered from here has no rows to tap', (WidgetTester tester) async {
    h.ask = <String, Object?>{..._permission(), 'answerable': false, 'source': 'scrollback'};
    await h.pumpView(tester);
    expect(find.text('Do you want to proceed?'), findsOneWidget);
    await tester.ensureVisible(find.byTooltip('1. Yes'));
    await tester.tap(find.byTooltip('1. Yes'), warnIfMissed: false);
    await h.settle(tester);
    expect(h.callsTo('/chat/answer'), isEmpty);
    expect(h.callsTo('/key'), isEmpty);
    expect(find.byKey(const ValueKey<String>('ask-key-row')), findsOneWidget);
    await h.leave(tester);
  });

  testWidgets('two taps on an option send one answer', (WidgetTester tester) async {
    final Completer<void> gate = Completer<void>();
    h.ask = _permission();
    h.onAnswer = (Map<String, Object?> _) async {
      await gate.future;
      return jsonResponse(<String, Object?>{'ok': true});
    };
    await h.pumpView(tester);
    await tester.ensureVisible(find.byTooltip('1. Yes'));
    await tester.tap(find.byTooltip('1. Yes'));
    await tester.pump();
    await tester.tap(find.byTooltip('1. Yes'), warnIfMissed: false);
    await tester.tap(find.byTooltip('2. No'), warnIfMissed: false);
    await h.settle(tester, rounds: 2);
    expect(h.callsTo('/chat/answer'), hasLength(1));
    gate.complete();
    await h.settle(tester);
    expect(h.callsTo('/chat/answer'), hasLength(1));
    await h.leave(tester);
  });

  testWidgets('an answer that blows up leaves the card usable', (WidgetTester tester) async {
    int tries = 0;
    h.ask = _permission();
    h.onAnswer = (Map<String, Object?> _) {
      tries++;
      if (tries == 1) throw StateError('se cayó el enlace');
      return jsonResponse(<String, Object?>{'ok': true});
    };
    await h.pumpView(tester);
    await tester.ensureVisible(find.byTooltip('1. Yes'));
    await tester.tap(find.byTooltip('1. Yes'));
    await h.settle(tester);
    expect(find.byTooltip('1. Yes'), findsOneWidget, reason: 'not answered: the card stays');
    // Not dimmed and dead: the second tap goes out.
    await tester.tap(find.byTooltip('1. Yes'));
    await h.settle(tester);
    expect(tries, 2);
    await h.leave(tester);
  });

  testWidgets('settled: false keeps the card and says it was not confirmed', (WidgetTester tester) async {
    h.ask = _permission();
    h.onAnswer = (Map<String, Object?> _) => jsonResponse(<String, Object?>{'ok': true, 'settled': false});
    await h.pumpView(tester);
    await tester.ensureVisible(find.byTooltip('1. Yes'));
    await tester.tap(find.byTooltip('1. Yes'));
    await h.settle(tester);
    expect(find.text(kAnswerNotSettled), findsOneWidget);
    expect(find.byTooltip('1. Yes'), findsOneWidget);
    await h.leave(tester);
  });

  testWidgets('phone: text meant for the question that does not go stays in the box, never sent as a message', (
    WidgetTester tester,
  ) async {
    h.ask = _withFree();
    h.onAnswer = (Map<String, Object?> body) => body['fill'] == true
        ? jsonResponse(<String, Object?>{'ok': true})
        : http.Response(
            '{"ok":false,"error":"El menú cambió"}',
            409,
            headers: <String, String>{'content-type': 'application/json'},
          );
    await h.pumpView(tester);
    await tester.enterText(h.box, 'tres días');
    await tester.pump();
    await tester.runAsync(() async {
      await tester.tap(find.byTooltip('Enviar; vacío envía Enter'));
      await Future<void>.delayed(const Duration(milliseconds: 80));
    });
    await tester.pump();
    expect(h.callsTo('/chat/answer').where((Map<String, Object?> b) => b['fill'] != true), hasLength(1));
    expect(h.controllerOf(tester).text, 'tres días');
    expect(sl.get<Outbox>().items, isEmpty, reason: 'an answer is never queued as a chat message');
    expect(h.callsTo('/session/message'), isEmpty);
    await h.leave(tester);
  });

  testWidgets('phone: a lone digit and Enviar picks the row', (WidgetTester tester) async {
    h.ask = _permission();
    await h.pumpView(tester);
    await tester.enterText(h.box, '1');
    await tester.pump();
    expect(find.text('Enviar para elegir'), findsOneWidget, reason: 'a phone has no Enter that sends');
    await tester.runAsync(() async {
      await tester.tap(find.byTooltip('Enviar; vacío envía Enter'));
      await Future<void>.delayed(const Duration(milliseconds: 80));
    });
    await tester.pump();
    expect(h.callsTo('/chat/answer').single['row'], 0);
    expect(sl.get<Outbox>().items, isEmpty);
    expect(h.controllerOf(tester).text, isEmpty);
    await h.leave(tester);
  });

  testWidgets('phone with the keyboard up: the card folds to a bar that opens with a tap', (WidgetTester tester) async {
    h.ask = _permission();
    await h.pumpView(tester, viewInsets: const EdgeInsets.only(bottom: 320));
    expect(find.byKey(const ValueKey<String>('ask-dock-folded')), findsOneWidget);
    expect(find.text('La IA pregunta · 2 opciones'), findsOneWidget);
    expect(find.byTooltip('1. Yes'), findsNothing);
    // A digit in the box: the bar names the row the arrow will pick.
    await tester.enterText(h.box, '2');
    await tester.pump();
    expect(find.text('2. No · Enviar para elegir'), findsOneWidget);
    await tester.enterText(h.box, '');
    await tester.pump();
    expect(find.text('La IA pregunta · 2 opciones'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('ask-dock-folded')));
    await tester.pump();
    expect(find.byTooltip('1. Yes'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await h.leave(tester);
  });

  testWidgets('another pane asks: a chip takes there, with no request of its own', (WidgetTester tester) async {
    h.stateRows = <Map<String, Object?>>[
      SessionHarness.pane('%1', active: true),
      SessionHarness.pane('%2', status: 'waiting'),
    ];
    await h.pumpView(tester);
    expect(find.byKey(const ValueKey<String>('ask-other-pane')), findsOneWidget);
    expect(find.textContaining('Otro pane te pregunta'), findsOneWidget);
    final Set<String> paths = <String>{for (final (String, Map<String, Object?>) c in h.calls) c.$1};
    expect(
      paths.difference(<String>{'/state', '/chat/transcript', '/session-seen', '/pane-extensions'}),
      isEmpty,
      reason: 'the chip reads the panes already polled',
    );

    h.calls.clear();
    await tester.tap(find.text('Ver'));
    await h.settle(tester);
    expect(h.callsTo('/chat/transcript').last['pane'], '%2');
    expect(find.byKey(const ValueKey<String>('ask-other-pane')), findsNothing, reason: 'we are in that pane now');
    await h.leave(tester);
  });

  testWidgets('no chip when the only pane waiting is this one', (WidgetTester tester) async {
    h.stateRows = <Map<String, Object?>>[
      SessionHarness.pane('%1', status: 'waiting', active: true),
      SessionHarness.pane('%2'),
    ];
    await h.pumpView(tester);
    expect(find.byKey(const ValueKey<String>('ask-other-pane')), findsNothing);
    await h.leave(tester);
  });

  testWidgets('900×600 with a long command and 9 rows: the row the digit names is in view', (
    WidgetTester tester,
  ) async {
    h.ask = <String, Object?>{
      'question': 'Elige una',
      'sig': 'sig-long',
      'detail': <Object?>[for (int i = 0; i < 60; i++) 'línea $i del plan propuesto'],
      'options': <Object?>[for (int i = 1; i <= 9; i++) _opt('$i', 'Opción $i', on: i == 1)],
    };
    await h.pumpView(tester, palette: DesktopPalette.noche, size: const Size(900, 600));
    final Rect area = tester.getRect(find.byKey(dock));
    // The long command scrolls in its own box; it does not push the rows away.
    expect(tester.getSize(find.byKey(const ValueKey<String>('ask-context'))).height, lessThan(area.height * .5));
    expect(find.byTooltip('1. Opción 1').hitTestable(), findsOneWidget, reason: 'the first row shows at once');

    await tester.tap(h.box);
    await tester.enterText(h.box, '8');
    await tester.pump();
    await tester.pump();
    final Rect row = tester.getRect(find.byTooltip('8. Opción 8'));
    expect(row.top, greaterThanOrEqualTo(area.top - .5));
    expect(row.bottom, lessThanOrEqualTo(area.bottom + .5), reason: 'whole, inside the dock');
    expect(find.text('Enter para elegir').hitTestable(), findsOneWidget);
    expect(
      tester.getRect(find.byType(CustomScrollView).first).height,
      greaterThanOrEqualTo(56),
      reason: 'the conversation keeps its strip',
    );
    expect(tester.takeException(), isNull);
    await h.leave(tester);
  });

  testWidgets('the dock never takes more than the chat has (a phone on its side, keyboard up)', (
    WidgetTester tester,
  ) async {
    h.ask = <String, Object?>{
      'question': 'Elige una',
      'sig': 'sig-low',
      'detail': <Object?>[for (int i = 0; i < 30; i++) 'línea $i'],
      'options': <Object?>[for (int i = 1; i <= 6; i++) _opt('$i', 'Opción $i', on: i == 1)],
    };
    await h.pumpView(tester, size: const Size(640, 360));
    expect(tester.takeException(), isNull, reason: 'no overflow');
    final Rect area = tester.getRect(find.byKey(dock));
    final Rect feed = tester.getRect(find.byType(CustomScrollView).first);
    expect(feed.height, greaterThan(0));
    expect(area.top, greaterThanOrEqualTo(feed.bottom - .5), reason: 'under the conversation, not over it');
    await h.leave(tester);
  });

  testWidgets('phone with the keyboard up: a pending approval folds too', (WidgetTester tester) async {
    h.hubApproval = <String, Object?>{
      'id': 'ap-1',
      'server': 'gmail',
      'tool': 'send_message',
      'preview': 'Enviar correo a …',
      'actionLabel': 'Enviar',
    };
    await h.pumpView(tester, viewInsets: const EdgeInsets.only(bottom: 320));
    expect(find.byKey(const ValueKey<String>('hub-folded')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('hub-approve-btn')), findsNothing);
    await tester.tap(find.byKey(const ValueKey<String>('hub-folded')));
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('hub-approve-btn')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await h.leave(tester);
  });

  testWidgets(
    'desktop: after a click on the card the caret is back in the box, and digit + Enter still answers',
    (WidgetTester tester) async {
      h.ask = _permission();
      h.onAnswer = (Map<String, Object?> _) => jsonResponse(<String, Object?>{'ok': true, 'settled': false});
      await h.pumpView(tester, palette: DesktopPalette.noche);
      await tester.tap(h.box, kind: PointerDeviceKind.mouse);
      await tester.pump();
      final FocusNode focus = tester.widget<TextField>(h.box).focusNode!;
      expect(focus.hasFocus, isTrue);

      // A real mouse click on a row (on a desktop a click outside a field
      // takes its caret away).
      await tester.tap(find.byTooltip('1. Yes'), kind: PointerDeviceKind.mouse);
      await h.settle(tester);
      expect(h.callsTo('/chat/answer'), hasLength(1));
      expect(focus.hasFocus, isTrue, reason: 'the caret is still where the person writes');

      await tester.enterText(h.box, '2');
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await h.settle(tester);
      expect(h.callsTo('/chat/answer'), hasLength(2));
      expect(h.callsTo('/chat/answer').last['row'], 1);
      await h.leave(tester);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets(
    'desktop: a click on a key of the card or on ‹ › leaves the caret in the box',
    (WidgetTester tester) async {
      h.ask = <String, Object?>{
        'question': 'Dos preguntas',
        'source': 'screen',
        'answerable': false,
        'sig': 'sig-tabs',
        'tabs': <Object?>[
          <String, Object?>{'label': 'Base', 'done': false},
          <String, Object?>{'label': 'Deploy', 'done': false},
        ],
        'options': <Object?>[_opt('1', 'Postgres', on: true), _opt('2', 'SQLite')],
      };
      await h.pumpView(tester, palette: DesktopPalette.noche);
      await tester.tap(h.box, kind: PointerDeviceKind.mouse);
      await tester.pump();
      final FocusNode focus = tester.widget<TextField>(h.box).focusNode!;
      expect(focus.hasFocus, isTrue);
      // ‹ › are as wide as their glyph, side by side with the tabs.
      final Rect prev = tester.getRect(find.byKey(const ValueKey<String>('ask-tab-prev')));
      final Rect next = tester.getRect(find.byKey(const ValueKey<String>('ask-tab-next')));
      expect(prev.width, lessThan(60));
      expect((next.center.dy - prev.center.dy).abs(), lessThan(1), reason: 'on one line with the tabs');

      h.calls.clear();
      await tester.tap(find.byKey(const ValueKey<String>('ask-tab-next')), kind: PointerDeviceKind.mouse);
      await h.settle(tester);
      expect(h.callsTo('/key').single['key'], 'Right');
      expect(focus.hasFocus, isTrue);

      h.calls.clear();
      await tester.ensureVisible(find.byKey(const ValueKey<String>('ask-key-Down')));
      await tester.tap(find.byKey(const ValueKey<String>('ask-key-Down')), kind: PointerDeviceKind.mouse);
      await h.settle(tester);
      expect(h.callsTo('/key').single['key'], 'Down');
      expect(focus.hasFocus, isTrue);
      await h.leave(tester);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets(
    'desktop: the card\'s own field keeps its caret when a row is clicked',
    (WidgetTester tester) async {
      h.ask = <String, Object?>{
        'question': 'Qué incluyo?',
        'sig': 'sig-multi',
        'multi': true,
        'options': <Object?>[
          _opt('1', 'Pruebas', on: true, checked: false),
          _opt('2', 'Type something', kind: 'free'),
          <String, Object?>{'key': '', 'label': 'Submit', 'kind': 'submit'},
        ],
      };
      await h.pumpView(tester, palette: DesktopPalette.noche);
      final Finder free = find.descendant(of: find.byKey(dock), matching: find.byType(TextField));
      await tester.tap(free, kind: PointerDeviceKind.mouse);
      await tester.pump();
      final FocusNode inCard = tester.widget<TextField>(free).focusNode!;
      expect(inCard.hasFocus, isTrue);
      await tester.tap(find.byTooltip('1. Pruebas'), kind: PointerDeviceKind.mouse);
      await h.settle(tester);
      // The tick carries what the person saw, so two devices do not undo
      // each other.
      expect(h.callsTo('/chat/answer').where((Map<String, Object?> b) => b['fill'] != true).single['checked'], isFalse);
      expect(inCard.hasFocus, isTrue, reason: 'still writing the other answer');
      await h.leave(tester);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets('two permissions with the same question and rows: the card shows the one that is open now', (
    WidgetTester tester,
  ) async {
    Map<String, Object?> permission(String command) => <String, Object?>{
      'question': 'Do you want to proceed?',
      'detail': <Object?>['Bash command', command],
      'sig': 'same-sig',
      'options': <Object?>[_opt('1', 'Yes', on: true), _opt('2', 'No')],
    };
    h.ask = permission('git status');
    // The first is approved in the terminal as the tap is on its way: the
    // desktop cannot confirm, and the pane now asks for something else.
    h.onAnswer = (Map<String, Object?> _) {
      h.ask = permission('rm -rf build');
      return jsonResponse(<String, Object?>{'ok': true, 'settled': false});
    };
    await h.pumpView(tester);
    expect(find.textContaining('git status'), findsOneWidget);
    await tester.ensureVisible(find.byTooltip('1. Yes'));
    await tester.tap(find.byTooltip('1. Yes'));
    await h.settle(tester);
    await h.poll(tester);
    expect(find.textContaining('rm -rf build'), findsOneWidget, reason: 'what a retry would approve is on screen');
    expect(find.textContaining('git status'), findsNothing);
    await h.leave(tester);
  });

  testWidgets('an unconfirmed answer and a pane that cannot be read: the old card is not kept', (
    WidgetTester tester,
  ) async {
    h.ask = _permission();
    h.onAnswer = (Map<String, Object?> _) {
      h.askKey = false;
      return jsonResponse(<String, Object?>{'ok': true, 'settled': false});
    };
    await h.pumpView(tester);
    await tester.ensureVisible(find.byTooltip('1. Yes'));
    await tester.tap(find.byTooltip('1. Yes'));
    await h.settle(tester);
    await h.poll(tester);
    expect(find.byTooltip('1. Yes'), findsNothing);
    await h.leave(tester);
  });

  testWidgets('a slash command is not an answer to «Type something»: it waits', (WidgetTester tester) async {
    h.ask = _withFree();
    h.onSlash = (Map<String, String> _) => jsonResponse(<String, Object?>{
      'ok': true,
      'agent': 'claude',
      'etag': 'e1',
      'commands': <Object?>[
        <String, Object?>{'name': '/compact', 'insert': '/compact', 'description': 'Resume'},
      ],
    });
    await h.pumpView(tester, palette: DesktopPalette.noche);
    await tester.tap(h.box);
    await tester.enterText(h.box, '/compact ');
    await h.settle(tester);
    await tester.pump(const Duration(seconds: 1));
    await h.settle(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await h.settle(tester);
    expect(
      h.callsTo('/chat/answer').where((Map<String, Object?> b) => (b['text'] as String? ?? '').contains('/compact')),
      isEmpty,
      reason: 'neither sent as the answer nor mirrored into the row',
    );
    expect(h.callsTo('/session/message'), isEmpty);
    expect(h.controllerOf(tester).text, '/compact ');
    expect(find.text(blocked), findsWidgets);
    await h.leave(tester);
  });

  testWidgets('the conversation is not rebuilt when only the question\'s cursor moves', (WidgetTester tester) async {
    Map<String, Object?> menu(int on) => <String, Object?>{
      'question': 'Do you want to proceed?',
      'sig': 'sig-1',
      'options': <Object?>[_opt('1', 'Yes', on: on == 0), _opt('2', 'No', on: on == 1)],
    };
    h.ask = menu(0);
    await h.pumpView(tester);
    final Widget before = tester.widget(find.byType(CustomScrollView).first);
    h.ask = menu(1);
    await h.poll(tester);
    expect(identical(tester.widget(find.byType(CustomScrollView).first), before), isTrue);
    // A question closing is a reason: «working» may show again.
    h.ask = null;
    await h.poll(tester);
    expect(find.byKey(dock), findsNothing);
    expect(identical(tester.widget(find.byType(CustomScrollView).first), before), isFalse);
    await h.leave(tester);
  });

  testWidgets('the chat tells the shell when it shows something to answer, of any source', (WidgetTester tester) async {
    final List<bool> told = <bool>[];
    h.ask = <String, Object?>{
      'question': 'La IA espera una respuesta',
      'source': 'raw',
      'answerable': false,
      'sig': 'r',
      'options': <Object?>[],
      'panel': <Object?>['Continue? (y/n)'],
    };
    await h.pumpView(tester, palette: DesktopPalette.noche, onAsking: told.add);
    expect(told, <bool>[true]);
    h.ask = null;
    await h.poll(tester);
    expect(told, <bool>[true, false]);
    h.hubApproval = <String, Object?>{'id': 'ap', 'server': 's', 'tool': 't', 'preview': 'p', 'actionLabel': 'a'};
    await h.poll(tester);
    expect(told, <bool>[true, false, true]);
    await h.leave(tester);
  });

  // The dock as the desktop shell leaves it at 900×600 (tabs, header, guard
  // bar and composer taken): about 180 px. Nothing is scrolled by the test.
  group('a 180 px dock', () {
    Future<Rect> pumpDock(WidgetTester tester, Map<String, Object?> ask, {String? armed, double height = 180}) async {
      final ValueNotifier<String?> digit = ValueNotifier<String?>(armed);
      addTearDown(digit.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: DesktopPalette.noche.toThemeData(),
          home: Scaffold(
            // As in the chat: a column, the dock at its foot.
            body: Column(
              mainAxisAlignment: MainAxisAlignment.end,
              children: <Widget>[
                SizedBox(
                  width: 640,
                  child: AskDock(
                    ask: AskPrompt.tryParse(ask),
                    hubApproval: null,
                    busy: false,
                    maxHeight: height,
                    desktop: true,
                    armed: digit,
                    onAnswer: (AskPrompt a, AskOption o, String? text) {},
                    onDecideHub: (_, _) {},
                    onKey: (String key) {},
                    onOpenTerminal: () {},
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      final Rect area = tester.getRect(find.byKey(dock));
      expect(area.height, lessThanOrEqualTo(height + .5));
      return area;
    }

    void inside(WidgetTester tester, Finder what, Rect area, String name) {
      final Rect r = tester.getRect(what);
      expect(r.top, greaterThanOrEqualTo(area.top - .5), reason: '$name starts in the dock');
      expect(r.bottom, lessThanOrEqualTo(area.bottom + .5), reason: '$name ends in the dock');
      expect(what.hitTestable(), findsOneWidget, reason: '$name can be pressed');
    }

    testWidgets('the raw screen with 24 lines: every key and «Ver en Terminal» show at once', (
      WidgetTester tester,
    ) async {
      final Rect area = await pumpDock(tester, <String, Object?>{
        'question': '',
        'source': 'raw',
        'answerable': false,
        'sig': 'sig-raw-24',
        'options': <Object?>[],
        'panel': <Object?>[for (int i = 0; i < 23; i++) 'línea $i de la pantalla', 'Overwrite? [y/N]'],
      });
      for (final (String _, String key, String _) k in AskKeyRow.keys) {
        inside(tester, find.byKey(ValueKey<String>('ask-key-${k.$2}')), area, 'key ${k.$2}');
      }
      inside(tester, find.byKey(const ValueKey<String>('ask-open-terminal')), area, '«Ver en Terminal»');
      // The screen is under them, in its own box, at its smallest.
      final Rect screen = tester.getRect(find.byKey(const ValueKey<String>('ask-context')));
      expect(screen.height, lessThanOrEqualTo(48.5));
      expect(screen.top, greaterThan(tester.getRect(find.byKey(const ValueKey<String>('ask-key-row'))).bottom));
      expect(tester.takeException(), isNull);
    });

    for (final bool cursor in <bool>[true, false]) {
      testWidgets('a long command and 4 rows: row 1 shows whole (${cursor ? 'the cursor on it' : 'no cursor known'})', (
        WidgetTester tester,
      ) async {
        final Rect area = await pumpDock(tester, <String, Object?>{
          'question': 'Do you want to proceed?',
          'sig': 'sig-4',
          'detail': <Object?>[for (int i = 0; i < 60; i++) 'línea $i del comando'],
          'options': <Object?>[for (int i = 1; i <= 4; i++) _opt('$i', 'Opción $i', on: cursor && i == 1)],
        });
        // The command gave way first: its smallest, not a share of the dock.
        expect(tester.getSize(find.byKey(const ValueKey<String>('ask-context'))).height, lessThanOrEqualTo(48.5));
        inside(tester, find.byTooltip('1. Opción 1'), area, 'row 1');
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('9 rows and the digit 8 in the box: row 8 shows whole', (WidgetTester tester) async {
      final Rect area = await pumpDock(tester, <String, Object?>{
        'question': 'Elige una',
        'sig': 'sig-9',
        'detail': <Object?>[for (int i = 0; i < 60; i++) 'línea $i del plan'],
        'options': <Object?>[for (int i = 1; i <= 9; i++) _opt('$i', 'Opción $i', on: i == 1)],
      }, armed: '8');
      inside(tester, find.byTooltip('8. Opción 8'), area, 'row 8');
      expect(tester.takeException(), isNull);
    });

    testWidgets('with room to spare the command takes what the rows leave, never over 42 %', (
      WidgetTester tester,
    ) async {
      final Rect area = await pumpDock(tester, <String, Object?>{
        'question': 'Do you want to proceed?',
        'sig': 'sig-room',
        'detail': <Object?>[for (int i = 0; i < 60; i++) 'línea $i del comando'],
        'options': <Object?>[_opt('1', 'Yes', on: true), _opt('2', 'No')],
      }, height: 420);
      final double context = tester.getSize(find.byKey(const ValueKey<String>('ask-context'))).height;
      expect(context, greaterThan(100));
      expect(context, lessThanOrEqualTo(420 * .42));
      inside(tester, find.byTooltip('1. Yes'), area, 'row 1');
      inside(tester, find.byTooltip('2. No'), area, 'row 2');
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('phone: opening the pane guard over the chat takes the caret out of the box', (
    WidgetTester tester,
  ) async {
    int expanded = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PaneGuardOverlay(
            info: const PaneGuardInfo(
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
            ),
            onExpanded: () => expanded++,
            child: const SizedBox.expand(),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(expanded, 0, reason: 'it starts folded');
    await tester.tap(find.byKey(const ValueKey<String>('pane-guard-expand')));
    await tester.pump();
    expect(expanded, 1);
  });

  group('Context Guard veil', () {
    const PaneGuardInfo urgent = PaneGuardInfo(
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
    const ValueKey<String> veil = ValueKey<String>('desktop-guard-veil');

    Widget app({required bool hold}) => MaterialApp(
      theme: DesktopPalette.noche.toThemeData(),
      home: Scaffold(
        body: ContextGuardBanner(
          info: urgent,
          holdFolded: hold,
          child: const Center(child: Text('La pregunta')),
        ),
      ),
    );

    testWidgets('does not open by itself over an open question, and still opens by hand', (WidgetTester tester) async {
      await tester.pumpWidget(app(hold: true));
      expect(find.byKey(const ValueKey<String>('desktop-guard-bar')), findsOneWidget);
      expect(find.byKey(veil), findsNothing);
      await tester.tap(find.byKey(const ValueKey<String>('desktop-guard-expand-btn')));
      await tester.pump();
      expect(find.byKey(veil), findsOneWidget);
    });

    testWidgets('opening the veil takes the caret out of the chat under it', (WidgetTester tester) async {
      final FocusNode focus = FocusNode();
      addTearDown(focus.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: DesktopPalette.noche.toThemeData(),
          home: Scaffold(
            body: ContextGuardBanner(
              info: urgent,
              holdFolded: true,
              child: Align(
                alignment: Alignment.bottomCenter,
                child: TextField(focusNode: focus),
              ),
            ),
          ),
        ),
      );
      focus.requestFocus();
      await tester.pump();
      expect(focus.hasFocus, isTrue);
      await tester.tap(find.byKey(const ValueKey<String>('desktop-guard-expand-btn')));
      await tester.pump();
      await tester.pump();
      expect(find.byKey(veil), findsOneWidget);
      expect(focus.hasFocus, isFalse, reason: 'a list of commands would float over the veil');
    });

    testWidgets('one that opened by itself folds when the question arrives; one opened by hand stays', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(app(hold: false));
      expect(find.byKey(veil), findsOneWidget);
      await tester.pumpWidget(app(hold: true));
      expect(find.byKey(veil), findsNothing);

      await tester.pumpWidget(app(hold: false));
      await tester.tap(find.byKey(const ValueKey<String>('desktop-guard-expand-btn')));
      await tester.pump();
      expect(find.byKey(veil), findsOneWidget);
      await tester.pumpWidget(app(hold: true));
      expect(find.byKey(veil), findsOneWidget, reason: 'the person opened it');
    });
  });
}
