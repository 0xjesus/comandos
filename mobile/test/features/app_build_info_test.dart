import 'dart:io';

import 'package:comandos_mobile/core/config/app_build_info.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('AppBuildInfo', () {
    test('detects upToDate, restartToUpdate, and behindRepo accurately', () {
      final DesktopBuildSnapshot same = AppBuildInfo.evaluateDesktopStatus(
        runningExe: '/home/u/.local/share/comandos/releases/a1b2c3d4-flutter/bundle/comandos_desktop',
        deletedExe: false,
        installedExe: '/home/u/.local/share/comandos/releases/a1b2c3d4-flutter/bundle/comandos_desktop',
        installedTag: 'a1b2c3d4-flutter',
        compiledSha: 'a1b2c3d4',
        repoSha: 'a1b2c3d4',
      );
      expect(same.status, DesktopBuildStatus.upToDate);

      final DesktopBuildSnapshot newerBin = AppBuildInfo.evaluateDesktopStatus(
        runningExe: '/home/u/.local/share/comandos/releases/old-flutter/bundle/comandos_desktop',
        deletedExe: false,
        installedExe: '/home/u/.local/share/comandos/releases/new-flutter/bundle/comandos_desktop',
        installedTag: 'new-flutter',
        compiledSha: '11111111',
        repoSha: '22222222',
      );
      expect(newerBin.status, DesktopBuildStatus.restartToUpdate);

      final DesktopBuildSnapshot deleted = AppBuildInfo.evaluateDesktopStatus(
        runningExe: '/tmp/comandos_desktop',
        deletedExe: true,
        installedExe: '/tmp/comandos_desktop',
        installedTag: null,
        compiledSha: 'a1b2c3d4',
        repoSha: 'a1b2c3d4',
      );
      expect(deleted.status, DesktopBuildStatus.restartToUpdate);

      final DesktopBuildSnapshot behind = AppBuildInfo.evaluateDesktopStatus(
        runningExe: '/home/u/.local/share/comandos/releases/a1b2c3d4-flutter/bundle/comandos_desktop',
        deletedExe: false,
        installedExe: '/home/u/.local/share/comandos/releases/a1b2c3d4-flutter/bundle/comandos_desktop',
        installedTag: 'a1b2c3d4-flutter',
        compiledSha: 'a1b2c3d4',
        repoSha: 'deadbeef',
      );
      expect(behind.status, DesktopBuildStatus.behindRepo);
    });

    test('readGitHeadShortSha reads symbolic ref and detached HEAD', () {
      final Directory dir = Directory.systemTemp.createTempSync('cc-build-info-');
      try {
        Directory('${dir.path}/.git/refs/heads').createSync(recursive: true);
        File('${dir.path}/.git/HEAD').writeAsStringSync('ref: refs/heads/main\n');
        File('${dir.path}/.git/refs/heads/main').writeAsStringSync('abcdef1234567890\n');
        expect(AppBuildInfo.readGitHeadShortSha(dir.path), 'abcdef12');

        File('${dir.path}/.git/HEAD').writeAsStringSync('9876543210fedcba\n');
        expect(AppBuildInfo.readGitHeadShortSha(dir.path), '98765432');
      } finally {
        dir.deleteSync(recursive: true);
      }
    });
  });
}
