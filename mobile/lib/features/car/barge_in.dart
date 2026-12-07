import 'package:flutter/foundation.dart';

import 'option_parser.dart' show foldSpoken;
import 'wake_phrase.dart';

/// What the person can say (or press) while Modo auto is talking. Pure Dart.
enum BargeIn {
  /// «para», «ya», «basta»: stop talking, it is my turn.
  stop,

  /// «siguiente», «pasa»: skip to the next announcement.
  next,

  /// «repite», «otra vez»: say it again from the start.
  repeat,

  /// «cancela», «olvídalo»: stop and drop every pending announcement.
  cancel,
}

const Map<BargeIn, Set<String>> _phrases = <BargeIn, Set<String>>{
  BargeIn.stop: <String>{
    'para', 'parale', 'ya', 'ya esta', 'ya estuvo', 'basta', 'calla', 'callate', 'silencio', 'alto', //
    'detente', 'stop', 'espera',
  },
  BargeIn.next: <String>{
    'siguiente', 'el siguiente', 'la siguiente', 'pasa', 'pasale', 'salta', 'saltalo', 'saltala', //
    'next', 'skip',
  },
  BargeIn.repeat: <String>{'repite', 'repitelo', 'repitela', 'otra vez', 'de nuevo', 'repeat'},
  BargeIn.cancel: <String>{
    'cancela', 'cancelalo', 'cancelar', 'olvidalo', 'ya no', 'cancel', 'callate ya', 'ya callate', //
  },
};

const Set<String> _filler = <String>{'oye', 'porfa', 'pues', 'eh', 'em', 'mm', 'bueno', 'este', 'favor', 'por'};

/// The barge-in command [heard] is (the WHOLE utterance, filler and a
/// leading «OK ComandOS» aside), or null. Anything longer is not a command:
/// «para el deploy» is a message.
BargeIn? parseBargeIn(String heard) {
  final List<String> words =
      foldSpoken(stripWakePhrase(heard)).split(' ').where((String w) => w.isNotEmpty && !_filler.contains(w)).toList();
  if (words.isEmpty || words.length > 3) return null;
  // «ya ya», «para para»: the same word said twice over the voice.
  final List<String> dedup = <String>[
    for (int i = 0; i < words.length; i++)
      if (i == 0 || words[i] != words[i - 1]) words[i],
  ];
  final String said = dedup.join(' ');
  for (final MapEntry<BargeIn, Set<String>> e in _phrases.entries) {
    if (e.value.contains(said)) return e.key;
  }
  return null;
}

/// «sí», «léela», «la completa»: the answer to «Quieres la respuesta
/// completa?». Strict: anything else is not a yes.
bool isReadAllAnswer(String heard) {
  final String f = foldSpoken(stripWakePhrase(heard)).replaceAll(RegExp(r'^(si|ok|okay|dale|va|claro)\s+'), '');
  const Set<String> yes = <String>{
    'si', 'sip', 'ok', 'okay', 'dale', 'va', 'claro', 'leela', 'leemela', 'lee', 'leela toda', 'leela completa', //
    'la completa', 'completa', 'toda', 'todo', 'si por favor', 'por favor', 'leemela toda', 'lee todo',
    'lee la completa', 'lee toda', 'yes', 'read it',
  };
  return yes.contains(f);
}

/// Who acts on barge-in: the Modo auto call while it is open.
abstract class BargeInTarget {
  /// Acts on [b]; false when there was nothing to act on.
  bool bargeIn(BargeIn b);

  /// Push-to-talk: stop talking and listen.
  Future<void> talk();

  /// Modo auto is talking right now (a reply or an announcement).
  bool get talking;
}

/// The Dart entry points the native side calls for barge-in.
///
/// Listening to the person WHILE the phone talks needs echo cancellation
/// (the car's speakers are louder than the voice), which only the native
/// microphone can do. So the native side decides how it hears «para», and
/// calls one of these:
///
/// * [heardWhileTalking]: text its recognizer heard while [talking] is true
///   (e.g. Vosk on a VOICE_COMMUNICATION source); only a whole-utterance
///   command acts ([parseBargeIn]), anything else is ignored.
/// * [interrupt], [next], [repeat], [cancel]: a button (steering wheel,
///   headset, a notification action) meaning that command.
/// * [pushToTalk]: stop talking and start the person's turn.
///
/// [talkingChanged] tells it when to open and close its microphone.
class CarVoice {
  CarVoice._();

  static final CarVoice instance = CarVoice._();

  BargeInTarget? _target;

  /// True while Modo auto is talking (open the barge-in microphone).
  final ValueNotifier<bool> talkingChanged = ValueNotifier<bool>(false);

  void attach(BargeInTarget t) => _target = t;

  void detach(BargeInTarget t) {
    if (identical(_target, t)) {
      _target = null;
      talkingChanged.value = false;
    }
  }

  bool get talking => _target?.talking ?? false;

  bool interrupt() => _target?.bargeIn(BargeIn.stop) ?? false;
  bool next() => _target?.bargeIn(BargeIn.next) ?? false;
  bool repeat() => _target?.bargeIn(BargeIn.repeat) ?? false;
  bool cancel() => _target?.bargeIn(BargeIn.cancel) ?? false;

  Future<void> pushToTalk() async => _target?.talk();

  /// Text heard while Modo auto talks. True when it was a command and acted.
  bool heardWhileTalking(String text) {
    final BargeInTarget? t = _target;
    if (t == null || !t.talking) return false;
    final BargeIn? b = parseBargeIn(text);
    return b != null && t.bargeIn(b);
  }
}
