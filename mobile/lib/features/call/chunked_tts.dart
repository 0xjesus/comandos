import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:audio_session/audio_session.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:just_audio/just_audio.dart';

import 'call_earcons.dart';

/// Abstracts chunked voice playback + earcons for [CallEngine] so pure-Dart
/// unit tests can run deterministically without audio hardware.
abstract class CallAudioOut {
  Future<bool> speakChunks(
    List<String> chunks, {
    required String voice,
    required String rate,
    void Function(int chunkIndex)? onChunkStart,
  });

  Future<void> playEarcon(CallEarcon cue);

  Future<void> interrupt();

  Future<void> dispose();
}

/// Two-`AudioPlayer` ping-pong chunked TTS player on `USAGE_VOICE_COMMUNICATION`
/// (`handleInterruptions: false` — `VoiceCallService.kt` owns focus & routing).
///
/// Prefetches up to 2 chunks ahead from `POST /tts` (`edge-tts`). If Edge fails
/// or times out (`6 s` first chunk, `10 s` subsequent), falls back seamlessly
/// to `flutter_tts.synthesizeToFile` played through the exact same `AudioPlayer`
/// so Bluetooth SCO audio routing never changes mid-call.
class PingPongCallAudioOut implements CallAudioOut {
  PingPongCallAudioOut({
    required this.fetchTts,
    required this.cacheDir,
    required this.earcons,
    this.earconsEnabled = _alwaysTrue,
  });

  static bool _alwaysTrue() => true;

  /// Calls `POST /tts` on `cc-dash`. Null if disconnected / unpaired.
  final Future<Uint8List> Function(String text, String voice, String rate)? Function() fetchTts;
  final Future<String> Function() cacheDir;
  final CallEarconStore earcons;
  final bool Function() earconsEnabled;

  AudioPlayer? _a;
  AudioPlayer? _b;
  AudioPlayer? _earconPlayer;
  FlutterTts? _localTts;
  bool _localTtsReady = false;
  int _gen = 0;
  int _seq = 0;

  static const AndroidAudioAttributes _callAudioAttributes = AndroidAudioAttributes(
    contentType: AndroidAudioContentType.speech,
    usage: AndroidAudioUsage.voiceCommunication,
  );

  static const AudioSessionConfiguration _callSession = AudioSessionConfiguration(
    androidAudioAttributes: _callAudioAttributes,
    androidAudioFocusGainType: AndroidAudioFocusGainType.gain,
    androidWillPauseWhenDucked: false,
  );

  Future<void> _ensurePlayers() async {
    try {
      await (await AudioSession.instance).configure(_callSession);
    } catch (_) {}
    final bool createdA = _a == null;
    final bool createdB = _b == null;
    final bool createdE = _earconPlayer == null;
    _a ??= AudioPlayer(handleInterruptions: false, androidApplyAudioAttributes: true);
    _b ??= AudioPlayer(handleInterruptions: false, androidApplyAudioAttributes: true);
    _earconPlayer ??= AudioPlayer(handleInterruptions: false, androidApplyAudioAttributes: true);
    if (createdA) await _a!.setAndroidAudioAttributes(_callAudioAttributes);
    if (createdB) await _b!.setAndroidAudioAttributes(_callAudioAttributes);
    if (createdE) await _earconPlayer!.setAndroidAudioAttributes(_callAudioAttributes);
  }

  Future<String?> _synthesizeLocal(String text, String dir, int seq) async {
    try {
      final FlutterTts tts = _localTts ??= FlutterTts();
      if (!_localTtsReady) {
        _localTtsReady = true;
        await tts.setLanguage('es-MX');
        await tts.setSpeechRate(0.52);
        await tts.awaitSynthCompletion(true);
      }
      final String path = '$dir/call-local-$seq.wav';
      final dynamic res = await tts.synthesizeToFile(text, path);
      final File f = File(path);
      if ((res == 1 || res == true) && await f.exists() && await f.length() > 44) {
        return path;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<String?> _fetchChunkFile({
    required String text,
    required String voice,
    required String rate,
    required bool useEdge,
    required Duration timeout,
    required String dir,
    required int seq,
  }) async {
    if (useEdge && voice.isNotEmpty) {
      final Future<Uint8List> Function(String, String, String)? fn = fetchTts();
      if (fn != null) {
        try {
          final Uint8List audioBytes = await fn(text, voice, rate).timeout(timeout);
          if (audioBytes.isNotEmpty) {
            final bool isWav = audioBytes.length >= 4 &&
                audioBytes[0] == 0x52 &&
                audioBytes[1] == 0x49 &&
                audioBytes[2] == 0x46 &&
                audioBytes[3] == 0x46;
            final String path = '$dir/call-tts-$seq.${isWav ? 'wav' : 'mp3'}';
            await File(path).writeAsBytes(audioBytes, flush: true);
            return path;
          }
        } catch (_) {
          // Fall through to local synthesis.
        }
      }
    }
    return _synthesizeLocal(text, dir, seq);
  }

  @override
  Future<bool> speakChunks(
    List<String> chunks, {
    required String voice,
    required String rate,
    void Function(int chunkIndex)? onChunkStart,
  }) async {
    if (chunks.isEmpty) return true;
    await _ensurePlayers();
    final int myGen = ++_gen;
    final String dir = await cacheDir();
    await Directory(dir).create(recursive: true);

    bool edgeAlive = voice.isNotEmpty && fetchTts() != null;
    final Map<int, Future<String?>> prefetched = <int, Future<String?>>{};
    final List<String> tempFiles = <String>[];

    Future<String?> schedule(int i) {
      if (i >= chunks.length) return Future<String?>.value(null);
      return prefetched.putIfAbsent(i, () async {
        final int seq = ++_seq;
        final Duration timeout = i == 0 ? const Duration(seconds: 6) : const Duration(seconds: 10);
        final bool tryEdge = edgeAlive;
        final String? path = await _fetchChunkFile(
          text: chunks[i],
          voice: voice,
          rate: rate,
          useEdge: tryEdge,
          timeout: timeout,
          dir: dir,
          seq: seq,
        );
        if (tryEdge && (path == null || path.endsWith('.wav'))) {
          // Edge failed on this reply: stay on local voice for the rest of this reply.
          edgeAlive = false;
        }
        if (path != null) tempFiles.add(path);
        return path;
      });
    }

    try {
      // Kick off 2-ahead prefetch right away.
      unawaited(schedule(0));
      if (chunks.length > 1) unawaited(schedule(1));

      bool preloadedNext = false;
      for (int i = 0; i < chunks.length; i++) {
        if (_gen != myGen) return false;
        if (i + 2 < chunks.length) unawaited(schedule(i + 2));

        final String? path = await schedule(i);
        if (_gen != myGen) return false;
        if (path == null) continue;

        final AudioPlayer cur = (i % 2 == 0) ? _a! : _b!;
        final AudioPlayer next = (i % 2 == 0) ? _b! : _a!;

        if (!preloadedNext) {
          await cur.setFilePath(path);
        }
        preloadedNext = false;
        if (_gen != myGen) return false;

        // Preload chunk i+1 on the opposite player while chunk i plays.
        Future<void>? preloadTask;
        if (i + 1 < chunks.length) {
          preloadTask = schedule(i + 1).then((String? nextPath) async {
            if (_gen != myGen || nextPath == null) return;
            try {
              await next.setFilePath(nextPath);
              if (_gen == myGen) preloadedNext = true;
            } catch (_) {}
          });
        }

        onChunkStart?.call(i);
        await cur.play();
        await cur.pause();
        if (preloadTask != null) await preloadTask;
        if (_gen != myGen) return false;
      }
      return _gen == myGen;
    } catch (_) {
      return false;
    } finally {
      for (final String p in tempFiles) {
        try {
          final File f = File(p);
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
    }
  }

  @override
  Future<void> playEarcon(CallEarcon cue) async {
    if (!earconsEnabled()) return;
    try {
      await _ensurePlayers();
      final String path = await earcons.fileFor(cue);
      await _earconPlayer!.stop();
      await _earconPlayer!.setFilePath(path);
      await _earconPlayer!.play();
      await _earconPlayer!.pause();
    } catch (_) {}
  }

  @override
  Future<void> interrupt() async {
    _gen++;
    try {
      await _a?.stop();
    } catch (_) {}
    try {
      await _b?.stop();
    } catch (_) {}
  }

  @override
  Future<void> dispose() async {
    _gen++;
    try {
      await _a?.dispose();
    } catch (_) {}
    try {
      await _b?.dispose();
    } catch (_) {}
    try {
      await _earconPlayer?.dispose();
    } catch (_) {}
    _a = null;
    _b = null;
    _earconPlayer = null;
  }
}
