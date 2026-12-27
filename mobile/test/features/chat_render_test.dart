import 'package:comandos_mobile/core/config/paired_server.dart';
import 'package:comandos_mobile/core/models/ask_prompt.dart';
import 'package:comandos_mobile/core/models/transcript.dart';
import 'package:comandos_mobile/features/chat/ask_card.dart';
import 'package:comandos_mobile/features/chat/chat_media.dart';
import 'package:comandos_mobile/features/chat/code_tokens.dart';
import 'package:comandos_mobile/features/chat/markdown.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// The menu Claude draws for AskUserQuestion, as the server sends it
/// (`dash/native/ask.rs::to_json`).
const Map<String, Object?> _question = <String, Object?>{
  'question': 'Which features?',
  'detail': <String>[],
  'tabs': <Map<String, Object?>>[
    <String, Object?>{'label': 'Images', 'done': true},
    <String, Object?>{'label': 'Extras', 'done': false},
  ],
  'multi': true,
  'sig': 'abc123',
  'options': <Map<String, Object?>>[
    <String, Object?>{'key': '1', 'label': 'Mermaid', 'desc': <String>['Draw diagrams'], 'on': true, 'checked': true, 'kind': 'option'},
    <String, Object?>{'key': '2', 'label': 'Videos', 'desc': <String>[], 'on': false, 'checked': false, 'kind': 'option'},
    <String, Object?>{'key': '3', 'label': 'Type something.', 'desc': <String>[], 'on': false, 'kind': 'free'},
    <String, Object?>{'key': '', 'label': 'Submit', 'desc': <String>[], 'on': false, 'kind': 'submit'},
    <String, Object?>{'key': '4', 'label': 'Chat about this', 'desc': <String>[], 'on': false, 'kind': 'chat'},
  ],
};

void main() {
  group('menu', () {
    test('every row is read with its place in the menu', () {
      final AskPrompt a = AskPrompt.tryParse(_question)!;
      expect(a.sig, 'abc123');
      expect(a.signature, 'abc123');
      expect(a.multi, isTrue);
      expect(a.tabs, <(String, bool)>[('Images', true), ('Extras', false)]);
      expect(a.options.map((AskOption o) => o.row), <int>[0, 1, 2, 3, 4]);
      expect(a.options.map((AskOption o) => o.kind),
          <AskKind>[AskKind.option, AskKind.option, AskKind.free, AskKind.submit, AskKind.chat]);
      expect(a.options.first.desc, <String>['Draw diagrams']);
      expect(a.options.first.checked, isTrue);
      // A voice names numbered rows, never the text field.
      expect(a.choices.map((AskOption o) => o.key), <String>['1', '2', '4']);
    });

    testWidgets('the card draws every row and answers the one tapped', (WidgetTester t) async {
      final List<(int, String?)> answered = <(int, String?)>[];
      await t.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: AskCard(ask: AskPrompt.tryParse(_question)!, onAnswer: (AskOption o, String? text) => answered.add((o.row, text))),
          ),
        ),
      ));
      expect(find.text('Which features?'), findsOneWidget);
      expect(find.text('Draw diagrams'), findsOneWidget);
      expect(find.text('✓ Images'), findsOneWidget);
      expect(find.text('Hablar de esto en el chat'), findsOneWidget);
      await t.tap(find.text('Videos'));
      await t.enterText(find.byType(TextField), 'GIFs también');
      // In a multiple choice the field's button confirms the row; «Enviar» is Submit.
      await t.tap(find.text('Listo'));
      await t.pump();
      expect(answered, <(int, String?)>[(1, null), (2, 'GIFs también')]);
    });

    testWidgets('«Type something» shows what the terminal has and fills it as it is written', (WidgetTester t) async {
      final Map<String, Object?> typed = <String, Object?>{
        ..._question,
        'options': <Map<String, Object?>>[
          <String, Object?>{'key': '1', 'label': 'Mermaid', 'on': false, 'checked': false, 'kind': 'option'},
          <String, Object?>{'key': '2', 'label': 'Mango', 'on': true, 'checked': true, 'kind': 'free', 'value': 'Mango'},
          <String, Object?>{'key': '', 'label': 'Next', 'on': false, 'kind': 'submit'},
        ],
      };
      final List<String> filled = <String>[];
      await t.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: AskCard(
              ask: AskPrompt.tryParse(typed)!,
              onAnswer: (AskOption o, String? text) {},
              onFill: (AskOption o, String text) async => filled.add('${o.row}:$text'),
            ),
          ),
        ),
      ));
      expect(find.widgetWithText(TextField, 'Mango'), findsOneWidget);
      expect(find.byIcon(Icons.check_rounded), findsOneWidget);
      await t.enterText(find.byType(TextField), 'Mangos');
      await t.pump(const Duration(milliseconds: 200));
      await t.enterText(find.byType(TextField), 'Mangos verdes');
      expect(filled, isEmpty, reason: 'it waits for a pause');
      await t.pump(const Duration(milliseconds: 500));
      expect(filled, <String>['1:Mangos verdes']);
    });

    testWidgets('the card draws the web card: amber title, numbered rows 8 px apart, no shadows', (WidgetTester t) async {
      final AskPrompt permit = AskPrompt.tryParse(<String, Object?>{
        'question': 'Do you want to proceed?',
        'sig': 'p1',
        'options': <Object?>[
          <String, Object?>{'key': '1', 'label': 'Yes', 'on': true, 'kind': 'option'},
          <String, Object?>{'key': '2', 'label': 'Yes, and don’t ask again', 'desc': <String>['for this folder'], 'on': false, 'kind': 'option'},
          <String, Object?>{'key': '3', 'label': 'No', 'on': false, 'kind': 'option'},
        ],
      })!;
      await t.pumpWidget(MaterialApp(
        home: Scaffold(body: SingleChildScrollView(child: AskCard(ask: permit, onAnswer: (AskOption o, String? text) {}))),
      ));
      expect(find.text('PIDE PERMISO'), findsOneWidget);
      expect(find.text('Pide permiso'), findsNothing);

      Finder row(int i) => find.byKey(ValueKey<String>('ask-opt-$i'));
      for (final (int i, String key) in <String>['1', '2', '3'].indexed) {
        final Finder badge = find.descendant(of: row(i), matching: find.text(key));
        expect(badge, findsOneWidget, reason: 'row $i shows its number');
        expect(t.getSize(find.ancestor(of: badge, matching: find.byType(Container)).first), const Size(24, 24));
        expect(t.getSize(row(i)).height, greaterThanOrEqualTo(46));
      }
      for (int i = 1; i < 3; i++) {
        expect(t.getRect(row(i)).top - t.getRect(row(i - 1)).bottom, 8, reason: 'rows never touch');
      }
      final Iterable<BoxDecoration> decorations = <Widget>[
        for (int i = 0; i < 3; i++) ...t.widgetList(find.descendant(of: row(i), matching: find.byType(Container))),
      ].whereType<Container>().map((Container c) => c.decoration).whereType<BoxDecoration>();
      expect(decorations, isNotEmpty);
      expect(decorations.every((BoxDecoration d) => d.boxShadow == null || d.boxShadow!.isEmpty), isTrue,
          reason: 'a shadow made one row look stuck to the next');

      // The multiple-choice menu: boxes, the field's number and the same gap.
      await t.pumpWidget(MaterialApp(
        home: Scaffold(
            body: SingleChildScrollView(child: AskCard(ask: AskPrompt.tryParse(_question)!, onAnswer: (AskOption o, String? text) {}))),
      ));
      expect(find.text('TE PREGUNTA'), findsOneWidget);
      expect(find.descendant(of: row(0), matching: find.byIcon(Icons.check_rounded)), findsOneWidget, reason: 'ticked: a filled check');
      expect(find.descendant(of: row(1), matching: find.byIcon(Icons.check_rounded)), findsNothing, reason: 'not ticked: an empty box');
      expect(find.descendant(of: row(2), matching: find.text('3')), findsOneWidget);
      expect(find.descendant(of: row(4), matching: find.text('4')), findsOneWidget);
      for (int i = 1; i < 5; i++) {
        expect(t.getRect(row(i)).top - t.getRect(row(i - 1)).bottom, 8);
      }
    });

    testWidgets('a panel the person opened shows as it is, or as rows to tap', (WidgetTester t) async {
      final AskPrompt memory = AskPrompt.tryParse(<String, Object?>{
        'question': 'Memory',
        'sig': 'm1',
        'opened': true,
        'options': <Object?>[],
        'panel': <String>['Memory', '', '❯ User instructions', '↑/↓ to navigate · Esc to close'],
      })!;
      expect(memory.onlyPanel, isTrue);
      expect(memory.choices, isEmpty, reason: 'nothing for the car to read out');
      await t.pumpWidget(MaterialApp(
        home: Scaffold(body: SingleChildScrollView(child: AskCard(ask: memory, onAnswer: (AskOption o, String? text) {}))),
      ));
      expect(find.text('MENÚ ABIERTO'), findsOneWidget, reason: 'the title in capitals, as on the web');
      expect(find.textContaining('❯ User instructions'), findsOneWidget);

      Map<String, Object?> effort(int on) => <String, Object?>{
            'question': 'Effort',
            'sig': 'e1',
            'opened': true,
            'options': <Object?>[
              for (final (int i, String l) in <String>['low', 'high'].indexed)
                <String, Object?>{'key': '${i + 1}', 'label': l, 'on': i == on, 'kind': 'option'},
            ],
          };
      final AskPrompt a = AskPrompt.tryParse(effort(1))!;
      final AskPrompt b = AskPrompt.tryParse(effort(0))!;
      expect(a.onlyPanel, isFalse);
      expect(a.signature, b.signature, reason: 'the same menu to answer');
      expect(a.look == b.look, isFalse, reason: 'the card redraws as the cursor moves');
      expect(AskPrompt.tryParse(<String, Object?>{'question': 'q', 'options': <Object?>[]}), isNull);
    });
  });

  group('media', () {
    test('only internet images, videos and PDFs are media', () {
      expect(mediaOf('https://x.io/a.GIF?x=1'), MediaKind.image);
      expect(mediaOf('https://x.io/nota.mp3'), MediaKind.audio);
      expect(mediaOf('https://x.io/voz.wav?v=1'), MediaKind.audio);
      expect(mediaOf('http://x.io/v.mp4#t=3'), MediaKind.video);
      expect(mediaOf('https://x.io/doc.pdf'), MediaKind.pdf);
      expect(mediaOf('/chat/media?path=%2Ftmp%2Fclip.mp4'), MediaKind.video);
      expect(mediaOf('/chat/media?path=%2Ftmp%2Fvoz.mp3'), MediaKind.audio);
      expect(mediaOf('/chat/media?path=%2Ftmp%2Fshot.png'), MediaKind.image);
      expect(mediaOf('https://x.io/page'), isNull);
      expect(mediaOf('/srv/demo/a.png'), isNull);
      expect(mediaOf('file:///srv/demo/a.png'), isNull);
      expect(localMediaOf('/srv/demo/a.png'), MediaKind.image);
      expect(localMediaOf('~/notas/voz.mp3'), MediaKind.audio);
      expect(localMediaOf('file:///tmp/demo.mp4'), MediaKind.video);
      expect(localMediaOf('/tmp/main.rs'), isNull);
    });

    test('detects local image, audio, and video paths in prose, links and backticks', () {
      final List<MediaRef> m = mediaIn(
        'Mira /tmp/shot.png, audio ~/voz.mp3, video `/tmp/mi clip.mp4` y [escuchar](https://x.io/a.ogg). No `/tmp/main.rs` ni `ffplay /tmp/x.mp4`.',
      );
      expect(m.map((MediaRef r) => (r.kind, r.url)), <(MediaKind, String)>[
        (MediaKind.image, '/chat/media?path=%2Ftmp%2Fshot.png'),
        (MediaKind.audio, '/chat/media?path=~%2Fvoz.mp3'),
        (MediaKind.video, '/chat/media?path=%2Ftmp%2Fmi+clip.mp4'),
        (MediaKind.audio, 'https://x.io/a.ogg'),
      ]);
      expect(m.first.inlineByDefault, isFalse);
    });

    test('each address once, in order, from images, links and bare addresses', () {
      final List<MediaRef> m = mediaIn(
          '![gato](https://x.io/g.gif) mira [el manual](https://x.io/m.pdf) y https://x.io/v.webm. Otra vez https://x.io/g.gif, `https://x.io/no.png`');
      expect(m.map((MediaRef r) => (r.kind, r.url, r.alt)), <(MediaKind, String, String)>[
        (MediaKind.image, 'https://x.io/g.gif', 'gato'),
        (MediaKind.pdf, 'https://x.io/m.pdf', 'el manual'),
        (MediaKind.video, 'https://x.io/v.webm', ''),
      ]);
    });

    test('the viewer page cannot be broken out of', () {
      final String mermaid = viewerHtml(null, mermaid: 'graph TD\nA-->B</script><script>alert(1)</script>');
      expect(mermaid, isNot(contains('</script><script>alert')));
      expect(mermaid, contains('securityLevel:"strict"'));
      expect(mermaid, contains('integrity="sha384-'));
      final String video = viewerHtml(MediaKind.video, url: 'https://x.io/v.mp4"><script>');
      expect(video, isNot(contains('"><script>')));
    });

    testWidgets('an image alone is drawn without its markup; a Mermaid block gets its card', (WidgetTester t) async {
      await t.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: MarkdownView(parseMarkdown('![logo](https://x.io/logo.png)\n\n```mermaid\ngraph TD\nA-->B\n```')),
          ),
        ),
      ));
      expect(find.byType(MediaPreview), findsOneWidget);
      expect(find.textContaining('logo.png'), findsNothing);
      expect(find.textContaining('🖼'), findsNothing);
      expect(find.byType(MermaidCard), findsOneWidget);
      expect(find.text('Ver diagrama'), findsOneWidget);
    });

    test('ChatMediaScope attaches token only to paired server local media, never external URLs', () {
      const PairedServer srv = PairedServer(host: 'box.ts.net', token: 'secret-tok', port: 4777, scheme: 'http');
      final ResolvedMedia local = ChatMediaScope.resolveWith(srv, '/chat/media?path=%2Ftmp%2Fclip.mp4');
      expect(local.url, 'http://box.ts.net:4777/chat/media?path=%2Ftmp%2Fclip.mp4');
      expect(local.headers, <String, String>{'X-Comandos-Token': 'secret-tok'});
      expect(local.url, isNot(contains('secret-tok')));

      final ResolvedMedia ext = ChatMediaScope.resolveWith(srv, 'https://example.com/clip.mp4');
      expect(ext.url, 'https://example.com/clip.mp4');
      expect(ext.headers, isEmpty);
    });

    testWidgets('inline media buttons render for local image, audio, and video paths', (WidgetTester t) async {
      const PairedServer srv = PairedServer(host: '127.0.0.1', token: 'tok', port: 4777, scheme: 'http');
      await t.pumpWidget(MaterialApp(
        home: Scaffold(
          body: ChatMediaScope(
            server: srv,
            child: SingleChildScrollView(
              child: MarkdownView(parseMarkdown(
                'Archivos listos: `/tmp/captura.png`, `/tmp/nota.mp3` y `/tmp/demo.mp4`',
              )),
            ),
          ),
        ),
      ));
      expect(find.textContaining('Ver imagen'), findsOneWidget);
      expect(find.textContaining('nota.mp3'), findsWidgets);
      expect(find.textContaining('Reproducir video'), findsOneWidget);
    });

    testWidgets('multi-backtick inline code spans render cleanly without eating following bold/code', (WidgetTester t) async {
      const String sample =
          'e incluso dentro de backticks `` `/tmp/mi clip.mp4` ``) como en **URLs `http(s)://`**, cubriendo **Backend, Web y App Móvil**.';
      final List<MdBlock> blocks = parseMarkdown(sample);
      expect(blocks, hasLength(1));
      expect(
        inlinePlain((blocks.first as MdParagraph).text),
        'e incluso dentro de backticks `/tmp/mi clip.mp4`) como en URLs http(s)://, cubriendo Backend, Web y App Móvil.',
      );

      await t.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: MarkdownView(blocks),
          ),
        ),
      ));
      expect(find.text('`/tmp/mi clip.mp4`'), findsOneWidget);
      expect(find.text('http(s)://'), findsOneWidget);
      expect(find.textContaining('**URLs'), findsNothing);
      expect(find.textContaining('Móvil**'), findsNothing);
    });
  });

  group('code', () {
    test('pieces cover the code exactly and name each one', () {
      const String rust = 'fn main() {\n    let s = "hola"; // saludo\n    println!("{}", 42);\n}';
      final List<(Tok, String)> r = codeTokens('rust', rust);
      expect(r.map(((Tok, String) p) => p.$2).join(), rust);
      expect(r, contains((Tok.keyword, 'fn')));
      expect(r, contains((Tok.function, 'main')));
      expect(r, contains((Tok.string, '"hola"')));
      expect(r, contains((Tok.comment, '// saludo')));
      expect(r, contains((Tok.function, 'println')));
      expect(r, contains((Tok.number, '42')));

      final List<(Tok, String)> sh = codeTokens('bash', r'echo "$HOME" # dónde');
      expect(sh, contains((Tok.function, 'echo')));
      expect(sh, contains((Tok.comment, '# dónde')));

      final List<(Tok, String)> json = codeTokens('json', '{"a": "b", "n": 1}');
      expect(json, contains((Tok.function, '"a"')));
      expect(json, contains((Tok.string, '"b"')));

      final List<(Tok, String)> diff = codeTokens('', '@@ -1 +1 @@\n-viejo\n+nuevo');
      expect(diff.map(((Tok, String) p) => p.$1), containsAll(<Tok>[Tok.meta, Tok.removed, Tok.added]));

      expect(codeTokens('brainfuck', '+-.'), <(Tok, String)>[(Tok.plain, '+-.')]);
    });
  });

  group('markdown view', () {
    testWidgets('«10.» stays on one line in the numbers column, tables fill the bubble, code chips are rounded',
        (WidgetTester t) async {
      final String list = <String>[for (int i = 1; i <= 10; i++) '$i. paso'].join('\n');
      final String md = '$list\n\n| Nombre | Total |\n|---|---:|\n| a | 12 |\n\nUsa `cargo` aquí.';
      await t.pumpWidget(MaterialApp(
        home: Scaffold(body: SingleChildScrollView(child: SizedBox(width: 360, child: MarkdownView(parseMarkdown(md))))),
      ));
      expect(t.takeException(), isNull);
      final double line = t.getSize(find.text('9.')).height;
      expect(t.getSize(find.text('10.')).height, line, reason: '«10.» never wraps');
      expect(t.getRect(find.text('9.')).right, t.getRect(find.text('10.')).right, reason: 'numbers end in one column');

      final Rect table = t.getRect(find.byType(Table));
      expect(table.width, 360 - 2, reason: 'a narrow table still reaches the right edge of its frame');
      final Text total = t.widget<Text>(find.text('12'));
      expect(total.textAlign, TextAlign.right);

      final Container chip = t.widget<Container>(find.ancestor(of: find.text('cargo'), matching: find.byType(Container)).first);
      expect((chip.decoration! as BoxDecoration).borderRadius, BorderRadius.circular(5));
    });

    testWidgets('FULL Markdown: list Copy/MD, inline link copy, file links, wrap toggle, callouts, math & extended tokens',
        (WidgetTester t) async {
      const String rich = r'''
> [!TIP]
> Consejo útil

- [x] Tarea hecha
- [ ] Tarea pendiente
  - Subpunto con \*escape\*

Mira https://example.com/docs y crates/comandos-core/src/chat_markdown.rs:42

$$E = mc^2$$

```tsx
const re = /abc+/gi;
return <Card ok={true} />;
```
''';
      final List<MdBlock> blocks = parseMarkdown(rich);
      expect(blocks.whereType<MdQuote>().first.alert, 'tip');
      expect(blocks.whereType<MdQuote>().first.markdownSource, contains('[!TIP]'));
      expect(blocks.whereType<MdMath>().length, 1);

      // Extended syntax tokens cover YAML, TOML, JSX, Rust lifetimes, GraphQL, Ruby
      for (final (String lang, String src) in const <(String, String)>[
        ('yaml', '---\nkey: &a val\nref: *a # c'),
        ('toml', '[pkg]\nname = "x"'),
        ('tsx', 'const r = /a+/g;\n<Box />'),
        ('rust', "#[inline]\nfn f<'a>(x: &'a str) {}"),
        ('graphql', 'query Q(\$id: ID!) @live { me { id } }'),
        ('ruby', 'def hi; @a = :ok; end'),
      ]) {
        final List<(Tok, String)> toks = codeTokens(lang, src);
        expect(toks.map(((Tok, String) p) => p.$2).join(), src, reason: lang);
        expect(toks.any(((Tok, String) p) => p.$1 != Tok.plain), isTrue, reason: lang);
      }

      await t.pumpWidget(MaterialApp(
        home: Scaffold(body: SingleChildScrollView(child: SizedBox(width: 380, child: MarkdownView(blocks)))),
      ));
      expect(t.takeException(), isNull);
      // Distinct list block has visible Copy & MD buttons
      expect(find.byKey(const ValueKey<String>('copy-plain-list')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('copy-md-list')), findsOneWidget);
      // Code block has Wrap toggle + Copy/MD
      expect(find.byKey(const ValueKey<String>('code-wrap-toggle')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('copy-plain-code')), findsOneWidget);
      // Both web and file links are clean clickable text spans (no inline copy buttons)
      expect(find.byKey(const ValueKey<String>('link-copy-https://example.com/docs')), findsNothing);
      expect(find.byKey(const ValueKey<String>('link-copy-crates/comandos-core/src/chat_markdown.rs:42')), findsNothing);
    });
  });

  group('ask on the wire (Ola 2)', () {
    Map<String, Object?> menu({bool? first, String value = '', int on = 0}) => <String, Object?>{
          'question': 'Qué incluyo?',
          'sig': 's1',
          'multi': true,
          'options': <Object?>[
            <String, Object?>{'key': '1', 'label': 'Pruebas', 'on': on == 0, 'checked': ?first},
            <String, Object?>{'key': '2', 'label': 'Docs', 'on': on == 1, 'checked': false},
            <String, Object?>{'key': '3', 'label': 'Type something', 'kind': 'free', 'value': value},
          ],
        };

    test('look changes with a tick and with the free text, not only with the cursor', () {
      final AskPrompt a = AskPrompt.tryParse(menu(first: false))!;
      final AskPrompt ticked = AskPrompt.tryParse(menu(first: true))!;
      final AskPrompt typed = AskPrompt.tryParse(menu(first: false, value: 'hola'))!;
      final AskPrompt moved = AskPrompt.tryParse(menu(first: false, on: 1))!;
      expect(ticked.signature, a.signature, reason: 'the same menu');
      expect(ticked.look, isNot(a.look));
      expect(typed.look, isNot(a.look));
      expect(moved.look, isNot(a.look));
      expect(AskPrompt.tryParse(menu(first: false))!.look, a.look, reason: 'equal menus look equal');
    });

    test('look tells apart two permissions that differ only in what they approve', () {
      Map<String, Object?> permission(String command, {String full = ''}) => <String, Object?>{
            'question': 'Do you want to proceed?',
            'questionFull': full,
            'detail': <Object?>['Bash command', command],
            'sig': 'same',
            'options': <Object?>[
              <String, Object?>{'key': '1', 'label': 'Yes', 'on': true},
              <String, Object?>{'key': '2', 'label': 'No'},
            ],
          };
      final AskPrompt a = AskPrompt.tryParse(permission('git status'))!;
      expect(AskPrompt.tryParse(permission('rm -rf build'))!.look, isNot(a.look));
      expect(AskPrompt.tryParse(permission('git status', full: 'Otro texto'))!.look, isNot(a.look));
      expect(AskPrompt.tryParse(permission('git status'))!.look, a.look);
      expect(AskPrompt.tryParse(<String, Object?>{...permission('x'), 'source': 'transcript'})!.freeInTerminal, isTrue);
      expect(a.freeInTerminal, isFalse);
    });

    test('defaults: a card from an older desktop is a screen card that can be answered', () {
      final AskPrompt a = AskPrompt.tryParse(menu(first: false))!;
      expect(a.source, 'screen');
      expect(a.answerable, isTrue);
      expect(a.raw, isFalse);
      expect(a.questionShown, 'Qué incluyo?');
      expect(a.engine, '');
    });

    test('questionFull is what is read; a blank one falls back to the short question', () {
      final AskPrompt full = AskPrompt.tryParse(<String, Object?>{
        ...menu(first: false),
        'question': 'Qué incluyo…',
        'questionFull': 'Qué incluyo en la entrega de esta semana?',
        'source': 'transcript',
        'engine': 'claude',
      })!;
      expect(full.questionShown, 'Qué incluyo en la entrega de esta semana?');
      expect(full.source, 'transcript');
      expect(full.engine, 'claude');
      expect(AskPrompt.tryParse(<String, Object?>{...menu(), 'questionFull': '   '})!.questionShown, 'Qué incluyo?');
    });

    test('the raw screen is a card without rows; without rows and without text it is none', () {
      final AskPrompt? raw = AskPrompt.tryParse(<String, Object?>{
        'question': 'La IA espera una respuesta',
        'source': 'raw',
        'answerable': false,
        'sig': 'h1',
        'options': <Object?>[],
        'panel': <Object?>['Overwrite? [y/N]'],
      });
      expect(raw, isNotNull);
      expect(raw!.raw, isTrue);
      expect(raw.answerable, isFalse);
      expect(raw.options, isEmpty);
      final AskPrompt? other = AskPrompt.tryParse(<String, Object?>{
        'question': 'La IA espera una respuesta',
        'source': 'raw',
        'answerable': false,
        'sig': 'h2',
        'options': <Object?>[],
        'panel': <Object?>['Overwrite everything? [y/N]'],
      });
      expect(other!.look, isNot(raw.look), reason: 'another screen repaints');
      expect(
        AskPrompt.tryParse(<String, Object?>{'question': '', 'options': <Object?>[], 'answerable': false}),
        isNull,
      );
      expect(AskPrompt.tryParse(<String, Object?>{'question': 'Seguir?', 'options': <Object?>[]}), isNull,
          reason: 'answerable and nothing to answer with: not a card');
    });

    test('a transcript answer says whether it read the screen', () {
      TranscriptResponse parse(Map<String, Object?> extra) => TranscriptResponse.tryParse(<String, Object?>{
            'ok': true,
            'agent': 'claude',
            'pane': '%1',
            'token': 't',
            'messages': <Object?>[],
            ...extra,
          })!;
      expect(parse(<String, Object?>{}).askPresent, isFalse);
      expect(parse(<String, Object?>{'ask': null}).askPresent, isTrue);
      expect(parse(<String, Object?>{'ask': null}).ask, isNull);
      expect(parse(<String, Object?>{'ask': menu(first: true)}).ask?.sig, 's1');
    });

    test('a sent slash command and what it printed', () {
      final ChatMessage cmd = ChatMessage.tryParse(<String, Object?>{
        'r': 'u',
        't': '/model fable',
        'id': 'm1',
        'cmd': <String, Object?>{'n': '/model', 'a': 'fable'},
      })!;
      expect(cmd.cmdName, '/model');
      expect(cmd.cmdArgs, 'fable');
      final ChatMessage plain = ChatMessage.tryParse(<String, Object?>{'r': 'u', 't': '/model fable', 'id': 'm1'})!;
      expect(plain.cmdName, isNull);
      expect(cmd.sameAs(plain), isFalse, reason: 'the pill arrives: the row repaints');
      // Only the person's own message is a command, and only a slash name.
      expect(
        ChatMessage.tryParse(<String, Object?>{'r': 'a', 't': 'x', 'cmd': <String, Object?>{'n': '/model'}})!.cmdName,
        isNull,
      );
      expect(
        ChatMessage.tryParse(<String, Object?>{'r': 'u', 't': 'x', 'cmd': <String, Object?>{'n': 'model'}})!.cmdName,
        isNull,
      );
      expect(ChatMessage.tryParse(<String, Object?>{'r': 'u', 't': 'x', 'cmd': 'roto'})!.cmdName, isNull);
      final ChatMessage out = ChatMessage.tryParse(<String, Object?>{'r': 't', 't': 'Set model', 'k': 'cmdout'})!;
      expect(out.isCommandOutput, isTrue);
      expect(ChatMessage.tryParse(<String, Object?>{'r': 't', 't': 'Bash · ls'})!.isCommandOutput, isFalse);
    });
  });
}
