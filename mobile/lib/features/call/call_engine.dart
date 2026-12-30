import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../../core/models/ask_prompt.dart';
import '../voice/edge_voice.dart';
import '../voice/reply_feed.dart';
import '../voice/speech_owner.dart';
import '../voice/text_prep.dart';
import 'call_commands.dart';
import 'call_earcons.dart';
import 'chunked_tts.dart';
import 'pcm_chunker.dart';
import 'speakable.dart';

enum CallState {
  idle,
  connecting,
  listening,
  committing,
  speaking,
  askPending,
  held,
  ended,
}

class SttReply {
  const SttReply({required this.text, this.durMs = 0, this.rejected, this.engine});
  final String text;
  final int durMs;
  final String? rejected;
  final String? engine;
}

enum SendOutcome {
  delivered,
  paneNotAgent,
  paneGone,
  askOpen,
  transientError,
}

class CallPlatformEvent {
  const CallPlatformEvent({required this.type, this.reason, this.route, this.action});
  final String type; // route_ready, route_changed, held, resumed, action
  final String? reason;
  final String? route;
  final String? action; // send, interrupt, hangup
}

abstract class CallPlatformPort {
  Future<bool> requestBluetooth();
  Future<bool> startService({required String title, required String subtitle});
  Future<void> stopService();
  Future<void> updateNotice({required String title, required String subtitle});
  Future<String> setSpeaker(bool speaker);
  Stream<CallPlatformEvent> get events;
}

abstract class CallMicPort {
  Future<bool> hasPermission();
  Future<Stream<Uint8List>> startPcmStream();
  Future<void> stopPcmStream();
}

abstract class CallServerPort {
  Future<SttReply> transcribeWav(Uint8List wavBytes, {String language = 'es'});

  Future<SendOutcome> sendMessage({
    required String clientMessageId,
    required String session,
    String? pane,
    required String text,
  });

  Future<AskPrompt?> fetchOpenAsk({required String session, String? pane});

  Future<String?> fetchLatestAssistantReply({
    required String session,
    String? pane,
    bool allowWorking = false,
  });

  /// Current server head sequence of `GET /replies` so a freshly opened call
  /// skips historical backlog events from before the call began.
  Future<int?> fetchReplyHeadSeq();

  Future<bool> answerAsk({
    required String session,
    String? pane,
    required AskPrompt prompt,
    required bool approve,
    int? optionNumber,
  });

  Stream<ReplyEvent> get replyEvents;
  void acquireFeed();
  void releaseFeed();
}

/// Core per-session phone-call voice engine (Modo Auto v2).
///
/// Pure Dart with injected ports + clock so every state transition, thinking
/// pause, echo gate, undo window, `repeat` replay, and failure mode can be
/// exhaustively unit-tested without Android hardware.
class CallEngine extends ChangeNotifier {
  CallEngine({
    required this.session,
    required this.sessionTitle,
    this.pane,
    required this.platform,
    required this.mic,
    required this.server,
    required this.audio,
    required this.voice,
    required this.speed,
    String Function()? language,
    DateTime Function()? now,
    this.micWatchdogTimeout,
  })  : _language = language ?? _defaultLanguage,
        _now = now ?? DateTime.now;

  static String _defaultLanguage() => 'es';

  final String session;
  final String sessionTitle;
  final String? pane;
  final CallPlatformPort platform;
  final CallMicPort mic;
  final CallServerPort server;
  final CallAudioOut audio;
  final String Function() voice;
  final double Function() speed;
  final String Function() _language;
  final DateTime Function() _now;

  /// Optional watchdog duration for live hardware mics: if zero PCM bytes
  /// arrive for this long while listening & ungated, [CallEngine] restarts the
  /// mic stream automatically (up to 2 times) instead of hanging deaf forever.
  final Duration? micWatchdogTimeout;

  CallState _state = CallState.idle;
  String _route = 'none';
  bool _speakerPreferred = true;
  double _micLevel = 0.0;
  String _statusDetail = 'Conectando audio…';
  String? _errorBanner;
  String? _telemetry;
  int _pcmPackets = 0;
  DateTime? _startedAt;

  /// Accumulated spoken draft chunks waiting for explicit "enviar".
  final List<String> _draftChunks = <String>[];
  String? _lastReplyRaw;
  String? _lastSpokenPreview;
  AskPrompt? _activeAsk;
  bool _askPromptSpoken = false;
  bool _aiWorking = false;
  int? _minReplySeq;

  // Sequence-ordered STT resolution & free undo window.
  int _nextChunkSeq = 0;
  int _nextApplySeq = 0;
  int _speechStartCount = 0;
  final Map<int, _ResolvedChunk> _resolvedStt = <int, _ResolvedChunk>{};
  int _inFlightStt = 0;
  bool _pendingSendOnDrain = false;
  bool _committingInFlight = false;
  int _speakGen = 0;
  bool _disposed = false;
  DateTime? _lastLevelNotifyAt;
  DateTime? _lastPcmAt;
  int _micRecoveryAttempts = 0;
  bool _micRecovering = false;

  // Idempotent commit state.
  String? _pendingClientMsgId;
  String? _pendingCommitText;
  Timer? _retryCommitTimer;
  Timer? _btLostTimer;
  Timer? _thinkingPulseTimer;
  Timer? _routeFallbackTimer;
  Timer? _fallbackPollTimer;
  Timer? _micWatchdogTimer;

  // Queue of pending finished AI replies while user is speaking.
  String? _queuedReplyRaw;
  final Set<String> _spokenDigests = <String>{};

  PcmChunker? _chunker;
  StreamSubscription<Uint8List>? _micSub;
  StreamSubscription<CallPlatformEvent>? _platformSub;
  StreamSubscription<ReplyEvent>? _replySub;

  String get _ownerKey => 'call:$session:${pane ?? ''}';

  CallState get state => _state;
  String get route => _route;
  bool get speakerPreferred => _speakerPreferred;
  double get micLevel => _micLevel;
  String get statusDetail => _statusDetail;
  String? get errorBanner => _errorBanner;
  String? get telemetry => _telemetry;
  bool get micAlive => _pcmPackets > 0;
  DateTime? get startedAt => _startedAt;
  String get draftText => _draftChunks.join(' ').trim();
  bool get hasDraft => draftText.isNotEmpty;
  bool get hasLastReply => (_lastReplyRaw ?? '').trim().isNotEmpty;
  String? get lastSpokenPreview => _lastSpokenPreview;
  AskPrompt? get activeAsk => _activeAsk;
  bool get aiWorking => _aiWorking;
  bool get sttBusy => _inFlightStt > 0;

  Future<bool> start() async {
    if (_state != CallState.idle) return false;
    final bool hasMic = await mic.hasPermission();
    if (!hasMic) {
      _errorBanner = 'Necesito permiso de micrófono para iniciar la llamada.';
      _setState(CallState.ended, detail: 'Sin permiso de micrófono');
      return false;
    }
    await platform.requestBluetooth();

    _startedAt = _now();
    _errorBanner = null;
    SpeechOwner.instance.acquire(_ownerKey);
    _setState(CallState.connecting, detail: 'Conectando audio…');

    // Baseline the latest visible reply and current `/replies` head sequence
    // BEFORE attaching the feed so opening Auto stays silent and never replays
    // stale historical messages from `reply_feed.json` (only narrates on
    // explicit "repetir" or genuinely new replies that finish after start).
    await Future.wait(<Future<void>>[
      _seedInitialReply(),
      _syncReplyHeadSeq(),
    ]).timeout(const Duration(milliseconds: 2500), onTimeout: () => <void>[]);
    if (_state == CallState.ended) return false;

    _platformSub = platform.events.listen(_onPlatformEvent);
    _replySub = server.replyEvents.listen(_onReplyEvent);
    server.acquireFeed();

    final bool started = await platform.startService(
      title: 'ComandOS · $sessionTitle',
      subtitle: 'Conectando audio…',
    );
    if (!started) {
      await _cleanup(endedDetail: 'Android bloqueó el servicio de llamada');
      return false;
    }

    // Safety timer in case platform route_ready never arrives (e.g. non-Android/tests).
    _routeFallbackTimer?.cancel();
    _routeFallbackTimer = Timer(const Duration(seconds: 5), () {
      if (_state == CallState.connecting) {
        _enterListening('speaker');
      }
    });
    return true;
  }

  Future<void> _seedInitialReply() async {
    try {
      final String? latest = await server.fetchLatestAssistantReply(
        session: session,
        pane: pane,
        allowWorking: true,
      );
      if (latest != null && latest.trim().isNotEmpty && _state != CallState.ended) {
        _lastReplyRaw ??= latest;
        final String dig = _digest(latest);
        _spokenDigests.add(dig);
        SpeechOwner.instance.markSpokenDigest(dig);
      }
    } catch (_) {}
  }

  Future<void> _syncReplyHeadSeq() async {
    try {
      final int? head = await server.fetchReplyHeadSeq();
      if (head != null && head > 0 && _state != CallState.ended) {
        _minReplySeq = head;
      }
    } catch (_) {}
  }

  Future<void> _enterListening(String route) async {
    if (_state == CallState.ended) return;
    _routeFallbackTimer?.cancel();
    _route = route;
    if (_micSub == null) {
      final PcmChunker chunker = _chunker = PcmChunker(
        onChunk: _onAudioChunk,
        onSpeechStart: (_) {
          _speechStartCount++;
          _pendingSendOnDrain = false;
        },
        onLevel: (double m) {
          final DateTime now = _now();
          final bool zeroTransition = m == 0 && _micLevel != 0;
          final bool due = _lastLevelNotifyAt == null || now.difference(_lastLevelNotifyAt!).inMilliseconds >= 100;
          if (zeroTransition || (due && (m - _micLevel).abs() > 0.03)) {
            _micLevel = m;
            _lastLevelNotifyAt = now;
            _safeNotify();
          }
        },
      );
      if (!await _openMicStream(chunker)) {
        _errorBanner = 'No pude abrir el micrófono.';
        await _cleanup(endedDetail: 'Error de micrófono');
        return;
      }
      _startMicWatchdog();
    } else {
      _chunker?.openGateAfterTail(tailMs: _echoTailMs);
      _lastPcmAt = _now();
    }

    _setState(CallState.listening, detail: _listeningDetail());
    unawaited(audio.playEarcon(CallEarcon.micReady));

    if (_queuedReplyRaw != null) {
      final String pending = _queuedReplyRaw!;
      _queuedReplyRaw = null;
      unawaited(_speakReply(pending, full: false));
    }
  }

  Future<bool> _openMicStream(PcmChunker chunker) async {
    try {
      await _micSub?.cancel();
      _micSub = null;
      final Stream<Uint8List> pcm = await mic.startPcmStream().timeout(const Duration(seconds: 4));
      _lastPcmAt = _now();
      _micSub = pcm.listen(
        (Uint8List bytes) {
          if (bytes.isNotEmpty) {
            _lastPcmAt = _now();
            _micRecoveryAttempts = 0;
            if (_pcmPackets == 0) {
              _pcmPackets = 1;
              _telemetry ??= 'Micrófono activo';
              _safeNotify();
            } else {
              _pcmPackets++;
            }
          }
          chunker.addPcmBytes(bytes);
        },
        onError: (_) {
          _errorBanner = 'Se interrumpió el micrófono.';
          _safeNotify();
        },
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  void _startMicWatchdog() {
    final Duration? limit = micWatchdogTimeout;
    if (limit == null) return;
    _micWatchdogTimer?.cancel();
    _micWatchdogTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      if (_state == CallState.ended || _micRecovering) return;
      if (_state != CallState.listening && _state != CallState.askPending) return;
      final PcmChunker? chunker = _chunker;
      if (chunker == null || chunker.isGated) {
        _lastPcmAt = _now();
        return;
      }
      final DateTime? last = _lastPcmAt;
      if (last == null) return;
      if (_now().difference(last) < limit) return;
      if (_micRecoveryAttempts >= 2) {
        if (_errorBanner == null) {
          _errorBanner = 'El micrófono dejó de responder. Toca Colgar y vuelve a abrir Modo Auto.';
          _safeNotify();
        }
        return;
      }
      _micRecovering = true;
      _micRecoveryAttempts++;
      _telemetry = 'Reconectando micrófono…';
      _safeNotify();
      unawaited(() async {
        try {
          await mic.stopPcmStream().timeout(const Duration(seconds: 2), onTimeout: () {});
          if (_state == CallState.ended) return;
          await _openMicStream(chunker);
        } finally {
          _micRecovering = false;
        }
      }());
    });
  }

  int get _echoTailMs => _route == 'speaker' ? 200 : 350;

  String _listeningDetail() {
    if (_aiWorking) return 'IA pensando…';
    if (hasDraft) return 'Borrador listo · pausa y di «enviar»';
    return 'Escuchando…';
  }

  void _onPlatformEvent(CallPlatformEvent ev) {
    if (_state == CallState.ended) return;
    switch (ev.type) {
      case 'route_ready':
        if (_state == CallState.connecting) {
          unawaited(_enterListening(ev.route ?? 'speaker'));
        }
      case 'route_changed':
        _route = ev.route ?? _route;
        if (_state == CallState.held && _route == 'bluetooth') {
          _btLostTimer?.cancel();
          unawaited(_enterListening(_route));
        } else {
          _safeNotify();
        }
      case 'held':
        unawaited(_enterHeld(ev.reason ?? 'focus', route: ev.route));
      case 'resumed':
        if (_state == CallState.held) {
          _btLostTimer?.cancel();
          unawaited(_enterListening(ev.route ?? _route));
        }
      case 'mic_fgs_denied':
        _errorBanner = 'Abre ComandOS en el teléfono para activar el micrófono.';
        _safeNotify();
      case 'action':
        switch (ev.action) {
          case 'hangup':
            unawaited(hangUp());
          case 'send':
            unawaited(sendDraftNow());
          case 'interrupt':
            unawaited(interruptOrRepeat());
        }
    }
  }

  Future<void> _enterHeld(String reason, {String? route}) async {
    if (_state == CallState.ended) return;
    _speakGen++;
    if (route != null) _route = route;
    _chunker?.closeGate();
    await audio.interrupt();
    _retryCommitTimer?.cancel();
    final String msg = switch (reason) {
      'phone_call' => 'En espera (llamada telefónica)',
      'bt_lost' => 'Bluetooth desconectado · en espera',
      _ => 'Audio en espera',
    };
    _setState(CallState.held, detail: msg);
    if (reason == 'bt_lost') {
      _btLostTimer?.cancel();
      _btLostTimer = Timer(const Duration(seconds: 60), () {
        if (_state == CallState.held) {
          unawaited(hangUp());
        }
      });
    }
  }

  void _onAudioChunk(AudioChunk chunk) {
    if (_state != CallState.listening && _state != CallState.askPending) return;
    final int seq = _nextChunkSeq++;
    final int speechCountAtCut = _speechStartCount;
    _inFlightStt++;
    // Soft tick at cut confirms pause was registered (so "enviar" will be isolated).
    unawaited(audio.playEarcon(CallEarcon.cut));
    _safeNotify();

    unawaited(_transcribeChunk(seq, chunk, speechCountAtCut));
  }

  Future<void> _transcribeChunk(int seq, AudioChunk chunk, int speechCountAtCut) async {
    final DateTime t0 = _now();
    SttReply res;
    try {
      res = await server
          .transcribeWav(chunk.wavBytes, language: _language())
          .timeout(const Duration(seconds: 20));
    } catch (_) {
      res = const SttReply(text: '', rejected: 'network');
    } finally {
      _inFlightStt = math.max(0, _inFlightStt - 1);
    }

    if (_state == CallState.ended) return;
    final int rttMs = math.max(1, _now().difference(t0).inMilliseconds);
    final String engTag = (res.engine != null && res.engine!.isNotEmpty) ? ' · ${res.engine}' : '';
    if (res.rejected != null) {
      _telemetry = 'STT ${res.rejected} ($rttMs ms)';
    } else if (res.text.trim().isNotEmpty) {
      _telemetry = 'STT $rttMs ms$engTag';
    }
    _resolvedStt[seq] = _ResolvedChunk(
      reply: res,
      chunk: chunk,
      speechCountAtCut: speechCountAtCut,
    );
    _drainOrderedStt();
    _safeNotify();
  }

  void _drainOrderedStt() {
    while (_resolvedStt.containsKey(_nextApplySeq)) {
      final _ResolvedChunk item = _resolvedStt.remove(_nextApplySeq)!;
      _nextApplySeq++;
      _applyResolvedChunk(item);
    }
    if (_pendingSendOnDrain &&
        _inFlightStt == 0 &&
        _resolvedStt.isEmpty &&
        _state == CallState.listening &&
        _activeAsk == null) {
      _pendingSendOnDrain = false;
      if (hasDraft) {
        unawaited(sendDraftNow());
      } else {
        unawaited(audio.playEarcon(CallEarcon.error));
      }
      return;
    }
    _maybeSpeakQueuedReply();
  }

  void _maybeSpeakQueuedReply() {
    if (_queuedReplyRaw == null) return;
    if (_state != CallState.listening || _activeAsk != null) return;
    if (_inFlightStt > 0 || (_chunker?.inSpeech ?? false) || hasDraft) return;
    final String pending = _queuedReplyRaw!;
    _queuedReplyRaw = null;
    unawaited(_speakReply(pending, full: false));
  }

  void _applyResolvedChunk(_ResolvedChunk item) {
    if (_state == CallState.ended || _state == CallState.held) return;

    if (item.reply.rejected != null) {
      unawaited(audio.playEarcon(CallEarcon.error));
      _errorBanner = switch (item.reply.rejected) {
        'network' => 'Sin conexión con tu equipo al transcribir.',
        'timeout' => 'El servidor tardó demasiado en transcribir.',
        'server' => 'Error del servidor de transcripción.',
        _ => null,
      };
      return;
    }

    final String text = item.reply.text.trim();
    if (text.isEmpty) return;
    _errorBanner = null;

    // Free undo window: if the user resumed talking while STT was in flight,
    // any command (like "enviar") is downgraded to ordinary speech content.
    final bool speechResumedBeforeResolve = _speechStartCount > item.speechCountAtCut;

    final CallCommand cmd = classifyUtterance(
      text,
      speechDur: item.chunk.speechDur,
      askPending: _state == CallState.askPending,
      askPromptSpoken: _askPromptSpoken,
      overlappedTts: item.chunk.overlappedTts,
    );

    if (speechResumedBeforeResolve && cmd.kind == CallCommandKind.send) {
      _appendDraft(text);
      return;
    }

    switch (cmd.kind) {
      case CallCommandKind.content:
        if (_state == CallState.listening) {
          _appendDraft(cmd.text);
        }
      case CallCommandKind.send:
        if (_state == CallState.listening && _activeAsk == null) {
          if (_inFlightStt == 0) {
            if (hasDraft) {
              unawaited(sendDraftNow());
            } else {
              unawaited(audio.playEarcon(CallEarcon.error));
            }
          } else {
            // Earlier chunk still transcribing: commit automatically once drained.
            _pendingSendOnDrain = true;
          }
        }
      case CallCommandKind.sendWithSuffixText:
        if (_state == CallState.listening && _activeAsk == null) {
          _appendDraft(cmd.text);
          if (_inFlightStt == 0) {
            unawaited(sendDraftNow());
          } else {
            _pendingSendOnDrain = true;
          }
        }
      case CallCommandKind.popLast:
        popLastDraftChunk();
      case CallCommandKind.clearDraft:
        clearDraft();
      case CallCommandKind.readDraft:
        if (hasDraft) {
          unawaited(_speakPhrase('Tu borrador dice: $draftText'));
        } else {
          unawaited(_speakPhrase('Tu borrador está vacío.'));
        }
      case CallCommandKind.repeat:
        unawaited(repeatLastReply(full: false));
      case CallCommandKind.repeatFull:
        unawaited(repeatLastReply(full: true));
      case CallCommandKind.approve:
        if (_state == CallState.askPending && _activeAsk != null && _askPromptSpoken) {
          unawaited(answerActiveAsk(approve: true));
        }
      case CallCommandKind.reject:
        if (_state == CallState.askPending && _activeAsk != null) {
          unawaited(answerActiveAsk(approve: false));
        }
      case CallCommandKind.chooseOption:
        if (_state == CallState.askPending && _activeAsk != null && _askPromptSpoken) {
          unawaited(answerActiveAsk(approve: true, optionNumber: cmd.optionNumber));
        }
    }
  }

  void _appendDraft(String piece) {
    final String clean = piece.trim();
    if (clean.isEmpty) return;
    _draftChunks.add(clean);
    _statusDetail = _listeningDetail();
    unawaited(platform.updateNotice(title: 'ComandOS · $sessionTitle', subtitle: _statusDetail));
    _safeNotify();
  }

  void forceCutSpeech() {
    _chunker?.forceCutNow();
  }

  void popLastDraftChunk() {
    if (_draftChunks.isEmpty) return;
    _draftChunks.removeLast();
    _statusDetail = _listeningDetail();
    unawaited(audio.playEarcon(CallEarcon.cut));
    _safeNotify();
  }

  void clearDraft() {
    if (_draftChunks.isEmpty) return;
    _draftChunks.clear();
    _pendingSendOnDrain = false;
    _pendingClientMsgId = null;
    _pendingCommitText = null;
    _retryCommitTimer?.cancel();
    _statusDetail = _listeningDetail();
    unawaited(audio.playEarcon(CallEarcon.cut));
    _safeNotify();
    _maybeSpeakQueuedReply();
  }

  /// Deterministic send (triggered by isolated `"enviar"` OR the big Send button).
  Future<void> sendDraftNow() async {
    if (_committingInFlight) return;
    if (_state != CallState.listening && _state != CallState.committing) return;
    if (_activeAsk != null) {
      unawaited(audio.playEarcon(CallEarcon.error));
      return;
    }
    final String text = _pendingCommitText ?? draftText;
    if (text.isEmpty) return;

    // Mint clientMessageId ONCE per draft so retries never duplicate delivery.
    _committingInFlight = true;
    _pendingSendOnDrain = false;
    _pendingCommitText ??= text;
    _pendingClientMsgId ??= 'call_${_now().millisecondsSinceEpoch}_${math.Random().nextInt(99999)}';

    _setState(CallState.committing, detail: 'Enviando…');
    SendOutcome out;
    try {
      out = await server.sendMessage(
        clientMessageId: _pendingClientMsgId!,
        session: session,
        pane: pane,
        text: text,
      );
    } finally {
      _committingInFlight = false;
    }
    if (_state == CallState.ended) return;

    switch (out) {
      case SendOutcome.delivered:
        _draftChunks.clear();
        _pendingClientMsgId = null;
        _pendingCommitText = null;
        _retryCommitTimer?.cancel();
        _aiWorking = true;
        _errorBanner = null;
        _startThinkingPulse();
        _setState(CallState.listening, detail: 'IA pensando…');
        unawaited(audio.playEarcon(CallEarcon.sent));
      case SendOutcome.paneNotAgent:
      case SendOutcome.paneGone:
        _pendingClientMsgId = null;
        _pendingCommitText = null;
        await _speakPhrase('El agente en esta sesión terminó. Colgando llamada.');
        await hangUp();
      case SendOutcome.askOpen:
        _pendingClientMsgId = null;
        _pendingCommitText = null;
        _setState(CallState.listening, detail: 'Permiso pendiente en la sesión');
        unawaited(_checkOpenAsk());
      case SendOutcome.transientError:
        _errorBanner = 'Sin conexión al enviar. Reintentando…';
        _setState(CallState.listening, detail: 'Sin conexión · borrador guardado');
        unawaited(audio.playEarcon(CallEarcon.error));
        _retryCommitTimer?.cancel();
        _retryCommitTimer = Timer(const Duration(seconds: 4), () {
          if (_pendingCommitText != null && _state == CallState.listening) {
            unawaited(sendDraftNow());
          }
        });
    }
  }

  void _startThinkingPulse() {
    _thinkingPulseTimer?.cancel();
    _thinkingPulseTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (_aiWorking && _state == CallState.listening && !(_chunker?.inSpeech ?? false)) {
        unawaited(audio.playEarcon(CallEarcon.thinking));
      }
    });
    // Fallback transcript check in case a provider omits a `done` hook event.
    _fallbackPollTimer?.cancel();
    _fallbackPollTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (!_aiWorking || _state == CallState.ended) {
        _fallbackPollTimer?.cancel();
        return;
      }
      unawaited(_pollFallbackReply());
    });
  }

  Future<void> _pollFallbackReply() async {
    try {
      final String? latest = await server.fetchLatestAssistantReply(session: session, pane: pane);
      if (latest == null || latest.trim().isEmpty || _state == CallState.ended) return;
      final String dig = _digest(latest);
      if (_spokenDigests.contains(dig)) return;
      _onNewCompletedReply(latest);
    } catch (_) {}
  }

  void _onReplyEvent(ReplyEvent e) {
    if (_state == CallState.ended) return;
    if (!e.isFor(session, pane)) return;
    // Ignore historical backlog events emitted when ReplyFeed catches up from
    // an older persisted cursor (`reply_feed.json`).
    if (_minReplySeq != null && e.seq > 0 && e.seq <= _minReplySeq!) return;
    final DateTime? started = _startedAt;
    if (e.kind == ReplyKind.done &&
        e.atMs > 0 &&
        started != null &&
        e.atMs < started.millisecondsSinceEpoch - 5000) {
      return;
    }
    switch (e.kind) {
      case ReplyKind.done:
        if (e.text.trim().isNotEmpty) {
          _onNewCompletedReply(e.text);
        } else {
          unawaited(_pollFallbackReply());
        }
      case ReplyKind.ask:
        unawaited(_checkOpenAsk());
      case ReplyKind.askCleared:
        if (_state == CallState.askPending) {
          _activeAsk = null;
          _askPromptSpoken = false;
          _setState(CallState.listening, detail: _listeningDetail());
        }
    }
  }

  void _onNewCompletedReply(String rawReply) {
    final String dig = _digest(rawReply);
    if (!_spokenDigests.add(dig)) return;
    SpeechOwner.instance.markSpokenDigest(dig);

    _aiWorking = false;
    _thinkingPulseTimer?.cancel();
    _fallbackPollTimer?.cancel();
    _lastReplyRaw = rawReply;

    if (_state == CallState.held || _state == CallState.connecting) {
      _queuedReplyRaw = rawReply;
      _safeNotify();
      return;
    }
    if (_chunker?.inSpeech ?? false) {
      // Wait for user to finish speaking before reading the AI's reply.
      _queuedReplyRaw = rawReply;
      _safeNotify();
      return;
    }
    unawaited(_speakReply(rawReply, full: false));
  }

  Future<void> _checkOpenAsk() async {
    if (_state == CallState.ended) return;
    final AskPrompt? ask = await server.fetchOpenAsk(session: session, pane: pane);
    if (ask == null || _state == CallState.ended) return;
    _activeAsk = ask;
    _askPromptSpoken = false;
    _aiWorking = false;
    _thinkingPulseTimer?.cancel();
    _setState(CallState.askPending, detail: 'Permiso pendiente · di aprobar o rechazar');

    final String summary = speakableText(ask.question.isNotEmpty ? ask.question : ask.detail.join(' '));
    final String announce = summary.isEmpty
        ? 'La sesión pide permiso. Di aprobar o rechazar.'
        : 'Permiso: $summary. Di aprobar o rechazar.';
    await _speakPhrase(announce, returnToState: CallState.askPending);
    if (_state == CallState.askPending && _activeAsk?.sig == ask.sig) {
      _askPromptSpoken = true;
      _safeNotify();
    }
  }

  Future<void> answerActiveAsk({required bool approve, int? optionNumber}) async {
    final AskPrompt? ask = _activeAsk;
    if (ask == null || _state != CallState.askPending) return;
    final bool ok = await server.answerAsk(
      session: session,
      pane: pane,
      prompt: ask,
      approve: approve,
      optionNumber: optionNumber,
    );
    if (!ok) {
      unawaited(audio.playEarcon(CallEarcon.error));
      return;
    }
    _activeAsk = null;
    _askPromptSpoken = false;
    _aiWorking = approve;
    if (approve) _startThinkingPulse();
    _setState(CallState.listening, detail: approve ? 'Permiso aprobado' : 'Permiso rechazado');
    unawaited(audio.playEarcon(CallEarcon.sent));
  }

  /// Re-reads the last AI message (`repeat` / `repetir` / `repetir completo`).
  Future<void> repeatLastReply({bool full = false}) async {
    if (_state == CallState.ended || _state == CallState.held) return;
    if (_state == CallState.askPending && _activeAsk != null) {
      final String summary =
          speakableText(_activeAsk!.question.isNotEmpty ? _activeAsk!.question : _activeAsk!.detail.join(' '));
      await _speakPhrase('Permiso: $summary. Di aprobar o rechazar.', returnToState: CallState.askPending);
      _askPromptSpoken = true;
      _safeNotify();
      return;
    }
    // Always prefer the latest visible assistant message from the transcript
    // when the user explicitly asks to repeat, falling back to cached reply.
    String? raw = _lastReplyRaw;
    try {
      final String? latest = await server
          .fetchLatestAssistantReply(session: session, pane: pane, allowWorking: true)
          .timeout(const Duration(seconds: 3));
      if (latest != null && latest.trim().isNotEmpty) {
        raw = latest;
        _lastReplyRaw = latest;
      }
    } catch (_) {}
    if (_state == CallState.ended || _state == CallState.held) return;
    if (raw == null || raw.trim().isEmpty) {
      await _speakPhrase('Todavía no hay una respuesta para repetir.');
      return;
    }
    await _speakReply(raw, full: full);
  }

  /// Tactile button / headset hook: interrupts TTS if speaking, else repeats last reply.
  Future<void> interruptOrRepeat() async {
    if (_state == CallState.speaking) {
      await interruptSpeech();
    } else {
      await repeatLastReply(full: false);
    }
  }

  Future<void> interruptSpeech() async {
    if (_state != CallState.speaking) return;
    _speakGen++;
    await audio.interrupt();
    _chunker?.openGateAfterTail(tailMs: _echoTailMs);
    _lastPcmAt = _now();
    _setState(_activeAsk != null ? CallState.askPending : CallState.listening, detail: _listeningDetail());
    unawaited(audio.playEarcon(CallEarcon.micReady));
  }

  Future<void> _speakReply(String rawMarkdown, {required bool full}) async {
    final SpeakableReply prep = buildSpeakableReply(rawMarkdown, full: full);
    if (prep.isEmpty) return;
    _lastSpokenPreview = prep.fullText;
    await _speakChunksInternal(prep.chunks, returnToState: _activeAsk != null ? CallState.askPending : CallState.listening);
  }

  Future<void> _speakPhrase(String phrase, {CallState returnToState = CallState.listening}) async {
    final SpeakableReply prep = buildSpeakableReply(phrase, full: true);
    if (prep.isEmpty) return;
    await _speakChunksInternal(prep.chunks, returnToState: returnToState);
  }

  Future<void> _speakChunksInternal(List<String> chunks, {required CallState returnToState}) async {
    if (_state == CallState.ended || _state == CallState.held) return;
    final int mySpeakGen = ++_speakGen;
    if (_state == CallState.speaking) {
      await audio.interrupt();
      if (_state == CallState.ended || _state == CallState.held || mySpeakGen != _speakGen) return;
    }
    _chunker?.closeGate();
    _setState(CallState.speaking, detail: 'Hablando…');
    bool completed = false;
    try {
      completed = await audio.speakChunks(
        chunks,
        voice: voice(),
        rate: edgeRate(speed()),
      );
    } catch (_) {
      completed = false;
    } finally {
      if (mySpeakGen == _speakGen && _state != CallState.ended && _state != CallState.held) {
        _chunker?.openGateAfterTail(tailMs: _echoTailMs);
        _lastPcmAt = _now();
        _setState(
          returnToState,
          detail: returnToState == CallState.askPending ? 'Di aprobar o rechazar' : _listeningDetail(),
        );
      }
    }
    if (mySpeakGen != _speakGen || _state == CallState.ended || _state == CallState.held) return;
    if (completed) {
      unawaited(audio.playEarcon(CallEarcon.micReady));
    }
    if (_queuedReplyRaw != null && returnToState == CallState.listening) {
      final String next = _queuedReplyRaw!;
      _queuedReplyRaw = null;
      unawaited(_speakReply(next, full: false));
    }
  }

  Future<void> toggleSpeaker() async {
    _speakerPreferred = !_speakerPreferred;
    final String nextRoute = await platform.setSpeaker(_speakerPreferred);
    if (nextRoute.isNotEmpty && nextRoute != 'none') _route = nextRoute;
    _safeNotify();
  }

  Future<void> hangUp() => _cleanup(endedDetail: 'Llamada finalizada');

  Future<void> _cleanup({required String endedDetail}) async {
    if (_state == CallState.ended) return;
    _state = CallState.ended;
    _statusDetail = endedDetail;
    _speakGen++;
    _pendingSendOnDrain = false;
    _retryCommitTimer?.cancel();
    _btLostTimer?.cancel();
    _thinkingPulseTimer?.cancel();
    _routeFallbackTimer?.cancel();
    _fallbackPollTimer?.cancel();
    _micWatchdogTimer?.cancel();
    _chunker?.closeGate();
    try {
      await _micSub?.cancel().timeout(const Duration(seconds: 2));
    } catch (_) {}
    _micSub = null;
    try {
      await mic.stopPcmStream().timeout(const Duration(seconds: 2));
    } catch (_) {}
    try {
      await audio.interrupt().timeout(const Duration(seconds: 2));
    } catch (_) {}
    try {
      await audio.dispose().timeout(const Duration(seconds: 2));
    } catch (_) {}
    try {
      await _platformSub?.cancel().timeout(const Duration(seconds: 2));
    } catch (_) {}
    _platformSub = null;
    try {
      await _replySub?.cancel().timeout(const Duration(seconds: 2));
    } catch (_) {}
    _replySub = null;
    server.releaseFeed();
    try {
      await platform.stopService().timeout(const Duration(seconds: 2));
    } catch (_) {}
    SpeechOwner.instance.release(_ownerKey);
    _safeNotify();
  }

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  void _setState(CallState next, {required String detail}) {
    _state = next;
    _statusDetail = detail;
    if (next != CallState.ended && next != CallState.idle) {
      unawaited(platform.updateNotice(title: 'ComandOS · $sessionTitle', subtitle: detail));
    }
    _safeNotify();
  }

  static String _digest(String text) =>
      fnv64(prepareForSpeech(text).replaceAll(RegExp(r'\s+'), ' ').trim().toLowerCase());

  @override
  void dispose() {
    _disposed = true;
    unawaited(_cleanup(endedDetail: 'Llamada finalizada'));
    super.dispose();
  }
}

class _ResolvedChunk {
  const _ResolvedChunk({
    required this.reply,
    required this.chunk,
    required this.speechCountAtCut,
  });

  final SttReply reply;
  final AudioChunk chunk;
  final int speechCountAtCut;
}
