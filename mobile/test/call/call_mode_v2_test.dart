import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:comandos_mobile/core/models/ask_prompt.dart';
import 'package:comandos_mobile/features/call/call_commands.dart';
import 'package:comandos_mobile/features/call/call_earcons.dart';
import 'package:comandos_mobile/features/call/call_engine.dart';
import 'package:comandos_mobile/features/call/call_screen.dart';
import 'package:comandos_mobile/features/call/chunked_tts.dart';
import 'package:comandos_mobile/features/call/pcm_chunker.dart';
import 'package:comandos_mobile/features/call/speakable.dart';
import 'package:comandos_mobile/features/voice/reply_feed.dart';
import 'package:comandos_mobile/features/voice/speech_owner.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _pcmFrame({required int ms, required double amp, int rate = 16000}) {
  final int n = (rate * ms) ~/ 1000;
  final ByteData b = ByteData(n * 2);
  for (int i = 0; i < n; i++) {
    final double v = amp * math.sin(2 * math.pi * 440 * i / rate);
    b.setInt16(i * 2, (v * 32767).round().clamp(-32768, 32767), Endian.little);
  }
  return b.buffer.asUint8List();
}

class _FakePlatform implements CallPlatformPort {
  final StreamController<CallPlatformEvent> ctrl = StreamController<CallPlatformEvent>.broadcast();
  bool started = false;
  bool stopped = false;

  @override
  Stream<CallPlatformEvent> get events => ctrl.stream;

  @override
  Future<bool> requestBluetooth() async => true;

  @override
  Future<String> setSpeaker(bool speaker) async => speaker ? 'speaker' : 'earpiece';

  @override
  Future<bool> startService({required String title, required String subtitle}) async {
    started = true;
    return true;
  }

  @override
  Future<void> stopService() async {
    stopped = true;
  }

  @override
  Future<void> updateNotice({required String title, required String subtitle}) async {}
}

class _FakeMic implements CallMicPort {
  final StreamController<Uint8List> pcm = StreamController<Uint8List>.broadcast();
  bool streaming = false;

  @override
  Future<bool> hasPermission() async => true;

  @override
  Future<Stream<Uint8List>> startPcmStream() async {
    streaming = true;
    return pcm.stream;
  }

  @override
  Future<void> stopPcmStream() async {
    streaming = false;
  }
}

class _FakeAudio implements CallAudioOut {
  final List<List<String>> spoken = <List<String>>[];
  final List<CallEarcon> earcons = <CallEarcon>[];
  int interrupts = 0;
  Completer<bool>? blockNextSpeak;

  @override
  Future<void> dispose() async {}

  @override
  Future<void> interrupt() async {
    interrupts++;
    if (blockNextSpeak != null && !blockNextSpeak!.isCompleted) {
      blockNextSpeak!.complete(false);
    }
  }

  @override
  Future<void> playEarcon(CallEarcon cue) async {
    earcons.add(cue);
  }

  @override
  Future<bool> speakChunks(
    List<String> chunks, {
    required String voice,
    required String rate,
    void Function(int chunkIndex)? onChunkStart,
  }) async {
    spoken.add(List<String>.of(chunks));
    onChunkStart?.call(0);
    if (blockNextSpeak != null) {
      final Completer<bool> c = blockNextSpeak!;
      blockNextSpeak = null;
      return c.future;
    }
    return true;
  }
}

class _FakeServer implements CallServerPort {
  final StreamController<ReplyEvent> replies = StreamController<ReplyEvent>.broadcast();
  final List<Completer<SttReply>> sttQueue = <Completer<SttReply>>[];
  final List<SttReply> autoStt = <SttReply>[];
  final List<({String id, String text})> sent = <({String id, String text})>[];
  SendOutcome nextSendOutcome = SendOutcome.delivered;
  AskPrompt? openAsk;
  String? latestReply;
  int? replyHeadSeq;
  bool? lastAskApproved;

  @override
  Stream<ReplyEvent> get replyEvents => replies.stream;

  @override
  void acquireFeed() {}

  @override
  void releaseFeed() {}

  @override
  Future<SttReply> transcribeWav(Uint8List wavBytes, {String language = 'es'}) {
    if (autoStt.isNotEmpty) return Future<SttReply>.value(autoStt.removeAt(0));
    final Completer<SttReply> c = Completer<SttReply>();
    sttQueue.add(c);
    return c.future;
  }

  @override
  Future<SendOutcome> sendMessage({
    required String clientMessageId,
    required String session,
    String? pane,
    required String text,
  }) async {
    sent.add((id: clientMessageId, text: text));
    return nextSendOutcome;
  }

  @override
  Future<AskPrompt?> fetchOpenAsk({required String session, String? pane}) async => openAsk;

  @override
  Future<String?> fetchLatestAssistantReply({
    required String session,
    String? pane,
    bool allowWorking = false,
  }) async =>
      latestReply;

  @override
  Future<int?> fetchReplyHeadSeq() async => replyHeadSeq;

  @override
  Future<bool> answerAsk({
    required String session,
    String? pane,
    required AskPrompt prompt,
    required bool approve,
    int? optionNumber,
  }) async {
    lastAskApproved = approve;
    return true;
  }
}

void main() {
  setUp(() => SpeechOwner.instance.resetForTest());

  group('call_commands', () {
    test('isolated enviar sends, while trailing enviar in a sentence NEVER sends', () {
      expect(
        classifyUtterance('Enviar.', speechDur: const Duration(milliseconds: 700), askPending: false, askPromptSpoken: false).kind,
        CallCommandKind.send,
      );
      expect(
        classifyUtterance('Lo que falta es enviar.', speechDur: const Duration(milliseconds: 1400), askPending: false, askPromptSpoken: false).kind,
        CallCommandKind.content,
      );
      final CallCommand suffix = classifyUtterance(
        'Revisa el archivo de configuración enviar mensaje.',
        speechDur: const Duration(milliseconds: 3000),
        askPending: false,
        askPromptSpoken: false,
      );
      expect(suffix.kind, CallCommandKind.sendWithSuffixText);
      expect(suffix.text, 'Revisa el archivo de configuración');
    });

    test('repeat and repetir trigger replay; repetir completo triggers full replay', () {
      for (final String word in <String>['repeat', 'Repeat.', 'ripit', 'repetir', 'Repítelo', 'otra vez']) {
        expect(
          classifyUtterance(word, speechDur: const Duration(milliseconds: 700), askPending: false, askPromptSpoken: false).kind,
          CallCommandKind.repeat,
          reason: word,
        );
      }
      expect(
        classifyUtterance('repetir completo', speechDur: const Duration(milliseconds: 1100), askPending: false, askPromptSpoken: false).kind,
        CallCommandKind.repeatFull,
      );
    });

    test('overlapped TTS rejects every command (echo safety)', () {
      expect(
        classifyUtterance(
          'enviar',
          speechDur: const Duration(milliseconds: 700),
          askPending: false,
          askPromptSpoken: false,
          overlappedTts: true,
        ).kind,
        CallCommandKind.content,
      );
    });

    test('askPending blocks bare si and blocks aprobar until prompt finished speaking', () {
      expect(
        classifyUtterance('sí', speechDur: const Duration(milliseconds: 500), askPending: true, askPromptSpoken: true).kind,
        CallCommandKind.content,
      );
      expect(
        classifyUtterance('aprobar', speechDur: const Duration(milliseconds: 700), askPending: true, askPromptSpoken: false).kind,
        CallCommandKind.content,
      );
      expect(
        classifyUtterance('aprobar', speechDur: const Duration(milliseconds: 700), askPending: true, askPromptSpoken: true).kind,
        CallCommandKind.approve,
      );
      expect(
        classifyUtterance('rechazar', speechDur: const Duration(milliseconds: 700), askPending: true, askPromptSpoken: false).kind,
        CallCommandKind.reject,
      );
    });
  });

  group('speakable', () {
    test('summarizes code blocks, diffs, paths, tables and caps first chunk <= 120 chars', () {
      const String md = '''
Listo, ya arreglé `crates/comandos-server/src/dash/native/stt.rs:288`.

```rust
fn a() {}
fn b() {}
fn c() {}
```

| Col | Val |
| --- | --- |
| A | 1 |
| B | 2 |

Revisa la versión 0.10.6 → todo quedó ✓.
''';
      final SpeakableReply r = buildSpeakableReply(md);
      expect(r.chunks, isNotEmpty);
      expect(r.chunks.first.length, lessThanOrEqualTo(120));
      expect(r.fullText, contains('stt punto rs, línea 288'));
      expect(r.fullText, contains('Bloque de código en Rust, 3 líneas.'));
      expect(r.fullText, contains('Tabla de 2 filas.'));
      expect(r.fullText, contains('0.10.6'));
      expect(r.fullText, contains('listo'));
    });

    test('summarizes long replies unless full=true', () {
      final String longMd = List<String>.generate(
        20,
        (int i) => 'Esta es la oración número ${i + 1} con suficiente contenido técnico para probar el resumen automático.',
      ).join(' ');
      final SpeakableReply short = buildSpeakableReply(longMd, full: false);
      final SpeakableReply full = buildSpeakableReply(longMd, full: true);
      expect(short.summarized, isTrue);
      expect(short.fullText, contains('Omito'));
      expect(full.summarized, isFalse);
      expect(full.fullText.length, greaterThan(short.fullText.length));
    });
  });

  group('PcmChunker', () {
    test('cuts at 1.1s silence, gates TTS echo, and includes pre-roll', () {
      final List<AudioChunk> chunks = <AudioChunk>[];
      final PcmChunker chunker = PcmChunker(onChunk: chunks.add);

      // Baseline noise floor.
      chunker.addPcmBytes(_pcmFrame(ms: 600, amp: 0.002));
      // Speak 500 ms + pause 1200 ms -> 1 chunk emitted.
      chunker.addPcmBytes(_pcmFrame(ms: 500, amp: 0.25));
      chunker.addPcmBytes(_pcmFrame(ms: 1200, amp: 0.002));
      expect(chunks.length, 1);
      expect(chunks.first.wavBytes.length, greaterThan(44));

      // Gate closed during TTS: loud audio is completely ignored.
      chunker.closeGate();
      chunker.addPcmBytes(_pcmFrame(ms: 1000, amp: 0.4));
      chunker.openGateAfterTail(tailMs: 350);
      // Audio during 350 ms echo tail is also dropped.
      chunker.addPcmBytes(_pcmFrame(ms: 300, amp: 0.4));
      chunker.addPcmBytes(_pcmFrame(ms: 1200, amp: 0.002));
      expect(chunks.length, 1);
    });
  });

  group('CallEngine', () {
    Future<void> pumpMicChunk(_FakeMic mic) async {
      mic.pcm.add(_pcmFrame(ms: 400, amp: 0.001));
      mic.pcm.add(_pcmFrame(ms: 600, amp: 0.25));
      mic.pcm.add(_pcmFrame(ms: 1200, amp: 0.001));
      await Future<void>.delayed(Duration.zero);
    }

    test('thinking pauses accumulate draft without sending; isolated enviar commits; repeat replays reply', () async {
      final _FakePlatform plat = _FakePlatform();
      final _FakeMic mic = _FakeMic();
      final _FakeServer srv = _FakeServer();
      final _FakeAudio aud = _FakeAudio();
      final CallEngine eng = CallEngine(
        session: 'ComandOS',
        sessionTitle: 'ComandOS',
        pane: '%1',
        platform: plat,
        mic: mic,
        server: srv,
        audio: aud,
        voice: () => 'es-MX-DaliaNeural',
        speed: () => 1.0,
      );

      expect(await eng.start(), isTrue);
      expect(SpeechOwner.instance.callActive, isTrue);
      plat.ctrl.add(const CallPlatformEvent(type: 'route_ready', route: 'bluetooth'));
      await Future<void>.delayed(Duration.zero);
      expect(eng.state, CallState.listening);

      // Pause 1: user dictates first half, thinks...
      srv.autoStt.add(const SttReply(text: 'Revisa los tests de voz'));
      await pumpMicChunk(mic);
      await Future<void>.delayed(Duration.zero);
      expect(eng.draftText, 'Revisa los tests de voz');
      expect(srv.sent, isEmpty);

      // Pause 2: user adds second half mentioning "enviar" mid-sentence -> still NO send!
      srv.autoStt.add(const SttReply(text: 'y dime si falta algo por enviar.'));
      await pumpMicChunk(mic);
      await Future<void>.delayed(Duration.zero);
      expect(eng.draftText, 'Revisa los tests de voz y dime si falta algo por enviar.');
      expect(srv.sent, isEmpty);

      // Pause 3: user pauses and says isolated "enviar" -> commits!
      srv.autoStt.add(const SttReply(text: 'Enviar.'));
      await pumpMicChunk(mic);
      await Future<void>.delayed(Duration.zero);
      expect(srv.sent.length, 1);
      expect(srv.sent.first.text, 'Revisa los tests de voz y dime si falta algo por enviar.');
      expect(eng.hasDraft, isFalse);

      // AI finishes reply -> auto-read!
      srv.replies.add(const ReplyEvent(seq: 1, session: 'ComandOS', pane: '%1', turn: 't1', kind: ReplyKind.done, text: 'Todo pasó en verde.'));
      await Future<void>.delayed(Duration.zero);
      expect(aud.spoken.length, 1);
      expect(aud.spoken.last.join(' '), 'Todo pasó en verde.');

      // User says "repeat" -> re-reads the exact last message!
      srv.autoStt.add(const SttReply(text: 'Repeat.'));
      await pumpMicChunk(mic);
      await Future<void>.delayed(Duration.zero);
      expect(aud.spoken.length, 2);
      expect(aud.spoken.last.join(' '), 'Todo pasó en verde.');

      await eng.hangUp();
      expect(SpeechOwner.instance.callActive, isFalse);
      expect(plat.stopped, isTrue);
    });

    test('free undo window cancels enviar when user resumes talking before STT returns', () async {
      final _FakePlatform plat = _FakePlatform();
      final _FakeMic mic = _FakeMic();
      final _FakeServer srv = _FakeServer();
      final _FakeAudio aud = _FakeAudio();
      final CallEngine eng = CallEngine(
        session: 'ComandOS',
        sessionTitle: 'ComandOS',
        pane: '%1',
        platform: plat,
        mic: mic,
        server: srv,
        audio: aud,
        voice: () => 'es-MX-DaliaNeural',
        speed: () => 1.0,
      );

      await eng.start();
      plat.ctrl.add(const CallPlatformEvent(type: 'route_ready', route: 'bluetooth'));
      await Future<void>.delayed(Duration.zero);

      srv.autoStt.add(const SttReply(text: 'Lo que falta es'));
      await pumpMicChunk(mic);
      await Future<void>.delayed(Duration.zero);

      // Next chunk will hang in sttQueue[0] while user resumes talking!
      await pumpMicChunk(mic);
      expect(srv.sttQueue.length, 1);
      // User immediately resumes speaking ("el correo") before STT returns "enviar"!
      mic.pcm.add(_pcmFrame(ms: 400, amp: 0.25));
      await Future<void>.delayed(Duration.zero);
      srv.sttQueue.removeAt(0).complete(const SttReply(text: 'enviar'));
      await Future<void>.delayed(Duration.zero);

      expect(srv.sent, isEmpty);
      expect(eng.draftText, 'Lo que falta es enviar');

      await eng.hangUp();
    });

    test('409 paneNotAgent announces and hangs up cleanly', () async {
      final _FakePlatform plat = _FakePlatform();
      final _FakeMic mic = _FakeMic();
      final _FakeServer srv = _FakeServer()..nextSendOutcome = SendOutcome.paneNotAgent;
      final _FakeAudio aud = _FakeAudio();
      final CallEngine eng = CallEngine(
        session: 'ComandOS',
        sessionTitle: 'ComandOS',
        pane: '%1',
        platform: plat,
        mic: mic,
        server: srv,
        audio: aud,
        voice: () => 'es-MX-DaliaNeural',
        speed: () => 1.0,
      );

      await eng.start();
      plat.ctrl.add(const CallPlatformEvent(type: 'route_ready', route: 'speaker'));
      await Future<void>.delayed(Duration.zero);

      srv.autoStt.add(const SttReply(text: 'Hola'));
      await pumpMicChunk(mic);
      srv.autoStt.add(const SttReply(text: 'enviar'));
      await pumpMicChunk(mic);
      await Future<void>.delayed(Duration.zero);

      expect(eng.state, CallState.ended);
      expect(aud.spoken.last.join(' '), contains('terminó'));
    });

    test('incoming phone call enters HELD, preserves draft, and recovers on resumed', () async {
      final _FakePlatform plat = _FakePlatform();
      final _FakeMic mic = _FakeMic();
      final _FakeServer srv = _FakeServer();
      final _FakeAudio aud = _FakeAudio();
      final CallEngine eng = CallEngine(
        session: 'ComandOS',
        sessionTitle: 'ComandOS',
        pane: '%1',
        platform: plat,
        mic: mic,
        server: srv,
        audio: aud,
        voice: () => 'es-MX-DaliaNeural',
        speed: () => 1.0,
      );

      await eng.start();
      plat.ctrl.add(const CallPlatformEvent(type: 'route_ready', route: 'bluetooth'));
      await Future<void>.delayed(Duration.zero);

      srv.autoStt.add(const SttReply(text: 'Borrador importante'));
      await pumpMicChunk(mic);
      await Future<void>.delayed(Duration.zero);

      plat.ctrl.add(const CallPlatformEvent(type: 'held', reason: 'phone_call'));
      await Future<void>.delayed(Duration.zero);
      expect(eng.state, CallState.held);
      expect(eng.draftText, 'Borrador importante');

      plat.ctrl.add(const CallPlatformEvent(type: 'resumed', route: 'bluetooth'));
      await Future<void>.delayed(Duration.zero);
      expect(eng.state, CallState.listening);
      expect(eng.draftText, 'Borrador importante');

      await eng.hangUp();
    });

    test('opening Auto skips stale ReplyFeed backlog and only narrates latest visible reply on repeat', () async {
      final _FakePlatform plat = _FakePlatform();
      final _FakeMic mic = _FakeMic();
      final _FakeServer srv = _FakeServer()
        ..replyHeadSeq = 6550
        ..latestReply = 'Último mensaje visible en pantalla.';
      final _FakeAudio aud = _FakeAudio();
      final DateTime now = DateTime(2026, 12, 25, 17, 0, 0);
      final CallEngine eng = CallEngine(
        session: 'local',
        sessionTitle: 'PropuestaCura',
        pane: '%108',
        platform: plat,
        mic: mic,
        server: srv,
        audio: aud,
        voice: () => 'kokoro:ef_dora',
        speed: () => 1.0,
        now: () => now,
      );

      await eng.start();
      plat.ctrl.add(const CallPlatformEvent(type: 'route_ready', route: 'speaker'));
      await Future<void>.delayed(Duration.zero);

      // Historical backlog replayed from stale reply_feed.json cursor (seq <= 6550).
      srv.replies.add(ReplyEvent(
        seq: 6531,
        session: 'local',
        pane: '%108',
        kind: ReplyKind.done,
        turn: 't-old-1',
        text: 'Mensaje viejo del historial hace 30 minutos.',
        atMs: now.subtract(const Duration(minutes: 30)).millisecondsSinceEpoch,
      ));
      srv.replies.add(ReplyEvent(
        seq: 6550,
        session: 'local',
        pane: '%108',
        kind: ReplyKind.done,
        turn: 't-old-2',
        text: 'Mensaje que ya estaba antes de abrir Auto.',
        atMs: now.subtract(const Duration(seconds: 2)).millisecondsSinceEpoch,
      ));
      await Future<void>.delayed(Duration.zero);

      // Must stay silent on open — ZERO unsolicited narration!
      expect(aud.spoken, isEmpty);

      // Explicit "repetir" narrates the exact latest visible reply.
      await eng.repeatLastReply();
      expect(aud.spoken.length, 1);
      expect(aud.spoken.last.join(' '), contains('Último mensaje visible en pantalla'));

      // A genuinely new reply (seq > 6550) after opening Auto IS narrated automatically.
      srv.replies.add(ReplyEvent(
        seq: 6551,
        session: 'local',
        pane: '%108',
        kind: ReplyKind.done,
        turn: 't-new-1',
        text: 'Respuesta nueva recién llegada.',
        atMs: now.add(const Duration(seconds: 10)).millisecondsSinceEpoch,
      ));
      await Future<void>.delayed(Duration.zero);
      expect(aud.spoken.length, 2);
      expect(aud.spoken.last.join(' '), contains('Respuesta nueva recién llegada'));

      await eng.hangUp();
    });

    testWidgets('CallScreen renders session title, draft, Repeat/Send/Colgar buttons and hangs up cleanly',
        (WidgetTester tester) async {
      final _FakePlatform plat = _FakePlatform();
      final _FakeMic mic = _FakeMic();
      final _FakeServer srv = _FakeServer();
      final _FakeAudio aud = _FakeAudio();
      final CallEngine eng = CallEngine(
        session: 'ComandOS',
        sessionTitle: 'ComandOS',
        pane: '%2',
        platform: plat,
        mic: mic,
        server: srv,
        audio: aud,
        voice: () => 'es-MX-DaliaNeural',
        speed: () => 1.0,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: CallScreen(
            session: 'ComandOS',
            sessionTitle: 'ComandOS',
            pane: '%2',
            engineOverride: eng,
          ),
        ),
      );
      await tester.pumpAndSettle();
      plat.ctrl.add(const CallPlatformEvent(type: 'route_ready', route: 'bluetooth'));
      await tester.pumpAndSettle();

      expect(find.text('ComandOS'), findsOneWidget);
      expect(find.text('%2'), findsOneWidget);
      expect(find.text('Bluetooth'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('call-send-btn')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('call-repeat-btn')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('call-hangup-btn')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('call-hangup-btn')));
      await tester.pump(const Duration(milliseconds: 700));
      expect(eng.state, CallState.ended);
    });
  });
}
