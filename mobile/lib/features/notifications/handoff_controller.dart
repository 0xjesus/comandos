import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../core/api/api_client.dart';
import '../../core/api/api_errors.dart';
import '../../core/connection.dart';
import '../../core/locator.dart';
import '../../core/polling/app_visibility.dart';
import '../../core/util/clock.dart';
import 'handoff_job.dart';

/// What `POST /api/session/handoff-terminate` answered. The job itself (when
/// there is one) lives in [HandoffController.listenableFor]: a surface only
/// needs this to know whether its tap went through.
sealed class HandoffStartResult {
  const HandoffStartResult();

  /// A job runs or ended well: there is nothing to ask the person again.
  bool get accepted => this is HandoffStarted || this is HandoffAttached || this is HandoffAlreadyDone;
}

/// A new job runs on the desktop.
final class HandoffStarted extends HandoffStartResult {
  const HandoffStarted(this.job);
  final HandoffJob job;
}

/// A job already ran for that pane: this request watches the same one.
final class HandoffAttached extends HandoffStartResult {
  const HandoffAttached(this.job);
  final HandoffJob job;
}

/// Nothing new was started and nothing is left to watch: the pane's handoff
/// ended moments ago, or the desktop has no jobs and answered at the end.
final class HandoffAlreadyDone extends HandoffStartResult {
  const HandoffAlreadyDone(this.job);
  final HandoffJob job;
}

/// 409 `busy_children`: the one answer that offers «Forzar».
final class HandoffBusyChildren extends HandoffStartResult {
  const HandoffBusyChildren(this.children, this.message);
  final List<String> children;
  final String message;
}

/// Any other refusal, shown as the server wrote it.
final class HandoffRejected extends HandoffStartResult {
  const HandoffRejected(this.code, this.message);
  final String code;
  final String message;
}

/// What `POST /api/session/exit-pane` answered, with `ok` read from the body.
@immutable
class HandoffExitResult {
  const HandoffExitResult.ok({this.closedPane = false, this.closedTab = false})
      : ok = true,
        code = '',
        message = '';
  const HandoffExitResult.failed(this.code, this.message)
      : ok = false,
        closedPane = false,
        closedTab = false;

  final bool ok;
  final String code;
  final String message;
  final bool closedPane;
  final bool closedTab;
}

/// The one owner of handoff / exit requests and of their state, per pane.
///
/// * every surface of a pane listens to that pane's key only
///   ([listenableFor]); nothing here notifies the shell;
/// * the request belongs to this object, not to the widget that was tapped:
///   its answer is applied to the key it left with, whatever is on screen by
///   then;
/// * while a job of the server is running, one periodic timer asks
///   `GET /api/session/handoff-status` for those keys. No running job, no
///   timer. Hidden app, no timer.
class HandoffController {
  HandoffController(
    this._api, {
    ValueListenable<bool>? visibility,
    NowMs now = systemNowMs,
    this.pollInterval = const Duration(milliseconds: 500),
    this.forceWindow = const Duration(seconds: 10),
    this.staleAfter = const Duration(seconds: 20),
    this.localDoneTtl = const Duration(seconds: 8),
  })  : _visibility = visibility,
        _now = now;

  /// The app's instance, made on first use where nothing registered one.
  static HandoffController get shared {
    final HandoffController? registered = sl.maybe<HandoffController>();
    if (registered != null) return registered;
    final HandoffController made = HandoffController(
      () => sl.maybe<Connection>()?.api,
      visibility: sl.maybe<AppVisibility>(),
    );
    sl.register<HandoffController>(made);
    return made;
  }

  static const String _route = '/api/session/handoff-terminate';
  static const Duration _startTimeout = Duration(seconds: 45);
  static const Duration _statusTimeout = Duration(seconds: 5);

  final ComandosApi? Function() _api;
  final ValueListenable<bool>? _visibility;
  final NowMs _now;

  final Duration pollInterval;

  /// How long a `busy_children` answer keeps «Forzar» on offer.
  final Duration forceWindow;

  /// A running job nobody could be asked about for this long stops being
  /// shown as running (the desktop may be off): the pane unlocks.
  final Duration staleAfter;

  /// How long the «Listo» of a desktop without jobs stays.
  final Duration localDoneTtl;

  final Map<String, _Slot> _slots = <String, _Slot>{};
  static final ValueNotifier<HandoffJob?> _none = ValueNotifier<HandoffJob?>(null);

  Timer? _poll;
  bool _roundInFlight = false;

  /// The app's visibility is only listened to while a job is being polled:
  /// at rest this object holds no listener and no timer anywhere.
  bool _watching = false;
  bool _visible = true;
  bool _disposed = false;

  /// True while the status timer exists. For tests and for the budget: it
  /// must be false whenever no job of the server is running.
  bool get isPolling => _poll != null;

  /// Panes this object holds anything for.
  int get entryCount => _slots.length;

  /// The job of one pane; null when it has none. Stable while the pane has a
  /// job or a listener.
  ValueListenable<HandoffJob?> listenableFor(String session, String pane) {
    if (_disposed || session.isEmpty || pane.isEmpty) return _none;
    return _slot(handoffKey(session, pane)).notifier;
  }

  HandoffJob? jobFor(String session, String pane) => _slots[handoffKey(session, pane)]?.notifier.value;

  // ---- Requests ------------------------------------------------------------

  /// Starts (or joins) the handoff of [pane]. [force] is only sent while this
  /// very pane holds a fresh `busy_children` answer: a stale or foreign
  /// «Forzar» never leaves this device.
  Future<HandoffStartResult> start(
    String session,
    String pane, {
    bool reopen = true,
    bool force = false,
    String? goal,
    ComandosApi? api,
  }) {
    if (_disposed) return Future<HandoffStartResult>.value(const HandoffRejected('disposed', ''));
    if (session.isEmpty || pane.isEmpty) {
      return Future<HandoffStartResult>.value(
        const HandoffRejected('bad_request', 'No sé a qué pane hacerle el handoff.'),
      );
    }
    final _Slot slot = _slot(handoffKey(session, pane));
    final Future<HandoffStartResult>? pending = slot.pendingStart;
    if (pending != null) return pending;
    final HandoffJob? cur = slot.notifier.value;
    if (slot.requests > 0) {
      return Future<HandoffStartResult>.value(
        const HandoffRejected('client_busy', 'Ya hay una acción en curso en este pane.'),
      );
    }
    if (cur != null && cur.isActive && !cur.local) {
      return Future<HandoffStartResult>.value(HandoffAttached(cur));
    }
    final bool sendForce = force && (cur?.forceOffered ?? false);
    final ComandosApi? client = api ?? _api();
    if (client == null) {
      const String msg = 'Sin conexión con tu equipo. Revisa el vínculo.';
      _setLocal(
        slot,
        HandoffJob.localError(
          session: session,
          pane: pane,
          kind: 'handoff',
          nowMs: _now(),
          code: HandoffCodes.noConnection,
          message: msg,
        ),
      );
      return Future<HandoffStartResult>.value(const HandoffRejected(HandoffCodes.noConnection, msg));
    }
    slot.api = api;
    _setLocal(
      slot,
      HandoffJob.localPending(
        session: session,
        pane: pane,
        kind: 'handoff',
        nowMs: _now(),
        reopen: reopen,
        force: sendForce,
      ),
    );
    final Future<HandoffStartResult> run =
        _start(slot, client, session, pane, reopen: reopen, force: sendForce, goal: goal);
    slot.pendingStart = run;
    return run;
  }

  Future<HandoffStartResult> _start(
    _Slot slot,
    ComandosApi client,
    String session,
    String pane, {
    required bool reopen,
    required bool force,
    String? goal,
  }) async {
    slot.requests++;
    try {
      final ApiResponse r;
      try {
        r = await client.request(
          'POST',
          _route,
          body: <String, Object?>{
            'session': session,
            'pane': pane,
            'reopen': reopen,
            if (force) 'force': true,
            if (goal != null && goal.trim().isNotEmpty) 'goal': goal.trim(),
            'async': true,
          },
          timeout: _startTimeout,
        );
      } on ApiException catch (e) {
        return _lost(slot, session, pane, 'handoff', e.userMessage, reopen: reopen);
      } catch (_) {
        return _lost(slot, session, pane, 'handoff', 'No se pudo pedir el handoff.', reopen: reopen);
      }
      if (_disposed) return const HandoffRejected('disposed', '');
      final Map<String, Object?> body = r.map;
      final HandoffJob? job = HandoffJob.tryParse(body['job'], session: session, pane: pane);
      if (r.ok && body['ok'] != false) {
        if (job != null) {
          _applyServer(slot, job, fromRequest: true);
          final HandoffJob shown = slot.notifier.value ?? job;
          if (body['alreadyDone'] == true) return HandoffAlreadyDone(shown);
          if (body['attached'] == true) return HandoffAttached(shown);
          return HandoffStarted(shown);
        }
        // A desktop without jobs: it answered when everything was over.
        final HandoffJob done = HandoffJob.localDone(
          session: session,
          pane: pane,
          kind: 'handoff',
          nowMs: _now(),
          detail: reopen ? 'Handoff guardado y sesión reiniciada limpia' : 'Handoff guardado y sesión terminada',
          handoffId: _text(body['handoffId']),
          handoffPath: _text(body['handoffPath']),
          closed: body['closed'] == true,
          reopened: body['reopened'] == true,
        );
        _setLocal(slot, done);
        return HandoffAlreadyDone(done);
      }
      final String code = r.code ?? '';
      final String message = _errorText(r, 'No se pudo hacer el handoff (${r.status}).');
      if (job != null) {
        // The synchronous answer of a job that failed: the job says it all.
        _applyServer(slot, job, fromRequest: true);
        return HandoffRejected(code, message);
      }
      final bool busy = r.status == 409 &&
          (code == HandoffCodes.busyChildren || (code.isEmpty && body['busy'] == true));
      if (busy) {
        final List<String> children = <String>[
          for (final Object? c in body['activeChildren'] is List ? body['activeChildren']! as List<Object?> : const <Object?>[])
            if (c is String && c.trim().isNotEmpty) c.trim() else if (c is Map) _childLabel(c),
        ]..removeWhere((String c) => c.isEmpty);
        final bool offered = _setLocalError(
          slot,
          HandoffJob.localError(
            session: session,
            pane: pane,
            kind: 'handoff',
            nowMs: _now(),
            code: HandoffCodes.busyChildren,
            message: message,
            reopen: reopen,
            forceOffered: true,
            activeChildren: children,
          ),
        );
        if (offered) {
          slot.forceTimer = Timer(forceWindow, () => _lapseForce(slot));
        }
        return HandoffBusyChildren(children, message);
      }
      _setLocalError(
        slot,
        HandoffJob.localError(
          session: session,
          pane: pane,
          kind: 'handoff',
          nowMs: _now(),
          code: code,
          message: message,
          reopen: reopen,
        ),
      );
      return HandoffRejected(code, message);
    } finally {
      slot.requests--;
      slot.pendingStart = null;
      _syncTimer();
    }
  }

  /// `retry`, `force_close` or `dismiss` on the job [jobId] of [pane]. Null
  /// when it went through, else what to tell the person.
  Future<String?> act(String session, String pane, String action, String jobId, {ComandosApi? api}) async {
    if (_disposed || session.isEmpty || pane.isEmpty) return null;
    final String key = handoffKey(session, pane);
    final _Slot? slot = _slots[key];
    final HandoffJob? cur = slot?.notifier.value;
    if (slot == null || cur == null) return null;
    if (action == 'dismiss' && (cur.local || cur.isDone)) {
      // Nothing of the server to dismiss: the notice is only on this device.
      if (cur.isActive) return 'Esa acción sigue en curso.';
      _clear(slot, hide: cur);
      return null;
    }
    if (cur.local || cur.id != jobId || !cur.isError) return 'Ese aviso ya cambió. Mira el estado actual.';
    if (action != 'dismiss' && !cur.can(action)) return 'Esa acción ya no está disponible.';
    if (slot.requests > 0) return 'Ya hay una acción en curso en este pane.';
    final ComandosApi? client = api ?? slot.api ?? _api();
    if (client == null) return 'Sin conexión con tu equipo. Revisa el vínculo.';
    slot.requests++;
    if (action != 'dismiss') {
      // Lock every surface while the desktop takes the job up again.
      slot.hide(cur);
      _set(
        slot,
        HandoffJob.localPending(
          session: session,
          pane: pane,
          kind: cur.kind,
          nowMs: _now(),
          reopen: cur.reopen,
          force: action == 'force_close',
          after: cur,
        ),
      );
    }
    try {
      final ApiResponse r;
      try {
        r = await client.request(
          'POST',
          _route,
          body: <String, Object?>{'session': session, 'pane': pane, 'action': action, 'jobId': jobId},
          timeout: ApiTimeouts.send,
        );
      } on ApiException catch (e) {
        _restore(slot, cur);
        unawaited(_refresh(key));
        return e.userMessage;
      } catch (_) {
        _restore(slot, cur);
        return 'No se pudo completar la acción.';
      }
      if (_disposed) return null;
      final Map<String, Object?> body = r.map;
      if (r.ok && body['ok'] != false) {
        final HandoffJob? job = HandoffJob.tryParse(body['job'], session: session, pane: pane);
        if (job != null) {
          _applyServer(slot, job, fromRequest: true);
        } else if (action == 'dismiss') {
          _clear(slot, hide: cur);
        } else {
          // Accepted without a job in the answer: the status says the rest.
          _restore(slot, cur);
          unawaited(_refresh(key));
        }
        return null;
      }
      final String code = r.code ?? '';
      if (code == 'job_not_found' || r.status == 404) {
        // The desktop no longer has it (the pane died, or it was dismissed
        // elsewhere): the notice must not stay stuck here.
        final HandoffJob? now = slot.notifier.value;
        if (now == null || now.local || now.id == cur.id) _clear(slot, hide: cur);
        unawaited(_refresh(key));
        return action == 'dismiss' ? null : _errorText(r, 'Ese aviso ya no existe en tu equipo.');
      }
      _restore(slot, cur);
      return _errorText(r, 'No se pudo completar la acción (${r.status}).');
    } finally {
      slot.requests--;
      _syncTimer();
    }
  }

  /// `POST /api/session/exit-pane`. Success is `ok == true` in the body with
  /// the agent really gone, not the HTTP status.
  Future<HandoffExitResult> exitPane(
    String session,
    String pane, {
    required bool closeTerminal,
    ComandosApi? api,
  }) async {
    if (_disposed) return const HandoffExitResult.failed('disposed', '');
    if (session.isEmpty || pane.isEmpty) {
      return const HandoffExitResult.failed('bad_request', 'No sé qué pane terminar.');
    }
    final String key = handoffKey(session, pane);
    final _Slot slot = _slot(key);
    final HandoffJob? cur = slot.notifier.value;
    if (slot.requests > 0 || (cur != null && cur.isActive)) {
      return const HandoffExitResult.failed('handoff_in_progress', 'Ya hay una operación en curso en este pane.');
    }
    final ComandosApi? client = api ?? _api();
    if (client == null) {
      const String msg = 'Sin conexión con tu equipo. Revisa el vínculo.';
      _setLocal(
        slot,
        HandoffJob.localError(
          session: session,
          pane: pane,
          kind: 'exit',
          nowMs: _now(),
          code: HandoffCodes.noConnection,
          message: msg,
        ),
      );
      return const HandoffExitResult.failed(HandoffCodes.noConnection, msg);
    }
    slot.api = api;
    slot.requests++;
    _setLocal(slot, HandoffJob.localPending(session: session, pane: pane, kind: 'exit', nowMs: _now()));
    try {
      final ApiResponse r;
      try {
        r = await client.request(
          'POST',
          '/api/session/exit-pane',
          body: <String, Object?>{'session': session, 'pane': pane, 'closeTerminal': closeTerminal},
          timeout: _startTimeout,
        );
      } on ApiException catch (e) {
        _lost(slot, session, pane, 'exit', e.userMessage);
        return HandoffExitResult.failed(HandoffCodes.network, e.userMessage);
      } catch (_) {
        const String msg = 'No se pudo terminar el pane.';
        _lost(slot, session, pane, 'exit', msg);
        return const HandoffExitResult.failed(HandoffCodes.network, msg);
      }
      if (_disposed) return const HandoffExitResult.failed('disposed', '');
      final Map<String, Object?> body = r.map;
      final HandoffJob? job = HandoffJob.tryParse(body['job'], session: session, pane: pane);
      // An older desktop answered `ok: true` with `exited: false` when the
      // agent did not close: that is not a success.
      if (r.ok && body['ok'] == true && body['exited'] != false) {
        if (job != null) {
          _applyServer(slot, job, fromRequest: true);
        } else {
          _setLocal(
            slot,
            HandoffJob.localDone(
              session: session,
              pane: pane,
              kind: 'exit',
              nowMs: _now(),
              detail: closeTerminal ? 'Sesión terminada y terminal cerrada' : 'Sesión terminada · terminal libre',
              closed: true,
            ),
          );
        }
        return HandoffExitResult.ok(
          closedPane: body['closedPane'] == true,
          closedTab: body['closedTab'] == true,
        );
      }
      final String code = r.code ?? '';
      final String message = _errorText(
        r,
        !r.ok
            ? 'No se pudo terminar el pane (${r.status}).'
            : (body['exited'] == false
                ? 'El agente no cerró. Sigue abierto en el pane.'
                : 'Respuesta inesperada de tu equipo.'),
      );
      if (job != null) {
        _applyServer(slot, job, fromRequest: true);
      } else {
        _setLocalError(
          slot,
          HandoffJob.localError(
            session: session,
            pane: pane,
            kind: 'exit',
            nowMs: _now(),
            code: code,
            message: message,
          ),
        );
      }
      // A handoff runs there: show it instead of this refusal.
      if (code == 'handoff_in_progress') unawaited(_refresh(key));
      return HandoffExitResult.failed(code, message);
    } finally {
      slot.requests--;
      _syncTimer();
    }
  }

  /// Withdraws the «Forzar» offer of [pane] (another confirmation was armed
  /// there). The refusal stays on screen.
  void disarmForce(String session, String pane) {
    final _Slot? slot = _slots[handoffKey(session, pane)];
    if (slot != null) _lapseForce(slot);
  }

  // ---- Feed ----------------------------------------------------------------

  /// `handoffJobs[]` of one `/session-feed` answer (empty for a desktop that
  /// does not send it). Per job the greater `seq` wins and older news is
  /// ignored. A «Listo» the feed no longer lists is over: its entry goes.
  /// Errors stay until dismissed.
  void mergeFeed(List<Object?> handoffJobs) {
    if (_disposed) return;
    final Set<String> listed = <String>{};
    final Set<String> ids = <String>{};
    for (final Object? raw in handoffJobs) {
      final HandoffJob? job = HandoffJob.tryParse(raw);
      if (job == null) continue;
      listed.add(job.key);
      if (job.id.isNotEmpty) ids.add(job.id);
      _applyServer(_slot(job.key), job);
    }
    final int now = _now();
    for (final MapEntry<String, _Slot> e in _slots.entries.toList(growable: false)) {
      final _Slot slot = e.value;
      if (slot.hiddenId.isNotEmpty && !ids.contains(slot.hiddenId)) slot.unhide();
      final HandoffJob? cur = slot.notifier.value;
      if (cur != null && cur.isDone && slot.requests == 0) {
        final bool over = cur.local ? now - cur.phaseAtMs >= localDoneTtl.inMilliseconds : !listed.contains(e.key);
        if (over) _set(slot, null);
      } else if (cur != null &&
          cur.local &&
          cur.error?.code == HandoffCodes.unreachable &&
          slot.requests == 0 &&
          !listed.contains(e.key)) {
        // The desktop answers again and lists no job for this pane: the
        // «it goes on over there» notice has nothing left to stand for.
        _set(slot, null);
      }
      _dropIfIdle(e.key, slot);
    }
    _syncTimer();
  }

  /// Forgets everything (the pairing changed: those panes were another
  /// desktop's).
  void reset() {
    if (_disposed) return;
    for (final MapEntry<String, _Slot> e in _slots.entries.toList(growable: false)) {
      e.value
        ..forceTimer?.cancel()
        ..forceTimer = null
        ..unhide()
        ..api = null;
      e.value.notifier.value = null;
      _dropIfIdle(e.key, e.value);
    }
    _syncTimer();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _poll?.cancel();
    _poll = null;
    if (_watching) _visibility?.removeListener(_onVisibility);
    _watching = false;
    for (final _Slot slot in _slots.values) {
      slot.forceTimer?.cancel();
      slot.notifier.dispose();
    }
    _slots.clear();
    if (identical(sl.maybe<HandoffController>(), this)) sl.unregister<HandoffController>();
  }

  // ---- State ---------------------------------------------------------------

  _Slot _slot(String key) => _slots.putIfAbsent(key, () => _Slot(_now()));

  void _set(_Slot slot, HandoffJob? job) {
    slot.forceTimer?.cancel();
    slot.forceTimer = null;
    slot.notifier.value = job;
  }

  /// Shows a client-side job; the server job it replaces (if any) is not
  /// taken back from an older feed.
  void _setLocal(_Slot slot, HandoffJob job) {
    final HandoffJob? cur = slot.notifier.value;
    if (cur != null && !cur.local) slot.hide(cur);
    _set(slot, job);
  }

  /// Like [_setLocal], unless a job of the server started running meanwhile:
  /// that one is the truth. False when the refusal was not shown.
  bool _setLocalError(_Slot slot, HandoffJob job) {
    final HandoffJob? cur = slot.notifier.value;
    if (cur != null && !cur.local && cur.isActive) return false;
    _setLocal(slot, job);
    return true;
  }

  void _restore(_Slot slot, HandoffJob job) {
    if (_disposed) return;
    final HandoffJob? cur = slot.notifier.value;
    // Only over the placeholder this request put there.
    if (cur != null && !cur.local) return;
    slot.unhide();
    _set(slot, job);
  }

  void _clear(_Slot slot, {required HandoffJob hide}) {
    if (!hide.local) slot.hide(hide);
    _set(slot, null);
    _syncTimer();
  }

  void _lapseForce(_Slot slot) {
    slot.forceTimer?.cancel();
    slot.forceTimer = null;
    if (_disposed) return;
    final HandoffJob? cur = slot.notifier.value;
    if (cur != null && cur.forceOffered) slot.notifier.value = cur.withoutForceOffer();
  }

  /// The request never got an answer: the job may still run on the desktop.
  HandoffRejected _lost(
    _Slot slot,
    String session,
    String pane,
    String kind,
    String message, {
    bool reopen = true,
  }) {
    if (_disposed) return HandoffRejected(HandoffCodes.network, message);
    _setLocalError(
      slot,
      HandoffJob.localError(
        session: session,
        pane: pane,
        kind: kind,
        nowMs: _now(),
        code: HandoffCodes.network,
        message: message,
        reopen: reopen,
      ),
    );
    unawaited(_refresh(handoffKey(session, pane)));
    return HandoffRejected(HandoffCodes.network, message);
  }

  /// Takes [incoming] if it is news for its pane. [fromRequest]: it is the
  /// answer to a request of this very pane, so it also replaces the
  /// placeholder that request put on screen.
  bool _applyServer(_Slot slot, HandoffJob incoming, {bool fromRequest = false}) {
    if (_disposed) return false;
    final HandoffJob? cur = slot.notifier.value;
    if (!_isNews(slot, cur, incoming, fromRequest: fromRequest)) return false;
    final int now = _now();
    final HandoffJob stamped = (cur != null && !cur.local && cur.id == incoming.id && cur.seenAtMs > 0)
        ? incoming.seen(atMs: cur.seenAtMs, elapsedMs: cur.seenElapsedMs)
        : incoming.seen(
            atMs: now,
            elapsedMs: (incoming.startedAtMs > 0 && incoming.phaseAtMs > incoming.startedAtMs)
                ? incoming.phaseAtMs - incoming.startedAtMs
                : 0,
          );
    if (fromRequest) slot.unhide();
    slot.lastAnswerMs = now;
    _set(slot, stamped);
    _syncTimer();
    return true;
  }

  bool _isNews(_Slot slot, HandoffJob? cur, HandoffJob incoming, {required bool fromRequest}) {
    if (!fromRequest && slot.hides(incoming)) return false;
    if (cur == null) return true;
    if (cur.local) {
      if (fromRequest) return true;
      // A request of this pane is in flight: its own answer brings the end.
      if (slot.requests > 0) return incoming.isActive;
      // A refusal the desktop just gave is newer than any «Listo» it lists.
      final String? why = cur.error?.code;
      if (cur.isError && why != HandoffCodes.network && why != HandoffCodes.unreachable && incoming.isDone) {
        return false;
      }
      return true;
    }
    if (incoming.id == cur.id) return incoming.seq > cur.seq;
    if (incoming.startedAtMs != cur.startedAtMs) return incoming.startedAtMs > cur.startedAtMs;
    return cur.isTerminal;
  }

  void _dropIfIdle(String key, _Slot slot) {
    if (slot.notifier.value != null || slot.requests > 0 || slot.hiddenId.isNotEmpty) return;
    if (slot.notifier.listened) return;
    slot.forceTimer?.cancel();
    slot.notifier.dispose();
    _slots.remove(key);
  }

  // ---- Status polling ------------------------------------------------------

  bool _pollable(_Slot slot) {
    final HandoffJob? job = slot.notifier.value;
    return job != null && !job.local && job.isActive;
  }

  void _syncTimer() {
    if (_disposed) return;
    final bool jobs = _slots.values.any(_pollable);
    if (jobs && !_watching) {
      _watching = true;
      _visible = _visibility?.value ?? true;
      _visibility?.addListener(_onVisibility);
    } else if (!jobs && _watching) {
      _watching = false;
      _visibility?.removeListener(_onVisibility);
    }
    final bool need = jobs && _visible;
    if (need && _poll == null) {
      _poll = Timer.periodic(pollInterval, (_) => unawaited(_round()));
    } else if (!need && _poll != null) {
      _poll!.cancel();
      _poll = null;
    }
  }

  /// One status round for every running job. A round still in flight makes
  /// the next tick a no-op: requests never pile up.
  Future<void> _round() async {
    if (_roundInFlight || _disposed || !_visible) return;
    final List<String> keys = <String>[
      for (final MapEntry<String, _Slot> e in _slots.entries)
        if (_pollable(e.value)) e.key,
    ];
    if (keys.isEmpty) {
      _syncTimer();
      return;
    }
    _roundInFlight = true;
    try {
      await Future.wait(<Future<void>>[for (final String k in keys) _refresh(k)]);
    } finally {
      _roundInFlight = false;
      _syncTimer();
    }
  }

  /// Asks the status of one pane and applies it to that pane only.
  Future<void> _refresh(String key) async {
    final _Slot? slot = _slots[key];
    if (slot == null || _disposed) return;
    final ComandosApi? client = slot.api ?? _api();
    final int sep = key.lastIndexOf('|');
    if (client == null || sep <= 0) return;
    final String session = key.substring(0, sep);
    final String pane = key.substring(sep + 1);
    final HandoffJob? asked = slot.notifier.value;
    ApiResponse? r;
    try {
      r = await client.request(
        'GET',
        '/api/session/handoff-status',
        query: <String, String>{'session': session, 'pane': pane},
        timeout: _statusTimeout,
      );
    } on ApiException {
      r = null;
    } catch (_) {
      r = null;
    }
    if (_disposed || !identical(_slots[key], slot)) return;
    _applyStatus(slot, session, pane, asked, r);
    // A pane left without a job and without anyone listening keeps no entry.
    _dropIfIdle(key, slot);
    _syncTimer();
  }

  void _applyStatus(_Slot slot, String session, String pane, HandoffJob? asked, ApiResponse? r) {
    final HandoffJob? cur = slot.notifier.value;
    if (r != null && r.ok) {
      slot.lastAnswerMs = _now();
      final Map<String, Object?> body = r.map;
      final HandoffJob? job = HandoffJob.tryParse(body['job'], session: session, pane: pane);
      if (job != null) {
        _applyServer(slot, job);
      } else if (cur != null && !cur.local && cur.isActive && asked != null && cur.id == asked.id) {
        // The desktop has no job for this pane any more (it died or expired).
        _set(slot, null);
      }
      return;
    }
    if (r != null && r.status == 404 && cur != null && !cur.local && cur.isActive) {
      _set(slot, null);
      return;
    }
    if (cur == null || cur.local || !cur.isActive) return;
    if (_now() - slot.lastAnswerMs < staleAfter.inMilliseconds) return;
    // Nobody answers: stop showing it as running, and stop asking. The feed
    // brings the real state back when the desktop is reachable again.
    _set(
      slot,
      HandoffJob.localError(
        session: session,
        pane: pane,
        kind: cur.kind,
        nowMs: _now(),
        code: HandoffCodes.unreachable,
        message: 'No llego a tu equipo para saber cómo va. La operación sigue allá; '
            'su estado aparece aquí cuando vuelva la conexión.',
        reopen: cur.reopen,
      ),
    );
  }

  void _onVisibility() {
    if (_disposed) return;
    final bool visible = _visibility?.value ?? true;
    if (visible == _visible) return;
    _visible = visible;
    if (!visible) {
      _poll?.cancel();
      _poll = null;
      return;
    }
    // Back on screen: the time away does not count as silence, and the
    // running jobs are asked about right now.
    final int now = _now();
    for (final _Slot slot in _slots.values) {
      slot.lastAnswerMs = now;
    }
    _syncTimer();
    unawaited(_round());
  }

  static String _text(Object? v) => v is String ? v : '';

  /// The server's own `error` text, else the typed message of the status.
  static String _errorText(ApiResponse r, String fallback) {
    final Object? err = r.map['error'];
    if (err is String && err.trim().isNotEmpty) return err.trim();
    if (r.status == 401 || r.status == 403) return exceptionFor(r).userMessage;
    return fallback;
  }

  static String _childLabel(Map<Object?, Object?> c) {
    final Object? name = c['command'] ?? c['cmd'] ?? c['name'];
    final Object? pid = c['pid'];
    if (name is! String || name.trim().isEmpty) return pid == null ? '' : '$pid';
    return pid == null ? name.trim() : '${name.trim()} ($pid)';
  }
}

class _JobNotifier extends ValueNotifier<HandoffJob?> {
  _JobNotifier() : super(null);

  bool get listened => hasListeners;
}

/// What the controller keeps for one pane.
class _Slot {
  _Slot(this.lastAnswerMs);

  final _JobNotifier notifier = _JobNotifier();

  /// The start in flight: a second tap gets the same answer, not a second POST.
  Future<HandoffStartResult>? pendingStart;

  /// POSTs of this pane in flight.
  int requests = 0;

  /// The job of the server a client-side notice replaced: an older feed must
  /// not bring it back.
  String hiddenId = '';
  int hiddenSeq = -1;

  Timer? forceTimer;

  /// When the desktop last said anything about this pane's job.
  int lastAnswerMs;

  /// The client the pane's request went out with (a test's, or null for the
  /// paired one).
  ComandosApi? api;

  void hide(HandoffJob job) {
    hiddenId = job.id;
    hiddenSeq = job.seq;
  }

  void unhide() {
    hiddenId = '';
    hiddenSeq = -1;
  }

  bool hides(HandoffJob job) => hiddenId.isNotEmpty && job.id == hiddenId && job.seq <= hiddenSeq;
}
