import 'dart:io';

import 'package:flutter/foundation.dart';

import '../config/credential_store.dart';
import '../config/paired_server.dart';

/// Test override for [isDesktopPlatform]. Null = detect from `dart:io`.
@visibleForTesting
bool? desktopPlatformOverride;

/// True on Linux, macOS, and Windows desktop builds (never on Android/iOS/web).
bool get isDesktopPlatform {
  final bool? forced = desktopPlatformOverride;
  if (forced != null) return forced;
  if (kIsWeb) return false;
  return Platform.isLinux || Platform.isMacOS || Platform.isWindows;
}

/// Auto-connecting desktop credential store: reads `~/.claude/hooks/dash-token`
/// (or `COMANDOS_DASH_TOKEN`) and connects directly to `http://127.0.0.1:4777`
/// without any manual pairing screen.
class LocalDesktopCredentialStore implements CredentialStore {
  LocalDesktopCredentialStore({
    this.host = '127.0.0.1',
    this.port = 4777,
    this.tokenFilePath,
  });

  final String host;
  final int port;
  final String? tokenFilePath;

  PairedServer? _override;

  static String? defaultTokenPath() {
    final String? home = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
    if (home == null || home.isEmpty) return null;
    return '$home/.claude/hooks/dash-token';
  }

  @override
  Future<PairedServer?> load() async {
    if (_override != null) return _override;

    final String envHost = Platform.environment['COMANDOS_DASH_HOST']?.trim() ?? '';
    final String envPortStr = Platform.environment['COMANDOS_DASH_PORT']?.trim() ?? '';
    final int resolvedPort = int.tryParse(envPortStr) ?? port;
    final String resolvedHost = envHost.isNotEmpty ? envHost : host;

    String token = Platform.environment['COMANDOS_DASH_TOKEN']?.trim() ?? '';
    if (token.isEmpty) {
      final String? path = tokenFilePath ?? defaultTokenPath();
      if (path != null && path.isNotEmpty) {
        try {
          final File f = File(path);
          if (await f.exists()) {
            token = (await f.readAsString()).trim();
          }
        } catch (_) {
          // Unreadable token file — fall through to empty token (still connects
          // if local loopback allows it or displays a clear retry banner).
        }
      }
    }

    return PairedServer(
      host: resolvedHost,
      port: resolvedPort,
      scheme: 'http',
      token: token,
    );
  }

  @override
  Future<void> save(PairedServer server) async {
    _override = server;
  }

  @override
  Future<void> clear() async {
    _override = null;
  }
}
