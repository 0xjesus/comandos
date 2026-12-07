import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/api/api_client.dart';
import '../../core/api/api_errors.dart';
import '../../core/connection.dart';
import '../../core/locator.dart';
import '../../core/models/json_read.dart';
import '../../core/util/atomic_json_file.dart';

/// What happened in an agent's pane, as the desktop reports it
/// (`GET /replies`).
enum ReplyKind {
  /// The agent finished a turn: [ReplyEvent.text] is its reply.
  done,

  /// A permission prompt / question opened: [ReplyEvent.text] describes it.
  ask,

  /// That prompt is gone (answered on the desktop, or timed out).
  askCleared;

  static ReplyKind? named(String s) => switch (s) {
        'done' => ReplyKind.done,
        'ask' => ReplyKind.ask,
        'ask_cleared' => ReplyKind.askCleared,
        _ => null,
      };
}

/// One event of the desktop's reply feed.
@immutable
class ReplyEvent {
  const ReplyEvent({
    required this.seq,
    required this.session,
    this.pane,
    this.agent = '',
    required this.kind,
    required this.turn,
    this.text = '',
    this.atMs = 0,
  });

  final int seq;
  final String session;
  final String? pane;
  final String agent;
  final ReplyKind kind;

  /// The server's id of the agent turn: the same turn is reported once.
  final String turn;
  final String text;
  final int atMs;

  /// What makes two events "the same": a turn has one «done» and at most one
  /// «ask» / «ask_cleared» per prompt.
  String get dedupeKey => '${kind.name}\u0001$session\u0001${pane ?? ''}\u0001$turn';

  /// Whether this event belongs to [session] / [pane] (a null pane on either
  /// side matches any pane of the session).
  bool isFor(String session, String? pane) =>
      this.session == session && (this.pane == null || pane == null || this.pane == pane);

  static ReplyEvent? tryParse(Object? json) {
    final Map<String, Object?>? m = asMap(json);
    if (m == null) return null;
    final ReplyKind? kind = ReplyKind.named(readString(m, 'kind'));
    final Object? seq = m['seq'];
    final String session = readString(m, 'session');
    final String turn = readString(m, 'turn');
    if (kind == null || seq is! num || session.isEmpty || turn.isEmpty) return null;
    final String pane = readString(m, 'pane');
    final Object? at = m['at_ms'];
    return ReplyEvent(
      seq: seq.toInt(),
      session: session,
      pane: pane.isEmpty ? null : pane,
      agent: readString(m, 'agent'),
      kind: kind,
      turn: turn,
      text: readString(m, 'text'),
      atMs: at is num ? at.toInt() : 0,
    );
  }

  @override
  String toString() => 'ReplyEvent(#$seq ${kind.name} $session ${pane ?? ''} $turn)';
}

/// One answer of `GET /replies`.
@immutable
class ReplyPage {
  const ReplyPage(this.seq, this.events);

  /// The newest seq the server has (the next `after`).
  final int seq;
  final List<ReplyEvent> events;
}

/// Where the feed comes from. [fetch] returns null when the server does not
/// have the feed (404, an older ComandOS); it throws on a transport or
/// server failure (the loop backs off).
abstract class ReplySource {
  Future<ReplyPage?> fetch({required int after, required int wait, Future<void>? cancel});
}

/// [ReplySource] over the paired desktop (`GET /replies?after=&wait=`).
class ApiReplySource implements ReplySource {
  ApiReplySource(this._api);

  final ComandosApi? Function() _api;

  @override
  Future<ReplyPage?> fetch({required int after, required int wait, Future<void>? cancel}) async {
    final ComandosApi? api = _api();
    if (api == null) throw const NetworkException();
    final ApiResponse r = await api.request(
      'GET',
      '/replies',
      query: <String, String>{'after': '$after', 'wait': '$wait'},
      timeout: Duration(seconds: wait + 10),
      cancel: cancel,
    );
    if (r.status == 404) return null;
    final Map<String, Object?>? m = asMap(r.json);
    if (!r.ok || m == null || m['ok'] != true || m['seq'] is! num) {
      throw BadResponseException(status: r.status);
    }
    final Object? raw = m['events'];
    return ReplyPage(
      (m['seq']! as num).toInt(),
      <ReplyEvent>[
        if (raw is List)
          for (final Object? e in raw)
            if (ReplyEvent.tryParse(e) case final ReplyEvent ev) ev,
      ],
    );
  }
}

/// Where the feed's cursor survives a restart.
abstract class CursorStore {
  Future<int?> read();
  Future<void> write(int seq);
}

class MemoryCursorStore implements CursorStore {
  MemoryCursorStore([this.value]);
  int? value;

  @override
  Future<int?> read() async => value;

  @override
  Future<void> write(int seq) async => value = seq;
}

/// The cursor in app storage (`reply_feed.json`), one per paired desktop.
class FileCursorStore implements CursorStore {
  FileCursorStore(this._path, this._server);

  final Future<String> Function() _path;
  final String Function() _server;
  AtomicJsonFile? _file;

  Future<AtomicJsonFile> _f() async => _file ??= AtomicJsonFile(await _path());

  @override
  Future<int?> read() async {
    try {
      final Map<String, Object?>? m = asMap(await (await _f()).read());
      final Object? seq = m?['seq'];
      if (m == null || m['server'] != _server() || seq is! num) return null;
      return seq.toInt();
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> write(int seq) async {
    try {
      await (await _f()).write(<String, Object?>{'server': _server(), 'seq': seq});
    } catch (_) {}
  }
}

/// Whether the desktop has the feed.
enum FeedAvailability { unknown, live, unsupported }

/// The long-poll loop over [ReplySource]: events go out once each (dedupe by
/// [ReplyEvent.dedupeKey]), in order, through [events]; the cursor is
/// persisted after each page so a restart neither repeats nor skips.
///
/// * A first run without a cursor starts at the server's present: old
///   events are not replayed (the transcript already shows them).
/// * A server whose seq went back (it restarted) is followed from its present.
/// * Failures back off 1 s, 2 s, 4 s… up to [maxBackoff]; a success resets it.
/// * 404: [availability] becomes [FeedAvailability.unsupported] and the loop
///   only probes again every [probeEvery] (callers use their old path).
///
/// It runs only while someone holds it ([acquire] / [release]).
class ReplyFeed {
  ReplyFeed({
    required ReplySource source,
    CursorStore? cursor,
    this.wait = 25,
    this.maxBackoff = const Duration(seconds: 30),
    this.probeEvery = const Duration(minutes: 5),
    Future<void> Function(Duration d, Future<void> wake)? sleep,
    int dedupeCap = 500,
  })  : _source = source,
        _cursor = cursor ?? MemoryCursorStore(),
        _sleep = sleep ?? _defaultSleep,
        _dedupeCap = dedupeCap;

  final ReplySource _source;
  final CursorStore _cursor;
  final Future<void> Function(Duration d, Future<void> wake) _sleep;
  final int wait;
  final Duration maxBackoff;
  final Duration probeEvery;
  final int _dedupeCap;

  final StreamController<ReplyEvent> _out = StreamController<ReplyEvent>.broadcast();

  /// Every new event, once.
  Stream<ReplyEvent> get events => _out.stream;

  final ValueNotifier<FeedAvailability> availability = ValueNotifier<FeedAvailability>(FeedAvailability.unknown);
  bool get live => availability.value == FeedAvailability.live;

  final Set<String> _seen = <String>{};
  final List<String> _seenOrder = <String>[];
  int? _after;
  int _holders = 0;
  int _run = 0;
  Completer<void>? _stop;

  /// Failures in a row (drives the backoff).
  int _failures = 0;

  @visibleForTesting
  int? get cursor => _after;

  static Future<void> _defaultSleep(Duration d, Future<void> wake) =>
      Future.any(<Future<void>>[Future<void>.delayed(d), wake]);

  void acquire() {
    if (_holders++ == 0) unawaited(_loop());
  }

  void release() {
    if (_holders == 0) return;
    if (--_holders == 0) {
      _run++;
      final Completer<void>? s = _stop;
      _stop = null;
      if (s != null && !s.isCompleted) s.complete();
    }
  }

  /// The delay after [failures] failures in a row.
  Duration backoff(int failures) {
    if (failures <= 0) return Duration.zero;
    final int ms = 1000 * (1 << (failures - 1).clamp(0, 16));
    return Duration(milliseconds: ms.clamp(0, maxBackoff.inMilliseconds));
  }

  bool _fresh(ReplyEvent e) {
    if (_seen.contains(e.dedupeKey)) return false;
    _seen.add(e.dedupeKey);
    _seenOrder.add(e.dedupeKey);
    while (_seenOrder.length > _dedupeCap) {
      _seen.remove(_seenOrder.removeAt(0));
    }
    return true;
  }

  Future<void> _loop() async {
    final int run = ++_run;
    final Completer<void> stop = _stop = Completer<void>();
    bool alive() => run == _run && _holders > 0;
    _after ??= await _cursor.read();
    while (alive()) {
      final int? after = _after;
      ReplyPage? page;
      try {
        // Without a cursor: where the server is now, without waiting.
        page = await _source.fetch(after: after ?? 0, wait: after == null ? 0 : wait, cancel: stop.future);
      } catch (_) {
        if (!alive()) return;
        _failures++;
        await _sleep(backoff(_failures), stop.future);
        continue;
      }
      if (!alive()) return;
      if (page == null) {
        availability.value = FeedAvailability.unsupported;
        _failures = 0;
        await _sleep(probeEvery, stop.future);
        continue;
      }
      _failures = 0;
      availability.value = FeedAvailability.live;
      if (after == null || page.seq < after) {
        // First run, or the server restarted: follow it from its present.
        _after = page.seq;
        for (final ReplyEvent e in page.events) {
          _fresh(e);
        }
        await _cursor.write(page.seq);
        continue;
      }
      final List<ReplyEvent> sorted = <ReplyEvent>[...page.events]..sort((ReplyEvent a, ReplyEvent b) => a.seq.compareTo(b.seq));
      int next = after;
      for (final ReplyEvent e in sorted) {
        if (e.seq <= after) continue;
        if (e.seq > next) next = e.seq;
        if (_fresh(e)) _out.add(e);
      }
      if (page.seq > next) next = page.seq;
      if (next != after) {
        _after = next;
        await _cursor.write(next);
      } else if (page.events.isEmpty && wait == 0) {
        // A server that answers at once: do not spin.
        await _sleep(const Duration(seconds: 2), stop.future);
      }
    }
  }

  void dispose() {
    _holders = 0;
    _run++;
    final Completer<void>? s = _stop;
    if (s != null && !s.isCompleted) s.complete();
    unawaited(_out.close());
    availability.dispose();
  }

  static ReplyFeed? _shared;

  /// The app's feed over the paired desktop, created on first use.
  static ReplyFeed get shared => _shared ??= ReplyFeed(
        source: ApiReplySource(() => sl.maybe<Connection>()?.api),
        cursor: FileCursorStore(
          () async => '${(await getApplicationSupportDirectory()).path}/reply_feed.json',
          () => sl.maybe<Connection>()?.api?.server.baseUri.toString() ?? '',
        ),
      );

  @visibleForTesting
  static set shared(ReplyFeed? f) => _shared = f;
}
