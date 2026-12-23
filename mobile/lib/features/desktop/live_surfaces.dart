/// Which workspace surfaces the desktop shell keeps mounted, least recent
/// first.
///
/// A surface is one session in one mode: its terminal (with the PTY attached
/// to tmux) or its chat (with its controller and loaded history). Keeping the
/// last few mounted makes switching tabs, or Terminal ↔ Chat, instant. The cap
/// is strict: the surface that falls out is removed from the tree, so Flutter
/// disposes its State and with it the PTY, timers, controllers and streams.
class LiveSurfaces {
  LiveSurfaces({this.cap = defaultCap}) : assert(cap >= 1);

  /// The one on screen plus the three most recent.
  static const int defaultCap = 4;

  final int cap;
  final List<String> _ids = <String>[];

  /// Least recent first; the last one is the surface on screen.
  List<String> get ids => List<String>.unmodifiable(_ids);

  int get length => _ids.length;

  bool contains(String id) => _ids.contains(id);

  static String idOf(String session, {required bool chat}) => '$session\x00${chat ? 'c' : 't'}';

  static String sessionOf(String id) => id.substring(0, id.length - 2);

  static bool isChat(String id) => id.endsWith('\x00c');

  /// Marks [id] most recent and returns the ids that stop being kept:
  /// surfaces of sessions that [exists] says are gone, and the least recent
  /// ones over [cap]. [id] itself is never dropped.
  List<String> touch(String id, {bool Function(String session)? exists}) {
    final List<String> dropped = <String>[];
    _ids
      ..remove(id)
      ..add(id);
    if (exists != null) {
      _ids.removeWhere((String other) {
        if (other == id || exists(sessionOf(other))) return false;
        dropped.add(other);
        return true;
      });
    }
    while (_ids.length > cap) {
      dropped.add(_ids.removeAt(0));
    }
    return dropped;
  }

  /// Stops keeping every surface of [session] (its tab was closed) and
  /// returns their ids.
  List<String> forget(String session) {
    final List<String> dropped = _ids.where((String id) => sessionOf(id) == session).toList();
    _ids.removeWhere(dropped.contains);
    return dropped;
  }

  /// Drops everything (no session open).
  void clear() => _ids.clear();
}
