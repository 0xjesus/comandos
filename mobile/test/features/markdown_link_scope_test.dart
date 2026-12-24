import 'package:comandos_mobile/features/chat/markdown.dart';
import 'package:comandos_mobile/ui/palettes.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

// Links of rendered markdown report to the chat they are drawn in
// ([MarkdownLinkScope]), and an address inside backticks is a link too.

class _Taps {
  final List<String> web = <String>[];
  final List<String> file = <String>[];
  final List<Offset?> at = <Offset?>[];

  late final MarkdownLinkHandler handler = MarkdownLinkHandler(
    web: (String url, Offset? where) {
      web.add(url);
      at.add(where);
    },
    file: (String path, Offset? where) {
      file.add(path);
      at.add(where);
    },
  );
}

void main() {
  Future<void> show(WidgetTester tester, Widget body) async {
    await tester.pumpWidget(MaterialApp(
      theme: DesktopPalette.noche.toThemeData(),
      home: Scaffold(body: Padding(padding: const EdgeInsets.all(16), child: body)),
    ));
    await tester.pump();
  }

  group('codeSpanUrl', () {
    test('a whole backtick span that is an address is a link', () {
      expect(codeSpanUrl('http://puebla-three.localhost'), 'http://puebla-three.localhost');
      expect(codeSpanUrl('https://example.com/docs?a=1#top'), 'https://example.com/docs?a=1#top');
      expect(codeSpanUrl('http://localhost:7200/'), 'http://localhost:7200/');
      expect(codeSpanUrl('http://127.0.0.1:7201/api'), 'http://127.0.0.1:7201/api');
      expect(codeSpanUrl('mailto:alguien@ejemplo.com'), 'mailto:alguien@ejemplo.com');
      expect(codeSpanUrl('http://[::1]:8080/estado'), 'http://[::1]:8080/estado');
      expect(codeSpanUrl('HTTP://Ejemplo.com'), 'HTTP://Ejemplo.com');
    });

    test('templates, commands, cut or hostile text stay plain code', () {
      for (final String code in <String>[
        'http://<nombre>.localhost',
        'http://[::1]:8080/a[0]',
        'http://[no-es-ipv6]/',
        'https://api.ejemplo.com/{id}',
        'curl http://x.localhost',
        'http://x.localhost y más',
        'https://ejemplo.com/ruta…',
        'http://host:PUERTO',
        r'http://$HOST/ruta',
        'http://',
        'https://',
        'mailto:',
        'mailto:sin-arroba',
        'javascript:alert(1)',
        'ftp://ejemplo.com',
        'ejemplo.com',
        '/home/someguy/app.dart',
        ' http://x.localhost',
        '',
      ]) {
        expect(codeSpanUrl(code), isNull, reason: '«$code»');
      }
    });
  });

  testWidgets('an address in backticks reports to the scope, with where it was pressed', (WidgetTester tester) async {
    final _Taps taps = _Taps();
    await show(
      tester,
      MarkdownLinkScope(
        handler: taps.handler,
        child: MarkdownView(parseMarkdown('Ya quedó en `http://puebla-three.localhost` para probar')),
      ),
    );
    final Finder chip = find.text('http://puebla-three.localhost');
    expect(chip, findsOneWidget);
    await tester.tap(chip);
    await tester.pump();
    expect(taps.web, <String>['http://puebla-three.localhost']);
    expect(taps.file, isEmpty);
    expect(taps.at.single, isNotNull);
    expect(tester.getRect(chip).inflate(4).contains(taps.at.single!), isTrue, reason: 'the menu opens at the link');
    // It looks like a link: the hand cursor over it.
    expect(
      find.ancestor(
        of: chip,
        matching: find.byWidgetPredicate((Widget w) => w is MouseRegion && w.cursor == SystemMouseCursors.click),
      ),
      findsOneWidget,
    );
  });

  testWidgets('a template or a command in backticks is not tappable', (WidgetTester tester) async {
    final _Taps taps = _Taps();
    await show(
      tester,
      MarkdownLinkScope(
        handler: taps.handler,
        child: MarkdownView(parseMarkdown('Usa `http://<nombre>.localhost` o corre `curl http://x.localhost`')),
      ),
    );
    await tester.tap(find.text('http://<nombre>.localhost'));
    await tester.tap(find.text('curl http://x.localhost'));
    await tester.pump();
    expect(taps.web, isEmpty);
    expect(taps.file, isEmpty);
  });

  testWidgets('two chats on screen: each link reports to its own chat', (WidgetTester tester) async {
    final _Taps left = _Taps();
    final _Taps right = _Taps();
    await show(
      tester,
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          MarkdownLinkScope(
            handler: left.handler,
            child: MarkdownView(parseMarkdown('Izquierda `http://uno.localhost` y `/srv/uno.dart`')),
          ),
          const SizedBox(height: 12),
          MarkdownLinkScope(
            handler: right.handler,
            child: MarkdownView(parseMarkdown('Derecha `http://dos.localhost` y `/srv/dos.dart`')),
          ),
        ],
      ),
    );
    // The chat built last does not take the taps of the first one.
    await tester.tap(find.text('http://uno.localhost'));
    await tester.tap(find.text('/srv/uno.dart'));
    await tester.pump();
    expect(left.web, <String>['http://uno.localhost']);
    expect(left.file, <String>['/srv/uno.dart']);
    expect(right.web, isEmpty);
    expect(right.file, isEmpty);

    await tester.tap(find.text('http://dos.localhost'));
    await tester.tap(find.text('/srv/dos.dart'));
    await tester.pump();
    expect(right.web, <String>['http://dos.localhost']);
    expect(right.file, <String>['/srv/dos.dart']);
    expect(left.web.length, 1);
    expect(left.file.length, 1);
  });

  testWidgets('a new handler for the scope takes the next tap without rebuilding the text', (WidgetTester tester) async {
    final _Taps a = _Taps();
    final _Taps b = _Taps();
    final List<MdBlock> blocks = parseMarkdown('Mira `https://ejemplo.com/a`');
    await show(tester, MarkdownLinkScope(handler: a.handler, child: MarkdownView(blocks)));
    await tester.tap(find.text('https://ejemplo.com/a'));
    await show(tester, MarkdownLinkScope(handler: b.handler, child: MarkdownView(blocks)));
    await tester.tap(find.text('https://ejemplo.com/a'));
    await tester.pump();
    expect(a.web.length, 1);
    expect(b.web, <String>['https://ejemplo.com/a']);
  });

  testWidgets('outside any chat a tap copies the target', (WidgetTester tester) async {
    final List<String> copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (MethodCall call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add((call.arguments as Map<Object?, Object?>)['text']! as String);
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await show(tester, MarkdownView(parseMarkdown('Sin dueño: `http://suelto.localhost`')));
    await tester.tap(find.text('http://suelto.localhost'));
    await tester.pump();
    expect(copied, <String>['http://suelto.localhost']);
    expect(tester.takeException(), isNull);
  });
}
