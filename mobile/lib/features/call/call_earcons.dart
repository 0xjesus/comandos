import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'pcm_chunker.dart';

/// Earcon cues for eyes-free phone-call feedback.
///
/// Every cue sits in the 400–2000 Hz voice-communication band and lasts at
/// least 65 ms so Bluetooth SCO noise gates never eat short clicks.
enum CallEarcon {
  /// Soft low tick at pause cut (tells user "enviar" will now be isolated).
  cut,

  /// Rising two-note chime ONLY after 2xx from `/session/message`.
  sent,

  /// Soft high blip when mic opens after TTS finishes.
  micReady,

  /// Double low bonk on STT loop/rejection or delivery error.
  error,

  /// Subtle faint pulse while AI is working.
  thinking,
}

class CallEarconStore {
  CallEarconStore(this.dir);

  final String dir;
  final Map<CallEarcon, String> _paths = <CallEarcon, String>{};

  Future<String> fileFor(CallEarcon cue) async {
    final String? cached = _paths[cue];
    if (cached != null && await File(cached).exists()) return cached;
    await Directory(dir).create(recursive: true);
    final String path = '$dir/call-earcon-${cue.name}-v1.wav';
    final File f = File(path);
    if (!await f.exists()) {
      await f.writeAsBytes(_synthesize(cue), flush: true);
    }
    _paths[cue] = path;
    return path;
  }

  static Uint8List _synthesize(CallEarcon cue) {
    final List<(double hz, int ms, double amp)> notes = switch (cue) {
      CallEarcon.cut => const <(double, int, double)>[(520, 75, 0.22)],
      CallEarcon.sent => const <(double, int, double)>[(660, 85, 0.30), (990, 115, 0.32)],
      CallEarcon.micReady => const <(double, int, double)>[(880, 70, 0.20)],
      CallEarcon.error => const <(double, int, double)>[(420, 80, 0.28), (0, 35, 0.0), (340, 100, 0.28)],
      CallEarcon.thinking => const <(double, int, double)>[(480, 65, 0.10)],
    };
    const int rate = 16000;
    final List<int> samples = <int>[];
    for (final (double hz, int ms, double amp) in notes) {
      final int n = (rate * ms) ~/ 1000;
      for (int i = 0; i < n; i++) {
        if (hz <= 0 || amp <= 0) {
          samples.add(0);
          continue;
        }
        final double env = math.min(1.0, math.min(i, n - i) / (rate * 0.012));
        final double v = math.sin(2 * math.pi * hz * i / rate) * env * amp;
        samples.add((v * 32767).round());
      }
    }
    return encodePcm16Wav(samples, sampleRate: rate);
  }
}
