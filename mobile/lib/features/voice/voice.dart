import 'dart:async';

import 'package:flutter/material.dart';

import '../../app_navigator.dart';
import '../../core/locator.dart';
import '../call/car_auto_bridge.dart';
import 'on_device.dart';
import 'dictation.dart';
import 'openai_client.dart';
import 'speech.dart';
import 'text_prep.dart';
import 'voice_services.dart';
import 'voice_settings.dart';
import 'voice_settings_section.dart';

/// Dictation hook for the chat composer's mic button.
///
/// The chat calls [dictate] when the mic is tapped and appends the returned
/// text to the composer (it does NOT send it; the person reviews first).
/// Return null when the person cancelled or nothing was recognised.
/// The mic button is hidden unless a [VoiceInput] is registered.
abstract class VoiceInput {
  /// Records and transcribes one utterance. Null = cancelled / nothing heard.
  Future<String?> dictate();

  /// Stops a dictation in progress (screen left). Optional.
  Future<void> cancel() async {}
}

/// Text-to-speech hook for "Leer en voz alta" on assistant replies.
/// The menu item is hidden unless a [Speaker] is registered.
abstract class Speaker {
  Future<void> speak(String text);
  Future<void> stop();
}

/// Stub used until the voice feature lands: always "nothing heard".
class NoVoiceInput extends VoiceInput {
  @override
  Future<String?> dictate() async => null;
}

/// Stub speaker: does nothing.
class SilentSpeaker implements Speaker {
  @override
  Future<void> speak(String text) async {}

  @override
  Future<void> stop() async {}
}

/// Forwards to [VoiceServices] without creating anything until used.
class _LazyVoiceInput extends VoiceInput {
  int _n = 0;

  @override
  Future<String?> dictate() async {
    final DictationController d = VoiceServices.instance.dictation;
    final String owner = '_dictate:${_n++}';
    final Completer<String?> got = Completer<String?>();
    Future<void> sink(String text) async {
      if (!got.isCompleted) got.complete(text);
    }

    d.attach(owner, sink);
    try {
      final DictationOutcome o = await d.start(owner);
      if (o is! DictationText) return null;
      return await got.future.timeout(const Duration(seconds: 1), onTimeout: () => o.text);
    } finally {
      d.detach(owner, sink);
    }
  }

  @override
  Future<void> cancel() async => VoiceServices.existing?.dictation.cancel();
}

class _LazySpeaker implements Speaker {
  @override
  Future<void> speak(String text) => readAloud(text, mode: ReadMode.full);

  @override
  Future<void> stop() async {
    _readGen++;
    _phoneGen++;
    readAloudActive.value = null;
    phoneReading.value = false;
    await VoiceServices.existing?.speech.stop();
    await DeviceVoice.tts.stop();
  }
}

/// Text currently being read aloud by [readAloud] (from the instant the user
/// taps «Leer» until playback ends or is stopped), so [ReadAloudAct] reacts on
/// the very first tap without eagerly instantiating [VoiceServices] at startup.
final ValueNotifier<String?> readAloudActive = ValueNotifier<String?>(null);
int _readGen = 0;

/// True while the phone's own voice reads an answer (the last resort of «Leer»),
/// so its button says «Callar» then too.
final ValueNotifier<bool> phoneReading = ValueNotifier<bool>(false);
int _phoneGen = 0;

/// Reads [text]: with OpenAI's voice when there is a key, else with Edge's free
/// voice through the paired desktop. When that fails (no balance, no network, a
/// model OpenAI no longer serves, no edge-tts on the desktop…) the phone's own
/// voice reads it, so «Leer» never stays silent and never needs a key.
Future<void> readAloud(String text, {required ReadMode mode}) async {
  final int readGen = ++_readGen;
  readAloudActive.value = text;
  try {
    // If Modo Auto is currently holding a Telecom phone call, hang it up
    // cleanly first so Android releases HFP/SCO and «Leer» plays on car
    // Bluetooth A2DP stereo or the phone's loudspeaker.
    if (CarAutoBridge.instance.activeEngine != null) {
      await CarAutoBridge.instance.hangUpActive();
      if (readGen != _readGen) return;
    }
    final VoiceServices v = VoiceServices.instance;
    await v.ready();
    if (readGen != _readGen) return;
    final SpeakResult r = await v.speech.speakReply(text, mode: mode);
    if (r != SpeakResult.failed || readGen != _readGen) return;
    final OpenAiException? e = v.speech.lastError;
    if (e == null) return;
    final BuildContext? context = AppNavigator.key.currentContext;
    // Without a key the phone's voice just takes over; an OpenAI failure is said.
    if (e.kind != OpenAiErrorKind.missingKey && context != null && context.mounted) {
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(
          content: Text('${e.userMessage} Lo leo con la voz del teléfono.'),
          duration: const Duration(seconds: 6),
          action: SnackBarAction(label: 'Voz', onPressed: () => unawaited(openVoiceSettings())),
        ));
    }
    final settings = v.settings.value;
    final int gen = ++_phoneGen;
    phoneReading.value = true;
    bool spokeAny = false;
    try {
      for (final String chunk in speechChunksFor(text, mode)) {
        if (gen != _phoneGen || readGen != _readGen) break;
        if (!await DeviceVoice.tts.speak(chunk, language: settings.language, speed: settings.speed)) break;
        spokeAny = true;
      }
    } finally {
      if (gen == _phoneGen) phoneReading.value = false;
    }
    if (!spokeAny && gen == _phoneGen && readGen == _readGen) {
      final BuildContext? ctx = AppNavigator.key.currentContext;
      if (ctx != null && ctx.mounted) {
        ScaffoldMessenger.maybeOf(ctx)
          ?..hideCurrentSnackBar()
          ..showSnackBar(const SnackBar(
            content: Text('No se pudo reproducir el audio. Revisa la voz del teléfono en Ajustes.'),
            duration: Duration(seconds: 5),
          ));
      }
    }
  } finally {
    if (readGen == _readGen && readAloudActive.value == text) {
      readAloudActive.value = null;
    }
  }
}

/// Opens Ajustes › Voz on its own (from the chat when the key is missing).
Future<void> openVoiceSettings([BuildContext? context]) async {
  final NavigatorState? nav = context != null ? Navigator.of(context) : AppNavigator.key.currentState;
  await nav?.push<void>(MaterialPageRoute<void>(
    settings: const RouteSettings(name: VoiceSettingsScreen.routeName),
    builder: (_) => const VoiceSettingsScreen(),
  ));
}

/// Registers dictation and read-aloud (OpenAI). Nothing is constructed
/// here: the registered objects are empty forwarders, and [VoiceServices]
/// is built on first use. Without a saved key the composer hides the mic;
/// "Leer en voz alta" works anyway (Edge, then the phone's voice).
void registerVoice() {
  VoiceServices.onNeedsKey = () => unawaited(openVoiceSettings());
  sl
    ..register<VoiceInput>(_LazyVoiceInput())
    ..register<Speaker>(_LazySpeaker());
}
