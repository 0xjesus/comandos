import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// Short sounds that tell what is happening without words (Modo auto).
/// Each is synthesised here as a tiny WAV (22.05 kHz, 16-bit mono, well
/// under 30 KB) and written once to the cache: no asset, no dependency.
enum Earcon {
  /// «Te escucho»: rising two tones (the original cue).
  listening(<(double, int)>[(660, 90), (990, 120)]),

  /// The message left the phone: one short high blip.
  sent(<(double, int)>[(1320, 70)]),

  /// A reply is waiting to be read: two soft equal tones.
  reply(<(double, int)>[(784, 80), (0, 50), (784, 80)]),

  /// Something needs your approval: three quick rising tones.
  approval(<(double, int)>[(880, 70), (0, 30), (1108, 70), (0, 30), (1318, 110)]),

  /// It did not work: a low falling pair.
  error(<(double, int)>[(440, 120), (330, 180)]);

  const Earcon(this.notes);

  /// (frequency Hz, milliseconds); 0 Hz is silence.
  final List<(double, int)> notes;

  /// The file name in the cache (bump the version when the sound changes).
  String get fileName => 'earcon-$name-v1.wav';
}

const int _rate = 22050;

/// The WAV bytes of [e].
Uint8List earconWav(Earcon e) {
  final List<int> samples = <int>[];
  for (final (double hz, int ms) in e.notes) {
    final int n = _rate * ms ~/ 1000;
    for (int i = 0; i < n; i++) {
      if (hz == 0) {
        samples.add(0);
        continue;
      }
      final double env = min(1.0, min(i, n - i) / (_rate * 0.01));
      samples.add((sin(2 * pi * hz * i / _rate) * env * 0.35 * 32767).round());
    }
  }
  final ByteData b = ByteData(44 + samples.length * 2);
  void str(int o, String s) {
    for (int i = 0; i < s.length; i++) {
      b.setUint8(o + i, s.codeUnitAt(i));
    }
  }

  str(0, 'RIFF');
  b.setUint32(4, 36 + samples.length * 2, Endian.little);
  str(8, 'WAVE');
  str(12, 'fmt ');
  b.setUint32(16, 16, Endian.little);
  b.setUint16(20, 1, Endian.little);
  b.setUint16(22, 1, Endian.little);
  b.setUint32(24, _rate, Endian.little);
  b.setUint32(28, _rate * 2, Endian.little);
  b.setUint16(32, 2, Endian.little);
  b.setUint16(34, 16, Endian.little);
  str(36, 'data');
  b.setUint32(40, samples.length * 2, Endian.little);
  for (int i = 0; i < samples.length; i++) {
    b.setInt16(44 + i * 2, samples[i], Endian.little);
  }
  return b.buffer.asUint8List();
}

/// The file of [e] in [dir], written on first use.
Future<String> earconPath(String dir, Earcon e) async {
  final File f = File('$dir/${e.fileName}');
  if (await f.exists()) return f.path;
  await Directory(dir).create(recursive: true);
  await f.writeAsBytes(earconWav(e), flush: true);
  return f.path;
}
