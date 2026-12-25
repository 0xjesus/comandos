import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import '../../core/api/api_client.dart';
import 'audio_out.dart';
import 'on_device.dart';
import 'speech.dart';
import 'voice_settings.dart';

/// Edge through the paired desktop (`POST /tts`), for [EdgeVoice.render].
Future<Uint8List> Function(String, String, String)? edgeThrough(ComandosApi? api) => api == null
    ? null
    : (String text, String voice, String rate) => api.speech(text: text, voice: voice, rate: rate);

/// Voices the Modo auto can speak with. Empty name: the phone's own voice.
const List<(String, String)> kCarVoices = <(String, String)>[
  ('kokoro:ef_dora', 'Dora · Kokoro GPU (local, instantánea)'),
  ('kokoro:em_alex', 'Alex · Kokoro GPU (local, masculina)'),
  ('es-MX-DaliaNeural', 'Dalia · Edge/Local (predeterminada)'),
  ('es-MX-JorgeNeural', 'Jorge · Edge, México'),
  ('es-US-PalomaNeural', 'Paloma · Edge, EE. UU.'),
  ('', 'Voz del teléfono (sin internet, privada)'),
];

/// `edge-tts --rate` for a speed setting (1.0 → "+0%", 1.2 → "+20%").
String edgeRate(double speed) {
  final int pct = ((speed - 1) * 100).round().clamp(-50, 99);
  return pct < 0 ? '$pct%' : '+$pct%';
}

/// Edge's neural voice (free, rendered on the desktop by `/tts`), with the
/// phone's voice as the fallback: when Edge fails or is slow the phone speaks
/// at once and keeps speaking for [cooldown], so a bad network never leaves
/// the driver waiting in silence. An empty [voice] is always the phone.
class EdgeVoice implements DeviceSpeech {
  EdgeVoice({
    required this.render,
    required this.voice,
    required this.phone,
    required this.dir,
    AudioOut? out,
    this.cooldown = const Duration(minutes: 2),
    this.wait = const Duration(seconds: 6),
  }) : _out = out ?? JustAudioOut();

  /// Renders [text] with an Edge voice (mp3); null when there is no desktop
  /// to ask (not paired).
  final Future<Uint8List> Function(String text, String voice, String rate)? Function() render;
  final String Function() voice;
  final DeviceSpeech phone;
  final Future<String> Function() dir;
  final Duration cooldown;
  final Duration wait;
  final AudioOut _out;

  DateTime? _failed;
  int _gen = 0;

  /// Short phrases repeat a lot («Enviado.», «¿Lo envío?»): their audio is
  /// kept (voice + speed + text → file) so they sound at once.
  final Map<String, String> _cache = <String, String>{};
  static const int _cacheMax = 40;
  static const int _cacheChars = 120;

  /// Chunks of a long reply rendered ahead ([prepare]): key → file (null: failed).
  final Map<String, Future<String?>> _ahead = <String, Future<String?>>{};
  int _aheadSlot = 0;

  bool get _edge {
    final DateTime? f = _failed;
    return voice().isNotEmpty && render() != null && (f == null || DateTime.now().difference(f) > cooldown);
  }

  @override
  Future<bool> speak(String text, {required SttLanguage language, required double speed}) async {
    final String t = text.trim();
    if (t.isEmpty) return true;
    final int gen = ++_gen;
    if (!_edge) return phone.speak(t, language: language, speed: speed);
    final String key = '${voice()}|${edgeRate(speed)}|$t';
    final String? cached = _cache[key];
    if (cached != null && File(cached).existsSync()) return _out.play(cached, 1.0);
    final Future<String?>? ahead = _ahead.remove(key);
    if (ahead != null) {
      final String? path = await ahead;
      if (gen != _gen) return false;
      return path != null ? _out.play(path, 1.0) : phone.speak(t, language: language, speed: speed);
    }
    final Future<Uint8List> Function(String, String, String) synth = render()!;
    final Uint8List mp3;
    try {
      mp3 = await synth(t, voice(), edgeRate(speed)).timeout(wait);
    } catch (_) {
      _failed = DateTime.now();
      if (gen != _gen) return false; // stopped meanwhile
      return phone.speak(t, language: language, speed: speed);
    }
    if (gen != _gen) return false;
    final bool keep = t.length <= _cacheChars;
    final File f = File('${await dir()}/edge-${keep ? 'c${_cache.length % _cacheMax}' : 'voice'}.mp3');
    try {
      await f.writeAsBytes(mp3, flush: true);
    } catch (_) {
      return phone.speak(t, language: language, speed: speed);
    }
    if (gen != _gen) return false;
    if (keep) {
      _cache.removeWhere((String _, String path) => path == f.path);
      if (_cache.length >= _cacheMax) _cache.remove(_cache.keys.first);
      _cache[key] = f.path;
    }
    return _out.play(f.path, 1.0);
  }

  /// Renders [text] now so a later [speak] of it plays at once: the next
  /// chunk of a long reply renders while this one plays. Nothing when Edge
  /// is not in use; a failure shows up as the phone's voice in [speak].
  void prepare(String text, {required double speed}) {
    final String t = text.trim();
    if (t.isEmpty || !_edge) return;
    final String key = '${voice()}|${edgeRate(speed)}|$t';
    if (_ahead.containsKey(key) || _cache.containsKey(key)) return;
    final Future<Uint8List> Function(String, String, String) synth = render()!;
    // A few slots: the chunk playing keeps its file while the next renders.
    final String name = 'edge-a${_aheadSlot++ % 3}.mp3';
    _ahead[key] = () async {
      try {
        final Uint8List mp3 = await synth(t, voice(), edgeRate(speed)).timeout(wait);
        final File f = File('${await dir()}/$name');
        await f.writeAsBytes(mp3, flush: true);
        return f.path;
      } catch (_) {
        _failed = DateTime.now();
        return null;
      }
    }();
  }

  @override
  Future<void> stop() async {
    _gen++;
    _ahead.clear();
    await Future.wait(<Future<void>>[_out.stop(), phone.stop()]);
  }
}
