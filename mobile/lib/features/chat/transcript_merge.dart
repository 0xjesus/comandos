import '../../core/models/transcript.dart';

/// What the chat shows after a fresh answer of `POST /chat/transcript`.
class WindowUpdate {
  const WindowUpdate(this.messages, {required this.changed});

  /// Exactly the server's window, in its order.
  final List<ChatMessage> messages;

  /// Anything differs from what was shown before.
  final bool changed;
}

/// Takes the server's latest window as the whole chat, like the web page does
/// (`chat_view.rs`: `me.messages.replace(messages)`). What the chat does with
/// a desktop that sends no message ids; with ids see [adoptLive].
///
/// The result always has the content and order of [incoming], never more.
/// The server sends no message ids and its window is a byte tail, so its
/// start moves freely (a group of tool calls loses lines from the top, the
/// same tool line repeats many times): lining windows up by content to keep
/// older messages pasted the same window twice and left the chat anchored on
/// an old answer. Nothing is kept from [current] except object identity:
/// an unchanged message keeps its object, so its widget, its parsed markdown
/// and an edit made on its card survive the poll. Each old object is reused
/// at most once (two equal messages stay two objects).
WindowUpdate adoptWindow(List<ChatMessage> current, List<ChatMessage> incoming) {
  if (current.length == incoming.length) {
    bool same = true;
    for (int i = 0; i < current.length; i++) {
      if (!current[i].sameAs(incoming[i])) {
        same = false;
        break;
      }
    }
    if (same) return WindowUpdate(current, changed: false);
  }
  final Map<int, List<ChatMessage>> pool = <int, List<ChatMessage>>{};
  for (final ChatMessage m in current) {
    (pool[m.hash] ??= <ChatMessage>[]).add(m);
  }
  ChatMessage keep(ChatMessage next) {
    final List<ChatMessage>? old = pool[next.hash];
    if (old == null) return next;
    for (int i = 0; i < old.length; i++) {
      if (old[i].sameAs(next)) return old.removeAt(i);
    }
    return next;
  }

  return WindowUpdate(
    List<ChatMessage>.unmodifiable(<ChatMessage>[for (final ChatMessage m in incoming) keep(m)]),
    changed: true,
  );
}

/// What a new live window does to the one shown, when the server names its
/// messages ([ChatMessage.id]).
class LiveUpdate {
  const LiveUpdate({required this.live, required this.left, required this.overlap, required this.changed});

  /// The server's window, in its order; an unchanged message keeps its object.
  final List<ChatMessage> live;

  /// Messages of the window before that are now above this one, oldest
  /// first: they left the window, not the conversation.
  final List<ChatMessage> left;

  /// The two windows share a message. False: nothing says what lies between
  /// them (the chat slept through more than a window, or it is another
  /// conversation), so what was kept above cannot be joined to this one.
  final bool overlap;
  final bool changed;
}

/// Lines the new window up with the one shown by message id. Ids are places
/// in the transcript, so unlike content they never match twice or by chance
/// (see [adoptWindow] for what matching by content did).
LiveUpdate adoptLive(List<ChatMessage> current, List<ChatMessage> incoming) {
  final Map<String, ChatMessage> old = <String, ChatMessage>{for (final ChatMessage m in current) m.id: m};
  final Set<String> ids = <String>{for (final ChatMessage m in incoming) m.id};
  int shared = -1;
  for (int i = 0; i < current.length; i++) {
    if (ids.contains(current[i].id)) {
      shared = i;
      break;
    }
  }
  bool same = current.length == incoming.length;
  final List<ChatMessage> live = <ChatMessage>[];
  for (int i = 0; i < incoming.length; i++) {
    final ChatMessage next = incoming[i];
    final ChatMessage? was = old[next.id];
    final ChatMessage keep = was != null && was.sameAs(next) ? was : next;
    // Carry previous incremental render cache forward while a message streams
    // so settled markdown blocks are reused instead of reparsing from line 1.
    if (was != null && !identical(keep, was) && was.role == next.role && was.renderCache != null && next.text.startsWith(was.text)) {
      next.renderCache = was.renderCache;
    }
    if (same && !identical(keep, current[i])) same = false;
    live.add(keep);
  }
  if (same) return LiveUpdate(live: current, left: const <ChatMessage>[], overlap: true, changed: false);
  return LiveUpdate(
    live: List<ChatMessage>.unmodifiable(live),
    left: shared > 0 ? current.sublist(0, shared) : const <ChatMessage>[],
    overlap: current.isEmpty || shared >= 0,
    changed: true,
  );
}

/// The messages one open chat keeps: the server's live window and, above it,
/// the older ones that left it or were asked for («Cargar anteriores»).
///
/// Bounded: never more than [maxRetained] messages, nor more than
/// [maxOlderChars] characters above the window. What goes over is cut from
/// the end the reader is not at, and can be asked for again:
/// * from the top (the oldest) while the reader is at the latest messages;
///   [hasOlder] and [cursor] then say they can be loaded again;
/// * from the bottom of the older ones while the reader is far up loading
///   more: the kept block is then detached from the live window
///   ([gapIndex]), and [dropOlder] goes back to the latest.
class ChatHistory {
  ChatHistory({this.maxRetained = maxRetainedMobile, this.maxOlderChars = maxOlderCharsMobile});

  /// A desktop window keeps about seven pages above the live one: enough to
  /// read a long session back without the feed ever holding thousands of
  /// parsed messages (each keeps its text, its parsed markdown and, while
  /// near the screen, its widgets).
  static const int maxRetainedDesktop = 600;

  /// A phone keeps three pages above the live window.
  static const int maxRetainedMobile = 320;

  /// Characters of text kept above the live window. A message is 1–3 thousand
  /// characters, so the count is what bounds a normal chat; this bounds one
  /// made of pasted logs or hours of dictation (400 000 characters each).
  static const int maxOlderCharsDesktop = 4000000;
  static const int maxOlderCharsMobile = 2000000;

  final int maxRetained;
  final int maxOlderChars;

  List<ChatMessage> _older = const <ChatMessage>[];
  List<ChatMessage> _live = const <ChatMessage>[];
  List<ChatMessage>? _all;
  bool _detached = false;
  bool _hasOlder = false;
  String? _cursor;

  /// The server's latest window.
  List<ChatMessage> get live => _live;

  /// Everything kept, oldest first. The same list object until it changes.
  List<ChatMessage> get messages =>
      _all ??= _older.isEmpty ? _live : List<ChatMessage>.unmodifiable(<ChatMessage>[..._older, ..._live]);

  /// Something older than [messages] can be asked for with [cursor].
  bool get hasOlder => _hasOlder && _cursor != null;

  /// The `before` that reads what is above the first of [messages].
  String? get cursor => _cursor;

  /// Where in [messages] the live window starts when the messages between it
  /// and the older block were let go; null while nothing is missing.
  int? get gapIndex => _detached && _older.isNotEmpty ? _older.length : null;

  /// Takes a fresh live window. [hasMore] and [cursor] are the server's for
  /// that window. [keepOldest]: the reader is in the upper half of the feed,
  /// so what goes over the bound is cut next to the live window instead of
  /// from the top. True when [messages] changed.
  bool applyLive(List<ChatMessage> incoming, {bool hasMore = false, String? cursor, bool keepOldest = false}) {
    if (incoming.isEmpty || incoming.any((ChatMessage m) => m.id.isEmpty)) {
      // A desktop that names no messages (or an empty chat): its window is
      // the whole chat, as before pages existed.
      final WindowUpdate w = adoptWindow(_live, incoming);
      final bool had = _older.isNotEmpty;
      _older = const <ChatMessage>[];
      _detached = false;
      _hasOlder = false;
      _cursor = null;
      if (w.changed) _live = w.messages;
      if (w.changed || had) _all = null;
      return w.changed || had;
    }
    final LiveUpdate u = adoptLive(_live, incoming);
    bool changed = u.changed;
    final Set<String> liveIds = <String>{for (final ChatMessage m in u.live) m.id};
    if (!u.overlap) {
      changed = changed || _older.isNotEmpty;
      _older = const <ChatMessage>[];
      _detached = false;
    } else {
      // Drop any older entry whose id re-entered the live window so `_older`
      // and `_live` never carry duplicate ids (duplicate `m:<id>` keys corrupt
      // CustomScrollView slot mapping).
      final List<ChatMessage> keptOlder = _older.any((ChatMessage m) => liveIds.contains(m.id))
          ? <ChatMessage>[
              for (final ChatMessage m in _older)
                if (!liveIds.contains(m.id)) m,
            ]
          : _older;
      if (keptOlder.length != _older.length) {
        _older = keptOlder;
        changed = true;
      }
      if (u.left.isNotEmpty && !_detached) {
        final Set<String> seen = <String>{for (final ChatMessage m in _older) m.id, ...liveIds};
        final List<ChatMessage> add = <ChatMessage>[
          for (final ChatMessage m in u.left)
            if (seen.add(m.id)) m,
        ];
        if (add.isNotEmpty) {
          _older = <ChatMessage>[..._older, ...add];
          changed = true;
        }
      }
    }
    // Detached: what leaves the window falls in the part that was let go.
    _live = u.live;
    if (_older.isEmpty) {
      // Nothing kept above the window: what is above it is what the server says.
      _detached = false;
      _hasOlder = hasMore && cursor != null && cursor.isNotEmpty;
      _cursor = cursor;
    }
    if (_trim(keepOldest: keepOldest)) changed = true;
    if (changed) _all = null;
    return changed;
  }

  /// Puts a page of older messages above everything. Messages already kept
  /// are skipped (ids), so a page asked twice changes nothing. How many came in.
  int prepend(TranscriptPage page) {
    final Set<String> have = <String>{for (final ChatMessage m in messages) m.id};
    final List<ChatMessage> fresh = <ChatMessage>[
      for (final ChatMessage m in page.messages)
        if (m.id.isNotEmpty && have.add(m.id)) m,
    ];
    final String? next = page.oldestCursor;
    // A page that brings nothing and moves the cursor nowhere is the end:
    // asking again would only repeat it.
    _hasOlder = page.hasMore && (fresh.isNotEmpty || (next != null && next != _cursor));
    if (next != null && next.isNotEmpty) {
      _cursor = next;
    } else if (fresh.isNotEmpty) {
      _cursor = fresh.first.id;
    }
    if (fresh.isEmpty) return 0;
    _older = <ChatMessage>[...fresh, ..._older];
    _trim(keepOldest: true);
    _all = null;
    return fresh.length;
  }

  /// Lets go of everything above the live window («Ir a lo más reciente»);
  /// it can be loaded again from there.
  void dropOlder() {
    if (_older.isEmpty) return;
    _older = const <ChatMessage>[];
    _detached = false;
    _all = null;
    if (_live.isNotEmpty && _live.first.id.isNotEmpty) {
      _hasOlder = true;
      _cursor = _live.first.id;
    }
  }

  void reset() {
    _older = const <ChatMessage>[];
    _live = const <ChatMessage>[];
    _all = null;
    _detached = false;
    _hasOlder = false;
    _cursor = null;
  }

  bool _trim({required bool keepOldest}) {
    if (_older.isEmpty) return false;
    final int count = _older.length + _live.length;
    int chars = 0;
    for (final ChatMessage m in _older) {
      chars += m.text.length;
    }
    int drop = 0;
    while (drop < _older.length && (count - drop > maxRetained || chars > maxOlderChars)) {
      chars -= (keepOldest ? _older[_older.length - 1 - drop] : _older[drop]).text.length;
      drop++;
    }
    if (drop == 0) return false;
    if (keepOldest && drop < _older.length) {
      _older = _older.sublist(0, _older.length - drop);
      _detached = true;
      return true;
    }
    // From the top, or nothing left of the block: what was cut is right
    // above the first message kept, and its id reads it again.
    _older = keepOldest ? const <ChatMessage>[] : _older.sublist(drop);
    if (_older.isEmpty) _detached = false;
    final ChatMessage? first = _older.isNotEmpty ? _older.first : (_live.isNotEmpty ? _live.first : null);
    if (first != null && first.id.isNotEmpty) {
      _hasOlder = true;
      _cursor = first.id;
    }
    return true;
  }
}
