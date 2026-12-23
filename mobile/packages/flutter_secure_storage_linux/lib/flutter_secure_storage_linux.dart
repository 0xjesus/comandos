import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';

/// Pure-Dart in-memory fallback on Linux desktop (ComandOS Desktop reads
/// `~/.claude/hooks/dash-token` directly via [LocalDesktopCredentialStore]).
class FlutterSecureStorageLinuxStub extends FlutterSecureStoragePlatform {
  final Map<String, String> _store = <String, String>{};

  static void registerWith() {
    FlutterSecureStoragePlatform.instance = FlutterSecureStorageLinuxStub();
  }

  @override
  Future<bool> containsKey({
    required String key,
    required Map<String, String> options,
  }) async =>
      _store.containsKey(key);

  @override
  Future<void> delete({
    required String key,
    required Map<String, String> options,
  }) async {
    _store.remove(key);
  }

  @override
  Future<void> deleteAll({required Map<String, String> options}) async {
    _store.clear();
  }

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) async =>
      _store[key];

  @override
  Future<Map<String, String>> readAll({
    required Map<String, String> options,
  }) async =>
      Map<String, String>.from(_store);

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) async {
    _store[key] = value;
  }
}
