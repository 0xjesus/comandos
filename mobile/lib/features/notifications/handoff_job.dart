import 'package:flutter/foundation.dart';

import '../../core/models/json_read.dart';

/// The key every surface of one pane shares: `session|pane`.
String handoffKey(String session, String pane) => '$session|$pane';

/// Phase names of the server's handoff job (see the job contract).
abstract final class HandoffPhases {
  static const String preparing = 'preparing';
  static const String saving = 'saving';
  static const String closing = 'closing';
  static const String cleaning = 'cleaning';
  static const String starting = 'starting';
  static const String sending = 'sending';
  static const String done = 'done';
  static const String error = 'error';

  /// The steps of a full handoff that reopens a clean session.
  static const List<String> full = <String>[preparing, saving, closing, cleaning, starting, sending, done];

  /// What the person reads for [phase]. An unknown phase (a newer server)
  /// reads as work in progress, never as an error.
  static String label(String phase) => switch (phase) {
        preparing => 'Preparando',
        saving => 'Guardando handoff',
        closing => 'Cerrando sesión anterior',
        cleaning => 'Limpiando procesos',
        starting => 'Iniciando sesión 0k',
        sending => 'Enviando handoff',
        done => 'Listo',
        error => 'Error',
        _ => 'En curso',
      };
}

/// Machine codes the client itself gives to an answer that left no job.
abstract final class HandoffCodes {
  /// The one rejection that offers «Forzar».
  static const String busyChildren = 'busy_children';

  /// The request did not reach the desktop, or its answer never came.
  static const String network = 'network';

  /// A running job nobody could be asked about any more: it may still run on
  /// the desktop. A feed that no longer lists it retires the notice.
  static const String unreachable = 'status_unreachable';
  static const String noConnection = 'no_connection';
}

/// `job.error`: why the job stopped, in the server's own words.
@immutable
class HandoffJobError {
  const HandoffJobError({this.code = '', this.message = '', this.phase = ''});

  final String code;

  /// Shown as is: it already says what happened, in Spanish.
  final String message;

  /// The phase that failed.
  final String phase;

  static HandoffJobError? tryParse(Object? json) {
    if (json is String) return json.trim().isEmpty ? null : HandoffJobError(message: json.trim());
    final Map<String, Object?>? m = asMap(json);
    if (m == null) return null;
    return HandoffJobError(
      code: readString(m, 'code'),
      message: readString(m, 'message', readString(m, 'error')).trim(),
      phase: readString(m, 'phase'),
    );
  }
}

/// One handoff (or exit) job of one pane, as the server reports it in
/// `POST /api/session/handoff-terminate`, `GET /api/session/handoff-status`
/// and `handoffJobs[]` of `/session-feed`. Immutable.
///
/// A [local] job never came from the server: it stands for a request in
/// flight, for the final answer of a desktop without jobs, or for a rejection
/// that left no job. It is never polled.
@immutable
class HandoffJob {
  const HandoffJob({
    required this.session,
    required this.pane,
    this.id = '',
    this.kind = 'handoff',
    this.phase = HandoffPhases.preparing,
    this.phases = const <String>[],
    this.step = 0,
    this.seq = 0,
    this.startedAtMs = 0,
    this.phaseAtMs = 0,
    this.harness = '',
    this.reopen = true,
    this.force = false,
    this.handoffId = '',
    this.handoffPath = '',
    this.detail = '',
    this.survivors = const <String>[],
    this.delivery,
    this.closed = false,
    this.reopened = false,
    this.error,
    this.actions = const <String>[],
    this.local = false,
    this.forceOffered = false,
    this.activeChildren = const <String>[],
    this.seenAtMs = 0,
    this.seenElapsedMs = 0,
  });

  final String session;
  final String pane;
  final String id;

  /// `handoff` or `exit`.
  final String kind;
  final String phase;

  /// The exact steps to draw, in order. Empty for a [local] job whose steps
  /// are not known yet.
  final List<String> phases;

  /// 1-based index of [phase] in [phases]; on error, the step that failed.
  /// 0 when unknown.
  final int step;

  /// Grows with every change of the same job: the greater one wins.
  final int seq;
  final int startedAtMs;
  final int phaseAtMs;
  final String harness;
  final bool reopen;
  final bool force;
  final String handoffId;
  final String handoffPath;

  /// Short optional note of the phase, already in Spanish.
  final String detail;

  /// Processes kept alive on purpose (dev servers started by the agent).
  final List<String> survivors;

  /// null, `argv` (confirmed) or `unconfirmed`.
  final String? delivery;
  final bool closed;
  final bool reopened;
  final HandoffJobError? error;

  /// On error: a subset of `retry`, `force_close`, `dismiss`.
  final List<String> actions;

  // ---- Client only --------------------------------------------------------

  final bool local;

  /// The rejection was `busy_children` and its offer is still fresh: the
  /// Handoff key of this pane reads «Forzar». Never true for anything else.
  final bool forceOffered;

  /// `activeChildren` of a `busy_children` rejection.
  final List<String> activeChildren;

  /// This device's clock when it first saw this job, and how long the job had
  /// run by then on the server's clock. The two clocks are never compared.
  final int seenAtMs;
  final int seenElapsedMs;

  String get key => handoffKey(session, pane);
  bool get isExit => kind == 'exit';
  bool get isDone => phase == HandoffPhases.done;
  bool get isError => phase == HandoffPhases.error;
  bool get isTerminal => isDone || isError;

  /// Work in course: every Handoff / Terminar / Cerrar key of the pane is off.
  bool get isActive => !isTerminal;
  bool get deliveryUnconfirmed => delivery == 'unconfirmed';
  bool can(String action) => actions.contains(action);

  /// What the person reads for the current phase.
  String get phaseLabel => HandoffPhases.label(phase);

  int get steps => phases.length;

  /// Whole seconds the job has run. Frozen once it ended.
  int elapsedSeconds(int nowMs) {
    final int ms;
    if (isTerminal && startedAtMs > 0 && phaseAtMs >= startedAtMs) {
      ms = phaseAtMs - startedAtMs;
    } else if (seenAtMs > 0) {
      ms = seenElapsedMs + (isTerminal ? 0 : nowMs - seenAtMs);
    } else {
      ms = 0;
    }
    return ms <= 0 ? 0 : ms ~/ 1000;
  }

  /// Parses the server's `job`. Null when it is not an object or names no
  /// pane ([session] and [pane] fill in for a body that omits them). Missing
  /// or mistyped fields take a default: versions drift.
  static HandoffJob? tryParse(Object? json, {String session = '', String pane = ''}) {
    final Map<String, Object?>? m = asMap(json);
    if (m == null) return null;
    final String s = readString(m, 'session', session);
    final String p = readString(m, 'pane', pane);
    if (s.isEmpty || p.isEmpty) return null;
    final HandoffJobError? error = HandoffJobError.tryParse(m['error']);
    final String kind = readString(m, 'kind', 'handoff');
    String phase = readString(m, 'phase');
    if (phase.isEmpty) phase = error != null ? HandoffPhases.error : HandoffPhases.preparing;
    final List<String> phases = _strings(m['phases']);
    int step = readInt(m, 'step');
    if (step <= 0) {
      final String at = phase == HandoffPhases.error ? (error?.phase ?? '') : phase;
      step = phases.indexOf(at) + 1;
    }
    if (step > phases.length) step = phases.length;
    final Object? delivery = m['delivery'];
    return HandoffJob(
      session: s,
      pane: p,
      id: readString(m, 'id'),
      kind: kind.isEmpty ? 'handoff' : kind,
      phase: phase,
      phases: phases,
      step: step < 0 ? 0 : step,
      seq: readInt(m, 'seq'),
      startedAtMs: readInt(m, 'startedAtMs'),
      phaseAtMs: readInt(m, 'phaseAtMs'),
      harness: readString(m, 'harness'),
      reopen: readBool(m, 'reopen', true),
      force: readBool(m, 'force'),
      handoffId: readString(m, 'handoffId'),
      handoffPath: readString(m, 'handoffPath'),
      detail: readString(m, 'detail').trim(),
      survivors: _strings(m['survivors']),
      delivery: delivery is String && delivery.isNotEmpty ? delivery : null,
      closed: readBool(m, 'closed'),
      reopened: readBool(m, 'reopened'),
      error: error,
      actions: _strings(m['actions']),
    );
  }

  /// A request on its way: every surface of the pane locks at once.
  factory HandoffJob.localPending({
    required String session,
    required String pane,
    required String kind,
    required int nowMs,
    bool reopen = true,
    bool force = false,
    HandoffJob? after,
  }) =>
      HandoffJob(
        session: session,
        pane: pane,
        kind: kind,
        // Taking a failed job up again: it stays on the step it failed at,
        // with the steps it had, so the strip keeps its shape until the
        // desktop answers.
        phase: after != null && after.step > 0 && after.phases.contains(after.error?.phase)
            ? after.error!.phase
            : HandoffPhases.preparing,
        phases: after?.phases ?? const <String>[],
        step: after != null &&
                after.phases.isNotEmpty &&
                (after.step <= 0 || !after.phases.contains(after.error?.phase))
            ? 1
            : (after?.step ?? 0),
        survivors: after?.survivors ?? const <String>[],
        reopen: reopen,
        force: force,
        local: true,
        seenAtMs: nowMs,
      );

  /// The final answer of a desktop without jobs, or of a synchronous route.
  factory HandoffJob.localDone({
    required String session,
    required String pane,
    required String kind,
    required int nowMs,
    String detail = '',
    String handoffId = '',
    String handoffPath = '',
    bool closed = false,
    bool reopened = false,
  }) =>
      HandoffJob(
        session: session,
        pane: pane,
        kind: kind,
        phase: HandoffPhases.done,
        detail: detail,
        handoffId: handoffId,
        handoffPath: handoffPath,
        closed: closed,
        reopened: reopened,
        local: true,
        phaseAtMs: nowMs,
        seenAtMs: nowMs,
      );

  /// A rejection that left no job on the server.
  factory HandoffJob.localError({
    required String session,
    required String pane,
    required String kind,
    required int nowMs,
    required String code,
    required String message,
    bool reopen = true,
    bool forceOffered = false,
    List<String> activeChildren = const <String>[],
  }) =>
      HandoffJob(
        session: session,
        pane: pane,
        kind: kind,
        phase: HandoffPhases.error,
        reopen: reopen,
        error: HandoffJobError(code: code, message: message),
        actions: const <String>['dismiss'],
        local: true,
        forceOffered: forceOffered,
        activeChildren: activeChildren,
        phaseAtMs: nowMs,
        seenAtMs: nowMs,
      );

  /// The same job, stamped with when this device first saw it.
  HandoffJob seen({required int atMs, required int elapsedMs}) => _copy(seenAtMs: atMs, seenElapsedMs: elapsedMs);

  /// The same rejection once its «Forzar» offer lapsed or was withdrawn.
  HandoffJob withoutForceOffer() => forceOffered ? _copy(forceOffered: false) : this;

  HandoffJob _copy({bool? forceOffered, int? seenAtMs, int? seenElapsedMs}) => HandoffJob(
        session: session,
        pane: pane,
        id: id,
        kind: kind,
        phase: phase,
        phases: phases,
        step: step,
        seq: seq,
        startedAtMs: startedAtMs,
        phaseAtMs: phaseAtMs,
        harness: harness,
        reopen: reopen,
        force: force,
        handoffId: handoffId,
        handoffPath: handoffPath,
        detail: detail,
        survivors: survivors,
        delivery: delivery,
        closed: closed,
        reopened: reopened,
        error: error,
        actions: actions,
        local: local,
        forceOffered: forceOffered ?? this.forceOffered,
        activeChildren: activeChildren,
        seenAtMs: seenAtMs ?? this.seenAtMs,
        seenElapsedMs: seenElapsedMs ?? this.seenElapsedMs,
      );

  static List<String> _strings(Object? v) {
    if (v is! List) return const <String>[];
    return <String>[
      for (final Object? e in v)
        if (e is String && e.trim().isNotEmpty) e.trim() else if (e is num) '$e',
    ];
  }

  @override
  String toString() => 'HandoffJob($key $kind $phase seq=$seq${local ? ' local' : ''})';
}
