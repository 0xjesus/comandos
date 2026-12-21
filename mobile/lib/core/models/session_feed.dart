import 'ask_prompt.dart';
import 'json_read.dart';

/// Session state as reported by `/session-feed` (most urgent pane wins).
enum SessionState {
  /// A numbered menu / permission prompt is waiting for the person.
  ask,

  /// A usage-limit message is on screen.
  limit,

  /// The agent is working.
  work,

  /// Nothing to do.
  idle;

  static SessionState parse(String s) {
    switch (s) {
      case 'ask':
        return SessionState.ask;
      case 'limit':
        return SessionState.limit;
      case 'work':
        return SessionState.work;
      default:
        return SessionState.idle;
    }
  }

  bool get waitsForHuman => this == SessionState.ask || this == SessionState.limit;
}

/// One pane of a session (from `paneList`).
class PaneSummary {
  const PaneSummary({
    required this.pane,
    required this.state,
    required this.ts,
    this.agent = '',
    this.model = '',
    this.account = '',
    this.accountLabel = '',
    this.reply = '',
    this.workSince,
  });

  final String pane;
  final SessionState state;
  final double ts;
  final String agent;
  final String model;
  final String account;

  /// The account's short name for the tab («signara», «main»); empty: not shown.
  final String accountLabel;
  final String reply;

  /// Since when this pane has been working, seconds since epoch (server
  /// clock); null when it is not working.
  final double? workSince;

  static PaneSummary? tryParse(Map<String, Object?> m) {
    final String pane = readString(m, 'pane');
    if (pane.isEmpty) return null;
    return PaneSummary(
      pane: pane,
      state: SessionState.parse(readString(m, 'state')),
      ts: readDouble(m, 'ts'),
      agent: readString(m, 'agent'),
      model: readString(m, 'model'),
      account: readString(m, 'account'),
      accountLabel: readString(m, 'accountLabel'),
      reply: readString(m, 'reply'),
      workSince: readDoubleOrNull(m, 'workSince'),
    );
  }
}

/// One card of the sessions list.
class SessionSummary {
  const SessionSummary({
    required this.session,
    required this.label,
    required this.state,
    required this.unread,
    required this.ts,
    this.seen = 0,
    this.pane,
    this.panes = 1,
    this.agent = '',
    this.model = '',
    this.accountLabel = '',
    this.prompt = '',
    this.reply = '',
    this.ask,
    this.workSince,
    this.paneList = const <PaneSummary>[],
  });

  final String session;
  final String label;
  final SessionState state;
  final bool unread;

  /// Last activity, seconds since epoch (server clock).
  final double ts;
  final double seen;
  final String? pane;
  final int panes;
  final String agent;
  final String model;

  /// The short account name of its chosen [pane] («signara»); empty: not shown.
  final String accountLabel;
  final String prompt;
  final String reply;
  final AskPrompt? ask;

  /// Since when the session has been working, seconds since epoch (server
  /// clock); null when it is not working.
  final double? workSince;
  final List<PaneSummary> paneList;

  /// "claude · opus-5", or whichever part is known.
  String get agentModel =>
      <String>[agent, model].where((String s) => s.isNotEmpty).join(' · ');

  /// Everything a row shows. Equal signatures ⇒ the row need not rebuild.
  String get signature =>
      '$label\u0001${state.name}\u0001$unread\u0001${ts.floor()}\u0001$agent\u0001$model'
      '\u0001$pane\u0001$reply\u0001${ask?.signature ?? ''}\u0001$workSince\u0001$accountLabel';

  static SessionSummary? tryParse(Map<String, Object?> m) {
    final String session = readString(m, 'session');
    if (session.isEmpty) return null;
    final String label = readString(m, 'label');
    return SessionSummary(
      session: session,
      label: label.isEmpty ? session : label,
      state: SessionState.parse(readString(m, 'state')),
      unread: readBool(m, 'unread'),
      ts: readDouble(m, 'ts'),
      seen: readDouble(m, 'seen'),
      pane: readStringOrNull(m, 'pane'),
      panes: readInt(m, 'panes', 1),
      agent: readString(m, 'agent'),
      model: readString(m, 'model'),
      accountLabel: readString(m, 'accountLabel'),
      prompt: readString(m, 'prompt'),
      reply: readString(m, 'reply'),
      ask: AskPrompt.tryParse(m['ask']),
      workSince: readDoubleOrNull(m, 'workSince'),
      paneList: <PaneSummary>[
        for (final Map<String, Object?> p in readMapList(m, 'paneList'))
          if (PaneSummary.tryParse(p) case final PaneSummary ps) ps,
      ],
    );
  }
}

/// Active ≥200k context-limit alert from `GET /session-feed` (`contextAlerts[]`).
class ContextLimitAlert {
  const ContextLimitAlert({
    required this.session,
    required this.pane,
    required this.project,
    this.harness = '',
    this.model = '',
    required this.tokens,
    this.threshold = 200000,
    this.eventId = '',
  });

  final String session;
  final String pane;
  final String project;
  final String harness;
  final String model;
  final int tokens;
  final int threshold;
  final String eventId;

  String get key => '$session|$pane|$threshold';

  static ContextLimitAlert? tryParse(Map<String, Object?> m) {
    final String session = readString(m, 'session');
    final String pane = readString(m, 'pane');
    if (session.isEmpty || pane.isEmpty) return null;
    final String project = readString(m, 'project');
    return ContextLimitAlert(
      session: session,
      pane: pane,
      project: project.isEmpty ? session : project,
      harness: readString(m, 'harness'),
      model: readString(m, 'model'),
      tokens: readInt(m, 'tokens'),
      threshold: readInt(m, 'threshold', 200000),
      eventId: readString(m, 'eventId'),
    );
  }
}

/// `GET /session-feed` answer.
class SessionFeed {
  const SessionFeed({
    required this.now,
    required this.sessions,
    this.contextAlerts = const <ContextLimitAlert>[],
  });

  /// Server clock, seconds since epoch. Relative times use it, not the phone's.
  final double now;
  final List<SessionSummary> sessions;
  final List<ContextLimitAlert> contextAlerts;

  static SessionFeed? tryParse(Object? json) {
    final Map<String, Object?>? m = asMap(json);
    if (m == null || m['sessions'] is! List) return null;
    return SessionFeed(
      now: readDouble(m, 'now', DateTime.now().millisecondsSinceEpoch / 1000),
      sessions: <SessionSummary>[
        for (final Map<String, Object?> s in readMapList(m, 'sessions'))
          if (SessionSummary.tryParse(s) case final SessionSummary ss) ss,
      ],
      contextAlerts: <ContextLimitAlert>[
        for (final Map<String, Object?> a in readMapList(m, 'contextAlerts'))
          if (ContextLimitAlert.tryParse(a) case final ContextLimitAlert ca) ca,
      ],
    );
  }
}
