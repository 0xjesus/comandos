import 'package:comandos_mobile/core/models/ask_prompt.dart';
import 'package:comandos_mobile/core/models/session_feed.dart';
import 'package:comandos_mobile/core/models/transcript.dart';
import 'package:comandos_mobile/features/chat/ask_card.dart';
import 'package:comandos_mobile/features/chat/code_tokens.dart';
import 'package:comandos_mobile/features/chat/markdown.dart';
import 'package:comandos_mobile/features/chat/message_view.dart';
import 'package:comandos_mobile/features/chat/pane_rows.dart';
import 'package:comandos_mobile/features/desktop/pane_header_bar.dart';
import 'package:comandos_mobile/features/webpanel/terminal_pane.dart';
import 'package:comandos_mobile/ui/palettes.dart';
import 'package:comandos_mobile/ui/style_prefs.dart';
import 'package:comandos_mobile/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUp(() {
    DesktopPaletteController.instance.resetForTest();
    StylePrefs.resetForTest();
  });

  tearDown(() {
    DesktopPaletteController.instance.resetForTest();
    StylePrefs.resetForTest();
  });

  testWidgets('Terminal 4-click global zoom steps 13.5 -> 15.5 -> 17.5 -> 19.5 -> 21.5 -> 13.5 + direct reset',
      (WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: const Scaffold(
          body: SizedBox(
            width: 960,
            child: PaneHeaderBar(
              session: 'term-1',
              sessionTitle: 'ComandOS',
              row: PaneRow(pane: '%1', agent: 'claude', model: 'claude-opus-5-6', effort: 'xhigh'),
              guardHealth: GuardHealth(),
              extSummary: <String, Object?>{},
              showChatStyle: false,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final DesktopPaletteController ctrl = DesktopPaletteController.instance;
    expect(ctrl.terminalPrefs.value.fontSize, 13.5);

    final Finder inc = find.byKey(const ValueKey<String>('pane-term-zoom-inc-%1'));
    expect(inc, findsOneWidget);

    for (final double expected in const <double>[15.5, 17.5, 19.5, 21.5, 13.5]) {
      await tester.tap(inc);
      await tester.pump();
      expect(ctrl.terminalPrefs.value.fontSize, expected);
    }

    // Two clicks up (17.5), then direct reset via center label returns to 13.5.
    await tester.tap(inc);
    await tester.tap(inc);
    await tester.pump();
    expect(ctrl.terminalPrefs.value.fontSize, 17.5);
    expect(ctrl.terminalPrefs.value.toJson()['font_size'], 17.5);

    await tester.tap(find.byKey(const ValueKey<String>('pane-term-zoom-reset-%1')));
    await tester.pump();
    expect(ctrl.terminalPrefs.value.fontSize, 13.5);

    // Mobile WebView script reflects 4-step font zoom too.
    final String js = terminalVisualStyleScript(TerminalVisualStyle.linear, fontStep: 4);
    expect(js, contains('font-size:21.0px'));
  });

  testWidgets('P0 regression: user pipe table in every non-lectura preset renders without IntrinsicWidth crash',
      (WidgetTester tester) async {
    final ChatMessage tableMsg = ChatMessage(
      ChatRole.user,
      '| Col A | Col B |\n|---|---:|\n| Foo | 42 |',
      id: 'u-tbl',
    );
    final BubbleEdits edits = BubbleEdits();
    addTearDown(edits.dispose);

    for (final ChatMarkdownStyle st in ChatMarkdownStyle.values) {
      StylePrefs.instance.setChatStyle(st);
      await tester.pumpWidget(
        MaterialApp(
          theme: DesktopPalette.dia.toThemeData(),
          home: Scaffold(
            body: SingleChildScrollView(
              child: MessageView(tableMsg, edits: edits, desktop: true),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull, reason: 'preset ${st.id} crashed on user table');
    }
  });

  testWidgets(r'Rich Markdown: <details>, <kbd>, <mark>, currency $10-$20 fix, diff +N/-M, shell Al input, checklists',
      (WidgetTester tester) async {
    // 1. Currency "$10 to $20" must NOT become a math chip; real math "$x + 1$" still works.
    final List<InlineSpan> currencySpans = inlineSpans('Precio de \$10 a \$20 USD', const TextStyle(fontSize: 14), MdInk.ai);
    expect(currencySpans.whereType<WidgetSpan>(), isEmpty);
    final List<InlineSpan> mathSpans = inlineSpans('Fórmula \$x + 1\$ aquí', const TextStyle(fontSize: 14), MdInk.ai);
    expect(mathSpans.whereType<WidgetSpan>(), hasLength(1));

    // 2. <details> + <kbd> + <mark> + diff + shell + interactive checklist in Documento.
    String? ranCommand;
    final String md = '''
<details>
<summary>Ver diagnóstico</summary>

Pulsa <kbd>Esc</kbd> para <mark>cancelar</mark>.

</details>

```diff
+++ b/lib/app.dart
@@ -1,2 +1,3 @@
-final old = 1;
+final next = 2;
+final extra = 3;
```

```bash
\$ flutter test
```

- [ ] Paso 1
- [x] Paso 2
- [ ] Paso 3
''';
    final List<MdBlock> blocks = parseMarkdown(md);
    expect(blocks.whereType<MdDetails>(), hasLength(1));

    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: MarkdownLinkScope(
              handler: MarkdownLinkHandler.clipboard,
              onRunCommand: (String cmd) => ranCommand = cmd,
              child: MarkdownView(blocks, style: ChatMarkdownStyle.documento),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // Details starts collapsed and opens on tap.
    expect(find.byKey(const ValueKey<String>('md-details-toggle')), findsOneWidget);
    expect(find.text('Esc'), findsNothing);
    await tester.tap(find.byKey(const ValueKey<String>('md-details-toggle')));
    await tester.pumpAndSettle();
    expect(find.text('Esc'), findsOneWidget);

    // Diff shows file name + +2 / -1 badges.
    expect(find.text('lib/app.dart'), findsOneWidget);
    expect(find.text('+2'), findsOneWidget);
    expect(find.text('−1'), findsOneWidget);

    // Shell block triggers onRunCommand with clean command (without leading "$ ").
    await tester.tap(find.byKey(const ValueKey<String>('code-run-cmd')));
    await tester.pump();
    expect(ranCommand, 'flutter test');

    // Interactive checklist shows tabular progress pill (1/3 -> 2/3 on tap).
    expect(find.text('1/3 completados'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('md-task-0')));
    await tester.pump();
    expect(find.text('2/3 completados'), findsOneWidget);
  });

  testWidgets('Lectura stays intact (list box kept, no auto-fold); Terminal auto-opens tool lines & folds >12',
      (WidgetTester tester) async {
    final List<MdBlock> listBlocks = parseMarkdown('- Uno\n- Dos');
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: Scaffold(
          body: MarkdownView(listBlocks, style: ChatMarkdownStyle.lectura),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Lista · 2'), findsOneWidget);

    // In Documento, lists are frameless (no "Lista · 2" header clutter).
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: Scaffold(
          body: MarkdownView(listBlocks, style: ChatMarkdownStyle.documento),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Lista · 2'), findsNothing);

    // Terminal auto-opens _ToolLines and folds >24 lines.
    StylePrefs.instance.setChatStyle(ChatMarkdownStyle.terminal);
    final ChatMessage toolMsg = ChatMessage(
      ChatRole.tool,
      <String>[for (int i = 1; i <= 28; i++) '\$ cmd-$i'].join('\n'),
      id: 't1',
    );
    final BubbleEdits edits = BubbleEdits();
    addTearDown(edits.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: Scaffold(
          body: SingleChildScrollView(child: MessageView(toolMsg, edits: edits, desktop: true)),
        ),
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('tool-steps-copy')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('tool-steps-more')), findsOneWidget);
  });

  testWidgets('AI Decisions 2.0: destructive risk tier, Spanish permission regex, Esc button, HubApprovalCard countdown',
      (WidgetTester tester) async {
    String? sentKey;
    const AskPrompt destructivePrompt = AskPrompt(
      sig: 's-dest',
      question: '¿Quieres ejecutar este comando?',
      detail: <String>['rm -rf /tmp/build-cache'],
      options: <AskOption>[
        AskOption(row: 0, key: '1', label: 'Sí, ejecutar'),
        AskOption(row: 1, key: '2', label: 'No'),
      ],
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: Scaffold(
          body: AskCard(
            ask: destructivePrompt,
            maxHeight: 420,
            onAnswer: (_, __) {},
            onKey: (String k) => sentKey = k,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('ACCIÓN IRREVERSIBLE'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('ask-cancel-esc')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('ask-cancel-esc')));
    await tester.pump();
    expect(sentKey, 'Escape');

    // HubApprovalCard shows live countdown and no internal cc-approve jargon.
    const HubApproval hub = HubApproval(
      id: 'h-1',
      server: 'gmail',
      tool: 'send_email',
      preview: 'Para: cliente@ejemplo.com\nAsunto: Propuesta',
      actionLabel: 'Enviar ahora',
      remainingSecs: 45,
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: Scaffold(
          body: SizedBox(
            width: 340,
            child: HubApprovalCard(
              approval: hub,
              maxHeight: 420,
              onDecide: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull, reason: 'narrow mobile HubApprovalCard must not overflow');
    expect(find.text('CONFIRMAR ENVÍO'), findsOneWidget);
    expect(find.text('Irreversible'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('hub-countdown')), findsOneWidget);
    expect(find.text('Expira en 45s'), findsOneWidget);
    expect(find.textContaining('cc-approve'), findsNothing);
    // Regression: hub-copy-btn inside Wrap must stay compact (never expand to 100% width).
    expect(tester.getSize(find.byKey(const ValueKey<String>('hub-copy-btn'))).width, lessThan(120));
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('Expira en 43s'), findsOneWidget);
  });

  testWidgets('Regression: desktop AI footer action pills stay compact on one horizontal row (never full-width stacked)',
      (WidgetTester tester) async {
    final ChatMessage aiMsg = ChatMessage(
      ChatRole.assistant,
      'Respuesta corta de prueba para validar los botones inferiores.',
      id: 'ai-btns',
    );
    final BubbleEdits edits = BubbleEdits();
    addTearDown(edits.dispose);

    for (final ChatMarkdownStyle st in ChatMarkdownStyle.values) {
      StylePrefs.instance.setChatStyle(st);
      await tester.pumpWidget(
        MaterialApp(
          theme: DesktopPalette.noche.toThemeData(),
          home: Scaffold(
            body: SizedBox(
              width: 760,
              child: SingleChildScrollView(
                child: MessageView(aiMsg, edits: edits, desktop: true),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final Rect copyRect = tester.getRect(find.byKey(const ValueKey<String>('ai-copy-plain')));
      final Rect mdRect = tester.getRect(find.byKey(const ValueKey<String>('ai-copy-md')));
      expect(copyRect.width, lessThan(120), reason: '${st.id} Copiar pill expanded full width');
      expect(mdRect.width, lessThan(100), reason: '${st.id} MD pill expanded full width');
      expect((copyRect.top - mdRect.top).abs(), lessThan(2.0), reason: '${st.id} action pills stacked vertically');
    }
  });

  test('Contrast & codeTokens O(N) invariants', () {
    // Mobile user bubble ink on Orbita.brand passes WCAG AA (>=4.5:1).
    expect(wcagContrastRatio(MdInk.me.codeFg, Orbita.brand), greaterThanOrEqualTo(4.5));
    // O(N) codeTokens preserves exact input text across languages.
    const String sample = 'fn main() {\n  let x = "hello"; // comment\n  println!("{}", x);\n}';
    final String joined = codeTokens('rust', sample).map(((Tok, String) t) => t.$2).join();
    expect(joined, sample);
  });

  testWidgets('Bloque 1: incremental streaming cache, CommonMark escapes, real LaTeX, CSV table & search highlight',
      (WidgetTester tester) async {
    // 1. Incremental prefix-frozen parsing reuses settled blocks during streaming.
    final String prefix = <String>[
      '# Título largo de sección inicial',
      '',
      'Primer párrafo suficientemente largo para superar el umbral incremental con más de doscientos cuarenta caracteres de contenido real en español sobre ComandOS y su motor Markdown en Flutter.',
      '',
      '```dart',
      'void main() => print("ok");',
      '```',
      '',
      'Segundo párrafo llegando',
    ].join('\n');
    final IncrementalMdCache c1 = parseMarkdownIncremental(prefix);
    expect(c1.settledEnd, greaterThan(0));
    expect(c1.settledBlocks, isNotEmpty);
    final IncrementalMdCache c2 = parseMarkdownIncremental('$prefix más tokens en vivo...', previous: c1);
    expect(identical(c2.settledBlocks, c1.settledBlocks), isTrue);

    // 2. CommonMark backslash escapes survive AST -> inline spans intact.
    final List<MdBlock> escBlocks = parseMarkdown(r'Literal \*no cursiva\* y \*\*no negrita\*\*');
    expect(markdownPlain(escBlocks), 'Literal *no cursiva* y **no negrita**');

    // 3. Streaming unclosed <details> renders cleanly instead of raw HTML.
    final List<MdBlock> streamDetails = parseMarkdown('<details>\n<summary>Pensando</summary>\n\nPaso 1 en curso');
    expect(streamDetails.whereType<MdDetails>(), hasLength(1));

    // 4. Real LaTeX (\frac, \sqrt, \[...\], \(...\)) + CSV table + Search highlight.
    final String rich = r'''
Fórmula inline \(\frac{a+b}{c}\) y bloque:

\[
\sum_{i=1}^{n} \frac{x_i}{\sqrt{2}}
\]

| Nombre | Valor |
|---|---:|
| Alfa, uno | 10 |
''';
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: Scaffold(
          body: SingleChildScrollView(
            child: MarkdownSearchScope(
              query: 'Fórmula',
              child: MarkdownView(parseMarkdown(rich), style: ChatMarkdownStyle.documento),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.byKey(const ValueKey<String>('table-copy-csv')), findsOneWidget);
    final MdTable tbl = parseMarkdown(rich).whereType<MdTable>().first;
    expect(tbl.csvText, 'Nombre,Valor\n"Alfa, uno",10');
  });

  testWidgets('Bloque 2: per-pane style override, Tarjetas artifact tabs, Denso 1-line code fold & Documento headings',
      (WidgetTester tester) async {
    // 1. Per-pane override leaves global Lectura untouched.
    expect(StylePrefs.instance.chatStyle.value, ChatMarkdownStyle.lectura);
    StylePrefs.instance.setPaneChatStyle('sess-1:%2', ChatMarkdownStyle.denso);
    expect(StylePrefs.instance.chatStyle.value, ChatMarkdownStyle.lectura);
    expect(StylePrefs.instance.chatStyleForPane('sess-1:%2'), ChatMarkdownStyle.denso);
    expect(StylePrefs.instance.chatStyleForPane('sess-1:%1'), ChatMarkdownStyle.lectura);

    // 2. Tarjetas interactive tabs isolate code vs tables cleanly.
    final ChatMessage msg = ChatMessage(
      ChatRole.assistant,
      '## Plan de cambio\n\nTexto explicativo.\n\n```dart\nfinal a = 1;\nfinal b = 2;\nfinal c = 3;\n```\n\n| K | V |\n|---|---|\n| x | 9 |',
      id: 'b2-ai',
    );
    expect(messageHeadings(msg), <(int, String)>[(2, 'Plan de cambio')]);

    final BubbleEdits edits = BubbleEdits();
    addTearDown(edits.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: Scaffold(
          body: ChatStyleScope(
            style: ChatMarkdownStyle.tarjetas,
            child: SingleChildScrollView(child: MessageView(msg, edits: edits, desktop: true)),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('tarjetas-tab-code')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('tarjetas-tab-tables')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('tarjetas-tab-code')));
    await tester.pump();
    expect(find.text('Texto explicativo.'), findsNothing);
    expect(find.byKey(const ValueKey<String>('code-wrap-toggle')), findsOneWidget);

    // 3. Denso collapses multi-line code (>2 lines) to 1-line summary bar by default.
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: Scaffold(
          body: ChatStyleScope(
            style: ChatMarkdownStyle.denso,
            child: SingleChildScrollView(child: MessageView(msg, edits: edits, desktop: true)),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('code-fold-toggle')), findsOneWidget);
  });

  testWidgets('Numbered code blocks never truncate the last line (Terminal/Tarjetas/Denso regression)',
      (WidgetTester tester) async {
    final List<MdBlock> blocks = parseMarkdown(
      '```dart\nfinal session = await AudioSession.instance;\nawait session.setActive(true);\n```',
    );
    for (final ChatMarkdownStyle st in const <ChatMarkdownStyle>[
      ChatMarkdownStyle.terminal,
      ChatMarkdownStyle.tarjetas,
      ChatMarkdownStyle.denso,
    ]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: DesktopPalette.noche.toThemeData(),
          home: Scaffold(
            body: SingleChildScrollView(
              child: MarkdownView(blocks, style: st),
            ),
          ),
        ),
      );
      await tester.pump();
      final Finder foldBtn = find.byKey(const ValueKey<String>('code-fold-toggle'));
      if (foldBtn.evaluate().isNotEmpty) {
        await tester.tap(foldBtn);
        await tester.pump();
      }
      expect(find.textContaining('setActive(true);', findRichText: true), findsOneWidget,
          reason: '${st.id} must render full final code line');
    }
  });

  testWidgets('Tarjetas omits empty artifact header bar on plain prose cards & keeps widths uniform',
      (WidgetTester tester) async {
    for (final ChatMarkdownStyle st in ChatMarkdownStyle.values) {
      expect(st.proseMaxWidth, st.wideMaxWidth,
          reason: '${st.id} must not leave asymmetric right-side dead voids');
    }
    final ChatMessage plainMsg = ChatMessage(ChatRole.assistant, 'Respuesta breve sin código ni tablas.', id: 't-plain');
    final BubbleEdits edits = BubbleEdits();
    addTearDown(edits.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: Scaffold(
          body: ChatStyleScope(
            style: ChatMarkdownStyle.tarjetas,
            child: SingleChildScrollView(child: MessageView(plainMsg, edits: edits, desktop: true)),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('tarjetas-tab-all')), findsNothing);
    expect(find.text('Respuesta breve sin código ni tablas.'), findsOneWidget);
  });

  testWidgets('Mobile user messages in Lectura and all styles keep WCAG AAA contrast on dark MeSurface',
      (WidgetTester tester) async {
    final ChatMessage meMsg = ChatMessage(
      ChatRole.user,
      'Revisa el contraste de este mensaje con `codigo` inline',
      id: 'me-contrast-1',
      tsMs: 1798700000000,
    );
    final BubbleEdits edits = BubbleEdits();
    addTearDown(edits.dispose);
    final Color meFill = MeSurface.fill(null);

    for (final ChatMarkdownStyle st in ChatMarkdownStyle.values) {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(),
          home: Scaffold(
            body: ChatStyleScope(
              style: st,
              child: SingleChildScrollView(child: MessageView(meMsg, edits: edits, desktop: false)),
            ),
          ),
        ),
      );
      await tester.pump();
      final Finder rich = find.descendant(
        of: find.byType(MarkdownView),
        matching: find.byType(RichText),
      );
      expect(rich, findsWidgets, reason: '${st.id} must render RichText inside MarkdownView');
      final RichText rt = tester.widget<RichText>(rich.first);
      final Color? fg = rt.text.style?.color;
      expect(fg, equals(Orbita.text), reason: '${st.id} mobile user text must use Orbita.text, not dark onBrand');
      expect(
        wcagContrastRatio(fg!, meFill),
        greaterThanOrEqualTo(7.0),
        reason: '${st.id} mobile user message contrast must pass WCAG AAA on MeSurface',
      );
    }
  });

  testWidgets('Table horizontal scrollbar ignores Android MediaQuery bottom inset and sits below last row',
      (WidgetTester tester) async {
    const String md = '''
| Parte | Mi tiempo | Notas largas para forzar scroll horizontal |
|---|---|---|
| Catedral y atrio | 2–3 h | Con detalle completo en fachada y torres |
| Los portales que faltan | 2–3 h | Geometría limpia y texturas ligeras |
| Total | 6–9 h, alrededor de revisiones | Incluyendo medición en laptop y Signature |
''';
    final List<MdBlock> blocks = parseMarkdown(md);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(360, 780),
            padding: EdgeInsets.only(top: 28, bottom: 48),
          ),
          child: Scaffold(
            body: Center(
              child: SizedBox(
                width: 320,
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: MarkdownView(blocks, style: ChatMarkdownStyle.lectura),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    final Finder sbFinder = find.descendant(
      of: find.byType(MarkdownView),
      matching: find.byType(RawScrollbar),
    );
    expect(sbFinder, findsOneWidget);
    final RawScrollbar sb = tester.widget<RawScrollbar>(sbFinder);
    expect(
      sb.padding,
      isNotNull,
      reason: 'Table scrollbar must pass explicit padding so Android MediaQuery.padding.bottom never lifts it over rows',
    );
    final EdgeInsets resolved = sb.padding!.resolve(TextDirection.ltr);
    expect(resolved.bottom, lessThanOrEqualTo(6));
    expect(sb.thumbVisibility, isTrue);

    // The SingleChildScrollView inside RawScrollbar reserves a bottom gutter
    // so the thumb never overlaps the last table row ("Total").
    final Finder scrollerFinder = find.descendant(
      of: sbFinder,
      matching: find.byType(SingleChildScrollView),
    );
    expect(scrollerFinder, findsOneWidget);
    final SingleChildScrollView scroller = tester.widget<SingleChildScrollView>(scrollerFinder);
    final EdgeInsets scrollerPad = (scroller.padding ?? EdgeInsets.zero).resolve(TextDirection.ltr);
    expect(scrollerPad.bottom, greaterThanOrEqualTo(10));
  });
}
