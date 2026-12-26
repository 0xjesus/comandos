import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../core/util/clock.dart';
import 'openai_client.dart';
import 'recorder.dart';

/// Result of one dictation (or retry).
sealed class DictationOutcome {
  const DictationOutcome();
}

/// Transcribed text. It has ALSO been delivered to the owner's sink (or its
/// draft); the audio is deleted once that delivery completes.
class DictationText extends DictationOutcome {
  const DictationText(this.text);
  final String text;
}

/// OpenAI heard nothing (empty transcription). The audio is deleted.
class DictationNothing extends DictationOutcome {
  const DictationNothing();
}

/// Transcription failed; the recording is kept as [take] for a retry.
class DictationFailed extends DictationOutcome {
  const DictationFailed(this.take, this.message, this.kind);
  final PendingTake take;
  final String message;
  final OpenAiErrorKind? kind;
}

class DictationCancelled extends DictationOutcome {
  const DictationCancelled();
}

/// Could not start (no permission, no key, mic busy).
class DictationDenied extends DictationOutcome {
  const DictationDenied(this.message);
  final String message;
}

/// A recording on disk waiting for (re)transcription.
class PendingTake {
  PendingTake({required this.id, required this.owner, required this.path, required this.createdAtMs, this.message});

  final String id;

  /// Session id the text belongs to.
  final String owner;
  final String path;
  final int createdAtMs;
  String? message;

  /// «Enviar» ended this take: once its text is in the composer, the composer
  /// sends it. In memory only: a retry (or a take found after a restart) only
  /// puts the text in the box for review.
  bool send = false;

  String get metaPath => '${path.substring(0, path.lastIndexOf('.'))}.json';
}

enum DictationPhase { idle, recording, transcribing }

/// Receives dictated text for one owner. Completes when the text is durable
/// (composer: inserted and saved as draft; car: sent or saved).
typedef TextSink = Future<void> Function(String text);

/// Sends what an owner's composer holds (its normal send path, with all its
/// guards). Called after a take ended with «Enviar» reached a live sink.
typedef DictationSender = Future<void> Function();

/// Turns an audio file into text. Throws [OpenAiException].
typedef Transcriber = Future<String> Function(String path, Future<void> abort);

const String kMicDenied = 'Sin permiso de micrófono. Actívalo en Ajustes de Android › Apps › '
    'ComandOS › Permisos › Micrófono.';

/// One microphone, many screens. Records until tapped again (Modo auto: until
/// a silence) or the cap, transcribes with retries, and NEVER drops a recording that has not
/// produced text: on failure the file stays on disk (also across restarts)
/// until a retry succeeds or the person discards it.
class DictationController extends ChangeNotifier {
  DictationController({
    required Recorder recorder,
    required Transcriber transcribe,
    required Future<String> Function() dir,
    required Future<void> Function(String owner, String text) fallback,
    Future<String?> Function()? precheck,
    Future<void> Function()? beforeRecord,
    Future<void> Function()? afterRecord,
    double Function()? silenceSeconds,
    NowMs now = systemNowMs,
    TimerFactory timer = systemTimer,
    Future<void> Function(Duration d)? delay,
    this.maxDuration = const Duration(hours: 3),
    this.retryDelays = const <Duration>[Duration(seconds: 1), Duration(seconds: 3)],
  })  : _recorder = recorder,
        _transcribe = transcribe,
        _dir = dir,
        _fallback = fallback,
        _precheck = precheck,
        _beforeRecord = beforeRecord,
        _afterRecord = afterRecord,
        _silenceSeconds = silenceSeconds ?? (() => 3.0),
        _now = now,
        _timer = timer,
        _delay = delay ?? ((Duration d) => Future<void>.delayed(d));

  final Recorder _recorder;
  final Transcriber _transcribe;
  final Future<String> Function() _dir;
  final Future<void> Function(String owner, String text) _fallback;
  final Future<String?> Function()? _precheck;
  final Future<void> Function()? _beforeRecord;
  final Future<void> Function()? _afterRecord;
  final double Function() _silenceSeconds;
  final NowMs _now;
  final TimerFactory _timer;
  final Future<void> Function(Duration d) _delay;
  final Duration maxDuration;

  /// Waits between automatic attempts (3 attempts in total by default).
  final List<Duration> retryDelays;

  static const Duration keepPending = Duration(days: 7);
  static const Duration orphanAge = Duration(hours: 24);

  DictationPhase _phase = DictationPhase.idle;
  String? _owner;
  int _startedMs = 0;
  int _elapsedMs = 0;
  double _level = 0;
  PendingTake? _current;
  Completer<DictationOutcome>? _done;
  bool _cancelled = false;
  void Function()? _pendingStop;
  final List<_Job> _jobs = <_Job>[];

  /// Per owner, the end of the last take handed in: texts reach the box in
  /// the order they were recorded, whichever transcription finishes first.
  final Map<String, Future<void>> _turns = <String, Future<void>>{};
  bool _requireSpeech = false;
  StreamSubscription<double>? _levels;
  Timer? _cap;
  SilenceDetector? _detector;
  String? _path;
  Future<void>? _loading;
  final List<PendingTake> _pending = <PendingTake>[];
  final Map<String, String> _notices = <String, String>{};
  final Map<String, List<TextSink>> _sinks = <String, List<TextSink>>{};
  final Map<String, List<DictationSender>> _senders = <String, List<DictationSender>>{};
  final List<PendingTake> _away = <PendingTake>[];

  DictationPhase get phase => _phase;

  /// The session currently recording / transcribing.
  String? get activeOwner => _owner;
  Duration get elapsed => Duration(milliseconds: _elapsedMs);

  /// 0..1 input level while recording.
  double get level => _level;

  /// The microphone is taken (recording, or the instant it stops). A
  /// transcription never holds it: the next take can start right away.
  bool get busy => _phase != DictationPhase.idle;

  /// Takes of [owner] being transcribed right now.
  int transcribingFor(String owner) => _jobs.where((_Job j) => j.take.owner == owner).length;

  /// One of them was ended with «Enviar».
  bool sendingFor(String owner) => _jobs.any((_Job j) => j.take.owner == owner && j.take.send);

  /// The highest 1-based attempt among them.
  int attemptFor(String owner) =>
      _jobs.where((_Job j) => j.take.owner == owner).fold(0, (int m, _Job j) => j.attempt > m ? j.attempt : m);

  /// Takes of [owner] ended with «Enviar» while moving on (Ponerse al día):
  /// transcribing and sending on their own, the microphone already free.
  int awayFor(String owner) => _away.where((PendingTake t) => t.owner == owner).length;

  List<PendingTake> pendingFor(String owner) =>
      _pending.where((PendingTake t) => t.owner == owner).toList(growable: false);

  PendingTake? take(String id) => _pending.where((PendingTake t) => t.id == id).firstOrNull;

  String? noticeFor(String owner) => _notices[owner];

  void clearNotice(String owner) {
    if (_notices.remove(owner) != null) notifyListeners();
  }

  // ---- Sinks ----------------------------------------------------------------

  /// The most recently attached sink of an owner receives its text.
  void attach(String owner, TextSink sink) => (_sinks[owner] ??= <TextSink>[]).add(sink);

  void detach(String owner, TextSink sink) {
    final List<TextSink>? l = _sinks[owner];
    l?.remove(sink);
    if (l != null && l.isEmpty) _sinks.remove(owner);
  }

  /// The most recently attached sender of an owner sends its composer.
  void attachSender(String owner, DictationSender send) => (_senders[owner] ??= <DictationSender>[]).add(send);

  void detachSender(String owner, DictationSender send) {
    final List<DictationSender>? l = _senders[owner];
    l?.remove(send);
    if (l != null && l.isEmpty) _senders.remove(owner);
  }

  /// Hands [text] to the owner's top sink (skipping [except]) or, with no
  /// screen open for it, to the fallback (the session's draft). With [send]
  /// (a take ended with «Enviar»), once a live sink has the text the owner's
  /// top sender sends it; the draft fallback never sends.
  Future<void> deliver(String owner, String text, {TextSink? except, bool send = false}) async {
    final List<TextSink> l = _sinks[owner] ?? const <TextSink>[];
    for (int i = l.length - 1; i >= 0; i--) {
      if (identical(l[i], except)) continue;
      await l[i](text);
      final List<DictationSender>? senders = _senders[owner];
      if (send && senders != null && senders.isNotEmpty) {
        // The text is safe in the box: a failed send keeps it there.
        try {
          await senders.last();
        } catch (_) {}
      }
      return;
    }
    return _fallback(owner, text);
  }

  // ---- Disk -----------------------------------------------------------------

  /// Scans the takes directory once: pending recordings come back (they
  /// survive restarts); orphans older than 24 h and takes older than 7 days
  /// are deleted. Runs on first voice use, never at app start.
  Future<void> load() => _loading ??= _load();

  Future<void> _load() async {
    try {
      final Directory d = Directory(await _dir());
      await d.create(recursive: true);
      final int now = _now();
      final Set<String> withMeta = <String>{};
      final List<File> audio = <File>[];
      await for (final FileSystemEntity e in d.list()) {
        if (e is! File) continue;
        final String p = e.path;
        if (p.endsWith('.json')) {
          final PendingTake? t = await _readMeta(e);
          final String base = p.substring(0, p.length - 5);
          if (t == null || now - t.createdAtMs > keepPending.inMilliseconds) {
            await _rm(e.path);
            await _rm('$base.m4a');
            await _rm('$base.wav');
            continue;
          }
          final File a = File(t.path);
          if (!await a.exists() || await a.length() == 0) {
            if (now - t.createdAtMs > orphanAge.inMilliseconds) await _rm(e.path);
            continue;
          }
          withMeta.add(t.path);
          if (!_pending.any((PendingTake x) => x.id == t.id) && _current?.id != t.id) {
            _pending.add(t..message = 'Grabación sin transcribir.');
          }
        } else {
          audio.add(e);
        }
      }
      for (final File f in audio) {
        if (withMeta.contains(f.path) || f.path == _path) continue;
        try {
          if (now - (await f.lastModified()).millisecondsSinceEpoch > orphanAge.inMilliseconds) {
            await _rm(f.path);
          }
        } catch (_) {}
      }
      _pending.sort((PendingTake a, PendingTake b) => a.createdAtMs.compareTo(b.createdAtMs));
      notifyListeners();
    } catch (_) {
      // No storage: dictation still works for the current process.
    }
  }

  Future<PendingTake?> _readMeta(File f) async {
    try {
      final Object? j = jsonDecode(await f.readAsString());
      if (j is! Map || j['owner'] is! String || j['id'] is! String || j['createdAtMs'] is! num) return null;
      final String p = f.path;
      // Modo auto's takes are WAV files recorded natively (see [adopt]).
      final String ext = j['ext'] == 'wav' ? 'wav' : 'm4a';
      return PendingTake(
        id: j['id'] as String,
        owner: j['owner'] as String,
        path: '${p.substring(0, p.length - 5)}.$ext',
        createdAtMs: (j['createdAtMs'] as num).toInt(),
      );
    } catch (_) {
      return null;
    }
  }

  static Future<void> _rm(String path) async {
    try {
      await File(path).delete();
    } catch (_) {}
  }

  Future<void> _forget(PendingTake t) async {
    _pending.removeWhere((PendingTake x) => x.id == t.id);
    await _rm(t.path);
    await _rm(t.metaPath);
  }

  // ---- Recording --------------------------------------------------------------

  /// Records for [owner] until [stop] or the cap ([maxDuration]), then
  /// transcribes. A pause, however long, never ends a tapped dictation.
  ///
  /// [requireSpeech] (Modo auto's hands-free rounds): the take also ends
  /// after the configured silence, and if no speech was detected in it, it
  /// is deleted without transcribing ([DictationNothing]), so silence or
  /// road noise is never turned into a message.
  Future<DictationOutcome> start(String owner, {bool requireSpeech = false}) async {
    if (_phase != DictationPhase.idle) return const DictationDenied('Ya hay una grabación en curso.');
    _phase = DictationPhase.recording; // claim the mic before any await
    _owner = owner;
    _requireSpeech = requireSpeech;
    _notices.remove(owner);
    _elapsedMs = 0;
    _level = 0;
    _cancelled = false;
    _pendingStop = null;
    notifyListeners();
    final String? problem = await _precheck?.call();
    if (problem != null) return _deny(owner, problem);
    await load();
    try {
      await _beforeRecord?.call().timeout(const Duration(seconds: 4));
    } catch (_) {}
    bool allowed = false;
    try {
      allowed = await _recorder.hasPermission().timeout(const Duration(seconds: 5));
    } catch (_) {}
    if (!allowed) return _deny(owner, kMicDenied);
    if (_cancelled) return _deny(owner, null);

    final int now = _now();
    final String dir = await _dir();
    final String id = 'take-$now';
    final PendingTake take = PendingTake(id: id, owner: owner, path: '$dir/$id.m4a', createdAtMs: now);
    try {
      await Directory(dir).create(recursive: true);
      // Meta first: a recording interrupted by a crash is still found.
      await File(take.metaPath).writeAsString(
          jsonEncode(<String, Object?>{'id': id, 'owner': owner, 'createdAtMs': now}),
          flush: true);
      _path = take.path;
      await _recorder.start(take.path).timeout(const Duration(seconds: 6));
    } catch (_) {
      _path = null;
      await _rm(take.metaPath);
      return _deny(owner, 'No pude usar el micrófono.');
    }
    _current = take;
    _startedMs = _now();
    final Completer<DictationOutcome> done = _done = Completer<DictationOutcome>();
    if (_cancelled) {
      unawaited(cancel());
      return done.future;
    }
    final void Function()? deferredStop = _pendingStop;
    _pendingStop = null;
    if (deferredStop != null) {
      deferredStop();
      return done.future;
    }
    _detector = SilenceDetector(silence: Duration(milliseconds: (_silenceSeconds() * 1000).round()));
    _levels = _recorder.levels().listen(_onLevel, onError: (Object _) {});
    _cap = _timer(maxDuration, () => unawaited(stop()));
    notifyListeners();
    return done.future;
  }

  DictationOutcome _deny(String owner, String? message) {
    unawaited(_afterRecord?.call());
    _phase = DictationPhase.idle;
    _owner = null;
    _pendingStop = null;
    if (message != null) _notices[owner] = message;
    notifyListeners();
    return message == null ? const DictationCancelled() : DictationDenied(message);
  }

  void _onLevel(double db) {
    if (_phase != DictationPhase.recording) return;
    final int now = _now();
    _elapsedMs = now - _startedMs;
    _level = SilenceDetector.meter(db);
    notifyListeners();
    // Only Modo auto's hands-free rounds end on their own; a tapped
    // dictation records until it is tapped again (or the cap).
    if ((_detector?.add(db, now) ?? false) && _requireSpeech) unawaited(stop());
  }

  void _stopSignals() {
    unawaited(_levels?.cancel());
    _levels = null;
    _cap?.cancel();
    _cap = null;
    _detector = null;
  }

  /// Ends the recording now and transcribes it. With [send] («Enviar») the
  /// text, once in the composer, is sent; without it («Revisar») it waits there.
  Future<void> stop({bool send = false}) async {
    if (_phase != DictationPhase.recording) return;
    if (_current == null) {
      _pendingStop = () => unawaited(stop(send: send));
      return;
    }
    final PendingTake take = _current!;
    take.send = send;
    final bool silent = _requireSpeech && !(_detector?.heardSpeech ?? false);
    _stopSignals();
    _phase = DictationPhase.transcribing;
    _elapsedMs = _now() - _startedMs;
    _level = 0;
    notifyListeners();
    try {
      await _recorder.stop().timeout(const Duration(seconds: 5));
    } catch (_) {}
    _path = null;
    unawaited(_afterRecord?.call());
    if (silent) {
      await _forget(take);
      _notices[take.owner] = 'No se oyó nada.';
      _finish(const DictationNothing());
      return;
    }
    final _Job job = _hand(take, _done);
    _done = null;
    _release();
    await _run(job);
  }

  /// «Enviar» when the person moves on at once (Ponerse al día): ends the
  /// recording and frees the microphone now; the take is transcribed in the
  /// background and its text handed to [send] (which sends it to the split it
  /// was recorded for). A failure keeps the recording for «Reintentar» on its
  /// session and puts [restoreOnFail] (text that was in the box) back there.
  Future<void> stopAway(Future<void> Function(String heard) send, {String restoreOnFail = ''}) async {
    if (_phase != DictationPhase.recording) return;
    if (_current == null) {
      _pendingStop = () => unawaited(stopAway(send, restoreOnFail: restoreOnFail));
      return;
    }
    final PendingTake take = _current!;
    final bool silent = _requireSpeech && !(_detector?.heardSpeech ?? false);
    _stopSignals();
    _phase = DictationPhase.transcribing;
    _elapsedMs = _now() - _startedMs;
    _level = 0;
    notifyListeners();
    try {
      await _recorder.stop().timeout(const Duration(seconds: 5));
    } catch (_) {}
    _path = null;
    unawaited(_afterRecord?.call());
    if (silent) {
      await _forget(take);
      _notices[take.owner] = 'No se oyó nada.';
      _finish(const DictationNothing());
      return;
    }
    _away.add(take);
    // The take left this screen: its outcome arrives later, on its own.
    _finish(const DictationCancelled());
    unawaited(_sendAway(take, send, restoreOnFail));
  }

  Future<void> _sendAway(PendingTake take, Future<void> Function(String) send, String restoreOnFail) async {
    String? text;
    OpenAiException? error;
    for (int i = 0; i <= retryDelays.length; i++) {
      try {
        text = await _transcribe(take.path, Completer<void>().future);
        error = null;
        break;
      } on OpenAiException catch (e) {
        error = e;
      } catch (_) {
        error = const OpenAiException(OpenAiErrorKind.badResponse);
      }
      if (!error.retryable || i == retryDelays.length) break;
      await _delay(retryDelays[i]);
    }
    _away.remove(take);
    Future<void> restore() async {
      if (restoreOnFail.trim().isEmpty) return;
      try {
        await deliver(take.owner, restoreOnFail);
      } catch (_) {}
    }

    if (error != null || text == null) {
      take.message = (error ?? const OpenAiException(OpenAiErrorKind.badResponse)).userMessage;
      _pending.add(take);
      await restore();
      notifyListeners();
      return;
    }
    final String heard = text.trim();
    if (heard.isEmpty && await _long(take)) {
      take.message = 'No salió texto de la grabación. Sigue guardada aquí: toca Reintentar.';
      take.send = false;
      _pending.add(take);
      await restore();
      notifyListeners();
      return;
    }
    if (heard.isEmpty) {
      await _forget(take);
      _notices[take.owner] = 'No se oyó nada.';
      await restore();
      notifyListeners();
      return;
    }
    try {
      await send(heard);
      await _forget(take);
    } catch (_) {
      take.message = 'No pude enviar el dictado. La grabación sigue aquí.';
      _pending.add(take);
      await restore();
    }
    notifyListeners();
  }

  /// Discards the recording in progress or, with none, the newest
  /// transcription.
  Future<void> cancel() async {
    if (_phase == DictationPhase.idle) return;
    _cancelled = true;
    _pendingStop = null;
    if (_phase == DictationPhase.recording && _current != null) {
      final PendingTake take = _current!;
      _stopSignals();
      try {
        await _recorder.cancel();
      } catch (_) {}
      _path = null;
      unawaited(_afterRecord?.call());
      await _forget(take);
      _finish(const DictationCancelled());
    } else if (_jobs.isNotEmpty) {
      _jobs.last.stop();
    }
  }

  /// Discards the takes of [owner] being transcribed («Cancelar»).
  void cancelTranscribing(String owner) {
    for (final _Job j in _jobs.where((_Job j) => j.take.owner == owner).toList()) {
      j.stop();
    }
  }

  /// Where recordings wait ([adopt] takes files recorded there).
  Future<String> takesDir() => _dir();

  /// Modo auto records its takes itself (`CarListener.kt`, a WAV in
  /// [takesDir]): [path] becomes a take of [owner] and is transcribed like a
  /// dictation (same retries, same rules: the file is deleted only once its
  /// text is safe with the owner, and kept for a retry when it fails).
  Future<DictationOutcome> adopt(String owner, String path) async {
    _notices.remove(owner);
    notifyListeners();
    await load();
    final String name = path.substring(path.lastIndexOf('/') + 1);
    final int dot = name.lastIndexOf('.');
    final PendingTake take = PendingTake(
      id: dot < 0 ? name : name.substring(0, dot),
      owner: owner,
      path: path,
      createdAtMs: _now(),
    );
    try {
      // Meta first: a transcription interrupted by a crash is still found.
      await File(take.metaPath).writeAsString(
          jsonEncode(<String, Object?>{
            'id': take.id,
            'owner': owner,
            'createdAtMs': take.createdAtMs,
            if (path.endsWith('.wav')) 'ext': 'wav',
          }),
          flush: true);
    } catch (_) {}
    final Completer<DictationOutcome> done = Completer<DictationOutcome>();
    // The outcome comes before the text is safe with its owner (Modo auto
    // holds it until it is sent): do not wait for that here.
    unawaited(_run(_hand(take, done)));
    return done.future;
  }

  /// Transcribes a pending take again.
  Future<DictationOutcome> retry(String takeId) async {
    final PendingTake? take = _pending.where((PendingTake t) => t.id == takeId).firstOrNull;
    if (take == null) return const DictationCancelled();
    _pending.remove(take);
    take.send = false;
    final Completer<DictationOutcome> done = Completer<DictationOutcome>();
    await _run(_hand(take, done));
    return done.future;
  }

  /// Deletes a pending take (the person chose Descartar).
  Future<void> discard(String takeId) async {
    final PendingTake? take = _pending.where((PendingTake t) => t.id == takeId).firstOrNull;
    if (take == null) return;
    await _forget(take);
    notifyListeners();
  }

  /// A stopped take becomes a transcription of its own; [done] (the
  /// caller of [start], [adopt] or [retry]) gets its outcome.
  _Job _hand(PendingTake take, Completer<DictationOutcome>? done) {
    final Future<void> before = _turns[take.owner] ?? Future<void>.value();
    final _Job job = _Job(take, done, before);
    _turns[take.owner] = job.handed.future;
    _jobs.add(job);
    notifyListeners();
    return job;
  }

  Future<void> _run(_Job job) async {
    final PendingTake take = job.take;
    try {
      String? text;
      OpenAiException? error;
      for (int i = 0; i <= retryDelays.length; i++) {
        job.attempt = i + 1;
        notifyListeners();
        try {
          text = await _transcribe(take.path, job.abort.future);
          error = null;
          break;
        } on OpenAiException catch (e) {
          error = e;
        } catch (_) {
          error = const OpenAiException(OpenAiErrorKind.badResponse);
        }
        if (job.cancelled || error.kind == OpenAiErrorKind.aborted) break;
        if (!error.retryable || i == retryDelays.length) break;
        await _delay(retryDelays[i]);
        if (job.cancelled) break;
      }
      // Earlier takes of this owner reach the box first.
      await job.before;
      _jobs.remove(job);
      if (job.cancelled) {
        await _forget(take);
        job.finish(const DictationCancelled());
        return;
      }
      if (error != null || text == null) {
        final OpenAiException e = error ?? const OpenAiException(OpenAiErrorKind.badResponse);
        take.message = e.userMessage;
        take.send = false;
        _pending.add(take);
        job.finish(DictationFailed(take, e.userMessage, e.kind));
        return;
      }
      final String heard = text.trim();
      if (heard.isEmpty && await _long(take)) {
        // A long take that came back empty is a transcriber failure, not
        // silence: the recording stays for a retry, never deleted.
        take.message = 'No salió texto de una grabación larga. La grabación sigue aquí: reintenta.';
        take.send = false;
        _pending.add(take);
        job.finish(DictationFailed(take, take.message!, null));
        return;
      }
      if (heard.isEmpty) {
        await _forget(take);
        _notices[take.owner] = 'No se oyó nada.';
        job.finish(const DictationNothing());
        return;
      }
      job.finish(DictationText(heard));
      // The audio goes only once the text is safe with its owner.
      try {
        await deliver(take.owner, heard, send: take.send);
        await _forget(take);
      } catch (_) {
        take.message = 'No pude guardar el texto. La grabación sigue aquí.';
        _pending.add(take);
      }
    } finally {
      _jobs.remove(job);
      if (!job.handed.isCompleted) job.handed.complete();
      if (identical(_turns[take.owner], job.handed.future)) _turns.remove(take.owner);
      notifyListeners();
    }
  }

  /// More than about 6 seconds of audio (AAC at 32 kbit/s ≈ 4 kB/s, WAV at 32 kB/s).
  /// Any real dictation of >= 6 s that comes back empty is kept for Retry so
  /// the person's audio is NEVER silently discarded.
  static Future<bool> _long(PendingTake take) async {
    try {
      return await File(take.path).length() > (take.path.endsWith('.wav') ? 192000 : 24000);
    } catch (_) {
      return false;
    }
  }

  /// The microphone is free again.
  void _release() {
    _phase = DictationPhase.idle;
    _owner = null;
    _current = null;
    notifyListeners();
  }

  void _finish(DictationOutcome outcome) {
    final Completer<DictationOutcome>? d = _done;
    _done = null;
    _release();
    if (d != null && !d.isCompleted) d.complete(outcome);
  }

  @override
  void dispose() {
    _stopSignals();
    super.dispose();
  }
}

/// Inserts dictated [text] at the cursor of [current] (selection replaced),
/// or appends it when there is no cursor. Adds a space where needed.
/// Returns the new text and the cursor offset after the insertion.
(String, int) insertDictation(String current, int selStart, int selEnd, String text) {
  final String t = text.trim();
  if (t.isEmpty) return (current, selEnd < 0 ? current.length : selEnd);
  int start = selStart, end = selEnd;
  if (start < 0 || end < 0 || start > current.length || end > current.length) {
    start = end = current.length;
  }
  if (start > end) (start, end) = (end, start);
  final String before = current.substring(0, start);
  final String after = current.substring(end);
  final String lead = before.isEmpty || RegExp(r'\s$').hasMatch(before) ? '' : ' ';
  final String trail = after.isEmpty || RegExp(r'^\s').hasMatch(after) ? '' : ' ';
  final String inserted = '$lead$t$trail';
  return ('$before$inserted$after', before.length + lead.length + t.length);
}

/// Appends [text] to a draft with one space between.
String appendToDraft(String draft, String text) {
  final String d = draft.trimRight();
  return d.isEmpty ? text.trim() : '$d ${text.trim()}';
}

/// One take being transcribed, alongside any other and the next recording.
class _Job {
  _Job(this.take, this.done, this.before);

  final PendingTake take;
  final Completer<DictationOutcome>? done;

  /// The previous take of the same owner has reached its box (or failed).
  final Future<void> before;
  final Completer<void> handed = Completer<void>();
  final Completer<void> abort = Completer<void>();
  int attempt = 0;
  bool cancelled = false;

  void stop() {
    cancelled = true;
    if (!abort.isCompleted) abort.complete();
  }

  void finish(DictationOutcome o) {
    if (done != null && !done!.isCompleted) done!.complete(o);
  }
}
