import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../../core/models/ask_prompt.dart';
import '../voice/edge_voice.dart';
import '../voice/reply_feed.dart';
import '../voice/reply_watcher.dart';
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

  // Idempotent commit state.
  String? _pendingClientMsgId;
  String? _pendingCommitText;
  Timer? _retryCommitTimer;
  Timer? _btLostTimer;
  Timer? _thinkingPulseTimer;
  Timer? _routeFallbackTimer;
  Timer? _fallbackPollTimer;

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
        onSpeechStart: (_) => _speechStartCount++,
        onLevel: (double m) {
          if ((m - _micLevel).abs() > 0.03 || (m == 0 && _micLevel != 0)) {
            _micLevel = m;
            notifyListeners();
          }
        },
      );
      try {
        final Stream<Uint8List> pcm = await mic.startPcmStream();
        _micSub = pcm.listen(
          (Uint8List bytes) {
            if (_pcmPackets == 0 && bytes.isNotEmpty) {
              _pcmPackets = 1;
              _telemetry ??= 'Micrófono activo';
              notifyListeners();
            } else {
              _pcmPackets++;
            }
            chunker.addPcmBytes(bytes);
          },
          onError: (_) {
            _errorBanner = 'Se interrumpió el micrófono.';
            notifyListeners();
          },
        );
      } catch (_) {
        _errorBanner = 'No pude abrir el micrófono.';
        await _cleanup(endedDetail: 'Error de micrófono');
        return;
      }
    } else {
      _chunker?.openGateAfterTail(tailMs: _echoTailMs);
    }

    _setState(CallState.listening, detail: _listeningDetail());
    unawaited(audio.playEarcon(CallEarcon.micReady));

    if (_queuedReplyRaw != null) {
      final String pending = _queuedReplyRaw!;
      _queuedReplyRaw = null;
      unawaited(_speakReply(pending, full: false));
    }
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
          notifyListeners();
        }
      case 'held':
        unawaited(_enterHeld(ev.reason ?? 'focus', route: ev.route));
      case 'resumed':
        if (_state == CallState.held) {
          _btLostTimer?.cancel();
          unawaited(_enterListening(ev.route ?? _route));
        }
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
    notifyListeners();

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
    notifyListeners();
  }

  void _drainOrderedStt() {
    while (_resolvedStt.containsKey(_nextApplySeq)) {
      final _ResolvedChunk item = _resolvedStt.remove(_nextApplySeq)!;
      _nextApplySeq++;
      _applyResolvedChunk(item);
    }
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
        if (_state == CallState.listening && hasDraft && _inFlightStt == 0 && _activeAsk == null) {
          unawaited(sendDraftNow());
        } else if (!hasDraft) {
          unawaited(audio.playEarcon(CallEarcon.error));
        }
      case CallCommandKind.sendWithSuffixText:
        if (_state == CallState.listening && _activeAsk == null) {
          _appendDraft(cmd.text);
          if (_inFlightStt == 0) unawaited(sendDraftNow());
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
    notifyListeners();
  }

  void forceCutSpeech() {
    _chunker?.forceCutNow();
  }

  void popLastDraftChunk() {
    if (_draftChunks.isEmpty) return;
    _draftChunks.removeLast();
    _statusDetail = _listeningDetail();
    unawaited(audio.playEarcon(CallEarcon.cut));
    notifyListeners();
  }

  void clearDraft() {
    if (_draftChunks.isEmpty) return;
    _draftChunks.clear();
    _pendingClientMsgId = null;
    _pendingCommitText = null;
    _retryCommitTimer?.cancel();
    _statusDetail = _listeningDetail();
    unawaited(audio.playEarcon(CallEarcon.cut));
    notifyListeners();
  }

  /// Deterministic send (triggered by isolated `"enviar"` OR the big Send button).
  Future<void> sendDraftNow() async {
    if (_state != CallState.listening && _state != CallState.committing) return;
    if (_activeAsk != null) {
      unawaited(audio.playEarcon(CallEarcon.error));
      return;
    }
    final String text = _pendingCommitText ?? draftText;
    if (text.isEmpty) return;

    // Mint clientMessageId ONCE per draft so retries never duplicate delivery.
    _pendingCommitText ??= text;
    _pendingClientMsgId ??= 'call_${_now().millisecondsSinceEpoch}_${math.Random().nextInt(99999)}';

    _setState(CallState.committing, detail: 'Enviando…');
    final SendOutcome out = await server.sendMessage(
      clientMessageId: _pendingClientMsgId!,
      session: session,
      pane: pane,
      text: text,
    );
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
      notifyListeners();
      return;
    }
    if (_chunker?.inSpeech ?? false) {
      // Wait for user to finish speaking before reading the AI's reply.
      _queuedReplyRaw = rawReply;
      notifyListeners();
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
      notifyListeners();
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
      notifyListeners();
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
    await audio.interrupt();
    _chunker?.openGateAfterTail(tailMs: _echoTailMs);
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
    _chunker?.closeGate();
    _setState(CallState.speaking, detail: 'Hablando…');
    final bool completed = await audio.speakChunks(
      chunks,
      voice: voice(),
      rate: edgeRate(speed()),
    );
    if (_state == CallState.ended || _state == CallState.held) return;
    _chunker?.openGateAfterTail(tailMs: _echoTailMs);
    _setState(returnToState, detail: returnToState == CallState.askPending ? 'Di aprobar o rechazar' : _listeningDetail());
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
    notifyListeners();
  }

  Future<void> hangUp() => _cleanup(endedDetail: 'Llamada finalizada');

  Future<void> _cleanup({required String endedDetail}) async {
    if (_state == CallState.ended) return;
    _state = CallState.ended;
    _statusDetail = endedDetail;
    _retryCommitTimer?.cancel();
    _btLostTimer?.cancel();
    _thinkingPulseTimer?.cancel();
    _routeFallbackTimer?.cancel();
    _fallbackPollTimer?.cancel();
    _chunker?.closeGate();
    await _micSub?.cancel();
    _micSub = null;
    await mic.stopPcmStream();
    await audio.interrupt();
    await audio.dispose();
    await _platformSub?.cancel();
    _platformSub = null;
    await _replySub?.cancel();
    _replySub = null;
    server.releaseFeed();
    await platform.stopService();
    SpeechOwner.instance.release(_ownerKey);
    notifyListeners();
  }

  void _setState(CallState next, {required String detail}) {
    _state = next;
    _statusDetail = detail;
    if (next != CallState.ended && next != CallState.idle) {
      unawaited(platform.updateNotice(title: 'ComandOS · $sessionTitle', subtitle: detail));
    }
    notifyListeners();
  }

  static String _digest(String text) =>
      fnv64(prepareForSpeech(text).replaceAll(RegExp(r'\s+'), ' ').trim().toLowerCase());

  @override
  void dispose() {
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
