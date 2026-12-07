import 'package:comandos_mobile/core/models/ask_prompt.dart';
import 'package:comandos_mobile/features/car/announcements.dart';
import 'package:comandos_mobile/features/car/barge_in.dart';
import 'package:comandos_mobile/features/car/option_parser.dart';
import 'package:comandos_mobile/features/voice/earcons.dart';
import 'package:comandos_mobile/features/voice/reply_feed.dart';
import 'package:flutter_test/flutter_test.dart';

ReplyEvent ev(String turn,
        {ReplyKind kind = ReplyKind.done, String session = 'relotto', String? pane, String text = 'Listo.', int atMs = 0}) =>
    ReplyEvent(seq: 1, session: session, pane: pane, kind: kind, turn: turn, text: text, atMs: atMs);

void main() {
  group('summary', () {
    test('first one or two sentences, markdown and code out, offer when there is more', () {
      final ReplySummary s = summarizeReply('''
## Hecho

Terminé el **deploy** de `api`. Todo pasó en `lib/features/car/orchestrator_call.dart`.

```
flutter test
```

Faltan los ajustes de la app.''');
      expect(s.summary, 'Hecho. Terminé el deploy de api.');
      expect(s.more, isTrue);
      expect(s.full, contains('Bloque de código.'));
    });

    test('a short reply is said whole, without an offer', () {
      final ReplySummary s = summarizeReply('Listo, ya quedó.');
      expect(s.summary, 'Listo, ya quedó.');
      expect(s.more, isFalse);
    });

    test('a single very long sentence is cut at a word, about 200 characters', () {
      final String long = List<String>.filled(60, 'palabra').join(' ');
      final ReplySummary s = summarizeReply(long);
      expect(s.summary.length, lessThanOrEqualTo(202));
      expect(s.summary, endsWith('…'));
      expect(s.summary, isNot(contains('palab…')));
      expect(s.more, isTrue);
    });

    test('the announcement starts with the session; asks say what to do', () {
      expect(announcementText(ev('t', session: 'relotto-app', text: 'Listo.')), 'relotto app. Listo.');
      expect(
        announcementText(ev('t', text: 'Uno. Dos. Tres.')),
        'relotto. Uno. Dos. $kOfferFull',
      );
      expect(kOfferFull.startsWith('¿'), isFalse);
      expect(announcementText(ev('t', kind: ReplyKind.ask, text: 'Quiere correr rm -rf build')),
          'relotto pide permiso. Quiere correr rm -rf build. Dime qué le respondo.');
      expect(announcementText(ev('t', text: '')), 'relotto terminó.');
    });
  });

  group('queue', () {
    test('one at a time in arrival order, each turn once', () {
      final AnnouncementQueue q = AnnouncementQueue();
      expect(q.add(ev('a')), isTrue);
      expect(q.add(ev('b', session: 'ventas')), isTrue);
      expect(q.add(ev('a')), isFalse); // same turn
      expect(q.add(ev('a', kind: ReplyKind.ask)), isTrue); // its question is another thing
      expect(q.take()!.turn, 'a');
      expect(q.add(ev('a')), isFalse); // already said
      expect(q.take()!.session, 'ventas');
      expect(q.take()!.kind, ReplyKind.ask);
      expect(q.take(), isNull);
    });

    test('ask_cleared takes its pending question out', () {
      final AnnouncementQueue q = AnnouncementQueue();
      q.add(ev('a', kind: ReplyKind.ask, pane: '%1'));
      q.add(ev('b'));
      expect(q.add(ev('a', kind: ReplyKind.askCleared, pane: '%1')), isFalse);
      expect(q.pending.map((ReplyEvent e) => e.turn), <String>['b']);
    });

    test('stale events are not announced; marked turns are skipped', () {
      final AnnouncementQueue q = AnnouncementQueue(nowMs: () => 1000000000);
      expect(q.add(ev('old', atMs: 1000000000 - 11 * 60 * 1000)), isFalse);
      expect(q.add(ev('new', atMs: 1000000000 - 60 * 1000)), isTrue);
      q.markSaid(ev('mine'));
      expect(q.add(ev('mine')), isFalse);
    });
  });

  group('barge-in', () {
    test('commands as the whole utterance', () {
      expect(parseBargeIn('para'), BargeIn.stop);
      expect(parseBargeIn('Ya.'), BargeIn.stop);
      expect(parseBargeIn('ya ya'), BargeIn.stop);
      expect(parseBargeIn('OK ComandOS, para'), BargeIn.stop);
      expect(parseBargeIn('siguiente'), BargeIn.next);
      expect(parseBargeIn('oye, el siguiente'), BargeIn.next);
      expect(parseBargeIn('repite'), BargeIn.repeat);
      expect(parseBargeIn('otra vez'), BargeIn.repeat);
      expect(parseBargeIn('cancela'), BargeIn.cancel);
      expect(parseBargeIn('olvídalo'), BargeIn.cancel);
      expect(parseBargeIn('para el deploy de relotto'), isNull);
      expect(parseBargeIn('ya terminé'), isNull);
      expect(parseBargeIn(''), isNull);
    });

    test('«léela» and friends answer the offer; anything else does not', () {
      for (final String yes in <String>['sí', 'Léela', 'léemela', 'la completa', 'sí, léela', 'dale']) {
        expect(isReadAllAnswer(yes), isTrue, reason: yes);
      }
      for (final String no in <String>['no', 'siguiente', 'dile que siga', 'sí y luego mándale el deploy']) {
        expect(isReadAllAnswer(no), isFalse, reason: no);
      }
    });

    test('CarVoice hands commands to the call only while it talks', () {
      final _Target t = _Target();
      CarVoice.instance.attach(t);
      expect(CarVoice.instance.heardWhileTalking('para'), isFalse); // not talking
      t.talking = true;
      expect(CarVoice.instance.heardWhileTalking('para el build'), isFalse);
      expect(CarVoice.instance.heardWhileTalking('siguiente'), isTrue);
      expect(CarVoice.instance.interrupt(), isTrue);
      expect(t.got, <BargeIn>[BargeIn.next, BargeIn.stop]);
      CarVoice.instance.detach(t);
      expect(CarVoice.instance.interrupt(), isFalse);
    });
  });

  group('permission risk', () {
    const AskOption yes = AskOption(key: '1', label: 'Yes');
    const AskOption always = AskOption(key: '2', label: "Yes, and don't ask again for this command");
    const AskOption no = AskOption(key: '3', label: 'No, and tell Claude what to do differently');

    test('a plain yes to something harmless goes straight; broad or destructive needs a «sí»', () {
      const AskPrompt read = AskPrompt(question: 'Do you want to proceed?', detail: <String>['ls -la lib'], options: <AskOption>[yes, always, no]);
      expect(needsConfirmation(read, yes), isFalse);
      expect(needsConfirmation(read, always), isTrue);
      expect(needsConfirmation(read, no), isFalse);
      const AskPrompt rm = AskPrompt(question: 'Do you want to proceed?', detail: <String>['rm -rf build/'], options: <AskOption>[yes, no]);
      expect(needsConfirmation(rm, yes), isTrue);
      expect(needsConfirmation(rm, no), isFalse);
      const AskPrompt push = AskPrompt(question: 'Run git push --force origin main?', options: <AskOption>[yes, no]);
      expect(needsConfirmation(push, yes), isTrue);
    });
  });

  test('earcons are distinct, tiny WAV files', () {
    final Set<int> sizes = <int>{};
    for (final Earcon e in Earcon.values) {
      final List<int> wav = earconWav(e);
      expect(String.fromCharCodes(wav.sublist(0, 4)), 'RIFF');
      expect(String.fromCharCodes(wav.sublist(8, 12)), 'WAVE');
      expect(wav.length, lessThan(30 * 1024), reason: e.name);
      sizes.add(wav.length);
    }
    expect(sizes.length, greaterThan(1));
    expect(Earcon.values.map((Earcon e) => e.fileName).toSet(), hasLength(Earcon.values.length));
  });
}

class _Target implements BargeInTarget {
  @override
  bool talking = false;
  final List<BargeIn> got = <BargeIn>[];

  @override
  bool bargeIn(BargeIn b) {
    got.add(b);
    return true;
  }

  @override
  Future<void> talk() async {}
}
