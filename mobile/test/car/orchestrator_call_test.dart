import 'dart:async';

import 'package:comandos_mobile/core/models/ask_prompt.dart';
import 'package:comandos_mobile/core/models/transcript.dart';
import 'package:comandos_mobile/features/car/barge_in.dart';
import 'package:comandos_mobile/features/car/car_ports.dart';
import 'package:comandos_mobile/features/car/orchestrator_call.dart';
import 'package:comandos_mobile/features/car/wake_phrase.dart';
import 'package:comandos_mobile/features/voice/dictation.dart';
import 'package:comandos_mobile/features/voice/earcons.dart';
import 'package:comandos_mobile/features/voice/reply_feed.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_ports.dart';

class FakeLink extends ChangeNotifier implements OrchestratorLink {
  final List<ChatMessage> messages = <ChatMessage>[];
  AskPrompt? ask;
  bool busy = false;
  int opens = 0;
  final List<String> answered = <String>[];

  void add(ChatRole r, String t) {
    messages.add(ChatMessage(r, t));
    notifyListeners();
  }

  @override
  Future<(String, String?)> open() async {
    opens++;
    return ('auto', '%9');
  }

  @override
  OrchSnapshot get now => OrchSnapshot(messages: List<ChatMessage>.of(messages), ask: ask, loaded: true, busy: busy);

  @override
  void poke() {}

  /// Questions it asks right after each answer, in order.
  final List<AskPrompt> asksAfterAnswer = <AskPrompt>[];

  @override
  Future<String?> answer(AskPrompt ask, AskOption option) async {
    answered.add(option.key);
    this.ask = asksAfterAnswer.isEmpty ? null : asksAfterAnswer.removeAt(0);
    notifyListeners();
    return null;
  }

  @override
  Future<String?> interrupt() async => null;

  @override
  void close() {}
}

class FakeWake implements WakeListener {
  Completer<WakeResult>? waiting;
  int stops = 0;

  @override
  String? problem;

  @override
  String heard = 'okay comandos';

  void hear([String what = 'okay comandos']) {
    heard = what;
    waiting!.complete(WakeResult.heard);
  }

  @override
  Future<WakeResult> wait() => (waiting = Completer<WakeResult>()).future;

  @override
  Future<void> stop() async {
    stops++;
    final Completer<WakeResult>? w = waiting;
    waiting = null;
    if (w != null && !w.isCompleted) w.complete(WakeResult.stopped);
  }
}

/// Set in a test to describe its state when [until] times out.
String Function()? debugLog;
Future<void> until(bool Function() ok) async {
  for (int i = 0; i < 400 && !ok(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(ok(), isTrue, reason: debugLog?.call());
}

void main() {
  OrchestratorCall call(FakePorts p, FakeLink l) =>
      OrchestratorCall(ports: p, link: l, settle: const Duration(milliseconds: 30), patience: const Duration(seconds: 5));

  test('it opens asleep: nothing is heard or sent until «OK ComandOS»', () async {
    final FakePorts p = FakePorts();
    final FakeLink l = FakeLink();
    final FakeWake w = FakeWake();
    final OrchestratorCall c = OrchestratorCall(
        ports: p, link: l, wake: w, settle: const Duration(milliseconds: 30), patience: const Duration(seconds: 5));
    unawaited(c.start());
    await until(() => w.waiting != null);
    expect(c.phase, OrchPhase.sleeping);
    expect(c.status, OrchestratorCall.sleepingStatus);
    expect(p.listening, isNull);
    expect(p.cues, 0);
    expect(p.sent, isEmpty);

    // «OK ComandOS»: a cue, and what the person says goes as it is.
    w.hear();
    await until(() => p.listening != null);
    expect(p.cues, 1);
    p.dictated(const DictationText('dile a Relotto que siga'));
    await until(() => p.sent.length == 1);
    expect(p.sent.single, ('auto', '%9', 'dile a Relotto que siga'));
    l.add(ChatRole.user, 'dile a Relotto que siga');
    l.add(ChatRole.tool, 'Bash · comandos auto sesiones');
    l.add(ChatRole.assistant, 'Le mando a Relotto: que siga. ¿Sí?');
    // After the answer it listens for the «sí» without the phrase.
    await until(() => p.listening != null);
    expect(p.spoken.last, 'REPLY:Le mando a Relotto: que siga. ¿Sí?');
    expect(c.phase, OrchPhase.listening);
    c.dispose();
  });

  test('a reply is not read while the desktop still sees the orchestrator working', () async {
    final FakePorts p = FakePorts();
    final FakeLink l = FakeLink();
    final FakeWake w = FakeWake();
    final OrchestratorCall c = OrchestratorCall(
        ports: p, link: l, wake: w, settle: const Duration(milliseconds: 30), patience: const Duration(seconds: 5));
    unawaited(c.start());
    await until(() => w.waiting != null);
    w.hear();
    await until(() => p.listening != null);
    p.dictated(const DictationText('revisa los tests de Relotto'));
    await until(() => p.sent.length == 1);
    l.busy = true;
    l.add(ChatRole.user, 'revisa los tests de Relotto');
    l.add(ChatRole.assistant, 'Va, los corro.');
    // Its text stopped changing, but it is still working (a tool runs).
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(p.spoken.where((String s) => s.startsWith('REPLY:')), isEmpty);
    expect(c.phase, OrchPhase.thinking);
    l.add(ChatRole.tool, 'Bash · flutter test');
    l.add(ChatRole.assistant, 'Pasan todas.');
    l.busy = false;
    l.notifyListeners();
    await until(() => p.spoken.any((String s) => s.startsWith('REPLY:')));
    expect(p.spoken.firstWhere((String s) => s.startsWith('REPLY:')), contains('Pasan todas.'));
    c.dispose();
  });

  test('without the phrase on this phone it waits for a tap, it never listens alone', () async {
    final FakePorts p = FakePorts();
    final FakeLink l = FakeLink();
    final OrchestratorCall c = call(p, l);
    unawaited(c.start());
    await until(() => c.phase == OrchPhase.idle);
    expect(p.listening, isNull);
    expect(p.sent, isEmpty);
    unawaited(c.talk());
    await until(() => p.listening != null);
    c.dispose();
  });

  test('«cuelga» ends the call without sending anything', () async {
    final FakePorts p = FakePorts();
    final FakeLink l = FakeLink();
    final OrchestratorCall c = call(p, l);
    unawaited(c.start());
    await until(() => c.phase == OrchPhase.idle);
    unawaited(c.talk());
    await until(() => p.listening != null);
    p.dictated(const DictationText('cuelga'));
    await until(() => c.ended);
    expect(p.sent, isEmpty);
    c.dispose();
  });

  test('an older identical message is never taken for the new answer', () {
    final ChatMessage oldYes = ChatMessage(ChatRole.user, 'sí');
    final ChatMessage oldDone = ChatMessage(ChatRole.assistant, 'Listo.');
    final List<ChatMessage> before = <ChatMessage>[oldYes, oldDone];
    // Sent «sí» again: until it shows up, there is no answer.
    expect(OrchestratorCall.answerTo(before, oldDone.hash, 'sí'), isNull);
    final List<ChatMessage> after = <ChatMessage>[...before, ChatMessage(ChatRole.user, 'sí'), ChatMessage(ChatRole.assistant, 'Listo.')];
    expect(OrchestratorCall.answerTo(after, oldDone.hash, 'sí')!.single.text, 'Listo.');
    // The window moved past the last message there was: by content.
    final List<ChatMessage> moved = <ChatMessage>[ChatMessage(ChatRole.user, 'sí'), ChatMessage(ChatRole.assistant, 'Hecho.')];
    expect(OrchestratorCall.answerTo(moved, oldDone.hash, 'sí')!.single.text, 'Hecho.');
  });

  test('ten seconds without a voice it sleeps; «OK ComandOS» wakes it', () async {
    DateTime now = DateTime(2026, 11, 25, 9);
    final FakePorts p = FakePorts();
    final FakeLink l = FakeLink();
    final FakeWake w = FakeWake();
    final OrchestratorCall c = OrchestratorCall(
      ports: p,
      link: l,
      wake: w,
      settle: const Duration(milliseconds: 30),
      patience: const Duration(seconds: 5),
      clock: () => now,
    );
    unawaited(c.start());
    await until(() => w.waiting != null);
    w.hear();
    await until(() => p.listening != null);
    p.dictated(const DictationText('qué hay'));
    await until(() => p.sent.isNotEmpty);
    l.add(ChatRole.user, 'qué hay');
    l.add(ChatRole.assistant, 'Nada pendiente.');
    await until(() => p.listening != null && p.spoken.contains('REPLY:Nada pendiente.'));
    final int cues = p.cues;

    // The recognizer gave up after 6 s: still within the window, it listens
    // again without a new cue.
    now = now.add(const Duration(seconds: 6));
    p.dictated(const DictationNothing());
    await until(() => p.listening != null);
    expect(p.cues, cues);
    expect(c.phase, OrchPhase.listening);

    // 10 s with no voice: asleep, waiting for the phrase, nothing sent.
    now = now.add(const Duration(seconds: 5));
    p.dictated(const DictationNothing());
    await until(() => w.waiting != null);
    expect(c.phase, OrchPhase.sleeping);
    expect(c.status, OrchestratorCall.sleepingStatus);
    expect(p.sent, hasLength(1));

    // «OK ComandOS»: a cue and it listens.
    w.hear();
    await until(() => p.listening != null);
    expect(p.cues, cues + 1);
    p.dictated(const DictationText('qué hace Relotto'));
    await until(() => p.sent.length == 2);
    expect(p.sent.last.$3, 'qué hace Relotto');
    c.dispose();
  });

  test('the steering wheel wakes it too, and «espera» puts it to sleep', () async {
    final FakePorts p = FakePorts();
    final FakeLink l = FakeLink();
    final FakeWake w = FakeWake();
    final OrchestratorCall c = OrchestratorCall(
        ports: p, link: l, wake: w, settle: const Duration(milliseconds: 30), patience: const Duration(seconds: 5));
    unawaited(c.start());
    await until(() => w.waiting != null);
    w.hear();
    await until(() => p.listening != null);
    p.dictated(const DictationText('qué hay'));
    await until(() => p.sent.isNotEmpty);
    l.add(ChatRole.user, 'qué hay');
    l.add(ChatRole.assistant, 'Nada pendiente.');
    await until(() => p.listening != null && p.spoken.contains('REPLY:Nada pendiente.'));
    p.dictated(const DictationText('espera'));
    await until(() => w.waiting != null);
    expect(c.phase, OrchPhase.sleeping);
    unawaited(c.talk());
    await until(() => p.listening != null);
    expect(w.stops, greaterThan(0));
    expect(c.phase, OrchPhase.listening);
    c.dispose();
  });

  test('a phone that cannot hear the phrase says so once and waits for a tap', () async {
    final FakePorts p = FakePorts();
    final FakeLink l = FakeLink();
    final FakeWake w = FakeWake()..problem = 'El micrófono está ocupado.';
    final OrchestratorCall c = OrchestratorCall(
        ports: p, link: l, wake: w, settle: const Duration(milliseconds: 30), patience: const Duration(seconds: 5));
    unawaited(c.start());
    await until(() => w.waiting != null);
    w.hear();
    await until(() => p.listening != null);
    p.dictated(const DictationText('qué hay'));
    await until(() => p.sent.isNotEmpty);
    l.add(ChatRole.user, 'qué hay');
    l.add(ChatRole.assistant, 'Nada pendiente.');
    await until(() => p.listening != null && p.spoken.contains('REPLY:Nada pendiente.'));
    p.dictated(const DictationText('espera'));
    await until(() => w.waiting != null);
    w.waiting!.complete(WakeResult.unavailable);
    await until(() => p.spoken.any((String s) => s.contains('El micrófono está ocupado.')));
    expect(c.phase, OrchPhase.idle);
    c.dispose();
  });

  test('«OK ComandOS, qué hay de nuevo» in one breath: the turn starts at the phrase, nothing to repeat', () async {
    final FakePorts p = FakePorts();
    final FakeLink l = FakeLink();
    final FakeWake w = FakeWake();
    final OrchestratorCall c = OrchestratorCall(
        ports: p, link: l, wake: w, settle: const Duration(milliseconds: 30), patience: const Duration(seconds: 5));
    unawaited(c.start());
    await until(() => w.waiting != null);
    w.hear('okay comandos qué');
    await until(() => p.listening != null);
    // The take that kept the microphone is started before the earcon and
    // is the turn the call listens to: no second «te escucho» round.
    expect(p.wakeTakes, <String>['okay comandos qué']);
    expect(p.log.indexOf('takeAfterWake'), lessThan(p.log.indexOf('listen:auto')));
    p.dictated(const DictationText('Qué hay de nuevo?'));
    await until(() => p.sent.length == 1);
    expect(p.sent.single.$3, 'Qué hay de nuevo?');
    expect(p.spoken.where((String s) => s.contains('Otra vez')), isEmpty);
    l.add(ChatRole.user, 'Qué hay de nuevo?');
    l.add(ChatRole.assistant, 'Relotto terminó el deploy.');
    // The follow-up needs no phrase and starts no wake take.
    await until(() => p.listening != null && p.spoken.contains('REPLY:Relotto terminó el deploy.'));
    expect(p.wakeTakes, hasLength(1));
    c.dispose();
  });

  test('«Hablar» or the steering wheel cut a long reading and listen at once', () async {
    final FakePorts p = FakePorts();
    final FakeLink l = FakeLink();
    final FakeWake w = FakeWake();
    final OrchestratorCall c = OrchestratorCall(
        ports: p, link: l, wake: w, settle: const Duration(milliseconds: 30), patience: const Duration(seconds: 5));
    unawaited(c.start());
    await until(() => w.waiting != null);
    w.hear();
    await until(() => p.listening != null);
    p.dictated(const DictationText('resume lo de hoy'));
    await until(() => p.sent.isNotEmpty);
    p.autoSpeak = false;
    l.add(ChatRole.user, 'resume lo de hoy');
    l.add(ChatRole.assistant, 'Un resumen muy largo…');
    await until(() => p.speaking != null && c.phase == OrchPhase.speaking);
    unawaited(c.wheel(CarButton.talk));
    await until(() => p.listening != null);
    expect(p.log, contains('stopSpeaking'));
    expect(c.phase, OrchPhase.listening);
    // While listening the button means «listo»: the turn ends now.
    p.log.clear();
    unawaited(c.talk());
    await until(() => p.log.contains('stopListening'));
    c.dispose();
  });

  test('the wake phrase is taken off what was transcribed, and only at the start', () {
    expect(stripWakePhrase('OK ComandOS, ¿qué hay de nuevo?'), 'Qué hay de nuevo?');
    expect(stripWakePhrase('Okay, Comandos. Dile a Relotto que siga.'), 'Dile a Relotto que siga.');
    expect(stripWakePhrase('Oye ComandOS revisa el deploy'), 'Revisa el deploy');
    expect(stripWakePhrase('Ok Command OS, qué hay'), 'Qué hay');
    expect(stripWakePhrase('y ya. OK ComandOS, qué hay'), 'Qué hay');
    expect(stripWakePhrase('ComandOS, revisa los tests'), 'Revisa los tests');
    expect(stripWakePhrase('okay comandos'), '');
    expect(stripWakePhrase('qué hay de nuevo'), 'qué hay de nuevo');
    expect(stripWakePhrase('Revisa los comandos de la terminal'), 'Revisa los comandos de la terminal');
    expect(stripWakePhrase('Okay, revisa los comandos'), 'Okay, revisa los comandos');
    expect(wakePhraseWords('okay y comandos qué hay'), 3);
    expect(wakePhraseWords('vamos por tacos'), 0);
  });

  test('the wake phrase as the offline recognizer writes it', () {
    for (final String yes in <String>[
      'okay comandos',
      'oye comandos',
      'okay y comandos',
      'oye y comandos',
      'aunque hay comandos',
      'okay comandos qué hay de nuevo',
      'OK ComandOS',
      'ok comando',
      // The «OK» lost at the start (heard on the Samsung, 26-nov-2026).
      'comandos esta es una prueba de este la computadora',
      'comandos qué hay de nuevo',
      'y comandos dime algo',
    ]) {
      expect(isWakePhrase(yes), isTrue, reason: yes);
    }
    // «comandos» alone: only once the recognizer says the utterance ended.
    expect(isWakePhrase('comandos'), isFalse);
    expect(isWakePhrase('comandos', last: true), isTrue);
    expect(isWakePhrase('o que comandos', last: true), isTrue);
    for (final String no in <String>[
      'comandos de la terminal',
      'comandos para el servidor',
      'mis comandos favoritos',
      'escribe los comandos',
    ]) {
      expect(isWakePhrase(no, last: true), isFalse, reason: no);
    }
    for (final String no in <String>[
      'vamos a comprar unos tacos al rato',
      'los comandos de la terminal no sirven',
      'okay cucho pon música',
      'okay google pon música',
      'comando especial de la policía',
      'okay como andas',
      'okay revisa los comandos',
      'comandos',
      '',
    ]) {
      expect(isWakePhrase(no), isFalse, reason: no);
    }
  });

  group('permissions never leave it stuck', () {
    const AskOption yes = AskOption(key: '1', label: 'Yes');
    const AskOption no = AskOption(key: '2', label: 'No');
    const AskPrompt lsAsk = AskPrompt(question: 'Do you want to proceed?', detail: <String>['ls -la'], options: <AskOption>[yes, no], sig: 'ls');
    const AskPrompt rmAsk =
        AskPrompt(question: 'Do you want to proceed?', detail: <String>['rm -rf build'], options: <AskOption>[yes, no], sig: 'rm');

    Future<(FakePorts, FakeLink, OrchestratorCall)> awake() async {
      final FakePorts p = FakePorts();
      final FakeLink l = FakeLink();
      final OrchestratorCall c = call(p, l);
      unawaited(c.start());
      await until(() => c.phase == OrchPhase.idle);
      unawaited(c.talk());
      await until(() => p.listening != null);
      return (p, l, c);
    }

    test('a message waiting behind an open question offers the question, then reads the answer', () async {
      final (FakePorts p, FakeLink l, OrchestratorCall c) = await awake();
      p.sendResult = const SendOutcome(SendKind.waitingPrompt);
      l.ask = lsAsk;
      p.dictated(const DictationText('revisa relotto'));
      await until(() => p.hearing != null);
      expect(p.spoken, contains('Antes, el orquestador te pregunta algo.'));
      expect(p.spoken.last, contains('Cuál opción?'));
      expect(p.spoken.any((String s) => s.contains('No le llegó')), isFalse);
      expect(p.earcons, contains(Earcon.approval));
      // A harmless «sí» is answered at once, no confirmation round.
      p.command('sí');
      await until(() => l.answered.isNotEmpty);
      expect(l.answered, <String>['1']);
      // The outbox delivers the message now; its answer is read.
      l.add(ChatRole.user, 'revisa relotto');
      l.add(ChatRole.assistant, 'Relotto va bien.');
      await until(() => p.spoken.contains('REPLY:Relotto va bien.'));
      await until(() => p.listening != null);
      expect(p.spoken.every((String s) => !s.contains('¿') && !s.contains('¡')), isTrue);
      c.dispose();
    });

    test('a miss asks again, «repite» rereads, delicate needs «sí», and a new question is offered too', () async {
      final (FakePorts p, FakeLink l, OrchestratorCall c) = await awake();
      p.dictated(const DictationText('limpia el build'));
      await until(() => p.sent.isNotEmpty);
      l.asksAfterAnswer.add(lsAsk);
      l.ask = rmAsk;
      l.notifyListeners();
      await until(() => p.hearing != null);
      final int reads = p.spoken.where((String s) => s.startsWith('Pide permiso')).length;
      p.command('mmm qué');
      await until(() => p.hearing != null);
      expect(p.earcons, contains(Earcon.error));
      expect(p.spoken.last, contains('repite'));
      p.command('repite');
      await until(() => p.hearing != null);
      expect(p.spoken.where((String s) => s.startsWith('Pide permiso')).length, reads + 1);
      p.command('sí');
      await until(() => p.hearing != null);
      expect(p.spoken.last, contains('Confirmas?'));
      expect(l.answered, isEmpty);
      p.command('sí');
      await until(() => l.answered.length == 1);
      // It asked again right away: offered, not dropped.
      await until(() => p.hearing != null && p.spoken.where((String s) => s.startsWith('Pide permiso')).length == reads + 2);
      p.command('no');
      await until(() => l.answered.length == 2);
      expect(l.answered, <String>['1', '2']);
      l.add(ChatRole.assistant, 'Va, no lo corro.');
      await until(() => p.spoken.contains('REPLY:Va, no lo corro.'));
      await until(() => p.listening != null);
      c.dispose();
    });

    test('«cancela» leaves it open; «repite» on the next turn offers it again; «la dos» answers it', () async {
      final (FakePorts p, FakeLink l, OrchestratorCall c) = await awake();
      p.dictated(const DictationText('qué haces'));
      await until(() => p.sent.isNotEmpty);
      l.ask = lsAsk;
      l.notifyListeners();
      await until(() => p.hearing != null);
      p.command('cancela');
      await until(() => p.listening != null);
      expect(p.spoken.any((String s) => s.contains('la dejo abierta')), isTrue);
      expect(l.answered, isEmpty);
      p.dictated(const DictationText('repite'));
      await until(() => p.hearing != null);
      expect(p.spoken.last, contains('Cuál opción?'));
      p.command('');
      await until(() => p.hearing != null);
      expect(p.spoken.last, contains('No te oí'));
      p.command('cancela');
      await until(() => p.listening != null);
      // What is said with a question open may be its answer: not sent.
      final int sent = p.sent.length;
      p.dictated(const DictationText('la dos'));
      await until(() => l.answered.isNotEmpty);
      expect(l.answered, <String>['2']);
      expect(p.sent, hasLength(sent));
      c.dispose();
    });
  });

  group('announcements', () {
    late StreamController<ReplyEvent> feed;
    setUp(() => feed = StreamController<ReplyEvent>.broadcast());
    tearDown(() => feed.close());

    ReplyEvent done(String session, String turn, String text) =>
        ReplyEvent(seq: 1, session: session, kind: ReplyKind.done, turn: turn, text: text);

    Future<(FakePorts, FakeLink, FakeWake, OrchestratorCall)> asleep() async {
      final FakePorts p = FakePorts();
      final FakeLink l = FakeLink();
      final FakeWake w = FakeWake();
      final OrchestratorCall c = OrchestratorCall(
          ports: p,
          link: l,
          wake: w,
          events: feed.stream,
          settle: const Duration(milliseconds: 30),
          patience: const Duration(seconds: 5));
      unawaited(c.start());
      await until(() => w.waiting != null && c.phase == OrchPhase.sleeping);
      return (p, l, w, c);
    }

    test('said between turns, one at a time, each turn once; «léela» reads it all', () async {
      final (FakePorts p, FakeLink _, FakeWake w, OrchestratorCall c) = await asleep();
      feed.add(done('ventas', 't1', 'Listo, ya quedó.'));
      await until(() => p.spoken.contains('ventas. Listo, ya quedó.'));
      expect(p.earcons, contains(Earcon.reply));
      await until(() => c.phase == OrchPhase.sleeping && w.waiting != null);
      feed.add(done('ventas', 't1', 'Listo, ya quedó.'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(p.spoken.where((String s) => s.startsWith('ventas.')), hasLength(1));
      feed.add(done('relotto', 't2', 'Corrí los tests. Pasan todos. Además arreglé el login.'));
      await until(() => p.listening != null);
      expect(p.spoken.last, 'relotto. Corrí los tests. Pasan todos. Quieres la respuesta completa?');
      p.dictated(const DictationText('léela'));
      await until(() => p.spoken.last.startsWith('REPLY:Corrí los tests.'));
      expect(p.sent, isEmpty);
      c.dispose();
    });

    test('never while the person talks: it waits for the turn to end', () async {
      final (FakePorts p, FakeLink l, FakeWake w, OrchestratorCall c) = await asleep();
      w.hear();
      await until(() => p.listening != null);
      feed.add(done('ventas', 't1', 'Listo.'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(p.spoken.where((String s) => s.startsWith('ventas')), isEmpty);
      p.dictated(const DictationText('qué hay'));
      await until(() => p.sent.isNotEmpty);
      // The orchestrator's own reply comes through the feed too: read once.
      feed.add(done('auto', 'o1', 'Nada nuevo.'));
      l.add(ChatRole.user, 'qué hay');
      l.add(ChatRole.assistant, 'Nada nuevo.');
      await until(() => p.listening != null && p.spoken.contains('REPLY:Nada nuevo.'));
      p.dictated(const DictationCancelled());
      await until(() => p.spoken.contains('ventas. Listo.'));
      expect(p.spoken.where((String s) => s.contains('Nada nuevo')), hasLength(1));
      c.dispose();
    });

    test('barge-in: «siguiente» skips, «repite» repeats, «cancela» drops the rest', () async {
      final (FakePorts p, FakeLink _, FakeWake w, OrchestratorCall c) = await asleep();
      p.autoSpeak = false;
      feed.add(done('a', '1', 'Uno.'));
      feed.add(done('b', '2', 'Dos.'));
      feed.add(done('d', '3', 'Tres.'));
      feed.add(done('e', '4', 'Cuatro.'));
      await until(() => p.speaking != null && p.spoken.last == 'a. Uno.');
      expect(c.talking, isTrue);
      expect(c.bargeIn(BargeIn.next), isTrue);
      await until(() => p.speaking != null && p.spoken.last == 'b. Dos.');
      expect(c.bargeIn(BargeIn.repeat), isTrue);
      await until(() => p.speaking != null && p.spoken.where((String s) => s == 'b. Dos.').length == 2);
      p.spoke();
      await until(() => p.speaking != null && p.spoken.last == 'd. Tres.');
      expect(c.bargeIn(BargeIn.cancel), isTrue);
      await until(() => w.waiting != null && c.phase == OrchPhase.sleeping);
      expect(p.spoken.any((String s) => s.startsWith('e.')), isFalse);
      expect(c.announcements.isEmpty, isTrue);
      c.dispose();
    });

    test('«para» while it talks stops and gives the person the turn', () async {
      final (FakePorts p, FakeLink _, FakeWake _, OrchestratorCall c) = await asleep();
      p.autoSpeak = false;
      feed.add(done('a', '1', 'Uno.'));
      await until(() => p.speaking != null);
      CarVoice.instance.attach(c);
      expect(CarVoice.instance.heardWhileTalking('para'), isTrue);
      await until(() => p.listening != null && c.phase == OrchPhase.listening);
      expect(p.log, contains('stopSpeaking'));
      CarVoice.instance.detach(c);
      c.dispose();
    });
  });
}
