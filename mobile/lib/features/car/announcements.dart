import '../voice/reply_feed.dart';
import '../voice/text_prep.dart';

/// What Modo auto says when another session finishes or asks: the queue
/// (one at a time, each turn once) and the words. Pure Dart.

/// The first sentence or two of a reply, to be heard while driving.
class ReplySummary {
  const ReplySummary(this.summary, {required this.more, required this.full});

  /// One or two sentences, at most about [kSummaryChars] characters.
  final String summary;

  /// The reply says more than [summary] (offer to read it all).
  final bool more;

  /// The whole reply as speakable text.
  final String full;
}

const int kSummaryChars = 200;

/// [markdown] → its first one or two sentences (code, links and markup
/// taken out like any reading). Deterministic: no model.
ReplySummary summarizeReply(String markdown, {int max = kSummaryChars}) {
  final String full = prepareForSpeech(markdown).trim();
  final List<String> sentences = splitSentences(full.replaceAll('\n\n', ' '));
  final StringBuffer b = StringBuffer();
  int taken = 0;
  for (final String s in sentences) {
    if (taken == 2) break;
    if (b.isNotEmpty && b.length + 1 + s.length > max) break;
    if (b.isEmpty && s.length > max) {
      // One long sentence: cut at a word.
      int cut = s.lastIndexOf(' ', max);
      if (cut < max ~/ 2) cut = max;
      b.write('${s.substring(0, cut).trimRight().replaceAll(RegExp(r'[,;:]$'), '')}…');
      taken = 1;
      return ReplySummary(b.toString(), more: true, full: full);
    }
    if (b.isNotEmpty) b.write(' ');
    b.write(s);
    taken++;
  }
  return ReplySummary(b.toString(), more: taken < sentences.length, full: full);
}

/// How a session is named aloud: its name without the separators.
String spokenSession(String session) {
  final String s = session.replaceAll(RegExp(r'[-_.]+'), ' ').trim();
  return s.isEmpty ? 'Una sesión' : s;
}

const String kOfferFull = 'Quieres la respuesta completa?';

/// The words for [e]: «sesión. resumen» (+ the offer to read it all).
String announcementText(ReplyEvent e, {String? name}) {
  final String who = name ?? spokenSession(e.session);
  final ReplySummary s = summarizeReply(e.text);
  if (e.kind == ReplyKind.ask) {
    final String what = s.summary.isEmpty ? '' : ' ${_end(s.summary)}';
    return '$who pide permiso.$what Dime qué le respondo.';
  }
  if (s.summary.isEmpty) return '$who terminó.';
  return s.more ? '$who. ${_end(s.summary)} $kOfferFull' : '$who. ${_end(s.summary)}';
}

String _end(String s) {
  final String t = s.trim();
  return RegExp(r'[.!?…:]$').hasMatch(t) ? t : '$t.';
}

/// The announcements waiting to be said: one serial queue, each turn once
/// (by [ReplyEvent.dedupeKey]), in arrival order. An «ask_cleared» takes its
/// pending «ask» out (it was answered elsewhere); events older than [maxAge]
/// are not announced (a phone that was offline does not read the past hour).
class AnnouncementQueue {
  AnnouncementQueue({this.maxAge = const Duration(minutes: 10), int Function()? nowMs, this.seenCap = 300})
      : _now = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  final Duration maxAge;
  final int seenCap;
  final int Function() _now;
  final List<ReplyEvent> _items = <ReplyEvent>[];
  final Set<String> _seen = <String>{};
  final List<String> _seenOrder = <String>[];

  bool get isEmpty => _items.isEmpty;
  bool get isNotEmpty => _items.isNotEmpty;
  int get length => _items.length;
  List<ReplyEvent> get pending => List<ReplyEvent>.unmodifiable(_items);

  /// Queues [e]; false when it was a repeat, stale, or not something to say.
  bool add(ReplyEvent e) {
    if (e.kind == ReplyKind.askCleared) {
      _items.removeWhere((ReplyEvent x) =>
          x.kind == ReplyKind.ask && x.session == e.session && x.pane == e.pane && x.turn == e.turn);
      return false;
    }
    if (e.atMs > 0 && _now() - e.atMs > maxAge.inMilliseconds) return false;
    if (!_mark(e.dedupeKey)) return false;
    _items.add(e);
    return true;
  }

  /// Marks a turn as already said (the call read it itself).
  void markSaid(ReplyEvent e) => _mark(e.dedupeKey);

  bool _mark(String key) {
    if (_seen.contains(key)) return false;
    _seen.add(key);
    _seenOrder.add(key);
    while (_seenOrder.length > seenCap) {
      _seen.remove(_seenOrder.removeAt(0));
    }
    return true;
  }

  /// The next one to say, taken out of the queue.
  ReplyEvent? take() => _items.isEmpty ? null : _items.removeAt(0);

  /// Puts [e] back at the front (it was interrupted before it was heard).
  void putBack(ReplyEvent e) => _items.insert(0, e);

  void clear() => _items.clear();
}
