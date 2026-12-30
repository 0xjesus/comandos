import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';

import '../../core/api/api_client.dart';
import '../../core/api/api_errors.dart';
import '../../core/connection.dart';
import '../../core/locator.dart';
import '../../core/models/ask_prompt.dart';
import '../../core/models/transcript.dart';
import '../../core/platform/native_channel.dart';
import '../voice/reply_feed.dart';
import '../voice/voice_services.dart';
import '../voice/voice_settings.dart';
import 'call_earcons.dart';
import 'call_engine.dart';
import 'chunked_tts.dart';

class LiveCallPlatformPort implements CallPlatformPort {
  LiveCallPlatformPort([NativeChannel? channel]) : _channel = channel ?? NativeChannel.instance;

  final NativeChannel _channel;

  @override
  Future<bool> requestBluetooth() => _channel.requestBluetooth();

  @override
  Future<bool> startService({required String title, required String subtitle}) =>
      _channel.startVoiceCall(title: title, subtitle: subtitle);

  @override
  Future<void> stopService() => _channel.stopVoiceCall();

  @override
  Future<void> updateNotice({required String title, required String subtitle}) =>
      _channel.updateVoiceCallNotice(title: title, subtitle: subtitle);

  @override
  Future<String> setSpeaker(bool speaker) => _channel.setVoiceCallSpeaker(speaker: speaker);

  @override
  Stream<CallPlatformEvent> get events => _channel.callEvents.map((Map<String, Object?> m) => CallPlatformEvent(
        type: m['type'] is String ? m['type']! as String : '',
        reason: m['reason'] is String ? m['reason'] as String : null,
        route: m['route'] is String ? m['route'] as String : null,
        action: m['action'] is String ? m['action'] as String : null,
      ));
}

/// Continuous PCM16 16 kHz mono mic stream using `record`.
///
/// Explicitly sets `manageBluetooth: false` so `record_android` NEVER invokes
/// deprecated `startBluetoothSco`/`stopBluetoothSco` behind `VoiceCallService`.
class LiveCallMicPort implements CallMicPort {
  AudioRecorder? _recorder;

  static const RecordConfig streamConfig = RecordConfig(
    encoder: AudioEncoder.pcm16bits,
    sampleRate: 16000,
    numChannels: 1,
    noiseSuppress: true,
    autoGain: false,
    // VoiceCallService / Core-Telecom is the sole owner of AudioFocus during a
    // call. Without `AudioInterruptionMode.none`, record_android requests
    // USAGE_MEDIA focus and permanently pauses the mic on the very first earcon
    // or TTS utterance.
    audioInterruption: AudioInterruptionMode.none,
    androidConfig: AndroidRecordConfig(
      manageBluetooth: false,
      audioSource: AndroidAudioSource.voiceCommunication,
    ),
  );

  @override
  Future<bool> hasPermission() async {
    final AudioRecorder r = AudioRecorder();
    try {
      return await r.hasPermission();
    } finally {
      unawaited(r.dispose());
    }
  }

  @override
  Future<Stream<Uint8List>> startPcmStream() async {
    await stopPcmStream();
    final AudioRecorder r = _recorder = AudioRecorder();
    return r.startStream(streamConfig);
  }

  @override
  Future<void> stopPcmStream() async {
    final AudioRecorder? r = _recorder;
    _recorder = null;
    if (r == null) return;
    try {
      await r.stop();
    } catch (_) {}
    try {
      await r.dispose();
    } catch (_) {}
  }
}

class LiveCallServerPort implements CallServerPort {
  LiveCallServerPort({
    required this.api,
    ReplyFeed? feed,
  }) : _feed = feed ?? ReplyFeed.shared;

  final ComandosApi? Function() api;
  final ReplyFeed _feed;

  @override
  Future<SttReply> transcribeWav(Uint8List wavBytes, {String language = 'es'}) async {
    final ComandosApi? a = api();
    if (a == null) return const SttReply(text: '', rejected: 'network');
    final ApiResponse r = await a.request(
      'POST',
      '/stt',
      body: <String, Object?>{
        'audio': base64Encode(wavBytes),
        'format': 'wav',
        'language': language,
      },
      timeout: const Duration(seconds: 22),
    );
    if (!r.ok) return const SttReply(text: '', rejected: 'server');
    final Map<String, Object?>? j = r.json is Map<String, Object?> ? r.json! as Map<String, Object?> : null;
    final String text = j?['text'] is String ? (j!['text']! as String) : '';
    final int durMs = j?['dur_ms'] is num ? (j!['dur_ms']! as num).toInt() : 0;
    final String? rej = j?['rejected'] is String ? j!['rejected'] as String : null;
    final String? engine = j?['engine'] is String ? j!['engine'] as String : null;
    return SttReply(text: text, durMs: durMs, rejected: rej, engine: engine);
  }

  @override
  Future<SendOutcome> sendMessage({
    required String clientMessageId,
    required String session,
    String? pane,
    required String text,
  }) async {
    final ComandosApi? a = api();
    if (a == null) return SendOutcome.transientError;
    try {
      final ApiResponse r = await a.request(
        'POST',
        '/session/message',
        body: <String, Object?>{
          'clientMessageId': clientMessageId,
          'session': session,
          if (pane != null && pane.isNotEmpty) 'pane': pane,
          'text': text,
          'submit': true,
          'requireAgent': true,
        },
        timeout: const Duration(seconds: 12),
      );
      if (r.ok || r.status == 202) return SendOutcome.delivered;
      final Map<String, Object?>? j = r.json is Map<String, Object?> ? r.json! as Map<String, Object?> : null;
      final String? code = j?['code'] is String ? j!['code'] as String : null;
      if (r.status == 409 && code == 'pane_not_agent') return SendOutcome.paneNotAgent;
      if (r.status == 409 && code == 'ask_open') return SendOutcome.askOpen;
      if (r.status == 404 && (code == 'pane_gone' || code == 'session_gone')) return SendOutcome.paneGone;
      return SendOutcome.transientError;
    } on ApiException {
      return SendOutcome.transientError;
    } catch (_) {
      return SendOutcome.transientError;
    }
  }

  @override
  Future<AskPrompt?> fetchOpenAsk({required String session, String? pane}) async {
    final ComandosApi? a = api();
    if (a == null) return null;
    try {
      final TranscriptResponse t = await a.transcript(session: session, pane: pane);
      return t.ask;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<String?> fetchLatestAssistantReply({
    required String session,
    String? pane,
    bool allowWorking = false,
  }) async {
    final ComandosApi? a = api();
    if (a == null) return null;
    try {
      final TranscriptResponse t = await a.transcript(session: session, pane: pane);
      if (t.messages.isEmpty) return null;
      final bool working = (t.age ?? 999) < 90 && t.messages.last.role != ChatRole.assistant;
      if (working && !allowWorking) return null;
      // Return the exact last visible assistant message (never concatenate
      // earlier intermediate progress updates from the same run).
      for (int i = t.messages.length - 1; i >= 0; i--) {
        final ChatMessage m = t.messages[i];
        if (m.role == ChatRole.user) break;
        if (m.role == ChatRole.assistant && !m.isCommandOutput && m.text.trim().isNotEmpty) {
          return m.text.trim();
        }
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<int?> fetchReplyHeadSeq() async {
    final ComandosApi? a = api();
    if (a == null) return null;
    try {
      final ApiResponse r = await a.request(
        'GET',
        '/replies?after=0&wait=0',
        timeout: const Duration(seconds: 2),
      );
      if (!r.ok) return null;
      final Map<String, Object?>? j = r.json is Map<String, Object?> ? r.json! as Map<String, Object?> : null;
      final Object? seq = j?['seq'];
      return seq is num ? seq.toInt() : null;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> answerAsk({
    required String session,
    String? pane,
    required AskPrompt prompt,
    required bool approve,
    int? optionNumber,
  }) async {
    final ComandosApi? a = api();
    if (a == null) return false;
    try {
      AskOption? chosen;
      if (optionNumber != null && optionNumber >= 1 && optionNumber <= prompt.options.length) {
        chosen = prompt.options[optionNumber - 1];
      } else if (approve) {
        chosen = prompt.options.isNotEmpty ? prompt.options.first : null;
      } else {
        chosen = prompt.options.length >= 2 ? prompt.options.last : null;
      }
      if (chosen == null) return false;
      if (prompt.sig.isNotEmpty && chosen.row >= 0) {
        final String? err = await a.answerRow(
          session: session,
          pane: pane,
          sig: prompt.sig,
          row: chosen.row,
        );
        return err == null;
      }
      await a.answerAsk(session: session, pane: pane, option: chosen.key);
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Stream<ReplyEvent> get replyEvents => _feed.events;

  @override
  void acquireFeed() => _feed.acquire();

  @override
  void releaseFeed() => _feed.release();
}

/// Factory wiring a live [CallEngine] for a specific `(session, pane)`.
Future<CallEngine> createLiveCallEngine({
  required String session,
  required String sessionTitle,
  String? pane,
}) async {
  final Connection conn = sl.get<Connection>();
  final VoiceServices voice = VoiceServices.instance;
  await voice.ready();
  final String tmpDir = '${(await getTemporaryDirectory()).path}/comandos-call';
  final CallEarconStore earcons = CallEarconStore(tmpDir);
  final PingPongCallAudioOut audioOut = PingPongCallAudioOut(
    fetchTts: () {
      final ComandosApi? a = conn.api;
      if (a == null) return null;
      return (String text, String v, String rate) => a.speech(text: text, voice: v, rate: rate);
    },
    cacheDir: () async => tmpDir,
    earcons: earcons,
    earconsEnabled: () => voice.settings.value.earcons,
  );
  return CallEngine(
    session: session,
    sessionTitle: sessionTitle,
    pane: pane,
    platform: LiveCallPlatformPort(),
    mic: LiveCallMicPort(),
    server: LiveCallServerPort(api: () => conn.api),
    audio: audioOut,
    voice: () => voice.settings.value.carVoice,
    speed: () => voice.settings.value.speed,
    language: () => voice.settings.value.language == SttLanguage.en ? 'en' : 'es',
    micWatchdogTimeout: const Duration(seconds: 5),
  );
}
