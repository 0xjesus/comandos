import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import '../api/api_client.dart';
import '../connection.dart';
import '../models/json_read.dart';

/// One slash command of an agent (`GET /commands/slash`): a built-in, a skill
/// of the person, a plugin's or the project's.
@immutable
class SlashCommand {
  SlashCommand({
    required this.name,
    required this.insert,
    this.kind = 'builtin',
    this.description = '',
    this.argHint,
    this.args = const <String>[],
    this.delivery = 'paste',
  }) : lower = name.toLowerCase();

  /// «/compact»: what is compared and what the pill shows.
  final String name;

  /// What completing writes; a trailing space means it takes an argument.
  final String insert;

  /// `builtin` | `skill` | `command` | `plugin` | `project` | `bundled`.
  final String kind;
  final String description;

  /// «[instructions]»; null when it takes none.
  final String? argHint;
  final List<String> args;
  final String delivery;

  /// [name] in lower case, computed once: what every keystroke filters on.
  final String lower;

  bool get takesArgs => insert.endsWith(' ');

  /// «skill», «plugin», «proyecto»…; empty for a built-in.
  String get kindLabel => switch (kind) {
        'skill' => 'skill',
        'command' => 'comando',
        'plugin' => 'plugin',
        'project' => 'proyecto',
        'bundled' => 'integrada',
        _ => '',
      };

  static final RegExp _name = RegExp(r'^/[A-Za-z0-9][\w:.-]{0,63}$');

  static SlashCommand? tryParse(Map<String, Object?> m) {
    final String name = readString(m, 'name');
    if (!_name.hasMatch(name)) return null;
    final String insert = readString(m, 'insert');
    final Object? a = m['args'];
    final List<String> args =
        a is List ? <String>[for (final Object? s in a) if (s is String && s.isNotEmpty) s] : const <String>[];
    final String hint = readString(m, 'argHint');
    return SlashCommand(
      name: name,
      // The completion must be the command itself (and at most a space).
      insert: insert == name || insert == '$name ' ? insert : name,
      kind: readString(m, 'kind', 'builtin'),
      description: readString(m, 'description'),
      // No hint from the agent: its known values say what it takes.
      argHint: hint.isNotEmpty ? hint : (args.isEmpty ? null : args.join(' | ')),
      args: args,
      delivery: readString(m, 'delivery', 'paste'),
    );
  }
}

/// The commands of one agent on one account in one session, ready to filter
/// in memory.
class SlashSet {
  SlashSet({required this.agent, required this.etag, required List<SlashCommand> commands})
      : commands = List<SlashCommand>.unmodifiable(commands),
        byName = <String, SlashCommand>{for (final SlashCommand c in commands.reversed) c.lower: c};

  /// The server's name of the agent (`claude`, `agy`…).
  final String agent;
  final String etag;
  final List<SlashCommand> commands;

  /// Lower-case name → command (the first of a repeated name wins).
  final Map<String, SlashCommand> byName;

  bool get isEmpty => commands.isEmpty;

  /// The command named exactly [token] («/compact»), whatever its case.
  SlashCommand? exact(String token) => byName[token.toLowerCase()];

  /// Commands for what is typed after the slash: those that start with it
  /// first, then those that hold its letters in order, each group in the
  /// catalogue's order. All of them (the list that shows them builds only
  /// the rows on screen); [limit] cuts it for a caller that wants fewer. One
  /// pass over at most a few hundred names already in lower case: no disk,
  /// no network, no sort.
  List<SlashCommand> match(String token, {int? limit}) {
    final String q = token.toLowerCase();
    final int max = limit ?? commands.length;
    if (q.length <= 1) return commands.length <= max ? commands : commands.sublist(0, max);
    final List<SlashCommand> starts = <SlashCommand>[];
    final List<SlashCommand> loose = <SlashCommand>[];
    for (final SlashCommand c in commands) {
      if (c.lower.startsWith(q)) {
        starts.add(c);
        if (starts.length >= max) return starts;
      } else if (loose.length < max && _subsequence(q, c.lower)) {
        loose.add(c);
      }
    }
    final int room = max - starts.length;
    if (room > 0) starts.addAll(loose.length <= room ? loose : loose.sublist(0, room));
    return starts;
  }

  /// Every letter of [q] (after its slash) appears in [name], in order.
  static bool _subsequence(String q, String name) {
    int at = 1;
    for (int i = 1; i < q.length; i++) {
      final int found = name.indexOf(q[i], at);
      if (found < 0) return false;
      at = found + 1;
    }
    return true;
  }
}

/// The slash commands of the agents this app talks to, kept in memory.
///
/// One request per pane (its agent, account, session and pane: the commands
/// of a project depend on the folder the pane is in), made the first time a
/// `/` is typed there. Panes whose catalogue is the same share one set: a
/// new pane asks with the `etag` of the set its agent already has here, and
/// an unchanged catalogue costs one tiny answer instead of a download. After
/// [maxAge] the next use revalidates the same way. At most [maxKeys] panes
/// are remembered and [maxSets] different sets kept, the least recently used
/// going first; a pane that was let go is asked again with the etag it had.
/// Requests in flight are shared, and a failed one is not repeated for
/// [retryAfter]. Nothing here runs per keystroke: [peek] is two map lookups.
class SlashCatalog {
  SlashCatalog(this._api, {int Function()? nowMs}) : _now = nowMs ?? _clock;

  /// The catalogue of [connection] (one per paired desktop link).
  factory SlashCatalog.of(Connection connection) =>
      _byConnection[connection] ??= SlashCatalog(() => connection.api);

  static final Expando<SlashCatalog> _byConnection = Expando<SlashCatalog>('slash-catalog');
  static int _clock() => DateTime.now().millisecondsSinceEpoch;

  static const int maxSets = 8;
  static const int maxKeys = 32;
  static const Duration maxAge = Duration(minutes: 5);
  static const Duration retryAfter = Duration(seconds: 30);

  final ComandosApi? Function() _api;
  final int Function() _now;

  /// Pane key → the etag it has and when it was last checked (light: 32).
  final LinkedHashMap<String, ({String etag, int atMs})> _keys = LinkedHashMap<String, ({String etag, int atMs})>();

  /// Agent, account and etag → the set (the heavy part: 8).
  final LinkedHashMap<String, SlashSet> _pool = LinkedHashMap<String, SlashSet>();

  /// The etag a pane let go had: it is asked again with it.
  final LinkedHashMap<String, String> _lastEtag = LinkedHashMap<String, String>();
  final Map<String, Future<SlashSet?>> _flying = <String, Future<SlashSet?>>{};
  final Map<String, int> _failedAtMs = <String, int>{};

  /// Bumps when a set arrives or changes: pills and strips painted before it
  /// came repaint.
  final ValueNotifier<int> version = ValueNotifier<int>(0);

  static String keyOf(String session, String? pane, String agent, String account) =>
      '$agent\u0001$account\u0001$session\u0001${pane ?? ''}';

  static String _poolKey(String key, String etag) {
    // agent and account are the first two parts of a key.
    final int second = key.indexOf('\u0001', key.indexOf('\u0001') + 1);
    return '${key.substring(0, second)}\u0001$etag';
  }

  /// What is in memory for this pane; null before the first answer. Never
  /// asks the server.
  SlashSet? peek(String session, String? pane, String agent, String account) {
    if (agent.isEmpty) return null;
    final String key = keyOf(session, pane, agent, account);
    final ({String etag, int atMs})? e = _keys[key];
    return e == null ? null : _pool[_poolKey(key, e.etag)];
  }

  /// True while the first answer for this pane is on its way.
  bool loading(String session, String? pane, String agent, String account) =>
      _flying.containsKey(keyOf(session, pane, agent, account)) && peek(session, pane, agent, account) == null;

  /// Every pane is revalidated the next time it is used (the app came back).
  void markStale() {
    for (final String k in _keys.keys.toList(growable: false)) {
      _keys[k] = (etag: _keys[k]!.etag, atMs: 0);
    }
  }

  /// The set for this pane: from memory when it is fresh, else asked for
  /// (once, however many callers). A stale set is returned at once and
  /// revalidated behind. Null when there is no agent, no link, or the request
  /// failed (tried again after [retryAfter]).
  Future<SlashSet?> ensure({
    required String session,
    String? pane,
    required String agent,
    required String account,
  }) {
    if (agent.isEmpty) return SynchronousFuture<SlashSet?>(null);
    final String key = keyOf(session, pane, agent, account);
    final ({String etag, int atMs})? entry = _keys[key];
    final SlashSet? have = entry == null ? null : _pool[_poolKey(key, entry.etag)];
    final int now = _now();
    if (entry != null && have != null) {
      // Used: both go to the young end.
      _touch(key, entry, have);
      if (now - entry.atMs < maxAge.inMilliseconds) return SynchronousFuture<SlashSet?>(have);
      if (!_flying.containsKey(key) && !_failedLately(key, now)) unawaited(_fetch(key, session, pane, have));
      return SynchronousFuture<SlashSet?>(have);
    }
    final Future<SlashSet?>? flying = _flying[key];
    if (flying != null) return flying;
    if (_failedLately(key, now)) return SynchronousFuture<SlashSet?>(null);
    return _fetch(key, session, pane, null);
  }

  void _touch(String key, ({String etag, int atMs}) entry, SlashSet set) {
    _keys
      ..remove(key)
      ..[key] = entry;
    final String pk = _poolKey(key, entry.etag);
    _pool
      ..remove(pk)
      ..[pk] = set;
  }

  bool _failedLately(String key, int now) {
    final int? at = _failedAtMs[key];
    return at != null && now - at < retryAfter.inMilliseconds;
  }

  Future<SlashSet?> _fetch(String key, String session, String? pane, SlashSet? have) {
    final Future<SlashSet?> f = _load(key, session, pane, have);
    _flying[key] = f;
    return f.whenComplete(() {
      if (identical(_flying[key], f)) _flying.remove(key);
    });
  }

  /// A set this pane may well have: its own, the one it had before it was
  /// let go, or the last one used for the same agent and account (another
  /// pane or session with the same catalogue).
  SlashSet? _candidate(String key, SlashSet? have) {
    if (have != null) return have;
    final String? last = _lastEtag[key];
    if (last != null) {
      final SlashSet? s = _pool[_poolKey(key, last)];
      if (s != null) return s;
    }
    final String prefix = _poolKey(key, '');
    SlashSet? found;
    for (final MapEntry<String, SlashSet> e in _pool.entries) {
      if (e.key.startsWith(prefix)) found = e.value; // the youngest wins
    }
    return found;
  }

  Future<SlashSet?> _load(String key, String session, String? pane, SlashSet? have) async {
    final ComandosApi? api = _api();
    if (api == null) return have;
    try {
      final SlashSet? guess = _candidate(key, have);
      final Map<String, Object?> m = await api.slashCommands(session: session, pane: pane, etag: guess?.etag ?? '');
      _failedAtMs.remove(key);
      final SlashSet set;
      final bool unchanged = readBool(m, 'unchanged');
      // «Unchanged» to a request that named no etag: not an answer to keep.
      if (unchanged && guess == null) throw const FormatException('unchanged without an etag');
      if (unchanged && guess != null) {
        set = guess;
      } else {
        final String etag = readString(m, 'etag');
        // The same catalogue as one already here (another pane): one object.
        set = _pool[_poolKey(key, etag)] ??
            SlashSet(
              agent: readString(m, 'agent'),
              etag: etag,
              commands: <SlashCommand>[
                for (final Map<String, Object?> c in readMapList(m, 'commands'))
                  if (SlashCommand.tryParse(c) case final SlashCommand cmd) cmd,
              ],
            );
      }
      final bool same = identical(set, have);
      _touch(key, (etag: set.etag, atMs: _now()), set);
      _lastEtag.remove(key);
      while (_keys.length > maxKeys) {
        final String old = _keys.keys.first;
        _lastEtag[old] = _keys.remove(old)!.etag;
      }
      while (_lastEtag.length > 2 * maxKeys) {
        _lastEtag.remove(_lastEtag.keys.first);
      }
      while (_pool.length > maxSets) {
        _pool.remove(_pool.keys.first);
      }
      if (!same) version.value++;
      return set;
    } catch (_) {
      // An older desktop (404), no network: no popup, and the composer works
      // as before. Asked again later, not on the next key.
      if (_failedAtMs.length >= 2 * maxKeys) _failedAtMs.clear();
      _failedAtMs[key] = _now();
      return have;
    }
  }
}
