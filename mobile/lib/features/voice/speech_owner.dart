import 'package:flutter/foundation.dart';

/// Process-wide speech coordinator so a phone-call Modo Auto session never
/// double-reads alongside `SessionView`'s `ChatAutoReader`.
///
/// While a call holds ownership, every other auto-reader stays silent. On
/// hang-up the call records the digests of replies it already read so the
/// chat view does not re-read the last reply.
class SpeechOwner extends ChangeNotifier {
  SpeechOwner._();

  static final SpeechOwner instance = SpeechOwner._();

  String? _owner;
  final Set<String> _spokenDigests = <String>{};

  String? get owner => _owner;
  bool get callActive => _owner != null;

  bool owns(String key) => _owner == null || _owner == key;

  void acquire(String key) {
    if (_owner == key) return;
    _owner = key;
    notifyListeners();
  }

  void release(String key) {
    if (_owner != key) return;
    _owner = null;
    notifyListeners();
  }

  void markSpokenDigest(String digest) {
    if (_spokenDigests.length > 256) {
      _spokenDigests.remove(_spokenDigests.first);
    }
    _spokenDigests.add(digest);
  }

  bool wasSpokenDigest(String digest) => _spokenDigests.contains(digest);

  @visibleForTesting
  void resetForTest() {
    _owner = null;
    _spokenDigests.clear();
  }
}
