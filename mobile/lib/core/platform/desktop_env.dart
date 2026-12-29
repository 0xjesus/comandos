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

/// Formats a desktop keyboard shortcut using `⌘` / `⌘⇧` on macOS (unless
/// [forceCtrl] is true, e.g. for `Ctrl+Tab`), and `Ctrl+` elsewhere.
String desktopShortcut(String key, {bool shift = false, bool forceCtrl = false}) {
  if (!kIsWeb && Platform.isMacOS && !forceCtrl) {
    return shift ? '⌘⇧$key' : '⌘$key';
  }
  return shift ? 'Ctrl+Shift+$key' : 'Ctrl+$key';
}

/// True when [host] points at the local loopback interface.
bool isLoopbackHost(String host) {
  final String h = host.trim().toLowerCase();
  return h == '127.0.0.1' || h == 'localhost' || h == '::1';
}

/// True when the desktop app is bound to a remote `cc-dash` (either directly
/// over a non-loopback host, or over an explicit SSH tunnel flagged via
/// `COMANDOS_REMOTE=1` or a non-default `COMANDOS_DASH_PORT`).
bool isRemoteDesktopServer(PairedServer? server) {
  if (kIsWeb) return false;
  final String envRemote = (Platform.environment['COMANDOS_REMOTE'] ?? '').trim().toLowerCase();
  if (envRemote == '1' || envRemote == 'true' || envRemote == 'yes') return true;
  if (server != null && !isLoopbackHost(server.host)) return true;
  if (Platform.environment['FLUTTER_TEST'] != 'true') {
    final String envPort = (Platform.environment['COMANDOS_DASH_PORT'] ?? '').trim();
    if (envPort.isNotEmpty && envPort != '4777') return true;
  }
  return false;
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
    final String envScheme = Platform.environment['COMANDOS_DASH_SCHEME']?.trim().toLowerCase() ?? '';
    final String resolvedScheme = (envScheme == 'https' || envScheme == 'http') ? envScheme : 'http';
    final int? resolvedPort = envPortStr.isNotEmpty
        ? int.tryParse(envPortStr)
        : (resolvedScheme == 'https' ? null : port);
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
      scheme: resolvedScheme,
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
