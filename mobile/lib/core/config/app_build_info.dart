import 'dart:io';

import 'package:flutter/foundation.dart';

/// Build identity compiled into the binary via `--dart-define`:
/// - `COMANDOS_VERSION` (e.g. `2.4.63`)
/// - `COMANDOS_BUILD` (e.g. `2102`)
/// - `COMANDOS_SHA` (e.g. `a1b2c3d4`)
/// - `COMANDOS_BUILD_TIME` (e.g. `2026-12-27T02:10Z`)
class AppBuildInfo {
  const AppBuildInfo._();

  static const String version = String.fromEnvironment(
    'COMANDOS_VERSION',
    defaultValue: '2.4.63',
  );
  static const String build = String.fromEnvironment(
    'COMANDOS_BUILD',
    defaultValue: '2106',
  );
  static const String sha = String.fromEnvironment(
    'COMANDOS_SHA',
    defaultValue: 'dev',
  );
  static const String buildTime = String.fromEnvironment(
    'COMANDOS_BUILD_TIME',
    defaultValue: '',
  );

  static String get shortSha => sha.length > 8 ? sha.substring(0, 8) : sha;

  /// Compact discreet label, e.g. `v2.4.63 · b2103 · a1b2c3d4`.
  static String get compactLabel => 'v$version · b$build · $shortSha';

  /// Full copyable string, e.g. `ComandOS v2.4.63 · b2103 · a1b2c3d4`.
  static String get fullLabel => 'ComandOS v$version · b$build · $shortSha';

  static DesktopBuildSnapshot probeDesktop({
    String? runningExeOverride,
    String? installedLinkOverride,
    String? repoDirOverride,
    String compiledSha = sha,
  }) {
    if (kIsWeb || !Platform.isLinux) {
      return DesktopBuildSnapshot(
        status: DesktopBuildStatus.upToDate,
        compiledSha: compiledSha,
      );
    }
    final String home = Platform.environment['HOME'] ?? '';
    final String runningRaw = runningExeOverride ?? _readProcSelfExe();
    final bool deletedExe = runningRaw.endsWith(' (deleted)');
    final String running = deletedExe
        ? runningRaw.substring(0, runningRaw.length - ' (deleted)'.length)
        : runningRaw;

    final String installedLink =
        installedLinkOverride ?? (home.isEmpty ? '' : '$home/.local/bin/cc-app');
    final String? installed = _resolvePath(installedLink);
    final String? installedTag = _extractReleaseTag(installed);

    final String repoDir =
        repoDirOverride ?? (home.isEmpty ? '' : '$home/codebase/0xJesus/ComandOS');
    final String? repoSha = repoDir.isEmpty ? null : readGitHeadShortSha(repoDir);

    return evaluateDesktopStatus(
      runningExe: running,
      deletedExe: deletedExe,
      installedExe: installed,
      installedTag: installedTag,
      compiledSha: compiledSha,
      repoSha: repoSha,
    );
  }

  /// Async version of [probeDesktop] that performs all filesystem metadata and
  /// `.git/HEAD` reads off the synchronous UI build frame.
  static Future<DesktopBuildSnapshot> probeDesktopAsync({
    String? runningExeOverride,
    String? installedLinkOverride,
    String? repoDirOverride,
    String compiledSha = sha,
  }) async {
    if (kIsWeb || !Platform.isLinux) {
      return DesktopBuildSnapshot(
        status: DesktopBuildStatus.upToDate,
        compiledSha: compiledSha,
      );
    }
    final String home = Platform.environment['HOME'] ?? '';
    final String runningRaw = runningExeOverride ?? await _readProcSelfExeAsync();
    final bool deletedExe = runningRaw.endsWith(' (deleted)');
    final String running = deletedExe
        ? runningRaw.substring(0, runningRaw.length - ' (deleted)'.length)
        : runningRaw;

    final String installedLink =
        installedLinkOverride ?? (home.isEmpty ? '' : '$home/.local/bin/cc-app');
    final String? installed = await _resolvePathAsync(installedLink);
    final String? installedTag = _extractReleaseTag(installed);

    final String repoDir =
        repoDirOverride ?? (home.isEmpty ? '' : '$home/codebase/0xJesus/ComandOS');
    final String? repoSha = repoDir.isEmpty ? null : await _readGitHeadShortShaAsync(repoDir);

    return evaluateDesktopStatus(
      runningExe: running,
      deletedExe: deletedExe,
      installedExe: installed,
      installedTag: installedTag,
      compiledSha: compiledSha,
      repoSha: repoSha,
    );
  }

  @visibleForTesting
  static DesktopBuildSnapshot evaluateDesktopStatus({
    required String runningExe,
    required bool deletedExe,
    required String? installedExe,
    required String? installedTag,
    required String compiledSha,
    required String? repoSha,
  }) {
    if (deletedExe ||
        (installedExe != null &&
            installedExe.isNotEmpty &&
            runningExe.isNotEmpty &&
            runningExe != installedExe)) {
      return DesktopBuildSnapshot(
        status: DesktopBuildStatus.restartToUpdate,
        compiledSha: compiledSha,
        installedTag: installedTag,
        repoSha: repoSha,
      );
    }
    final String normCompiled = compiledSha.trim().toLowerCase();
    final String normRepo = (repoSha ?? '').trim().toLowerCase();
    if (normCompiled.isNotEmpty &&
        normCompiled != 'dev' &&
        normRepo.isNotEmpty &&
        !normRepo.startsWith(normCompiled) &&
        !normCompiled.startsWith(normRepo)) {
      return DesktopBuildSnapshot(
        status: DesktopBuildStatus.behindRepo,
        compiledSha: compiledSha,
        installedTag: installedTag,
        repoSha: repoSha,
      );
    }
    return DesktopBuildSnapshot(
      status: DesktopBuildStatus.upToDate,
      compiledSha: compiledSha,
      installedTag: installedTag,
      repoSha: repoSha,
    );
  }

  /// Reads `.git/HEAD` (+ loose ref or `packed-refs`) in pure Dart without spawning `git`.
  @visibleForTesting
  static String? readGitHeadShortSha(String repoDir) {
    try {
      final File headFile = File('$repoDir/.git/HEAD');
      if (!headFile.existsSync()) return null;
      final String head = headFile.readAsStringSync().trim();
      String? fullHash;
      if (head.startsWith('ref:')) {
        final String ref = head.substring(4).trim();
        final File refFile = File('$repoDir/.git/$ref');
        if (refFile.existsSync()) {
          fullHash = refFile.readAsStringSync().trim();
        } else {
          final File packed = File('$repoDir/.git/packed-refs');
          if (packed.existsSync()) {
            for (final String line in packed.readAsLinesSync()) {
              if (line.isEmpty || line.startsWith('#') || line.startsWith('^')) continue;
              final int sp = line.indexOf(' ');
              if (sp > 0 && line.substring(sp + 1).trim() == ref) {
                fullHash = line.substring(0, sp).trim();
                break;
              }
            }
          }
        }
      } else if (head.length >= 7) {
        fullHash = head;
      }
      if (fullHash == null || fullHash.length < 7) return null;
      return fullHash.length >= 8 ? fullHash.substring(0, 8) : fullHash;
    } catch (_) {
      return null;
    }
  }

  /// Launches the installed `~/.local/bin/cc-app` binary detached and exits this process.
  static Future<bool> relaunchDesktop() async {
    if (kIsWeb || !Platform.isLinux) return false;
    final String home = Platform.environment['HOME'] ?? '';
    if (home.isEmpty) return false;
    final String bin = '$home/.local/bin/cc-app';
    if (!File(bin).existsSync()) return false;
    try {
      await Process.start(bin, const <String>[], mode: ProcessStartMode.detached);
      exit(0);
    } catch (_) {
      return false;
    }
  }

  static Future<String> _readProcSelfExeAsync() async {
    try {
      return await Link('/proc/self/exe').target();
    } catch (_) {
      return '';
    }
  }

  static Future<String?> _resolvePathAsync(String p) async {
    if (p.isEmpty) return null;
    try {
      return await File(p).resolveSymbolicLinks();
    } catch (_) {
      return null;
    }
  }

  static Future<String?> _readGitHeadShortShaAsync(String repoDir) async {
    try {
      final File headFile = File('$repoDir/.git/HEAD');
      if (!await headFile.exists()) return null;
      final String head = (await headFile.readAsString()).trim();
      String? fullHash;
      if (head.startsWith('ref:')) {
        final String ref = head.substring(4).trim();
        final File refFile = File('$repoDir/.git/$ref');
        if (await refFile.exists()) {
          fullHash = (await refFile.readAsString()).trim();
        } else {
          final File packed = File('$repoDir/.git/packed-refs');
          if (await packed.exists()) {
            for (final String line in await packed.readAsLines()) {
              if (line.isEmpty || line.startsWith('#') || line.startsWith('^')) continue;
              final int sp = line.indexOf(' ');
              if (sp > 0 && line.substring(sp + 1).trim() == ref) {
                fullHash = line.substring(0, sp).trim();
                break;
              }
            }
          }
        }
      } else if (head.length >= 7) {
        fullHash = head;
      }
      if (fullHash == null || fullHash.length < 7) return null;
      return fullHash.length >= 8 ? fullHash.substring(0, 8) : fullHash;
    } catch (_) {
      return null;
    }
  }

  static String _readProcSelfExe() {
    try {
      return Link('/proc/self/exe').targetSync();
    } catch (_) {
      return '';
    }
  }

  static String? _resolvePath(String p) {
    if (p.isEmpty) return null;
    try {
      return File(p).resolveSymbolicLinksSync();
    } catch (_) {
      return null;
    }
  }

  static String? _extractReleaseTag(String? resolvedPath) {
    if (resolvedPath == null || resolvedPath.isEmpty) return null;
    final RegExpMatch? m = RegExp(r'/releases/([^/]+)/').firstMatch(resolvedPath);
    return m?.group(1);
  }
}

enum DesktopBuildStatus {
  upToDate,
  restartToUpdate,
  behindRepo,
}

@immutable
class DesktopBuildSnapshot {
  const DesktopBuildSnapshot({
    required this.status,
    required this.compiledSha,
    this.installedTag,
    this.repoSha,
  });

  final DesktopBuildStatus status;
  final String compiledSha;
  final String? installedTag;
  final String? repoSha;

  @override
  bool operator ==(Object other) =>
      other is DesktopBuildSnapshot &&
      other.status == status &&
      other.compiledSha == compiledSha &&
      other.installedTag == installedTag &&
      other.repoSha == repoSha;

  @override
  int get hashCode => Object.hash(status, compiledSha, installedTag, repoSha);
}
