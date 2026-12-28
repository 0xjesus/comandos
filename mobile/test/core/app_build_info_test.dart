import 'package:comandos_mobile/core/config/app_build_info.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('AppBuildInfo.evaluateMobileStatus', () {
    test('reports upToDate when mobileSha matches even if backend repoSha moved ahead', () {
      const RemoteAppVersion remote = RemoteAppVersion(
        version: '2.4.63',
        repoSha: '9999aaaa',
        mobileSha: 'b20d5c07',
        serverRelease: '4e0f10c0de81',
        apkVersion: '2.4.63',
        apkBuild: '2108',
        apkSha: 'b20d5c07',
      );
      final MobileBuildSnapshot snap = AppBuildInfo.evaluateMobileStatus(
        compiledVersion: '2.4.63',
        compiledBuild: '2108',
        compiledSha: 'b20d5c07',
        remote: remote,
      );
      expect(snap.status, MobileBuildStatus.upToDate);
    });

    test('reports updateAvailable when a newer APK build exists on host', () {
      const RemoteAppVersion remote = RemoteAppVersion(
        version: '2.4.63',
        repoSha: 'aaaa1111',
        mobileSha: 'aaaa1111',
        apkVersion: '2.4.63',
        apkBuild: '2109',
        apkSha: 'aaaa1111',
      );
      final MobileBuildSnapshot snap = AppBuildInfo.evaluateMobileStatus(
        compiledVersion: '2.4.63',
        compiledBuild: '2108',
        compiledSha: 'b20d5c07',
        remote: remote,
      );
      expect(snap.status, MobileBuildStatus.updateAvailable);
    });

    test('reports behindRepo when mobileSha advanced but no newer APK was built yet', () {
      const RemoteAppVersion remote = RemoteAppVersion(
        version: '2.4.63',
        repoSha: 'cccc2222',
        mobileSha: 'cccc2222',
        apkVersion: '2.4.63',
        apkBuild: '2108',
        apkSha: 'b20d5c07',
      );
      final MobileBuildSnapshot snap = AppBuildInfo.evaluateMobileStatus(
        compiledVersion: '2.4.63',
        compiledBuild: '2108',
        compiledSha: 'b20d5c07',
        remote: remote,
      );
      expect(snap.status, MobileBuildStatus.behindRepo);
    });

    test('reports unknown when server returned empty metadata', () {
      final MobileBuildSnapshot snap = AppBuildInfo.evaluateMobileStatus(
        compiledVersion: '2.4.63',
        compiledBuild: '2108',
        compiledSha: 'b20d5c07',
        remote: const RemoteAppVersion(),
      );
      expect(snap.status, MobileBuildStatus.unknown);
    });
  });
}
