import 'package:comandos_mobile/core/models/ask_prompt.dart';
import 'package:comandos_mobile/core/models/session_feed.dart';
import 'package:comandos_mobile/core/models/transcript.dart';
import 'package:comandos_mobile/features/chat/ask_card.dart';
import 'package:comandos_mobile/features/chat/markdown.dart';
import 'package:comandos_mobile/features/chat/message_view.dart';
import 'package:comandos_mobile/features/chat/pane_rows.dart';
import 'package:comandos_mobile/features/desktop/pane_header_bar.dart';
import 'package:comandos_mobile/ui/palettes.dart';
import 'package:comandos_mobile/ui/style_prefs.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const String _richSampleMd = r'''
## Resumen técnico

Pulsa <kbd>Esc</kbd> para <mark>cancelar</mark> o revisa `mobile/lib/features/chat/markdown.dart`.

> Nota editorial: el bloque de cita conserva sus botones de copiar en los 5 estilos.

```diff
+++ b/lib/app.dart
@@ -1,2 +1,3 @@
-final oldVal = 1;
+final nextVal = 2;
```

```bash
$ flutter test test/features/chat_a11y_layout_gate_test.dart
```

| Modo | Ancho | Estado |
|---|---:|---|
| Lectura | 730 | Intacto |
| Documento | 760 | OK |

- [ ] Verificar layout a 360 px
- [x] Verificar contraste WCAG AA
- [ ] Verificar text scale 200%
''';

void main() {
  setUp(() {
    DesktopPaletteController.instance.resetForTest();
    StylePrefs.resetForTest();
  });

  tearDown(() {
    DesktopPaletteController.instance.resetForTest();
    StylePrefs.resetForTest();
  });

  testWidgets(
      'Flutter A11y & Layout Gate: all 5 chat styles × Noche/Día × 360px/960px × 1x/2x textScale render zero overflows with compact pills',
      (WidgetTester tester) async {
    final ChatMessage aiMsg = ChatMessage(ChatRole.assistant, _richSampleMd, id: 'gate-ai-1');
    final BubbleEdits edits = BubbleEdits();
    addTearDown(edits.dispose);

    final List<(DesktopPalette, double, double, bool)> matrix = <(DesktopPalette, double, double, bool)>[
      (DesktopPalette.noche, 960, 1.0, true),
      (DesktopPalette.dia, 960, 1.0, true),
      (DesktopPalette.noche, 360, 1.0, false),
      (DesktopPalette.dia, 360, 1.5, false),
      (DesktopPalette.noche, 960, 2.0, true),
    ];

    for (final ChatMarkdownStyle st in ChatMarkdownStyle.values) {
      StylePrefs.instance.setChatStyle(st);
      for (final (DesktopPalette pal, double width, double scale, bool desktop) in matrix) {
        await tester.pumpWidget(
          MaterialApp(
            theme: pal.toThemeData(),
            home: MediaQuery(
              data: MediaQueryData(size: Size(width, 900), textScaler: TextScaler.linear(scale)),
              child: Scaffold(
                body: SizedBox(
                  width: width,
                  child: SingleChildScrollView(
                    child: MarkdownLinkScope(
                      handler: MarkdownLinkHandler.clipboard,
                      onRunCommand: (_) {},
                      child: MessageView(aiMsg, edits: edits, desktop: desktop),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(
          tester.takeException(),
          isNull,
          reason: 'Overflow/exception in style=${st.id} theme=${pal.id} w=$width scale=$scale',
        );

        if (desktop && scale == 1.0) {
          final Rect copyRect = tester.getRect(find.byKey(const ValueKey<String>('ai-copy-plain')));
          final Rect mdRect = tester.getRect(find.byKey(const ValueKey<String>('ai-copy-md')));
          expect(copyRect.width, lessThan(120), reason: '${st.id}/${pal.id}: Copiar button expanded');
          expect(mdRect.width, lessThan(100), reason: '${st.id}/${pal.id}: MD button expanded');
          expect((copyRect.top - mdRect.top).abs(), lessThan(2.0), reason: '${st.id}/${pal.id}: footer buttons stacked');
        }
      }
    }

    // Verify Flutter Semantics labeledTapTargetGuideline on desktop Documento + Noche.
    final SemanticsHandle handle = tester.ensureSemantics();
    try {
      StylePrefs.instance.setChatStyle(ChatMarkdownStyle.documento);
      await tester.pumpWidget(
        MaterialApp(
          theme: DesktopPalette.noche.toThemeData(),
          home: Scaffold(
            body: SizedBox(
              width: 960,
              child: SingleChildScrollView(
                child: MarkdownLinkScope(
                  handler: MarkdownLinkHandler.clipboard,
                  onRunCommand: (_) {},
                  child: MessageView(aiMsg, edits: edits, desktop: true),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
    } finally {
      handle.dispose();
    }
  });

  testWidgets('Flutter A11y & Layout Gate: AskCard (3 risk tiers) & HubApprovalCard at 340px + 1.5x textScale',
      (WidgetTester tester) async {
    final SemanticsHandle handle = tester.ensureSemantics();
    try {

    const List<AskPrompt> prompts = <AskPrompt>[
      AskPrompt(
        sig: 'q1',
        question: '¿Qué base de datos prefieres?',
        options: <AskOption>[
          AskOption(row: 0, key: '1', label: 'Postgres'),
          AskOption(row: 1, key: '2', label: 'SQLite'),
        ],
      ),
      AskPrompt(
        sig: 'w1',
        question: '¿Permitir editar mobile/lib/app.dart?',
        detail: <String>['+final ok = true;'],
        options: <AskOption>[
          AskOption(row: 0, key: '1', label: 'Sí'),
          AskOption(row: 1, key: '2', label: 'No'),
        ],
      ),
      AskPrompt(
        sig: 'd1',
        question: '¿Ejecutar comando destructivo?',
        detail: <String>['rm -rf /tmp/cache'],
        options: <AskOption>[
          AskOption(row: 0, key: '1', label: 'Sí, borrar'),
          AskOption(row: 1, key: '2', label: 'Cancelar'),
        ],
      ),
    ];

    for (final DesktopPalette pal in const <DesktopPalette>[DesktopPalette.noche, DesktopPalette.dia]) {
      for (final AskPrompt ask in prompts) {
        await tester.pumpWidget(
          MaterialApp(
            theme: pal.toThemeData(),
            home: MediaQuery(
              data: const MediaQueryData(size: Size(340, 800), textScaler: TextScaler.linear(1.5)),
              child: Scaffold(
                body: SizedBox(
                  width: 340,
                  child: SingleChildScrollView(
                    child: AskCard(
                      ask: ask,
                      maxHeight: 500,
                      onAnswer: (_, __) {},
                      onKey: (_) {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull, reason: 'AskCard ${ask.sig} overflowed on ${pal.id} @340px 1.5x');
      }

      const HubApproval hub = HubApproval(
        id: 'hub-gate',
        server: 'whatsapp',
        tool: 'send_message',
        preview: 'Para: +520000000000\nMensaje: Prueba de layout a 340px',
        actionLabel: 'Enviar ahora',
        remainingSecs: 60,
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: pal.toThemeData(),
          home: MediaQuery(
            data: const MediaQueryData(size: Size(340, 800), textScaler: TextScaler.linear(1.5)),
            child: Scaffold(
              body: SizedBox(
                width: 340,
                child: SingleChildScrollView(
                  child: HubApprovalCard(approval: hub, maxHeight: 500, onDecide: (_) {}),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull, reason: 'HubApprovalCard overflowed on ${pal.id} @340px 1.5x');
      expect(tester.getSize(find.byKey(const ValueKey<String>('hub-copy-btn'))).width, lessThan(140));
      await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
    }
    } finally {
      handle.dispose();
    }
  });

  testWidgets('Flutter A11y & Layout Gate: PaneHeaderBar with terminal 4-click zoom at 320/460/580/960px',
      (WidgetTester tester) async {
    for (final DesktopPalette pal in const <DesktopPalette>[DesktopPalette.noche, DesktopPalette.dia]) {
      for (final double w in const <double>[320, 460, 580, 960]) {
        for (final bool chatMode in const <bool>[false, true]) {
          await tester.pumpWidget(
            MaterialApp(
              theme: pal.toThemeData(),
              home: Scaffold(
                body: SizedBox(
                  width: w,
                  child: PaneHeaderBar(
                    session: 'gate-s',
                    sessionTitle: 'ComandOS',
                    row: const PaneRow(pane: '%9', agent: 'claude', model: 'claude-opus-5-6', effort: 'xhigh'),
                    guardHealth: const GuardHealth(),
                    extSummary: const <String, Object?>{},
                    showChatStyle: chatMode,
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(tester.takeException(), isNull, reason: 'PaneHeaderBar overflowed at w=$w chat=$chatMode ${pal.id}');
        }
      }
    }
  });
}
