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

/// Live guard health for a terminal pane (`ok` | `warn` | `danger`), strictly emoji-free.
class GuardHealth {
  const GuardHealth({
    this.status = 'ok',
    this.sleepActive = false,
    this.tokens = 0,
    this.hubActive = true,
    this.label = 'OK',
  });

  final String status;
  final bool sleepActive;
  final int tokens;
  final bool hubActive;
  final String label;

  bool get isOk => status == 'ok';
  bool get isWarn => status == 'warn';
  bool get isDanger => status == 'danger';

  String get signature => '$status/$sleepActive/$tokens/$label';

  @override
  bool operator ==(Object other) =>
      other is GuardHealth &&
      other.status == status &&
      other.sleepActive == sleepActive &&
      other.tokens == tokens &&
      other.hubActive == hubActive &&
      other.label == label;

  @override
  int get hashCode => Object.hash(status, sleepActive, tokens, hubActive, label);

  static GuardHealth tryParse(Object? raw) {
    final Map<String, Object?>? m = asMap(raw);
    if (m == null) return const GuardHealth();
    final String rawStatus = readString(m, 'status');
    final String status = (rawStatus == 'warn' || rawStatus == 'danger') ? rawStatus : 'ok';
    final bool sleepActive = readBool(m, 'sleepActive');
    final int tokens = readInt(m, 'tokens');
    final bool hubActive = m.containsKey('hubActive') ? readBool(m, 'hubActive') : true;
    final String rawLabel = readString(m, 'label');
    final String label = rawLabel.isNotEmpty
        ? rawLabel
        : sleepActive
            ? 'sleep'
            : tokens >= 1000
                ? (status == 'ok' ? 'OK ${tokens ~/ 1000}k' : '${tokens ~/ 1000}k')
                : 'OK';
    return GuardHealth(
      status: status,
      sleepActive: sleepActive,
      tokens: tokens,
      hubActive: hubActive,
      label: label,
    );
  }
}

/// One pane of a session (from `paneList`).
class PaneSummary {
  const PaneSummary({
    required this.pane,
    required this.state,
    required this.ts,
    this.label = '',
    this.agent = '',
    this.model = '',
    this.effort = '',
    this.account = '',
    this.accountLabel = '',
    this.reply = '',
    this.workSince,
    this.guardHealth = const GuardHealth(),
  });

  final String pane;
  final SessionState state;
  final double ts;
  final String label;
  final String agent;
  final String model;
  final String effort;
  final String account;

  /// The account's short name for the tab («signara», «main»); empty: not shown.
  final String accountLabel;
  final String reply;

  /// Since when this pane has been working, seconds since epoch (server
  /// clock); null when it is not working.
  final double? workSince;
  final GuardHealth guardHealth;

  static PaneSummary? tryParse(Map<String, Object?> m) {
    final String pane = readString(m, 'pane');
    if (pane.isEmpty) return null;
    return PaneSummary(
      pane: pane,
      state: SessionState.parse(readString(m, 'state')),
      ts: readDouble(m, 'ts'),
      label: readString(m, 'label'),
      agent: readString(m, 'agent'),
      model: readString(m, 'model'),
      effort: readString(m, 'effort'),
      account: readString(m, 'account'),
      accountLabel: readString(m, 'accountLabel'),
      reply: readString(m, 'reply'),
      workSince: readDoubleOrNull(m, 'workSince'),
      guardHealth: GuardHealth.tryParse(m['guardHealth']),
    );
  }
}

/// Active AI-piloted control metadata emitted by `GET /session-feed` when
/// another AI agent is controlling this session via `enviar_a_sesion` or
/// `POST /api/session/ai-control`.
class AiControlInfo {
  const AiControlInfo({
    required this.by,
    this.pane = '',
    this.since = 0,
    this.lastAt = 0,
  });

  final String by;
  final String pane;
  final int since;
  final int lastAt;

  String get tooltip => by.isEmpty || by.toUpperCase() == 'IA'
      ? 'Sesión controlada por IA'
      : 'Controlada por IA ($by)';

  String get signature => '$by|$pane|$lastAt';

  static AiControlInfo? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final Map<String, Object?> m = raw.cast<String, Object?>();
    final String by = readString(m, 'by');
    if (by.isEmpty) return null;
    return AiControlInfo(
      by: by,
      pane: readString(m, 'pane'),
      since: readInt(m, 'since', 0),
      lastAt: readInt(m, 'lastAt', 0),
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
    this.effort = '',
    this.account = '',
    this.accountLabel = '',
    this.prompt = '',
    this.reply = '',
    this.ask,
    this.workSince,
    this.guardHealth = const GuardHealth(),
    this.aiControl,
    this.launchedBy,
    this.launchedByAi = false,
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
  final String effort;

  /// The raw account alias of its chosen [pane] («jesus-signara», «rod», «main»).
  final String account;

  /// The short account name of its chosen [pane] («signara»); empty: not shown.
  final String accountLabel;
  final String prompt;
  final String reply;
  final AskPrompt? ask;

  /// Since when the session has been working, seconds since epoch (server
  /// clock); null when it is not working.
  final double? workSince;
  final GuardHealth guardHealth;
  final AiControlInfo? aiControl;
  final String? launchedBy;
  final bool launchedByAi;
  final List<PaneSummary> paneList;

  String get aiOriginTooltip {
    final String? who = launchedBy?.trim();
    if (who == null || who.isEmpty || who.toLowerCase() == 'ai') {
      return 'Sesión lanzada por IA';
    }
    return 'Sesión lanzada por IA ($who)';
  }

  /// "claude · opus-5", or whichever part is known.
  String get agentModel =>
      <String>[agent, model].where((String s) => s.isNotEmpty).join(' · ');

  /// Everything a row shows. Equal signatures ⇒ the row need not rebuild.
  String get signature =>
      '$label\u0001${state.name}\u0001$unread\u0001${ts.floor()}\u0001$agent\u0001$model\u0001$effort'
      '\u0001$pane\u0001$reply\u0001${ask?.signature ?? ''}\u0001$workSince\u0001$account\u0001$accountLabel'
      '\u0001${guardHealth.signature}\u0001${aiControl?.signature ?? ''}'
      '\u0001${launchedByAi ? (launchedBy ?? 'ai') : ''}';

  static SessionSummary? tryParse(Map<String, Object?> m) {
    final String session = readString(m, 'session');
    if (session.isEmpty) return null;
    final String label = readString(m, 'label');
    final String? rawLauncher = readStringOrNull(m, 'launchedBy')?.trim();
    final bool launchedByAi = readBool(m, 'launchedByAi') ||
        (rawLauncher != null &&
            rawLauncher.isNotEmpty &&
            rawLauncher.toLowerCase() != 'user' &&
            rawLauncher.toLowerCase() != 'human');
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
      effort: readString(m, 'effort'),
      account: readString(m, 'account'),
      accountLabel: readString(m, 'accountLabel'),
      prompt: readString(m, 'prompt'),
      reply: readString(m, 'reply'),
      ask: AskPrompt.tryParse(m['ask']),
      workSince: readDoubleOrNull(m, 'workSince'),
      guardHealth: GuardHealth.tryParse(m['guardHealth']),
      aiControl: AiControlInfo.tryParse(m['aiControl']),
      launchedBy: launchedByAi ? (rawLauncher != null && rawLauncher.isNotEmpty ? rawLauncher : 'ai') : null,
      launchedByAi: launchedByAi,
      paneList: <PaneSummary>[
        for (final Map<String, Object?> p in readMapList(m, 'paneList'))
          if (PaneSummary.tryParse(p) case final PaneSummary ps) ps,
      ],
    );
  }
}

/// Active ≥200k context-limit alert or ≥120k preventive warning from
/// `GET /session-feed` (`contextAlerts[]` and `contextWarnings[]`).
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
    this.severity = 'high',
    this.promptSeq = 1,
    this.ignoredCount = 0,
    this.costMultiplier = 0.0,
    this.ignoreCooldownSecs = 3,
    this.retriggersNextPrompt = true,
  });

  final String session;
  final String pane;
  final String project;
  final String harness;
  final String model;
  final int tokens;
  final int threshold;
  final String eventId;
  final String severity;
  final int promptSeq;
  final int ignoredCount;
  final double costMultiplier;
  final int ignoreCooldownSecs;
  final bool retriggersNextPrompt;

  /// Tracked by `eventId` so every new `promptSeq` re-opens the dialog even if
  /// the previous prompt was ignored.
  String get key => eventId.isNotEmpty ? eventId : '$session|$pane|p$promptSeq';

  bool get isCritical => severity == 'critical' || tokens >= 250000 || ignoredCount >= 2;

  bool get isHighOrCritical => isCritical || severity == 'high' || tokens >= threshold;

  double get saturationFraction => (tokens / 250000.0).clamp(0.0, 1.0);

  double get effectiveMultiplier {
    if (costMultiplier >= 1.0) return costMultiplier;
    final double raw = (tokens / 100000.0).clamp(1.0, 99.0);
    return (raw * 10).round() / 10.0;
  }

  static ContextLimitAlert? tryParse(Map<String, Object?> m) {
    final String session = readString(m, 'session');
    final String pane = readString(m, 'pane');
    if (session.isEmpty || pane.isEmpty) return null;
    final String project = readString(m, 'project');
    final int tokens = readInt(m, 'tokens');
    final int threshold = readInt(m, 'threshold', 200000);
    final int ignoredCount = readInt(m, 'ignoredCount');
    final String rawSeverity = readString(m, 'severity');
    final String severity = rawSeverity.isNotEmpty
        ? rawSeverity
        : (tokens < threshold
            ? 'warn'
            : (tokens >= 250000 || ignoredCount >= 2 ? 'critical' : 'high'));
    final double rawMult = readDouble(m, 'costMultiplier');
    final double mult = rawMult >= 1.0
        ? rawMult
        : (((tokens / 100000.0).clamp(1.0, 99.0) * 10).round() / 10.0);
    final int cooldown = readInt(m, 'ignoreCooldownSecs', 3).clamp(1, 30);
    return ContextLimitAlert(
      session: session,
      pane: pane,
      project: project.isEmpty ? session : project,
      harness: readString(m, 'harness'),
      model: readString(m, 'model'),
      tokens: tokens,
      threshold: threshold,
      eventId: readString(m, 'eventId'),
      severity: severity,
      promptSeq: readInt(m, 'promptSeq', 1),
      ignoredCount: ignoredCount,
      costMultiplier: mult,
      ignoreCooldownSecs: cooldown,
      retriggersNextPrompt: m.containsKey('retriggersNextPrompt')
          ? readBool(m, 'retriggersNextPrompt')
          : true,
    );
  }
}

/// `GET /session-feed` answer.
class SessionFeed {
  const SessionFeed({
    required this.now,
    required this.sessions,
    this.contextAlerts = const <ContextLimitAlert>[],
    this.contextWarnings = const <ContextLimitAlert>[],
    this.handoffJobs = const <Map<String, Object?>>[],
  });

  /// Server clock, seconds since epoch. Relative times use it, not the phone's.
  final double now;
  final List<SessionSummary> sessions;
  final List<ContextLimitAlert> contextAlerts;
  final List<ContextLimitAlert> contextWarnings;

  /// `handoffJobs[]` as sent: the running handoff / exit jobs and the ones
  /// that just ended. Empty for a desktop that does not send it. The handoff
  /// controller reads them; nothing here draws from them.
  final List<Map<String, Object?>> handoffJobs;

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
      contextWarnings: <ContextLimitAlert>[
        for (final Map<String, Object?> w in readMapList(m, 'contextWarnings'))
          if (ContextLimitAlert.tryParse(w) case final ContextLimitAlert cw) cw,
      ],
      handoffJobs: readMapList(m, 'handoffJobs'),
    );
  }
}
