import 'dart:async';

import '../../core/api/api_client.dart';
import '../../core/connection.dart';
import '../../core/locator.dart';
import '../../core/models/session_feed.dart';
import '../../core/platform/native_channel.dart';
import '../../ui/palettes.dart';
import 'call_engine.dart';
import 'call_ports_live.dart';

/// Shared coordinator between the phone's `CallScreen` and Android Auto's
/// native `ComandosCarAppService` (`androidx.car.app`).
///
/// Registered in `bootstrap()` so tapping ComandOS on the truck's Android Auto
/// screen works even when the phone is locked (headless `watchMain` boot).
class CarAutoBridge {
  CarAutoBridge._();

  static final CarAutoBridge instance = CarAutoBridge._();

  CallEngine? _engine;
  bool _startedFromCar = false;
  bool _registered = false;
  DateTime? _lastPrefsSync;
  String? _lastPushedSig;

  CallEngine? get activeEngine => _engine;

  /// Cleanly hangs up any active Modo Auto call (used when the user taps
  /// «Leer» in chat so Telecom/HFP releases before media playback).
  Future<void> hangUpActive() => _tearDownCurrent();

  void register() {
    if (_registered) return;
    _registered = true;
    final NativeChannel ch = NativeChannel.instance;
    ch.onCarListSessions = _listSessions;
    ch.onCarStartCall = _startFromCar;
    ch.onCarCallAction = _handleCarAction;
    DesktopPaletteController.instance.addListener(_pushTheme);
    _pushTheme();
    unawaited(_syncServerTheme());
    unawaited(_pushInactive(ended: false));
  }

  void _pushTheme() {
    final DesktopPalette p = DesktopPaletteController.instance.value;
    unawaited(NativeChannel.instance.pushCarTheme(<String, Object?>{
      'id': p.id,
      'bg': colorToHex(p.bg),
      'panel': colorToHex(p.panel),
      'line': colorToHex(p.line),
      'text': colorToHex(p.text),
      'dim': colorToHex(p.dim),
      'brand': colorToHex(p.brand),
      'waiting': colorToHex(p.waiting),
      'done': colorToHex(p.done),
      'working': colorToHex(p.working),
      'err': colorToHex(p.err),
    }));
  }

  Future<void> _syncServerTheme() async {
    final DateTime now = DateTime.now();
    if (_lastPrefsSync != null && now.difference(_lastPrefsSync!).inSeconds < 15) return;
    final ComandosApi? api = sl.maybe<Connection>()?.api;
    if (api == null) return;
    _lastPrefsSync = now;
    try {
      final ApiResponse r = await api.request('GET', '/prefs', timeout: const Duration(seconds: 4));
      if (r.ok && r.json is Map<String, Object?>) {
        DesktopPaletteController.instance.applyServerPrefs(r.json! as Map<String, Object?>);
        _pushTheme();
      }
    } catch (_) {}
  }

  Future<List<Map<String, String>>> _listSessions() async {
    unawaited(_syncServerTheme());
    final Connection? conn = sl.maybe<Connection>();
    final ComandosApi? api = conn?.api;
    if (api == null) return const <Map<String, String>>[];
    try {
      final SessionFeed feed = await api.sessionFeed();
      final List<SessionSummary> items = List<SessionSummary>.of(feed.sessions);
      items.sort((SessionSummary a, SessionSummary b) {
        int rank(SessionSummary s) {
          if (s.state == SessionState.ask) return 0;
          if (s.unread) return 1;
          if (s.state == SessionState.work) return 2;
          return 3;
        }

        final int r = rank(a).compareTo(rank(b));
        if (r != 0) return r;
        return b.ts.compareTo(a.ts);
      });
      return <Map<String, String>>[
        for (final SessionSummary s in items)
          <String, String>{
            'session': s.session,
            'title': s.label.isNotEmpty ? s.label : s.session,
            if (s.pane != null && s.pane!.isNotEmpty) 'pane': s.pane!,
            'agent': s.agent,
            'state': s.state.name,
            'unread': s.unread ? '1' : '0',
            if (s.ask != null && s.ask!.question.trim().isNotEmpty)
              'askQuestion': s.ask!.question.trim(),
            'subtitle': _sessionSubtitle(s),
          },
      ];
    } catch (_) {
      return const <Map<String, String>>[];
    }
  }

  String _sessionSubtitle(SessionSummary s) {
    final String stateLabel = switch (s.state) {
      SessionState.ask => 'Permiso pendiente',
      SessionState.limit => 'Límite alcanzado',
      SessionState.work => 'Pensando…',
      SessionState.idle => s.unread ? 'Respuesta nueva' : 'Lista',
    };
    final String who = s.agent.isNotEmpty ? s.agent : 'IA';
    final String preview = (s.ask?.question ?? s.reply).replaceAll(RegExp(r'\s+'), ' ').trim();
    if (preview.isEmpty) return '$stateLabel · $who';
    final String clip = preview.length > 56 ? '${preview.substring(0, 55)}…' : preview;
    return '$stateLabel · $who · $clip';
  }

  Future<bool> _startFromCar({
    required String session,
    required String title,
    String? pane,
  }) async {
    if (session.isEmpty) return false;
    final CallEngine? cur = _engine;
    if (cur != null && cur.state != CallState.ended) {
      if (cur.session == session && cur.pane == pane) {
        _pushState(cur);
        return true;
      }
      await _tearDownCurrent();
    }
    _startedFromCar = true;
    final CallEngine eng = await createLiveCallEngine(
      session: session,
      sessionTitle: title,
      pane: pane,
    );
    _attachEngine(eng);
    final bool ok = await eng.start();
    _pushState(eng);
    return ok;
  }

  /// Called by phone `CallScreen`: attaches to an already-active call for the
  /// same session (e.g. started from Android Auto), or starts a new one.
  Future<CallEngine> attachOrStart({
    required String session,
    required String sessionTitle,
    String? pane,
  }) async {
    final CallEngine? cur = _engine;
    if (cur != null && cur.state != CallState.ended) {
      if (cur.session == session && cur.pane == pane) {
        _pushState(cur);
        return cur;
      }
      await _tearDownCurrent();
    }
    _startedFromCar = false;
    final CallEngine eng = await createLiveCallEngine(
      session: session,
      sessionTitle: sessionTitle,
      pane: pane,
    );
    _attachEngine(eng);
    await eng.start();
    _pushState(eng);
    return eng;
  }

  /// Called when phone `CallScreen` is disposed. If the call was started from
  /// the phone (not Android Auto) and is still live, ends and disposes it.
  void detachPhoneUi(CallEngine eng) {
    if (_engine != eng) {
      eng.dispose();
      return;
    }
    if (eng.state == CallState.ended) {
      _clearEngine(eng, ended: true);
      return;
    }
    if (!_startedFromCar) {
      unawaited(_tearDownCurrent());
    }
  }

  Future<bool> _handleCarAction(String action) async {
    final CallEngine? eng = _engine;
    if (eng == null || eng.state == CallState.ended) return false;
    switch (action) {
      case 'send':
        unawaited(eng.sendDraftNow());
        return true;
      case 'repeat':
        unawaited(eng.repeatLastReply(full: false));
        return true;
      case 'interrupt':
        unawaited(eng.interruptSpeech());
        return true;
      case 'approve':
        unawaited(eng.answerActiveAsk(approve: true));
        return true;
      case 'reject':
        unawaited(eng.answerActiveAsk(approve: false));
        return true;
      case 'hangup':
        await _tearDownCurrent();
        return true;
      default:
        return false;
    }
  }

  void _attachEngine(CallEngine eng) {
    _engine = eng;
    eng.addListener(_onEngineChanged);
  }

  void _onEngineChanged() {
    final CallEngine? eng = _engine;
    if (eng == null) return;
    if (eng.state == CallState.ended) {
      _clearEngine(eng, ended: true);
    } else {
      _pushState(eng);
    }
  }

  Future<void> _tearDownCurrent() async {
    final CallEngine? eng = _engine;
    if (eng == null) return;
    _engine = null;
    _startedFromCar = false;
    eng.removeListener(_onEngineChanged);
    try {
      await eng.hangUp();
    } catch (_) {}
    eng.dispose();
    await _pushInactive(ended: true);
  }

  void _clearEngine(CallEngine eng, {required bool ended}) {
    if (_engine == eng) {
      _engine = null;
      _startedFromCar = false;
    }
    eng.removeListener(_onEngineChanged);
    // Defer disposal slightly so CallScreen can observe CallState.ended and pop.
    Future<void>.delayed(const Duration(milliseconds: 800), () {
      try {
        eng.dispose();
      } catch (_) {}
    });
    unawaited(_pushInactive(ended: ended));
  }

  void _pushState(CallEngine eng) {
    final bool active = eng.state != CallState.ended && eng.state != CallState.idle;
    final String sig =
        '$active|${eng.state.name}|${eng.session}|${eng.sessionTitle}|${eng.pane ?? ''}|${eng.statusDetail}|${eng.route}|${eng.draftText}|${eng.lastSpokenPreview ?? ''}|${eng.activeAsk?.question ?? ''}|${eng.errorBanner ?? ''}';
    if (sig == _lastPushedSig) return;
    _lastPushedSig = sig;
    unawaited(NativeChannel.instance.pushCarCallState(<String, Object?>{
      'active': active,
      'ended': eng.state == CallState.ended,
      'session': eng.session,
      'sessionTitle': eng.sessionTitle,
      if (eng.pane != null) 'pane': eng.pane,
      'state': eng.state.name,
      'detail': eng.statusDetail,
      'route': eng.route,
      'draft': eng.draftText,
      'preview': eng.lastSpokenPreview ?? '',
      'askText': eng.activeAsk?.question ?? '',
      'error': eng.errorBanner ?? '',
    }));
  }

  Future<void> _pushInactive({required bool ended}) {
    _lastPushedSig = 'inactive|$ended';
    return NativeChannel.instance.pushCarCallState(<String, Object?>{
      'active': false,
      'ended': ended,
    });
  }
}
