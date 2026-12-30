import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:audio_session/audio_session.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:just_audio/just_audio.dart';

import '../voice/audio_out.dart';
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

/// Two-`AudioPlayer` ping-pong chunked TTS player on `USAGE_VOICE_COMMUNICATION`.
///
/// Key invariants for Android car HFP / Core-Telecom calls:
/// - **Never** reconfigures the global `AudioSession` (which would poison
///   `USAGE_MEDIA` players used by «Leer» and fight `VoiceCallService` for
///   audio focus).
/// - All players disable `handleInterruptions`, `androidApplyAudioAttributes`,
///   and `handleAudioSessionActivation`, applying `USAGE_VOICE_COMMUNICATION`
///   directly per-player (`VoiceCallService` owns Telecom / AudioFocus).
/// - Prefetches up to 2 chunks ahead from `POST /tts` (Kokoro GPU WAV or Edge
///   MP3). Tracks `fromServer` explicitly so fast Kokoro `.wav` responses never
///   falsely trip offline fallback.
/// - Offline `flutter_tts.synthesizeToFile(..., true)` fallback uses full paths
///   (required on Android 11+), serialized synthesis, completion/error handlers
///   (never `awaitSynthCompletion(true)` which hangs on errors), and an 8 s
///   timeout.
/// - Every `play()` runs through [playAudioToEnd] with a bounded watchdog so
///   `just_audio` can never freeze [CallEngine] in `CallState.speaking`.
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
  Completer<bool>? _localSynthDone;
  Future<void> _localSynthQueue = Future<void>.value();
  bool _earconBusy = false;
  int _gen = 0;
  int _seq = 0;

  static const AndroidAudioAttributes callAudioAttributes = AndroidAudioAttributes(
    contentType: AndroidAudioContentType.speech,
    usage: AndroidAudioUsage.voiceCommunication,
  );

  Future<void> _ensurePlayers() async {
    final bool createdA = _a == null;
    final bool createdB = _b == null;
    final bool createdE = _earconPlayer == null;
    _a ??= AudioPlayer(
      handleInterruptions: false,
      androidApplyAudioAttributes: false,
      handleAudioSessionActivation: false,
    );
    _b ??= AudioPlayer(
      handleInterruptions: false,
      androidApplyAudioAttributes: false,
      handleAudioSessionActivation: false,
    );
    _earconPlayer ??= AudioPlayer(
      handleInterruptions: false,
      androidApplyAudioAttributes: false,
      handleAudioSessionActivation: false,
    );
    if (createdA) await _a!.setAndroidAudioAttributes(callAudioAttributes);
    if (createdB) await _b!.setAndroidAudioAttributes(callAudioAttributes);
    if (createdE) await _earconPlayer!.setAndroidAudioAttributes(callAudioAttributes);
  }

  void _finishLocalSynth(bool ok) {
    final Completer<bool>? c = _localSynthDone;
    _localSynthDone = null;
    if (c != null && !c.isCompleted) c.complete(ok);
  }

  Future<String?> _synthesizeLocal(String text, String dir, int seq) {
    // Serialize local TTS calls: Android's FlutterTtsPlugin holds a single
    // synth slot and rejects concurrent synthesizeToFile calls.
    final Completer<String?> out = Completer<String?>();
    _localSynthQueue = _localSynthQueue.catchError((Object _) {}).then((_) async {
      try {
        final String? path = await _synthesizeLocalLocked(text, dir, seq);
        if (!out.isCompleted) out.complete(path);
      } catch (_) {
        if (!out.isCompleted) out.complete(null);
      }
    });
    return out.future;
  }

  Future<String?> _synthesizeLocalLocked(String text, String dir, int seq) async {
    try {
      final FlutterTts tts = _localTts ??= FlutterTts();
      if (!_localTtsReady) {
        _localTtsReady = true;
        await tts.awaitSynthCompletion(false);
        await tts.setLanguage('es-MX');
        await tts.setSpeechRate(0.52);
        tts.setCompletionHandler(() => _finishLocalSynth(true));
        tts.setCancelHandler(() => _finishLocalSynth(false));
        tts.setErrorHandler((dynamic _) => _finishLocalSynth(false));
      }
      _finishLocalSynth(false);
      final String path = '$dir/call-local-$seq.wav';
      final Completer<bool> done = _localSynthDone = Completer<bool>();
      final dynamic res = await tts.synthesizeToFile(text, path, true);
      if (res != 1 && res != true) {
        _finishLocalSynth(false);
        return null;
      }
      final bool ok = await done.future.timeout(
        const Duration(seconds: 8),
        onTimeout: () {
          _finishLocalSynth(false);
          return false;
        },
      );
      final File f = File(path);
      if (ok && await f.exists() && await f.length() > 44) {
        return path;
      }
      return null;
    } catch (_) {
      _finishLocalSynth(false);
      return null;
    }
  }

  Future<({String path, bool fromServer})?> _fetchChunkFile({
    required String text,
    required String voice,
    required String rate,
    required bool useServer,
    required Duration timeout,
    required String dir,
    required int seq,
  }) async {
    if (useServer && voice.isNotEmpty) {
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
            return (path: path, fromServer: true);
          }
        } catch (_) {
          // Fall through to local synthesis.
        }
      }
    }
    final String? local = await _synthesizeLocal(text, dir, seq);
    if (local == null) return null;
    return (path: local, fromServer: false);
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

    bool serverAlive = voice.isNotEmpty && fetchTts() != null;
    final Map<int, Future<({String path, bool fromServer})?>> prefetched =
        <int, Future<({String path, bool fromServer})?>>{};
    final List<String> tempFiles = <String>[];

    Future<({String path, bool fromServer})?> schedule(int i) {
      if (i >= chunks.length) return Future<({String path, bool fromServer})?>.value(null);
      return prefetched.putIfAbsent(i, () async {
        final int seq = ++_seq;
        final Duration timeout = i == 0 ? const Duration(seconds: 6) : const Duration(seconds: 10);
        final bool tryServer = serverAlive;
        final ({String path, bool fromServer})? res = await _fetchChunkFile(
          text: chunks[i],
          voice: voice,
          rate: rate,
          useServer: tryServer,
          timeout: timeout,
          dir: dir,
          seq: seq,
        );
        if (tryServer && (res == null || !res.fromServer)) {
          // Server TTS failed on this reply: stay on local voice for the rest of this reply.
          // Note: Kokoro GPU returns WAV with fromServer == true and stays on server!
          serverAlive = false;
        }
        if (res != null) tempFiles.add(res.path);
        return res;
      });
    }

    try {
      // Kick off 2-ahead prefetch right away.
      unawaited(schedule(0));
      if (chunks.length > 1) unawaited(schedule(1));

      bool preloadedNext = false;
      Duration? preloadedDur;
      for (int i = 0; i < chunks.length; i++) {
        if (_gen != myGen) return false;
        if (i + 2 < chunks.length) unawaited(schedule(i + 2));

        final ({String path, bool fromServer})? item = await schedule(i);
        if (_gen != myGen) return false;
        if (item == null) continue;

        final AudioPlayer cur = (i % 2 == 0) ? _a! : _b!;
        final AudioPlayer next = (i % 2 == 0) ? _b! : _a!;

        Duration? chunkDur = preloadedNext ? preloadedDur : null;
        if (!preloadedNext) {
          try {
            chunkDur = await cur.setFilePath(item.path).timeout(const Duration(seconds: 5));
          } catch (_) {
            continue;
          }
        }
        preloadedNext = false;
        preloadedDur = null;
        if (_gen != myGen) return false;

        // Preload chunk i+1 on the opposite player while chunk i plays.
        Future<void>? preloadTask;
        if (i + 1 < chunks.length) {
          preloadTask = schedule(i + 1).then((({String path, bool fromServer})? nextItem) async {
            if (_gen != myGen || nextItem == null) return;
            try {
              final Duration? d = await next.setFilePath(nextItem.path).timeout(const Duration(seconds: 5));
              if (_gen == myGen) {
                preloadedNext = true;
                preloadedDur = d;
              }
            } catch (_) {}
          });
        }

        onChunkStart?.call(i);
        await playAudioToEnd(
          cur,
          isCancelled: () => _gen != myGen,
          expectedDuration: chunkDur,
          minTimeout: const Duration(seconds: 12),
        );
        if (preloadTask != null) {
          try {
            await preloadTask.timeout(const Duration(seconds: 4));
          } catch (_) {}
        }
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
    if (!earconsEnabled() || _earconBusy) return;
    _earconBusy = true;
    try {
      await _ensurePlayers();
      final AudioPlayer? player = _earconPlayer;
      if (player == null) return;
      final String path = await earcons.fileFor(cue);
      await player.stop().timeout(const Duration(seconds: 2));
      final Duration? dur = await player.setFilePath(path).timeout(const Duration(seconds: 2));
      await playAudioToEnd(
        player,
        isCancelled: () => _earconPlayer == null,
        expectedDuration: dur ?? const Duration(milliseconds: 500),
        minTimeout: const Duration(seconds: 3),
      );
    } catch (_) {
    } finally {
      _earconBusy = false;
    }
  }

  @override
  Future<void> interrupt() async {
    _gen++;
    _finishLocalSynth(false);
    try {
      await _a?.stop().timeout(const Duration(seconds: 2));
    } catch (_) {}
    try {
      await _b?.stop().timeout(const Duration(seconds: 2));
    } catch (_) {}
  }

  @override
  Future<void> dispose() async {
    _gen++;
    _finishLocalSynth(false);
    final AudioPlayer? a = _a;
    final AudioPlayer? b = _b;
    final AudioPlayer? e = _earconPlayer;
    _a = null;
    _b = null;
    _earconPlayer = null;
    try {
      await a?.dispose().timeout(const Duration(seconds: 2));
    } catch (_) {}
    try {
      await b?.dispose().timeout(const Duration(seconds: 2));
    } catch (_) {}
    try {
      await e?.dispose().timeout(const Duration(seconds: 2));
    } catch (_) {}
  }
}
