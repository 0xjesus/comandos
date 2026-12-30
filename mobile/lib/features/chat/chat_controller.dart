import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../core/api/api_client.dart';
import '../../core/api/api_errors.dart';
import '../../core/connection.dart';
import '../../core/models/ask_prompt.dart';
import '../../core/models/transcript.dart';
import '../../core/outbox/message_transport.dart';
import '../../core/outbox/outbox.dart';
import '../../core/polling/poller.dart';
import 'transcript_merge.dart';

/// State of one open chat. Polls `POST /chat/transcript` every 2 s while
/// visible and feeds the outbox the user messages it sees (to settle
/// delivered/uncertain bubbles).
///
/// The poll brings the server's live window. Messages that leave it stay
/// above it, and [loadOlder] brings the page above the oldest one kept, so
/// the whole conversation can be read back; [ChatHistory] bounds how much is
/// kept. Older pages are only ever asked for by [loadOlder], one at a time.
class ChatController extends ChangeNotifier {
  ChatController({
    required this.session,
    String? pane,
    required Connection connection,
    required Outbox outbox,
    int maxRetained = ChatHistory.maxRetainedMobile,
    int maxOlderChars = ChatHistory.maxOlderCharsMobile,
  })  : _pane = pane,
        _connection = connection,
        _outbox = outbox,
        _history = ChatHistory(maxRetained: maxRetained, maxOlderChars: maxOlderChars) {
    _poller = Poller(interval: interval, task: _tick);
  }

  static const Duration interval = Duration(seconds: 2);

  /// How many answers in a row may say «no agent here» before the chat
  /// believes it (the agent restarting or its transcript rotating look the
  /// same for a moment). After that it shows what the server says, as the
  /// web does, instead of an old conversation that no longer moves.
  static const int gapPolls = 2;

  /// "Working" while the transcript changed this recently and the last
  /// message is not the assistant's (same rule as the web client).
  static const int workingAgeSec = 90;

  /// Messages asked for per page of older ones: the size of the live window.
  static const int pageSize = 80;

  /// A page that found the desktop busy (it reads 2 transcripts at once) is
  /// tried once more after this, then left to the reader.
  static const Duration olderRetry = Duration(milliseconds: 1200);

  final String session;
  final Connection _connection;
  final Outbox _outbox;
  late final Poller _poller;

  String? _pane;
  String _token = '';
  final ChatHistory _history;
  bool _loadingOlder = false;
  ApiException? _olderError;
  bool _disposed = false;

  /// Bumps per page request and when the chat changes pane: only the request
  /// that holds the current value may end the «loading» state.
  int _olderRun = 0;
  int _gaps = 0;
  int? _age;
  int _ageAtMs = 0;
  AskPrompt? _ask;

  /// Answers in a row that came without the `ask` key while a card shows.
  int _askMissing = 0;

  /// An answer came back unconfirmed: the card is not kept through a poll
  /// that could not read the pane.
  bool _askStale = false;

  /// How many of those keep the card (about 6 s) before it is let go.
  static const int askKeepPolls = 3;
  HubApproval? _hubApproval;
  String? _agent;
  bool _loaded = false;
  bool _gone = false;
  ApiException? _error;
  int _errors = 0;
  bool _visible = false;
  bool _seenSent = false;
  bool _lastWorking = false;
  bool _reconcileDelivered = false;

  /// Bumps when the target pane changes: an answer for the old pane is dropped.
  int _gen = 0;

  /// Bumps when the message list changed (for stick-to-bottom logic).
  final ValueNotifier<int> listVersion = ValueNotifier<int>(0);

  /// Bumps with every change the conversation paints (messages, working,
  /// errors, paging, a question opening or closing); not when only the open
  /// question's look changes.
  final ValueNotifier<int> feedRev = ValueNotifier<int>(0);

  String? get pane => _pane;
  /// Everything kept of the conversation, oldest first: the older messages
  /// loaded or seen before, then the server's live window. Bounded
  /// ([ChatHistory]); the same list object until it changes.
  List<ChatMessage> get messages => _history.messages;

  /// The server's latest window (≤ 80 messages): the end of [messages].
  List<ChatMessage> get live => _history.live;

  /// Older messages exist above [messages] and [loadOlder] can bring them.
  bool get hasOlder => _history.hasOlder;

  /// A page of older messages is on its way.
  bool get loadingOlder => _loadingOlder;

  /// Why the last page did not come; cleared by the next try.
  ApiException? get olderError => _olderError;

  /// Where in [messages] the live window starts when the messages between it
  /// and the older ones were let go to bound memory; null while none miss.
  int? get gapIndex => _history.gapIndex;

  /// Set by the view as the reader moves: in the upper half of the feed,
  /// away from the latest messages. Says which end gives way when the kept
  /// messages go over their bound.
  bool readingOlder = false;
  AskPrompt? get ask => _ask;
  HubApproval? get hubApproval => _hubApproval;
  String? get agent => _agent;
  bool get loaded => _loaded;

  /// Loaded, and the pane has no Claude/Codex transcript (a plain terminal).
  bool get noAgent => _loaded && _agent == null && messages.isEmpty;

  /// The session no longer exists on the desktop.
  bool get gone => _gone;
  ApiException? get error => _error;

  bool get working {
    final int? age = _age;
    if (age == null) return false;
    final int elapsed = ((DateTime.now().millisecondsSinceEpoch - _ageAtMs) / 1000).floor();
    if (age + elapsed >= workingAgeSec) return false;
    return live.isNotEmpty && live.last.role != ChatRole.assistant;
  }

  int _expectReplyUntilMs = 0;
  String? _expectReplyAfterAssistantId;
  Timer? _expectReplyTimer;

  /// True briefly right after the user sends a prompt so the UI shows an
  /// immediate, smooth loading/thinking transition before the first transcript
  /// or `/session-feed` update arrives.
  bool get awaitingFirstReply =>
      _expectReplyUntilMs > DateTime.now().millisecondsSinceEpoch && _ask == null && _hubApproval == null;

  /// Marks that the user just submitted a non-slash prompt from the composer.
  void notePromptSent({Duration window = const Duration(seconds: 15)}) {
    String? lastAssistantId;
    for (int i = live.length - 1; i >= 0; i--) {
      if (live[i].role == ChatRole.assistant) {
        lastAssistantId = live[i].id;
        break;
      }
    }
    _expectReplyAfterAssistantId = lastAssistantId;
    _expectReplyUntilMs = DateTime.now().millisecondsSinceEpoch + window.inMilliseconds;
    _expectReplyTimer?.cancel();
    _expectReplyTimer = Timer(window, () {
      if (_disposed) return;
      _expectReplyUntilMs = 0;
      notifyListeners();
    });
    notifyListeners();
  }

  void _clearExpectReplyIfAnswered() {
    if (_expectReplyUntilMs == 0) return;
    if (live.isNotEmpty && live.last.role == ChatRole.assistant && live.last.id != _expectReplyAfterAssistantId) {
      _expectReplyUntilMs = 0;
      _expectReplyTimer?.cancel();
      _expectReplyTimer = null;
    }
  }

  /// How many user messages equal [text] in the server's current window.
  /// Passed to the outbox at enqueue time.
  int? baselineFor(String text) => _loaded ? countMatchingUserMessages(live, text) : null;

  void setVisible(bool visible) {
    if (_visible == visible) return;
    _visible = visible;
    if (visible && !_gone) {
      _poller.start();
    } else {
      _poller.stop();
    }
  }

  /// Fetch right now (after sending, after answering a prompt).
  void poke() => _poller.poke();

  /// Called when switching back from tmux/terminal view into rendered chat:
  /// bumps `_gen` so any stale in-flight poll started before switching back is
  /// discarded, forces a full transcript fetch (never `unchanged`), and
  /// reconciles any delivered outbox items sent while in terminal mode.
  void refreshFromTerminal() {
    _gen++;
    _token = '';
    _reconcileDelivered = true;
    if (_visible && !_gone) _poller.poke();
  }

  /// Reads another pane of the session as chat (the dock's pane chips). Null
  /// or the same pane: nothing changes.
  void setPane(String? pane) {
    if (pane == null || pane.isEmpty || pane == _pane) return;
    _gen++;
    _pane = pane;
    _token = '';
    _history.reset();
    _olderRun++;
    _loadingOlder = false;
    _olderError = null;
    readingOlder = false;
    _gaps = 0;
    _loaded = false;
    _ask = null;
    _askMissing = 0;
    _hubApproval = null;
    _expectReplyTimer?.cancel();
    _expectReplyTimer = null;
    _expectReplyUntilMs = 0;
    _agent = null;
    _age = null;
    _error = null;
    _errors = 0;
    listVersion.value++;
    notifyListeners();
    if (_visible && !_gone) _poller.poke();
  }

  Future<Duration?> _tick() async {
    final ComandosApi? api = _connection.api;
    if (api == null) return const Duration(seconds: 10);
    if (!_seenSent) {
      _seenSent = true;
      unawaited(api.sessionSeen(session).catchError((Object _) {}));
    }
    final int gen = _gen;
    try {
      final TranscriptResponse r = await api.transcript(session: session, pane: _pane, since: _token);
      // The pane changed while this was in flight: its answer is for the old one.
      if (gen != _gen) return Duration.zero;
      _errors = 0;
      final bool hadError = _error != null;
      _error = null;
      _apply(r, force: hadError);
      return null;
    } on BusyException {
      // "Chat busy" (429): at most 2 transcripts run at once on the desktop.
      return const Duration(seconds: 3);
    } on NotFoundException {
      _gone = true;
      _ask = null;
      _error = const NotFoundException(message: 'Esta sesión ya no existe en tu equipo.');
      _poller.stop();
      notifyListeners();
      return null;
    } on ApiException catch (e) {
      _errors++;
      _error = e;
      if (e is UnauthorizedException) _connection.tokenRejected.value = true;
      notifyListeners();
      return errorBackoff(_errors, base: interval);
    } catch (_) {
      _errors++;
      _error = const BadResponseException();
      notifyListeners();
      return errorBackoff(_errors, base: interval);
    }
  }

  void _apply(TranscriptResponse r, {bool force = false}) {
    bool notify = force || !_loaded;
    _loaded = true;
    if (r.pane != null && r.pane != _pane) {
      _pane = r.pane;
      notify = true;
    }
    if (r.age != null) {
      _age = r.age;
      _ageAtMs = DateTime.now().millisecondsSinceEpoch;
    }
    final String? oldAsk = _ask?.look;
    if (r.askPresent) {
      // The pane was read: what it says is the truth (null clears the card).
      _askMissing = 0;
      _askStale = false;
      _ask = r.ask;
    } else if (_ask != null && (_askStale || ++_askMissing >= askKeepPolls)) {
      // The desktop could not read the pane this time: the card stays, but
      // not for ever (the pane may be gone for good).
      _askMissing = 0;
      _ask = null;
    }
    // The card is drawn out of the feed: a change of its look alone (the
    // cursor moved, a tick) repaints the card, not the conversation. The feed
    // only cares whether there is a question at all.
    final bool askLook = oldAsk != _ask?.look;
    if (askLook && (oldAsk == null) != (_ask == null)) notify = true;
    final String? oldHub = _hubApproval?.id;
    _hubApproval = r.hubApproval;
    if (oldHub != _hubApproval?.id) notify = true;
    if (!r.unchanged) {
      // Empty poll while a conversation is already on screen (agent restarting,
      // transient fresh/SQLite busy, transcript rotating): hold the feed for
      // `gapPolls` consecutive polls and do NOT lock `_token` onto the empty
      // response. Only accept emptiness once it persists.
      final bool gap = r.messages.isEmpty && messages.isNotEmpty;
      if (gap && _gaps < gapPolls) {
        _gaps++;
      } else {
        _gaps = 0;
        _token = r.token;
        if (r.agent != _agent) {
          _agent = r.agent;
          notify = true;
        }
        final bool hadOlder = _history.hasOlder;
        final String? cursor = _history.cursor;
        final bool changed = _history.applyLive(
          r.messages,
          hasMore: r.hasMore,
          cursor: r.oldestCursor,
          keepOldest: readingOlder,
        );
        if (changed) {
          _clearExpectReplyIfAnswered();
          listVersion.value++;
          notify = true;
        }
        if (cursor != _history.cursor) _olderError = null;
        if (hadOlder != _history.hasOlder) notify = true;
        final bool reconcile = _reconcileDelivered;
        _reconcileDelivered = false;
        _outbox.observeTranscript(
          session,
          <String>[
            for (final ChatMessage msg in live)
              if (msg.role == ChatRole.user) msg.text,
          ],
          pane: _pane,
          reconcileDelivered: reconcile,
          working: working,
        );
      }
    } else {
      _token = r.token;
      _outbox.setSessionWorking(session, working, pane: _pane);
    }
    if (working != _lastWorking) {
      _lastWorking = working;
      notify = true;
    }
    if (notify) {
      notifyListeners();
    } else if (askLook && !_disposed) {
      super.notifyListeners();
    }
  }

  /// Every notification but a change of the question's look alone bumps
  /// [feedRev]: what the conversation's list listens to.
  @override
  void notifyListeners() {
    if (_disposed) return;
    feedRev.value++;
    super.notifyListeners();
  }

  /// Brings the page of messages above the oldest one kept. One request at a
  /// time (a call while one is on its way does nothing), and only when asked:
  /// the reader scrolls up or presses «Cargar anteriores». Never a poll.
  Future<void> loadOlder() async {
    final ComandosApi? api = _connection.api;
    final String? cursor = _history.cursor;
    if (_loadingOlder || _disposed || _gone || api == null || cursor == null || !_history.hasOlder) return;
    final int run = ++_olderRun;
    final String? pane = _pane;
    _loadingOlder = true;
    _olderError = null;
    notifyListeners();
    Future<TranscriptPage> ask() =>
        api.transcriptBefore(session: session, pane: pane, before: cursor, limit: pageSize);
    try {
      TranscriptPage page;
      try {
        page = await ask();
      } on BusyException {
        await Future<void>.delayed(olderRetry);
        if (_disposed || run != _olderRun) return;
        page = await ask();
      }
      // The pane changed, or the chat was joined to another window meanwhile:
      // this page is of a place that is no longer the top.
      if (_disposed || run != _olderRun || cursor != _history.cursor) return;
      if (_history.prepend(page) > 0) listVersion.value++;
    } on ApiException catch (e) {
      if (!_disposed && run == _olderRun) _olderError = e;
    } catch (_) {
      if (!_disposed && run == _olderRun) _olderError = const BadResponseException();
    } finally {
      if (!_disposed && run == _olderRun) {
        _loadingOlder = false;
        notifyListeners();
      }
    }
  }

  /// Lets go of the older messages kept apart from the live window and shows
  /// the latest ones again; what was dropped can be loaded again from there.
  void backToLatest() {
    if (_history.messages.length == _history.live.length) return;
    _olderRun++;
    _loadingOlder = false;
    _olderError = null;
    readingOlder = false;
    _history.dropOlder();
    listVersion.value++;
    notifyListeners();
  }

  /// Answers the permission menu: digit, then Enter 250 ms later.
  Future<String?> answer(String option) async {
    final ComandosApi? api = _connection.api;
    if (api == null) return 'Sin vincular.';
    try {
      await api.answerAsk(session: session, pane: _pane, option: option);
      _ask = null;
      notifyListeners();
      poke();
      return null;
    } on ApiException catch (e) {
      return e.userMessage;
    }
  }

  /// Answers the prompt the person saw: reads the pane again first and only
  /// types the digit if the same prompt (same question, detail and options)
  /// is still open in the same pane, so a tap never lands on a prompt that
  /// replaced it. Null when answered, else a Spanish reason.
  ///
  /// With a current desktop the desktop does all of it (`/chat/answer`): it
  /// checks the menu is still [shown] and moves the cursor to the row, so any
  /// row works (descriptions, checkboxes, «Submit», «Type something» with
  /// [text], «Chat about this»).
  Future<String?> answerPrompt(AskPrompt shown, AskOption option, {String? text}) async {
    final ComandosApi? api = _connection.api;
    if (api == null) return 'Sin vincular.';
    final String? pane = _pane;
    final int gen = _gen;
    if (shown.sig.isNotEmpty && option.row >= 0) {
      try {
        final String? why =
            await api.answerRow(
          session: session,
          pane: pane,
          sig: shown.sig,
          row: option.row,
          text: text,
          checked: shown.multi ? option.checked : null,
        );
        if (gen != _gen) return why;
        // A tick in a multiple choice leaves the menu open: the card stays and
        // the next refresh shows the tick.
        if (why == null && !staysOpen(shown, option)) {
          _ask = null;
          _askMissing = 0;
        }
        // Not confirmed: what the card shows may no longer be what the pane
        // asks. The next poll decides; a poll that cannot read the pane does
        // not keep this card.
        if (why != null) _askStale = true;
        notifyListeners();
        poke();
        return why;
      } on NotFoundException {
        // An older desktop: the digit path below.
      } on ApiException catch (e) {
        return e.userMessage;
      }
    }
    if (option.key.isEmpty || text != null) return 'Actualiza ComandOS en tu equipo para responder esta opción.';
    try {
      final TranscriptResponse fresh = await api.transcript(session: session, pane: pane, since: _token);
      if (gen != _gen) return 'Cambiaste de pane; no respondí.';
      final AskPrompt? now = fresh.ask;
      if (now == null) {
        _ask = null;
        notifyListeners();
        poke();
        return 'Ese permiso ya no está abierto.';
      }
      if (now.signature != shown.signature || (pane != null && fresh.pane != null && fresh.pane != pane)) {
        _ask = now;
        notifyListeners();
        return 'El permiso cambió; revisa las opciones otra vez.';
      }
      if (!now.options.any((AskOption o) => o.key == option.key)) return 'Esa opción ya no está.';
    } on ApiException catch (e) {
      return e.userMessage;
    }
    return answer(option.key);
  }

  /// A row of a multiple choice that ticks (or fills) instead of sending.
  static bool staysOpen(AskPrompt shown, AskOption option) => shown.multi && option.kind != AskKind.submit;

  /// «Type something» as it is written on the card: the row in the terminal
  /// fills with [text] (no Enter). Null when filled, else the reason.
  Future<String?> fillPrompt(AskPrompt shown, AskOption option, String text) async {
    final ComandosApi? api = _connection.api;
    if (api == null || shown.sig.isEmpty || option.row < 0) return null;
    try {
      final String? why =
          await api.answerRow(session: session, pane: _pane, sig: shown.sig, row: option.row, text: text, fill: true);
      poke();
      return why;
    } on ApiException catch (e) {
      return e.userMessage;
    }
  }

  /// Approves or cancels a pending inline MCP hub approval card.
  Future<String?> decideHubApproval(HubApproval approval, {required bool approve}) async {
    final ComandosApi? api = _connection.api;
    if (api == null) return 'Sin vincular.';
    try {
      final String? why = await api.decideHubApproval(id: approval.id, approve: approve);
      if (why == null && _hubApproval?.id == approval.id) {
        _hubApproval = null;
      }
      notifyListeners();
      poke();
      return why;
    } on ApiException catch (e) {
      return e.userMessage;
    }
  }

  /// Interrupts the agent (Escape).
  Future<String?> interrupt() async {
    final ComandosApi? api = _connection.api;
    if (api == null) return 'Sin vincular.';
    try {
      await api.key(session: session, pane: _pane, key: 'Escape');
      poke();
      return null;
    } on ApiException catch (e) {
      return e.userMessage;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _expectReplyTimer?.cancel();
    _expectReplyTimer = null;
    _poller.stop();
    listVersion.dispose();
    feedRev.dispose();
    // Drop the cache of a closed chat right away.
    _history.reset();
    super.dispose();
  }
}
