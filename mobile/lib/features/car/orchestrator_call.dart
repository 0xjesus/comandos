import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../core/models/ask_prompt.dart';
import '../../core/models/transcript.dart';
import '../notifications/car_text.dart';
import '../voice/dictation.dart';
import '../voice/earcons.dart';
import '../voice/reply_feed.dart';
import '../voice/text_prep.dart';
import 'announcements.dart';
import 'barge_in.dart';
import 'car_commands.dart';
import 'car_ports.dart';
import 'option_parser.dart';
import 'wake_phrase.dart';

/// The orchestrator session as the call sees it.
class OrchSnapshot {
  const OrchSnapshot({required this.messages, this.ask, required this.loaded, this.busy = false});
  final List<ChatMessage> messages;
  final AskPrompt? ask;
  final bool loaded;

  /// The desktop sees the orchestrator working (`/session-feed` state
  /// `work`): an answer is not finished while this is true, even if its
  /// text stopped changing (a tool running, thinking between steps).
  final bool busy;
}

/// What the call needs from the server: open (or find) the orchestrator
/// session, watch its transcript and answer its own questions.
abstract class OrchestratorLink implements Listenable {
  /// `POST /auto/session`: (session, pane). Throws with a sayable message.
  Future<(String, String?)> open();

  OrchSnapshot get now;

  /// Asks for a fresh read soon.
  void poke();

  Future<String?> answer(AskPrompt ask, AskOption option);

  /// Esc in the orchestrator (stops what it is doing).
  Future<String?> interrupt();

  void close();
}

enum OrchPhase { connecting, sending, thinking, speaking, listening, asking, sleeping, idle, failed, ended }

/// Modo auto as a phone call with ONE Claude Code session (the orchestrator,
/// `dash/native/auto.rs`) that sees and drives the other sessions. The phone
/// only talks: what the person says goes to the orchestrator as a message,
/// what the orchestrator answers is read aloud, and it listens again. The
/// orchestrator asks for a «sí» before it sends or answers anything in
/// another session, so a misheard sentence never reaches a project.
///
/// Like «OK Google»: it opens asleep and only listens after «OK ComandOS»
/// (offline, never sent anywhere: [WakeListener]), a tap or the steering
/// wheel. After it speaks it listens for a follow-up; when [quiet] (10 s)
/// passes without the person's voice it sleeps again.
///
/// Commands that stay on the phone (whole utterance): «cuelga», «repite»,
/// «espera» (sleeps now), «siguiente» / «cancela» (announcements). Steering
/// wheel: play = talk (or interrupt the reading), next = skip an
/// announcement, previous = repeat it, hang-up = hang up. While it talks,
/// [bargeIn] (from [CarVoice]) stops, skips or repeats.
///
/// Announcements: with the desktop's reply feed ([events]), what other
/// sessions finish or ask is said between turns, one at a time
/// ([AnnouncementQueue]): «sesión. una o dos frases», and «Quieres la
/// respuesta completa?» when there is more. Never while the person talks.
///
/// Permissions never leave it stuck: an open question of the orchestrator
/// is offered again when a message waits behind it, after each answer, and
/// on «repite»; what is said to it may be its answer («sí», «no», «la
/// dos»). Approving something delicate needs a spoken «sí» first.
class OrchestratorCall extends ChangeNotifier implements BargeInTarget {
  OrchestratorCall({
    required CarPorts ports,
    required OrchestratorLink link,
    WakeListener? wake,
    Stream<ReplyEvent>? events,
    AnnouncementQueue? queue,
    Duration? settle,
    Duration? patience,
    Duration? quiet,
    DateTime Function()? clock,
  })  : _ports = ports,
        _link = link,
        _wake = wake,
        _events = events,
        _queue = queue ?? AnnouncementQueue(),
        _settle = settle ?? const Duration(milliseconds: 3200),
        _patience = patience ?? const Duration(minutes: 20),
        _quiet = quiet ?? const Duration(seconds: 10),
        _clock = clock ?? DateTime.now;

  final CarPorts _ports;
  final OrchestratorLink _link;
  final WakeListener? _wake;
  final Stream<ReplyEvent>? _events;
  final AnnouncementQueue _queue;
  StreamSubscription<ReplyEvent>? _sub;

  /// What other sessions finished or asked, waiting to be said.
  AnnouncementQueue get announcements => _queue;

  /// An announcement is being said (or its follow-up handled).
  bool _announcing = false;

  /// A barge-in for the announcement being said ([BargeIn.next] /
  /// [BargeIn.repeat]): it acts when the speech returns.
  BargeIn? _barge;

  /// Silence that puts it to sleep.
  final Duration _quiet;
  final DateTime Function() _clock;

  static const String sleepingStatus = 'Di «OK ComandOS»';

  /// A reply is complete when the last message is the orchestrator's and
  /// nothing changed for this long.
  final Duration _settle;

  /// Longest wait for a reply.
  final Duration _patience;

  OrchPhase _phase = OrchPhase.connecting;
  OrchPhase get phase => _phase;
  String _status = 'Conectando…';
  String get status => _status;

  /// What the person said last and what the orchestrator answered last
  /// (shown small; the call is meant to be heard).
  String heard = '';
  String said = '';

  String? _session;
  String? _pane;
  String? get session => _session;

  bool _ended = false;
  bool get ended => _ended;
  bool _disposed = false;
  bool _foreground = true;

  /// Bumped by anything that changes the plan (talk, hang up): a running
  /// step that sees another generation stops.
  int _gen = 0;

  /// The wake phrase cannot be heard on this phone: sleeping waits for a tap.
  bool _noWake = false;

  /// «OK ComandOS» does not work here: only a tap or the steering wheel wake it.
  bool get noWake => _wake == null || _noWake;

  void _set(OrchPhase p, String status) {
    _phase = p;
    _status = status;
    if (!_disposed) notifyListeners();
  }

  void setForeground(bool on) => _foreground = on;

  Future<void> start() async {
    _sub ??= _events?.listen(_onEvent);
    _set(OrchPhase.connecting, 'Conectando con el orquestador…');
    try {
      final (String s, String? p) = await _link.open();
      _session = s;
      _pane = p;
    } catch (e) {
      final String why = e.toString().replaceFirst('Exception: ', '');
      _set(OrchPhase.failed, why);
      await _ports.speak('No pude abrir el orquestador. $why');
      return;
    }
    if (_ended) return;
    await _loaded();
    if (_ended) return;
    if (_wake != null) await _ports.speak('Listo. Di OK ComandOS cuando me necesites.');
    if (!_ended) await _sleep();
  }

  Future<void> _loaded() async {
    final DateTime until = DateTime.now().add(const Duration(seconds: 12));
    while (!_link.now.loaded && DateTime.now().isBefore(until) && !_ended) {
      _link.poke();
      await _changed(const Duration(milliseconds: 600));
    }
  }

  /// Waits for the link to change (or [max]).
  Future<void> _changed(Duration max) {
    final Completer<void> c = Completer<void>();
    void on() {
      if (!c.isCompleted) c.complete();
    }

    _link.addListener(on);
    return c.future.timeout(max, onTimeout: () {}).whenComplete(() => _link.removeListener(on));
  }

  /// The orchestrator's open question with something to say a number for.
  /// (A panel with nothing to say a number for, `/memory`, is not one.)
  AskPrompt? _openAsk() {
    final AskPrompt? a = _link.now.ask;
    return a != null && a.choices.isNotEmpty ? a : null;
  }

  /// Waits a moment for the question the desktop says is open to show.
  Future<AskPrompt?> _waitAsk(int gen) async {
    final DateTime until = DateTime.now().add(const Duration(seconds: 4));
    while (gen == _gen && !_ended) {
      final AskPrompt? a = _openAsk();
      if (a != null || !DateTime.now().isBefore(until)) return a;
      _link.poke();
      await _changed(const Duration(milliseconds: 400));
    }
    return null;
  }

  /// Sends [text] to the orchestrator, reads its answer, listens again.
  Future<void> _turn(String text) async {
    final int gen = ++_gen;
    final String? s = _session;
    if (s == null) return;
    await _wake?.stop();
    heard = text;
    // A question is open: what was said may be its answer («sí», «la dos»).
    final AskPrompt? open = _openAsk();
    if (open != null && parseOptionChoice(text, open.choices) != null) {
      _ports.releaseDictation();
      await _answerOwnQuestion(open, gen, firstHeard: text);
      return;
    }
    _set(OrchPhase.sending, 'Enviando…');
    final List<ChatMessage> before = _link.now.messages;
    final int? base = before.isEmpty ? null : before.last.hash;
    final SendOutcome out = await _ports.send(s, _pane, text);
    if (gen != _gen || _ended) return;
    switch (out.kind) {
      case SendKind.delivered:
      case SendKind.queuedOffline:
        unawaited(_ports.earcon(Earcon.sent));
      case SendKind.waitingPrompt:
        // The orchestrator has a question open: the message waits in the
        // outbox until it is answered. Offer the question now.
        final AskPrompt? ask = await _waitAsk(gen);
        if (gen != _gen || _ended) return;
        if (ask == null) {
          await _ports.speak('Tu mensaje espera a que se responda una pregunta en la computadora. '
              'Lo envío en cuanto se pueda.');
          if (gen == _gen && !_ended) await _listen();
          return;
        }
        await _ports.speak('Antes, el orquestador te pregunta algo.');
        if (gen != _gen || _ended) return;
        final _AskEnd end = await _ask(ask, gen);
        if (end == _AskEnd.gone) return;
        if (end == _AskEnd.left) {
          await _ports.speak('Tu mensaje sigue en espera; sale en cuanto se responda.');
          if (gen == _gen && !_ended) await _listen();
          return;
        }
      case SendKind.blocked:
        await _ports.earcon(Earcon.error);
        await _ports.speak('Tu mensaje espera detrás de otro que no salió. Revísalo en el chat.');
        if (gen == _gen && !_ended) unawaited(_listen());
        return;
      case SendKind.failed:
      case SendKind.rejected:
        _set(OrchPhase.failed, out.message.isEmpty ? 'No se envió' : out.message);
        await _ports.earcon(Earcon.error);
        await _ports.speak('No le llegó al orquestador. ${out.message}');
        if (gen == _gen && !_ended) unawaited(_listen());
        return;
    }
    await _readAnswer(base, text, gen);
  }

  /// Waits for the orchestrator's answer to [text], reads it (or its
  /// question) and gives the person the turn.
  Future<void> _readAnswer(int? base, String text, int gen) async {
    _set(OrchPhase.thinking, 'Pensando…');
    final String? reply = await _reply(base, text, gen);
    if (gen != _gen || _ended) return;
    final AskPrompt? ask = _openAsk();
    if (ask != null) {
      await _answerOwnQuestion(ask, gen);
      return;
    }
    if (reply == null || reply.trim().isEmpty) {
      await _ports.speak('El orquestador no contestó. Lo intento de nuevo?');
    } else {
      said = reply;
      _set(OrchPhase.speaking, 'Hablando…');
      await _ports.speakReply(reply);
    }
    if (gen == _gen && !_ended) await _listen();
  }

  /// What the orchestrator wrote after [sent] (the person's message, found
  /// after the last message there was before sending, [base]): null until
  /// it is there. The chat keeps a window of the last messages, so this
  /// goes by content, never by position.
  static List<ChatMessage>? answerTo(List<ChatMessage> ms, int? base, String sent) {
    final String want = sent.trim();
    int u = -1;
    for (int i = ms.length - 1; i >= 0; i--) {
      if (ms[i].role == ChatRole.user && ms[i].text.trim() == want) {
        u = i;
        break;
      }
    }
    if (u < 0) return null;
    // Ours only if what was last before sending comes before it (or has
    // left the window): otherwise it is an older identical message.
    if (base != null && ms.any((ChatMessage m) => m.hash == base)) {
      bool before = false;
      for (int j = 0; j < u; j++) {
        if (ms[j].hash == base) before = true;
      }
      if (!before) return null;
    }
    return ms.sublist(u + 1);
  }

  /// The orchestrator's answer to [sent], once it stopped writing.
  Future<String?> _reply(int? base, String sent, int gen) async {
    final DateTime until = DateTime.now().add(_patience);
    DateTime stableSince = DateTime.now();
    int seen = -1;
    bool told = false;
    final DateTime started = DateTime.now();
    while (gen == _gen && !_ended && DateTime.now().isBefore(until)) {
      _link.poke();
      await _changed(const Duration(milliseconds: 800));
      final OrchSnapshot now = _link.now;
      if (now.ask?.choices.isNotEmpty ?? false) return null;
      final List<ChatMessage>? fresh = answerTo(now.messages, base, sent);
      final int count = fresh?.length ?? -1;
      if (count != seen) {
        seen = count;
        stableSince = DateTime.now();
      }
      if (fresh != null &&
          fresh.isNotEmpty &&
          fresh.last.role == ChatRole.assistant &&
          !now.busy &&
          DateTime.now().difference(stableSince) >= _settle) {
        return fresh.where((ChatMessage m) => m.role == ChatRole.assistant).map((ChatMessage m) => m.text).join('\n\n');
      }
      if (!told && DateTime.now().difference(started) > const Duration(seconds: 15) && _foreground) {
        told = true;
        await _ports.speak('Sigo en eso.');
      }
    }
    return null;
  }

  /// One question of the orchestrator (a permission it does not have): read
  /// it, hear the answer, confirm it if it is delicate, answer. Never gives
  /// up silently: «repite» reads it again, a miss asks again (with an error
  /// sound), and leaving it says that it stays open. [firstHeard]: the
  /// answer was already said (it is not read first).
  Future<_AskEnd> _ask(AskPrompt ask, int gen, {String? firstHeard}) async {
    bool gone() => gen != _gen || _ended;
    _set(OrchPhase.asking, 'Te pregunta');
    bool read = firstHeard == null;
    String? pending = firstHeard;
    int misses = 0;
    if (read) await _ports.earcon(Earcon.approval);
    while (!gone()) {
      if (read) {
        read = false;
        await _ports.speak('${askCarText(ask)} Cuál opción?');
        if (gone()) return _AskEnd.gone;
      }
      final String? h = pending ?? await _ports.hear(const Duration(seconds: 8));
      pending = null;
      if (gone()) return _AskEnd.gone;
      if (h == null) {
        await _ports.speak('Aquí no puedo escucharte. La pregunta sigue abierta en la pantalla.');
        return gone() ? _AskEnd.gone : _AskEnd.left;
      }
      // Answered or replaced on the desktop meanwhile.
      final AskPrompt? still = _openAsk();
      if (still == null) {
        await _ports.speak('Ya la respondieron.');
        return gone() ? _AskEnd.gone : _AskEnd.answered;
      }
      if (still.signature != ask.signature) {
        ask = still;
        read = true;
        await _ports.earcon(Earcon.approval);
        continue;
      }
      final String said = h.trim();
      final CarCommand? c = said.isEmpty ? null : parseCarCommand(said);
      if (c == CarCommand.repeat) {
        read = true;
        continue;
      }
      if (c == CarCommand.cancel || c == CarCommand.pause || c == CarCommand.hangUp) {
        await _ports.speak('Va, la dejo abierta. Di OK ComandOS y repite cuando quieras responderla.');
        return gone() ? _AskEnd.gone : _AskEnd.left;
      }
      final AskOption? o = said.isEmpty ? null : parseOptionChoice(said, ask.choices);
      if (o == null) {
        if (++misses >= 3) {
          await _ports.earcon(Earcon.error);
          await _ports.speak('La pregunta sigue abierta. Di OK ComandOS y repite cuando quieras responderla.');
          return gone() ? _AskEnd.gone : _AskEnd.left;
        }
        await _ports.earcon(Earcon.error);
        await _ports.speak(said.isEmpty
            ? 'No te oí. Di el número, o repite para oírla otra vez.'
            : 'No te entendí. Di el número, o repite para oírla otra vez.');
        continue;
      }
      if (needsConfirmation(ask, o)) {
        await _ports.speak('Opción ${optionWord(o.key)}: ${speakableLabel(o.label)}. Es delicado. Confirmas? Di sí.');
        if (gone()) return _AskEnd.gone;
        final String? yes = await _ports.hear(const Duration(seconds: 6));
        if (gone()) return _AskEnd.gone;
        final CarCommand? y = yes == null ? null : parseCarCommand(yes);
        if (y == CarCommand.repeat) {
          read = true;
          continue;
        }
        if (y != CarCommand.send) {
          if (++misses >= 3) {
            await _ports.speak('No respondí. La pregunta sigue abierta.');
            return gone() ? _AskEnd.gone : _AskEnd.left;
          }
          await _ports.speak('No respondí. Qué opción?');
          continue;
        }
      }
      final String? why = await _link.answer(ask, o);
      if (gone()) return _AskEnd.gone;
      if (why != null) {
        await _ports.earcon(Earcon.error);
        await _ports.speak(why);
        final AskPrompt? now = _openAsk();
        if (now == null || ++misses >= 3) return gone() ? _AskEnd.gone : _AskEnd.left;
        ask = now;
        read = true;
        continue;
      }
      await _ports.speak(labelIsNo(o.label) ? 'Listo, le dije que no.' : 'Listo.');
      return gone() ? _AskEnd.gone : _AskEnd.answered;
    }
    return _AskEnd.gone;
  }

  /// The orchestrator asks: answers its questions one after another (it
  /// may ask again right after an answer), reading what it says in between;
  /// then it is the person's turn.
  Future<void> _answerOwnQuestion(AskPrompt ask, int gen, {String? firstHeard}) async {
    AskPrompt? next = ask;
    String? first = firstHeard;
    while (next != null) {
      final _AskEnd end = await _ask(next, gen, firstHeard: first);
      first = null;
      if (end == _AskEnd.gone) return;
      if (end == _AskEnd.left) break;
      _set(OrchPhase.thinking, 'Pensando…');
      final (String? reply, AskPrompt? again) = await _afterAnswer(gen, next.signature);
      if (gen != _gen || _ended) return;
      if (reply != null && reply.trim().isNotEmpty) {
        said = reply;
        _set(OrchPhase.speaking, 'Hablando…');
        await _ports.speakReply(reply);
        if (gen != _gen || _ended) return;
      }
      next = again;
    }
    if (gen == _gen && !_ended) await _listen();
  }

  /// After answering the question [answered]: whatever the orchestrator
  /// writes next, and a new question if it asks one (the answered one may
  /// still show for a moment; it is not taken for new).
  Future<(String?, AskPrompt?)> _afterAnswer(int gen, String answered) async {
    final List<ChatMessage> before = _link.now.messages;
    final int? base = before.isEmpty ? null : before.last.hash;
    final DateTime start = DateTime.now();
    final DateTime until = start.add(_patience);
    DateTime stableSince = start;
    int seen = -1;
    String? text(List<ChatMessage> fresh) {
      final String t =
          fresh.where((ChatMessage m) => m.role == ChatRole.assistant).map((ChatMessage m) => m.text).join('\n\n');
      return t.trim().isEmpty ? null : t;
    }

    while (gen == _gen && !_ended && DateTime.now().isBefore(until)) {
      _link.poke();
      await _changed(const Duration(milliseconds: 800));
      final OrchSnapshot now = _link.now;
      final List<ChatMessage> ms = now.messages;
      int from = base == null ? 0 : ms.length;
      for (int i = ms.length - 1; i >= 0 && base != null; i--) {
        if (ms[i].hash == base) {
          from = i + 1;
          break;
        }
      }
      final List<ChatMessage> fresh = ms.sublist(from);
      final AskPrompt? ask = _openAsk();
      if (ask != null && (ask.signature != answered || DateTime.now().difference(start) > _settle * 2)) {
        return (text(fresh), ask);
      }
      if (fresh.length != seen) {
        seen = fresh.length;
        stableSince = DateTime.now();
      }
      if (fresh.isNotEmpty &&
          fresh.last.role == ChatRole.assistant &&
          !now.busy &&
          DateTime.now().difference(stableSince) >= _settle) {
        return (text(fresh), null);
      }
    }
    return (null, null);
  }

  /// The person's turn. [since]: when the quiet window started (a repeated
  /// listen within it plays no cue). [offer]: an announcement just asked
  /// «Quieres la respuesta completa?».
  Future<void> _listen({DateTime? since, ReplyEvent? offer}) async {
    final int gen = _gen;
    final String? s = _session;
    if (s == null || _ended) return;
    if (!_foreground) {
      _set(OrchPhase.idle, 'En pausa');
      return;
    }
    _set(OrchPhase.listening, 'Te escucho');
    if (since == null) {
      await _ports.cue();
      if (gen != _gen || _ended) return;
    }
    since ??= _clock();
    final DictationOutcome o = await _ports.listen(s, onTranscribing: () => _set(OrchPhase.thinking, 'Entendiendo…'), requireSpeech: true);
    if (gen != _gen || _ended) return;
    switch (o) {
      case DictationText(:final String text):
        if (offer != null && await _answeredOffer(text, offer, gen)) return;
        final CarCommand? c = parseCarCommand(text);
        if (c == CarCommand.hangUp) {
          _ports.releaseDictation();
          await hangUp();
          return;
        }
        if (c == CarCommand.repeat) {
          _ports.releaseDictation();
          // An open question first: it is what is waiting.
          final AskPrompt? ask = _openAsk();
          if (ask != null) {
            await _answerOwnQuestion(ask, gen);
            return;
          }
          if (said.isNotEmpty) {
            _set(OrchPhase.speaking, 'Hablando…');
            await _ports.speakReply(said);
          }
          if (gen == _gen && !_ended) await _listen();
          return;
        }
        if (c == CarCommand.pause) {
          _ports.releaseDictation();
          await _ports.speak(_wake == null || _noWake
              ? 'Va, aquí espero. Toca Hablar o el botón del volante.'
              : 'Va. Dime OK ComandOS cuando me necesites.');
          if (gen == _gen && !_ended) await _sleep(drain: false);
          return;
        }
        if (c == CarCommand.next && _queue.isNotEmpty) {
          _ports.releaseDictation();
          await _sleep(); // says the next announcement
          return;
        }
        if (c == CarCommand.cancel && _queue.isNotEmpty) {
          _ports.releaseDictation();
          _queue.clear();
          await _ports.speak('Va.');
          if (gen == _gen && !_ended) await _sleep();
          return;
        }
        await _turn(text);
      case DictationNothing():
        // After «Quieres la respuesta completa?» silence means no: go on.
        if (offer != null) {
          await _sleep();
        } else if (_clock().difference(since) < _quiet) {
          // Still within the quiet window: keep listening, without a new cue.
          await _listen(since: since);
        } else {
          await _sleep();
        }
      case DictationFailed(:final PendingTake take):
        await _ports.discard(take.id);
        await _ports.earcon(Earcon.error);
        await _ports.speak(_openAsk() != null
            ? 'No te entendí. La pregunta sigue abierta: di el número, o repite para oírla.'
            : 'No te entendí. Dilo otra vez, o di repite.');
        if (gen == _gen && !_ended) await _listen();
      case DictationCancelled():
        await _sleep();
      case DictationDenied(:final String message):
        _set(OrchPhase.failed, message);
        await _ports.earcon(Earcon.error);
        await _ports.speak(message);
    }
  }

  /// The answer to «Quieres la respuesta completa?» for [offer]: true when
  /// it was one (read it all, repeat, skip or no) and it was handled.
  Future<bool> _answeredOffer(String text, ReplyEvent offer, int gen) async {
    if (isReadAllAnswer(text)) {
      _ports.releaseDictation();
      said = offer.text;
      _set(OrchPhase.speaking, 'Hablando…');
      await _ports.speakReply(offer.text);
      if (gen == _gen && !_ended) await _listen();
      return true;
    }
    final CarCommand? c = parseCarCommand(text);
    final BargeIn? b = parseBargeIn(text);
    if (c == CarCommand.repeat) {
      _ports.releaseDictation();
      _queue.putBack(offer);
      await _sleep();
      return true;
    }
    if (c == CarCommand.no || c == CarCommand.next || b == BargeIn.next) {
      _ports.releaseDictation();
      await _sleep();
      return true;
    }
    return false;
  }

  /// Asleep until «OK ComandOS» (or a tap / the steering wheel: [talk]).
  /// Announcements waiting are said first, unless [drain] is false.
  Future<void> _sleep({bool drain = true}) async {
    final int gen = _gen;
    if (_ended) return;
    if (drain && _queue.isNotEmpty && !_announcing && _foreground) {
      await _drain();
      return;
    }
    final WakeListener? w = _wake;
    if (w == null || _noWake || !_foreground) {
      _set(OrchPhase.idle, 'En espera');
      return;
    }
    _set(OrchPhase.sleeping, sleepingStatus);
    final WakeResult r = await w.wait();
    if (gen != _gen || _ended) return;
    switch (r) {
      case WakeResult.heard:
        // The listener still has the microphone: the turn starts now.
        _ports.takeAfterWake(w.heard);
        await _listen();
      case WakeResult.stopped:
        _set(OrchPhase.idle, 'En espera');
      case WakeResult.unavailable:
        _noWake = true;
        _set(OrchPhase.idle, 'En espera');
        await _ports.speak('${w.problem ?? 'No puedo escuchar OK ComandOS.'} Toca Hablar o el botón del volante.');
    }
  }

  /// Speakable text of a reply, for comparing what was already read.
  static String _plain(String s) => prepareForSpeech(s).replaceAll(RegExp(r'\s+'), ' ').trim().toLowerCase();

  /// [text] is (part of) what the call itself just read.
  bool _alreadySaid(String text) {
    final String a = _plain(text), b = _plain(said);
    if (a.isEmpty || b.isEmpty) return false;
    return a == b || (a.length > 20 && b.contains(a)) || (b.length > 20 && a.contains(b));
  }

  void _onEvent(ReplyEvent e) {
    if (_ended) return;
    if (e.session == _session) {
      // The orchestrator's own: a turn in progress reads (or asks) it itself.
      const Set<OrchPhase> busy = <OrchPhase>{
        OrchPhase.connecting, OrchPhase.sending, OrchPhase.thinking, OrchPhase.speaking, OrchPhase.asking, //
      };
      final bool mine = busy.contains(_phase) && !_announcing;
      if (e.kind != ReplyKind.askCleared && (mine || (e.kind == ReplyKind.done && _alreadySaid(e.text)))) {
        _queue.markSaid(e);
        return;
      }
    }
    if (!_queue.add(e)) return;
    _kick();
  }

  /// Something to announce: now, if the call is only waiting.
  void _kick() {
    if (_announcing || _ended || !_foreground) return;
    if (_phase != OrchPhase.sleeping && _phase != OrchPhase.idle) return; // after the turn
    _gen++;
    final WakeListener? w = _wake;
    unawaited(() async {
      await w?.stop();
      await _drain();
    }());
  }

  /// Says the waiting announcements, one at a time, each with its sound.
  Future<void> _drain() async {
    if (_announcing || _ended) return;
    _announcing = true;
    final int gen = _gen;
    _After after = _After.sleep;
    ReplyEvent? last;
    AskPrompt? ownAsk;
    try {
      while (gen == _gen && !_ended && _foreground) {
        final ReplyEvent? e = _queue.take();
        if (e == null) break;
        last = e;
        final bool own = e.session == _session;
        if (own && e.kind == ReplyKind.ask) {
          _link.poke();
          ownAsk = await _waitAsk(gen);
          if (ownAsk != null) {
            after = _After.ownAsk;
            break;
          }
        }
        await _ports.earcon(e.kind == ReplyKind.ask ? Earcon.approval : Earcon.reply);
        if (gen != _gen || _ended) return;
        final String words = announcementText(e, name: own ? 'El orquestador' : null);
        _set(OrchPhase.speaking, 'Novedad: ${spokenSession(e.session)}');
        BargeIn? b;
        do {
          _barge = null;
          await _ports.speak(words);
          b = _barge;
          _barge = null;
          if (gen != _gen || _ended) return;
        } while (b == BargeIn.repeat);
        if (b == BargeIn.next) continue;
        if (e.kind == ReplyKind.ask) {
          after = _After.listen;
          break;
        }
        if (e.kind == ReplyKind.done && summarizeReply(e.text).more) {
          after = _After.offer;
          break;
        }
      }
    } finally {
      _announcing = false;
      _barge = null;
    }
    if (gen != _gen || _ended) return;
    switch (after) {
      case _After.sleep:
        await _sleep();
      case _After.listen:
        await _listen();
      case _After.offer:
        await _listen(offer: last);
      case _After.ownAsk:
        await _answerOwnQuestion(ownAsk!, gen);
    }
  }

  /// Modo auto is talking (a reply, an announcement, a question).
  @override
  bool get talking => _phase == OrchPhase.speaking || (_phase == OrchPhase.asking && !_ended);

  /// «para» / «siguiente» / «repite» / «cancela» while it talks (from
  /// [CarVoice]: the native recognizer, a button). False when there was
  /// nothing to act on.
  @override
  bool bargeIn(BargeIn b) {
    if (_ended) return false;
    switch (b) {
      case BargeIn.stop:
        if (!talking) return false;
        _gen++;
        _ports.stopSpeaking();
        _ports.stopHearing();
        unawaited(_listen());
        return true;
      case BargeIn.cancel:
        if (!talking && _queue.isEmpty) return false;
        _queue.clear();
        _gen++;
        _ports.stopSpeaking();
        _ports.stopHearing();
        unawaited(_sleep());
        return true;
      case BargeIn.next:
      case BargeIn.repeat:
        if (_announcing && _phase == OrchPhase.speaking) {
          _barge = b;
          _ports.stopSpeaking();
          return true;
        }
        if (_phase != OrchPhase.speaking) return false;
        _gen++;
        _ports.stopSpeaking();
        if (b == BargeIn.repeat && said.isNotEmpty) {
          unawaited(_repeatSaid());
        } else {
          unawaited(_listen());
        }
        return true;
    }
  }

  Future<void> _repeatSaid() async {
    final int gen = _gen;
    _set(OrchPhase.speaking, 'Hablando…');
    await _ports.speakReply(said);
    if (gen == _gen && !_ended) await _listen();
  }

  /// Button, steering wheel or screen: talk now (stops any reading).
  @override
  Future<void> talk() async {
    if (_ended) return;
    if (_phase == OrchPhase.listening) {
      _ports.stopListening();
      return;
    }
    _gen++;
    _ports.stopSpeaking();
    _ports.stopHearing();
    await _wake?.stop();
    await _listen();
  }

  /// Stops the reading; sleeps until «OK ComandOS» (announcements wait for
  /// the next one to arrive or the next turn).
  void hush() {
    _gen++;
    _ports.stopSpeaking();
    unawaited(_sleep(drain: false));
  }

  /// Esc in the orchestrator.
  Future<void> stopIt() async {
    final String? why = await _link.interrupt();
    if (why != null) await _ports.speak(why);
  }

  Future<void> hangUp() async {
    if (_ended) return;
    _gen++;
    _ended = true;
    _ports.stopSpeaking();
    _ports.cancelListening();
    _ports.stopHearing();
    unawaited(_wake?.stop());
    unawaited(_sub?.cancel());
    _sub = null;
    _set(OrchPhase.ended, 'Llamada terminada');
  }

  /// Steering wheel / headset: during an announcement ⏭ skips it and ⏮
  /// repeats it; otherwise any button talks.
  Future<void> wheel(CarButton b) async {
    if (b == CarButton.next && _announcing && bargeIn(BargeIn.next)) return;
    if (b == CarButton.previous && talking && bargeIn(BargeIn.repeat)) return;
    await talk();
  }

  @override
  void dispose() {
    _disposed = true;
    _gen++;
    _ended = true;
    _ports.stopSpeaking();
    _ports.cancelListening();
    unawaited(_wake?.stop());
    unawaited(_sub?.cancel());
    _sub = null;
    _link.close();
    super.dispose();
  }
}

enum _AskEnd {
  /// The question was answered (here or on the desktop).
  answered,

  /// It stays open (the person left it, or nothing could hear).
  left,

  /// Something else took over (talk, hang up).
  gone,
}

/// What follows the announcements.
enum _After { sleep, listen, offer, ownAsk }
