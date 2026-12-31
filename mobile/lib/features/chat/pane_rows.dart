import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../core/api/api_client.dart';
import '../../core/connection.dart';
import '../../core/models/session_feed.dart';
import '../sessions/sections.dart';

/// One live pane of a session, from `GET /state?live=1` (the rows the web page
/// polls as `S.list`; `chat_view.rs` `rows()`).
@immutable
class PaneRow {
  const PaneRow({
    required this.pane,
    this.agent = '',
    this.model = '',
    this.effort = '',
    this.status = '',
    this.active = false,
    this.title = '',
    this.account = '',
    this.guardHealth = const GuardHealth(),
  });

  final String pane;
  final String agent;
  final String model;
  final String effort;

  /// `waiting` | `working` | `done` | `idle` (the dot colour of `.cv-pane i`).
  final String status;

  /// tmux's active pane (`paneActive`).
  final bool active;

  /// The conversation's short title (`agentTitle`: Claude's, or the person's `/rename`).
  final String title;

  /// The agent account the pane runs on (`account`: «main», «relotto-jesus»).
  final String account;

  /// Live guard health for this pane (`ok` | `warn` | `danger`).
  final GuardHealth guardHealth;

  @override
  bool operator ==(Object other) =>
      other is PaneRow &&
      other.pane == pane &&
      other.agent == agent &&
      other.model == model &&
      other.effort == effort &&
      other.status == status &&
      other.title == title &&
      other.account == account &&
      other.active == active &&
      other.guardHealth == guardHealth;

  @override
  int get hashCode => Object.hash(pane, agent, model, effort, status, active, title, account, guardHealth);
}

int paneNumber(String pane) => int.tryParse(pane.startsWith('%') ? pane.substring(1) : pane) ?? 1 << 62;

/// The live panes of [session] in tmux order, from the `/state?live=1` rows
/// (dead rows and duplicates dropped), like `chat_view.rs` `rows()`.
List<PaneRow> paneRowsFor(Object? json, String session) {
  final List<PaneRow> out = <PaneRow>[];
  if (json is! List) return out;
  for (final Object? it in json) {
    if (it is! Map) continue;
    final Object? s = it['session'];
    final Object? p = it['pane'];
    if (s != session || p is! String || p.isEmpty || it['alive'] != true) continue;
    if (out.any((PaneRow r) => r.pane == p)) continue;
    String str(String k) => it[k] is String ? it[k] as String : '';
    final String effort = str('effort').isNotEmpty ? str('effort') : str('reasoning_effort');
    out.add(PaneRow(
      pane: p,
      agent: str('agent'),
      model: str('model'),
      effort: effort,
      status: str('status'),
      active: it['paneActive'] == true,
      title: str('agentTitle'),
      account: str('account') == 'unknown' ? '' : str('account'),
      guardHealth: GuardHealth.tryParse(it['guardHealth']),
    ));
  }
  out.sort((PaneRow a, PaneRow b) => paneNumber(a.pane).compareTo(paneNumber(b.pane)));
  return out;
}

/// The pane the phone writes to and reads as chat (`chat_view.rs` `choose`):
/// the one saved for this session while it lives, else tmux's active one,
/// else the first. A saved pane that closed gives way to the next one
/// (`closed: true`: tell the person). No rows yet: keep what was saved.
({String pane, bool closed}) choosePane(List<PaneRow> rows, String saved) {
  if (rows.isEmpty || rows.any((PaneRow r) => r.pane == saved)) return (pane: saved, closed: false);
  if (saved.isNotEmpty) {
    final int after = paneNumber(saved);
    final PaneRow next = rows.firstWhere((PaneRow r) => paneNumber(r.pane) > after, orElse: () => rows.first);
    return (pane: next.pane, closed: true);
  }
  final PaneRow active = rows.firstWhere((PaneRow r) => r.active, orElse: () => rows.first);
  return (pane: active.pane, closed: false);
}

/// Effective reasoning effort for a pane: explicit [effort], else for
/// Antigravity (`agy`) where the model id itself carries the level
/// (`gemini-4-neon-xhigh`), the trailing level suffix.
String effectivePaneEffort(String agent, String model, String effort) {
  final String explicit = effort.trim();
  if (explicit.isNotEmpty) return explicit;
  if (agent == 'agy') {
    final String lower = model.trim().toLowerCase();
    for (final String lvl in const <String>['xhigh', 'high', 'medium', 'low', 'minimal']) {
      if (lower.endsWith('-$lvl') && lower.length > lvl.length + 1) {
        return lvl;
      }
    }
  }
  return '';
}

/// Model label for a header that renders [effort] in a separate pill: strips
/// the redundant trailing `-<effort>` suffix on Antigravity ids
/// (`gemini-4-neon-xhigh` + `xhigh` -> `gemini-4-neon`).
String modelDisplayWithoutEffort(String agent, String model, String effort) {
  final String m = model.trim();
  final String e = effort.trim();
  if (agent == 'agy' && e.isNotEmpty && m.toLowerCase().endsWith('-${e.toLowerCase()}') && m.length > e.length + 1) {
    return m.substring(0, m.length - e.length - 1);
  }
  return m;
}

/// «Claude · opus-5.5», «Codex · gpt-6-astra», «Terminal» (`pane_label`).
String paneLabel(PaneRow row) {
  final String agent;
  switch (row.agent) {
    case '':
      return 'Terminal';
    case 'claude':
      agent = 'Claude';
    case 'codex':
      agent = 'Codex';
    case 'omp':
      agent = 'Oh My Pi';
    case 'muse':
      agent = 'Muse Code';
    case 'opencode':
      agent = 'OpenCode';
    case 'agy':
      agent = 'Antigravity';
    default:
      agent = row.agent[0].toUpperCase() + row.agent.substring(1);
  }
  String model = row.model.startsWith('claude-') ? row.model.substring(7) : row.model;
  final List<String> parts = model.split('-');
  final RegExp digits = RegExp(r'^\d+$');
  if (parts.length >= 3 && digits.hasMatch(parts[parts.length - 2]) && digits.hasMatch(parts.last)) {
    model = '${parts.sublist(0, parts.length - 2).join('-')}-${parts[parts.length - 2]}.${parts.last}';
  }
  return model.isEmpty ? agent : '$agent · $model';
}

/// «Claude · opus-5.5 · main»: [paneLabel] and the account the pane runs on.
String paneDetail(PaneRow row) => row.account.isEmpty ? paneLabel(row) : '${paneLabel(row)} · ${row.account}';

/// The composer's placeholder: «Escribe a 1 · Claude · fable-5.2…» on a
/// split, «Escribe a la sesión…» otherwise (`Chat::chips`).
/// Words that never name a split on their own.
const Set<String> _filler = <String>{
  'de', 'del', 'la', 'las', 'el', 'los', 'en', 'con', 'para', 'por', 'a', 'al', 'y', 'o', 'u', 'un', 'una', 'unos',
  'unas', 'que', 'se', 'su', 'sus', 'lo', 'le', 'mi', 'tu', 'es', 'the', 'of', 'and', 'to', 'for', 'in', 'on', 'with',
};

/// One short word for a split's pill: the first name-like word after the first
/// (a capital, as in «Respuesta a Juna en Teams» → «Juna»), else the first word
/// that isn't filler; no title: the tool («Claude», «Terminal»).
String paneWord(PaneRow r) {
  final List<String> words = r.title
      .split(RegExp(r'\s+'))
      .map((String w) => w.replaceAll(RegExp(r'^[^\p{L}\p{N}]+|[^\p{L}\p{N}]+$', unicode: true), ''))
      .where((String w) => w.isNotEmpty && !_filler.contains(w.toLowerCase()))
      .toList();
  if (words.isEmpty) return paneDetail(r).split(' · ').first;
  for (final String w in words.skip(1)) {
    if (w[0] != w[0].toLowerCase()) return w;
  }
  return words.first;
}

String composerHint(List<PaneRow> rows, String pane) {
  if (rows.length > 1) {
    final int i = rows.indexWhere((PaneRow r) => r.pane == pane);
    if (i >= 0) return 'Escribe a ${i + 1} · ${paneWord(rows[i])}…';
  }
  return 'Escribe a la sesión…';
}

/// Which pane of each session this phone targets, for the life of the app
/// (the web keeps `comandos.pane.<session>` in localStorage). Write it with
/// [savePane] so the tab bar's split label follows.
final Map<String, String> savedPanes = <String, String>{};

/// Bumps whenever [savedPanes] changes.
final ValueNotifier<int> panePicks = ValueNotifier<int>(0);

void savePane(String session, String pane) {
  if (savedPanes[session] == pane) return;
  savedPanes[session] = pane;
  panePicks.value++;
}

/// «2 · Claude · opus-5.5»: the split [pane] of [e] the phone talks to (the
/// number only on a split), else the feed's pane. Null without agent or model.
String? splitLabel(SessionSummary e, String? pane) {
  final (int i, int n, PaneRow r, _) = _splitPane(e, pane);
  final String l = paneLabel(r);
  if (n == 0) return l == 'Terminal' ? null : l;
  return n > 1 ? '${i + 1} · $l' : l;
}

/// The agent of the pane [splitLabel] names (whose logo goes with it); empty
/// for a plain terminal.
String splitAgent(SessionSummary e, String? pane) => _splitPane(e, pane).$3.agent;

/// The short account display name of the split [splitLabel] names («signara»,
/// «rod», «main»), falling back to the raw alias when no shortened label exists.
String splitAccount(SessionSummary e, String? pane) {
  final (int i, int n, _, _) = _splitPane(e, pane);
  if (n == 0) return e.accountLabel.isNotEmpty ? e.accountLabel : e.account;
  final List<PaneSummary> panes = <PaneSummary>[...e.paneList]
    ..sort((PaneSummary a, PaneSummary b) => paneNumber(a.pane).compareTo(paneNumber(b.pane)));
  final PaneSummary p = panes[i];
  return p.accountLabel.isNotEmpty ? p.accountLabel : p.account;
}

/// The exact raw account alias of the split [pane] («jesus-signara», «rod»,
/// «main») used for matching `/accounts` aliases and Consumos card IDs.
String splitAccountRaw(SessionSummary e, String? pane) {
  final (int i, int n, _, _) = _splitPane(e, pane);
  if (n == 0) return e.account.isNotEmpty ? e.account : e.accountLabel;
  final List<PaneSummary> panes = <PaneSummary>[...e.paneList]
    ..sort((PaneSummary a, PaneSummary b) => paneNumber(a.pane).compareTo(paneNumber(b.pane)));
  final PaneSummary p = panes[i];
  return p.account.isNotEmpty ? p.account : p.accountLabel;
}

/// The guard health of the split [pane] of [e], else the session's overall guard health.
GuardHealth splitGuardHealth(SessionSummary e, String? pane) {
  final (int i, int n, _, _) = _splitPane(e, pane);
  if (n == 0) return e.guardHealth;
  final List<PaneSummary> panes = <PaneSummary>[...e.paneList]
    ..sort((PaneSummary a, PaneSummary b) => paneNumber(a.pane).compareTo(paneNumber(b.pane)));
  return panes[i].guardHealth;
}

/// Since when the split [pane] of [e] (the one [splitLabel] names) has been
/// working, else since when the session has; null when neither works.
double? splitWorkSince(SessionSummary e, String? pane) => _splitPane(e, pane).$4 ?? e.workSince;

/// «cuánto lleva»: how long the split [pane] of [e] (else the session) has been
/// working at [now] (the feed's clock), as [feedWorkFor] writes it. Null when
/// the session is not working or the server does not say since when.
String? splitWorkFor(SessionSummary e, String? pane, double now) {
  if (feedMark(e) != FeedMark.working) return null;
  final double? since = splitWorkSince(e, pane);
  return since == null ? null : feedWorkFor(now, since);
}

/// Index, count, row and work start of the split [pane] of [e] (count 0: no
/// pane list, the feed's own pane).
(int, int, PaneRow, double?) _splitPane(SessionSummary e, String? pane) {
  final List<PaneSummary> panes = <PaneSummary>[...e.paneList]
    ..sort((PaneSummary a, PaneSummary b) => paneNumber(a.pane).compareTo(paneNumber(b.pane)));
  if (panes.isEmpty) {
    return (0, 0, PaneRow(pane: e.pane ?? '', agent: e.agent, model: e.model, effort: e.effort), e.workSince);
  }
  int i = panes.indexWhere((PaneSummary p) => p.pane == pane);
  if (i < 0) i = panes.indexWhere((PaneSummary p) => p.pane == e.pane);
  if (i < 0) i = 0;
  final PaneSummary p = panes[i];
  return (i, panes.length, PaneRow(pane: p.pane, agent: p.agent, model: p.model, effort: p.effort), p.workSince);
}

/// Polls the pane rows of one session while visible. The web page polls
/// `/state?live=1` every 2 s for everything it draws; here only the dock
/// needs them, so every 5 s (names, models and dots change rarely) plus
/// right away on open and on [refresh]. Notifies only on a real change.
class PaneTracker extends ChangeNotifier {
  PaneTracker({required this.session, required Connection connection, this.every = const Duration(seconds: 5)})
      : _connection = connection;

  final String session;
  final Connection _connection;
  final Duration every;

  List<PaneRow> _rows = const <PaneRow>[];
  bool _visible = false;
  bool _busy = false;
  bool _disposed = false;
  Timer? _timer;

  List<PaneRow> get rows => _rows;

  /// Feeds rows from elsewhere (tests, or a caller that already has them).
  void setRows(List<PaneRow> rows) {
    if (listEquals(rows, _rows)) return;
    _rows = List<PaneRow>.unmodifiable(rows);
    notifyListeners();
  }

  void setVisible(bool visible) {
    if (_visible == visible) return;
    _visible = visible;
    _timer?.cancel();
    if (visible) unawaited(refresh());
  }

  Future<void> refresh() async {
    if (_busy || _disposed) return;
    final ComandosApi? api = _connection.api;
    _timer?.cancel();
    if (api == null) return;
    _busy = true;
    try {
      final ApiResponse r = await api.request('GET', '/state', query: const <String, String>{'live': '1'});
      if (!_disposed && r.ok && r.json is List) setRows(paneRowsFor(r.json, session));
    } catch (_) {
      // Offline: keep the chips as they were; the next round retries.
    } finally {
      _busy = false;
      if (!_disposed && _visible) _timer = Timer(every, () => unawaited(refresh()));
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    super.dispose();
  }
}
