// «Ficha viva»: the pure rules of the web's «Sesiones» feed, copied from
// crates/comandos-web-view/src/session_feed.rs (mark, verb, ago, groups, chips,
// initials, agent glyph, the «Te espera» pin and the time buckets).
import '../../core/models/session_feed.dart';

/// The K5 mark of a row or tab chip: one accent, more intense = more urgent.
enum FeedMark {
  /// ask / limit: solid violet chip, violet verb and quote bar.
  waiting,

  /// work: the faint violet ring with a gap (spinning on the web).
  working,

  /// unread: 6–7 px violet dot.
  unread,
  none,
}

FeedMark feedMark(SessionSummary e) {
  if (e.state.waitsForHuman) return FeedMark.waiting;
  if (e.state == SessionState.work) return FeedMark.working;
  if (e.unread) return FeedMark.unread;
  return FeedMark.none;
}

/// «pide permiso», «está trabajando», «respondió», …
String feedVerb(SessionSummary e) {
  switch (e.state) {
    case SessionState.ask:
      return 'pide permiso';
    case SessionState.limit:
      return 'llegó al límite de uso';
    case SessionState.work:
      return 'está trabajando';
    case SessionState.idle:
      return e.reply.trim().isEmpty ? 'sin actividad' : 'respondió';
  }
}

/// «hace cuánto»: `ahora`, `14 min`, `3 h`, `2 d`. Empty when unknown.
String feedAgo(double now, double ts) {
  if (ts <= 0 || now <= 0) return '';
  final double minutes = ((now - ts) < 0 ? 0 : (now - ts)) / 60;
  final int m = minutes.floor();
  if (m < 1) return 'ahora';
  if (m < 60) return '$m min';
  final int hours = (m / 60).round();
  if (hours < 24) return '$hours h';
  return '${(hours / 24).round()} d';
}

/// «cuánto lleva» trabajando, from [since] to [now] (seconds since epoch):
/// `<1 min`, `7 min` (1–59), `1 h 05` from an hour on.
String feedWorkFor(double now, double since) {
  final int m = ((now - since) < 0 ? 0 : (now - since)) ~/ 60;
  if (m < 1) return '<1 min';
  if (m < 60) return '$m min';
  return '${m ~/ 60} h ${(m % 60).toString().padLeft(2, '0')}';
}

enum FeedGroup {
  now('Ahora'),
  lastHour('Última hora'),
  today('Hoy'),
  before('Antes');

  const FeedGroup(this.label);
  final String label;
}

/// [dayStart]: local midnight in epoch seconds.
FeedGroup feedGroup(double now, double ts, double dayStart) {
  final double age = now - ts;
  if (ts <= 0) return FeedGroup.before;
  if (age < 300) return FeedGroup.now;
  if (age < 3600) return FeedGroup.lastHour;
  if (ts >= dayStart) return FeedGroup.today;
  return FeedGroup.before;
}

/// Local midnight of [nowSec] (phone timezone, like the browser).
double localDayStart(double nowSec) {
  final DateTime t = DateTime.fromMillisecondsSinceEpoch((nowSec * 1000).round());
  return DateTime(t.year, t.month, t.day).millisecondsSinceEpoch / 1000;
}

/// Avatar letters: first letter of the first two words, else the first two characters.
String feedInitials(String label) {
  final List<String> words = label
      .split(RegExp(r'[^\p{L}\p{N}]+', unicode: true))
      .where((String w) => w.isNotEmpty)
      .toList();
  if (words.isEmpty) return '';
  String take(String w, int n) {
    final List<int> r = w.runes.toList();
    return String.fromCharCodes(r.take(n));
  }

  final String out = words.length == 1 ? take(words[0], 2) : take(words[0], 1) + take(words[1], 1);
  return out.toUpperCase();
}

/// Small corner glyph of the agent: ✻ Claude, ◎ Codex, π Oh My Pi.
String? feedGlyph(String agent) => switch (agent) {
      'claude' => '✻',
      'codex' => '◎',
      'omp' => 'π',
      'muse' => 'M',
      _ => null,
    };

/// The quoted block: the menu's question while it waits on one, else the
/// reply. The reply is readable text, not markdown source ([feedPlain]). The
/// question is what the person is about to approve or answer, so it stays as
/// it was asked, on one line: cleaning it would turn `rm *tmp*` into
/// `rm tmp` and a url into its host. Worked out once per summary, so a row's
/// `build` only looks it up.
String feedQuote(SessionSummary e) => _quotes[e] ??= _quoteOf(e);

String _quoteOf(SessionSummary e) {
  final String q = e.ask?.question ?? '';
  if (e.state == SessionState.ask && q.trim().isNotEmpty) return _oneLine(q);
  return feedPlain(e.reply).trim();
}

final RegExp _spaces = RegExp(r'\s+');

String _oneLine(String s) => s.split(_spaces).where((String w) => w.isNotEmpty).join(' ');

/// «Tú: …» text (one line), cleaned and kept like [feedQuote].
String feedPrompt(SessionSummary e) => _prompts[e] ??= _oneLine(feedPlain(e.prompt));

// Keyed by the summary object: an entry goes when the feed drops its summary.
final Expando<String> _quotes = Expando<String>('feedQuote');
final Expando<String> _prompts = Expando<String>('feedPrompt');

/// Anything [feedPlain] could change. Most previews have none of it.
final RegExp _mdHint = RegExp(r'[\[*_~>]|://|^[ \t]*[-+][ \t]', multiLine: true);

/// `[text](url)` and `![alt](url)`. The label may wrap onto the next line
/// (not across a blank one); the url may hold one level of parentheses.
/// Never right after a letter, a digit or a `]`: `arr[0](x)` and
/// `m[i][j](x)` are code that indexes and calls, not links.
final RegExp _mdLink = RegExp(
  r'!?(?<![\p{L}\p{N}\]])\[((?:[^\[\]\n]|\n(?![ \t]*\n))*)\]\(((?:[^()\n]|\([^()\n]*\))*)\)',
  unicode: true,
);

/// A link the server's length cut left without its `)`, at the very end.
final RegExp _mdLinkCut = RegExp(r'!?(?<![\p{L}\p{N}\]])\[([^\[\]\n]*)\]\([^)\s]*\s*$', unicode: true);

/// A link label the cut left without its `]`, at the very end. Only after a
/// space or at the start: `arr[0` is not one.
final RegExp _mdLabelCut = RegExp(r'(^|\s)!?\[([^\[\]\n]*)$');
final RegExp _mdAutolink = RegExp(r'<((?:https?|file)://[^\s<>]+)>');
final RegExp _mdBareUrl = RegExp(r'''(?:https?|file)://[^\s<>"']+''');
final RegExp _mdBullet = RegExp(r'^[ \t]*[-*+][ \t]+', multiLine: true);
final RegExp _mdQuoteMark = RegExp(r'^[ \t]*(?:>[ \t]?)+', multiLine: true);
final RegExp _mdStrike = RegExp(r'~~(?=\S)([^~\n]+?)(?<=\S)~~');

// Emphasis opens after a non-word character and closes before one, so
// `snake_case`, `2*3*4`, `2**3` and `__init__` stay as they are.
final RegExp _mdBold = RegExp(
  r'(?<![\p{L}\p{N}_*])\*\*(?=[^\s.,;:/\\)\]*])([^\n]+?)(?<=[^\s*])\*\*(?![\p{L}\p{N}_*])',
  unicode: true,
);
final RegExp _mdStar = RegExp(
  r'(?<![\p{L}\p{N}_*])\*(?=[^\s.,;:/\\)\]*])([^*\n]+?)(?<=\S)\*(?![\p{L}\p{N}_*])',
  unicode: true,
);
final RegExp _mdUnder = RegExp(
  r'(?<![\p{L}\p{N}_])_(?=[^\s_])([^_\n]+?)(?<=\S)_(?![\p{L}\p{N}_])',
  unicode: true,
);

const String _urlTail = '.,;:!?)]}\'"…';
final RegExp _urlQuery = RegExp('[?#]');
final RegExp _urlPath = RegExp('[/?#]');

/// Markdown source as the text a person reads in a preview: link labels
/// without their urls, bare urls as their host, `file://` paths as the file
/// name, no emphasis marks, `·` for list bullets, no `>` quote marks.
/// Numbered items (`1. `) and line breaks stay. Pure.
String feedPlain(String s) {
  if (s.isEmpty || !_mdHint.hasMatch(s)) return s;
  String out = s;
  // Twice: an image inside a link (`[![alt](img)](url)`) needs the second pass.
  for (int i = 0; i < 2 && _mdLink.hasMatch(out); i++) {
    out = out.replaceAllMapped(_mdLink, (Match m) {
      final String label = m[1]!.trim();
      return label.isNotEmpty ? label : _urlShort(m[2]!.trim());
    });
  }
  out = out.replaceFirstMapped(_mdLinkCut, (Match m) => m[1]!);
  out = out.replaceFirstMapped(_mdLabelCut, (Match m) => '${m[1]}${m[2]}');
  out = out.replaceAllMapped(_mdAutolink, (Match m) => _urlShort(m[1]!));
  out = out.replaceAllMapped(_mdBareUrl, (Match m) {
    final String url = m[0]!;
    final int end = _urlEnd(url);
    return _urlShort(url.substring(0, end)) + url.substring(end);
  });
  out = out.replaceAll(_mdQuoteMark, '');
  out = out.replaceAll(_mdBullet, '· ');
  out = out.replaceAllMapped(_mdStrike, (Match m) => m[1]!);
  out = out.replaceAllMapped(_mdBold, (Match m) => m[1]!);
  out = out.replaceAllMapped(_mdStar, (Match m) => m[1]!);
  out = out.replaceAllMapped(_mdUnder, (Match m) => m[1]!);
  return out;
}

/// Where a url found in running text ends: before the sentence's own
/// punctuation, keeping a `)` that closes a `(` of the url.
int _urlEnd(String url) {
  int end = url.length;
  while (end > 0) {
    final String c = url[end - 1];
    if (!_urlTail.contains(c)) break;
    if (c == ')') {
      final String head = url.substring(0, end);
      if ('('.allMatches(head).length >= ')'.allMatches(head).length) break;
    }
    end--;
  }
  return end;
}

/// `host[:port]` of a web url (never its user or password), the file name of
/// a `file://` one.
String _urlShort(String url) {
  final int scheme = url.indexOf('://');
  if (scheme < 0) return url;
  String rest = url.substring(scheme + 3);
  if (url.startsWith('file:')) {
    final int cut = rest.indexOf(_urlQuery);
    if (cut >= 0) rest = rest.substring(0, cut);
    final List<String> parts = rest.split('/').where((String p) => p.isNotEmpty).toList();
    if (parts.isEmpty) return url;
    try {
      return Uri.decodeComponent(parts.last);
    } on ArgumentError {
      return parts.last;
    } on FormatException {
      return parts.last;
    }
  }
  final int end = rest.indexOf(_urlPath);
  if (end >= 0) rest = rest.substring(0, end);
  final int at = rest.lastIndexOf('@');
  if (at >= 0) rest = rest.substring(at + 1);
  return rest.isEmpty ? url : rest;
}

/// Filter chips «Todas / Sin leer / Permisos / Trabajando».
enum FeedChip {
  all('Todas'),
  unread('Sin leer'),
  perm('Permisos'),
  work('Trabajando');

  const FeedChip(this.label);
  final String label;

  bool matches(SessionSummary e) => switch (this) {
        FeedChip.all => true,
        FeedChip.unread => e.unread,
        FeedChip.perm => e.state == SessionState.ask,
        FeedChip.work => e.state == SessionState.work,
      };
}

class FeedCounts {
  const FeedCounts({this.all = 0, this.unread = 0, this.perm = 0, this.work = 0, this.waiting = 0});

  final int all;
  final int unread;
  final int perm;
  final int work;

  /// ask + limit: the violet badge of the «Sesiones» tab.
  final int waiting;

  int of(FeedChip c) => switch (c) {
        FeedChip.all => all,
        FeedChip.unread => unread,
        FeedChip.perm => perm,
        FeedChip.work => work,
      };

  @override
  bool operator ==(Object other) =>
      other is FeedCounts &&
      other.all == all &&
      other.unread == unread &&
      other.perm == perm &&
      other.work == work &&
      other.waiting == waiting;

  @override
  int get hashCode => Object.hash(all, unread, perm, work, waiting);
}

FeedCounts feedCounts(List<SessionSummary> list) {
  int n(FeedChip c) => list.where(c.matches).length;
  return FeedCounts(
    all: list.length,
    unread: n(FeedChip.unread),
    perm: n(FeedChip.perm),
    work: n(FeedChip.work),
    waiting: list.where((SessionSummary e) => e.state.waitsForHuman).length,
  );
}

class FeedLayout {
  const FeedLayout(this.pinned, this.groups);

  /// «TE ESPERA · N» (oldest first, outside the scroll on the web).
  final List<SessionSummary> pinned;

  /// The rest, most recent first, cut into time buckets.
  final List<(FeedGroup, List<SessionSummary>)> groups;

  bool get isEmpty => pinned.isEmpty && groups.isEmpty;
}

/// Same as the web's `layout`: both parts respect the chip.
FeedLayout feedLayout(List<SessionSummary> list, FeedChip chip, double now, double dayStart) {
  final List<SessionSummary> pinned =
      list.where((SessionSummary e) => chip.matches(e) && e.state.waitsForHuman).toList();
  _stableSort(pinned, (SessionSummary a, SessionSummary b) => a.ts.compareTo(b.ts));
  final List<SessionSummary> rest =
      list.where((SessionSummary e) => chip.matches(e) && !e.state.waitsForHuman).toList();
  _stableSort(rest, (SessionSummary a, SessionSummary b) => b.ts.compareTo(a.ts));
  final List<(FeedGroup, List<SessionSummary>)> groups = <(FeedGroup, List<SessionSummary>)>[];
  for (final SessionSummary e in rest) {
    final FeedGroup g = feedGroup(now, e.ts, dayStart);
    if (groups.isNotEmpty && groups.last.$1 == g) {
      groups.last.$2.add(e);
    } else {
      groups.add((g, <SessionSummary>[e]));
    }
  }
  return FeedLayout(pinned, groups);
}

/// Whether opening the session would move its «seen» mark.
bool feedNeedsSeen(SessionSummary e) => e.unread || e.ts > e.seen;

void _stableSort<T>(List<T> list, int Function(T, T) cmp) {
  final List<(int, T)> indexed = <(int, T)>[for (int i = 0; i < list.length; i++) (i, list[i])];
  indexed.sort(((int, T) a, (int, T) b) {
    final int c = cmp(a.$2, b.$2);
    return c != 0 ? c : a.$1.compareTo(b.$1);
  });
  for (int i = 0; i < list.length; i++) {
    list[i] = indexed[i].$2;
  }
}

/// The model line of a tab (cv-head subtitle): first model, «+N» for the other panes.
/// Same shortening as the web's `tab_model_short`.
String modelLine(SessionSummary? e) {
  if (e == null) return '';
  final List<String> models = <String>[
    for (final PaneSummary p in e.paneList)
      if (p.model.isNotEmpty) p.model,
  ];
  if (models.isEmpty && e.model.isNotEmpty) models.add(e.model);
  if (models.isEmpty) return '';
  final String first = tabModelShort(models.first);
  return models.length > 1 ? '$first +${models.length - 1}' : first;
}

String tabModelShort(String model) {
  String m = model;
  final int nl = m.lastIndexOf(RegExp('[\n\r  ]'));
  final int lineStart = nl < 0 ? 0 : nl + 1;
  final int bracket = m.indexOf('[', lineStart);
  if (bracket >= 0) m = m.substring(0, bracket);
  m = m.replaceFirst('claude-', '');
  final int dash = m.lastIndexOf('-');
  if (dash >= 0) {
    final String tail = m.substring(dash + 1);
    if (tail == '5' || (tail.length == 8 && tail.startsWith('202') && RegExp(r'^\d+$').hasMatch(tail))) {
      return m.substring(0, dash);
    }
  }
  return m;
}
