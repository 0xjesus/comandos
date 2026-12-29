import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

// Audio focus: speech that ducks other audio.
import 'package:audio_session/audio_session.dart';
import 'package:just_audio/just_audio.dart';

import '../../core/platform/native_channel.dart';
import 'speech.dart';

/// Media playback attributes for message read-aloud («Leer») and inline chat
/// audio: `USAGE_MEDIA` routes to the phone's loudspeaker when unplugged and
/// automatically to car Bluetooth A2DP / Android Auto speakers when connected,
/// never to the earpiece.
const AndroidAudioAttributes kMediaAudioAttributes = AndroidAudioAttributes(
  contentType: AndroidAudioContentType.speech,
  usage: AndroidAudioUsage.media,
);

const AudioSessionConfiguration _mediaSession = AudioSessionConfiguration(
  avAudioSessionCategory: AVAudioSessionCategory.playback,
  avAudioSessionCategoryOptions: AVAudioSessionCategoryOptions.duckOthers,
  avAudioSessionMode: AVAudioSessionMode.spokenAudio,
  androidAudioAttributes: kMediaAudioAttributes,
  androidAudioFocusGainType: AndroidAudioFocusGainType.gainTransientMayDuck,
  androidWillPauseWhenDucked: true,
);

/// Reconfigures the global [AudioSession] to media playback (`USAGE_MEDIA`)
/// before reading messages or playing inline audio. Never skipped via a stale
/// flag because Modo auto / [PingPongCallAudioOut] switches the shared
/// [AudioSession] to `voiceCommunication` during calls.
Future<void> ensureMediaAudioSession() async {
  try {
    await NativeChannel.instance.prepareMediaPlayback();
  } catch (_) {}
  try {
    final AudioSession session = await AudioSession.instance;
    await session.configure(_mediaSession);
  } catch (_) {}
}

/// While the mic records, other audio (music in the car) pauses so it is
/// not recorded on top of the voice: transient exclusive focus.
Future<void> holdFocusForRecording() async {
  await ensureMediaAudioSession();
  try {
    await (await AudioSession.instance)
        .setActive(true, androidAudioFocusGainType: AndroidAudioFocusGainType.gainTransientExclusive);
  } catch (_) {}
}

/// Gives audio focus back (other apps un-duck / resume).
Future<void> releaseAudioFocus() async {
  try {
    await (await AudioSession.instance).setActive(false);
  } catch (_) {}
}

/// just_audio player for message read-aloud («Leer»), created on first play and
/// freed by [dispose] (the speech service disposes it after 30 s idle). Uses
/// `USAGE_MEDIA` + transient ducking so messages play through the phone speaker
/// or connected car Bluetooth stereo, never the voice-call earpiece.
class JustAudioOut implements AudioOut {
  AudioPlayer? _player;
  bool _stopped = false;

  @override
  Future<bool> play(String path, double speed) async {
    _stopped = false;
    await ensureMediaAudioSession();
    final AudioPlayer p = _player ??= AudioPlayer(androidApplyAudioAttributes: true);
    try {
      await p.setAndroidAudioAttributes(kMediaAudioAttributes);
      await p.setFilePath(path);
      if (_stopped) return false;
      await p.setSpeed(speed);
      await p.play(); // completes at the end, or when stopped/paused
      final bool ended = p.processingState == ProcessingState.completed;
      await p.pause(); // play() leaves `playing` true after completion
      return ended;
    } catch (_) {
      if (_stopped) return false;
      rethrow;
    }
  }

  @override
  Future<void> stop() async {
    _stopped = true;
    try {
      await _player?.stop();
    } catch (_) {}
  }

  @override
  Future<void> release() => releaseAudioFocus();

  @override
  Future<void> dispose() async {
    final AudioPlayer? p = _player;
    _player = null;
    try {
      await p?.dispose();
    } catch (_) {}
  }
}

/// A short two-tone "your turn" cue as a WAV file (generated, no asset).
Future<String> earconFile(String dir) async {
  final File f = File('$dir/earcon-v1.wav');
  if (await f.exists()) return f.path;
  await Directory(dir).create(recursive: true);
  await f.writeAsBytes(_tone(), flush: true);
  return f.path;
}

Uint8List _tone() {
  const int rate = 22050;
  const List<(double, int)> notes = <(double, int)>[(660, 90), (990, 120)];
  final List<int> samples = <int>[];
  for (final (double hz, int ms) in notes) {
    final int n = rate * ms ~/ 1000;
    for (int i = 0; i < n; i++) {
      final double env = min(1.0, min(i, n - i) / (rate * 0.01));
      samples.add((sin(2 * pi * hz * i / rate) * env * 0.35 * 32767).round());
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
  b.setUint32(24, rate, Endian.little);
  b.setUint32(28, rate * 2, Endian.little);
  b.setUint16(32, 2, Endian.little);
  b.setUint16(34, 16, Endian.little);
  str(36, 'data');
  b.setUint32(40, samples.length * 2, Endian.little);
  for (int i = 0; i < samples.length; i++) {
    b.setInt16(44 + i * 2, samples[i], Endian.little);
  }
  return b.buffer.asUint8List();
}
