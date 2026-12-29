import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/config/app_build_info.dart';
import '../../core/connection.dart';
import '../../core/locator.dart';
import '../../ui/palettes.dart';
import '../../ui/theme.dart';
import '../shell/mobile_native_routes.dart';

/// Shared helper to resolve dot color, short badge label, and detailed status
/// description for a [MobileBuildSnapshot], honoring active [DesktopPalette].
({Color dot, String badge, String footerText, String detail, bool highlight}) _describe(
  MobileBuildSnapshot snap,
  DesktopPalette? pal,
) {
  final Color faint = pal?.faint ?? Orbita.faint;
  final Color done = pal?.done ?? Orbita.done;
  final Color waiting = pal?.waiting ?? Orbita.waiting;
  final RemoteAppVersion? r = snap.remote;
  return switch (snap.status) {
    MobileBuildStatus.checking => (
        dot: faint.withValues(alpha: 0.65),
        badge: 'Comprobando…',
        footerText: AppBuildInfo.compactLabel,
        detail: 'Verificando versión con tu equipo…',
        highlight: false,
      ),
    MobileBuildStatus.upToDate => (
        dot: done,
        badge: 'Al día',
        footerText: '${AppBuildInfo.compactLabel} · Al día',
        detail: r?.serverRelease != null
            ? 'Estás en la última versión · servidor ${r!.serverRelease}'
            : 'Estás en la última versión',
        highlight: false,
      ),
    MobileBuildStatus.updateAvailable => (
        dot: waiting,
        badge: r?.apkBuild != null ? 'Nueva b${r!.apkBuild}' : 'Nueva versión',
        footerText: r?.apkBuild != null
            ? 'v${AppBuildInfo.version} · b${AppBuildInfo.build} · nueva b${r!.apkBuild}'
            : '${AppBuildInfo.compactLabel} · nueva versión',
        detail: '${Platform.isIOS ? 'Hay una build móvil más reciente en tu equipo' : 'Hay un APK más reciente en tu equipo'}'
            '${r?.apkVersion != null ? ' (v${r!.apkVersion}' : ''}'
            '${r?.apkBuild != null ? ' · b${r!.apkBuild}' : ''}'
            '${r?.apkSha != null ? ' · ${r!.apkSha}' : ''}'
            '${r?.apkVersion != null ? ')' : ''}',
        highlight: true,
      ),
    MobileBuildStatus.behindRepo => (
        dot: waiting.withValues(alpha: 0.85),
        badge: 'Repo ${r?.mobileSha ?? r?.repoSha ?? ''}'.trim(),
        footerText: '${AppBuildInfo.compactLabel} · repo ${r?.mobileSha ?? r?.repoSha ?? ''}'.trim(),
        detail: Platform.isIOS
            ? 'Hay cambios nuevos en móvil (${r?.mobileSha ?? r?.repoSha}) pendientes de compilar'
            : 'Hay cambios nuevos en móvil (${r?.mobileSha ?? r?.repoSha}) pendientes de compilar APK',
        highlight: true,
      ),
    MobileBuildStatus.unknown => (
        dot: faint,
        badge: 'Sin comprobar',
        footerText: AppBuildInfo.compactLabel,
        detail: 'No se pudo comprobar con tu equipo (toca para copiar)',
        highlight: false,
      ),
  };
}

/// Discreet footer at the bottom of the mobile side panel showing build
/// identity and a live dot indicating whether the app is on the latest version.
/// Uses `minHeight: 36` (not fixed `28`) so 200% font scaling never clips.
class MobileBuildFooter extends StatefulWidget {
  const MobileBuildFooter({super.key});

  @override
  State<MobileBuildFooter> createState() => _MobileBuildFooterState();
}

class _MobileBuildFooterState extends State<MobileBuildFooter> {
  MobileBuildSnapshot _snap = const MobileBuildSnapshot(
    status: MobileBuildStatus.checking,
    compiledVersion: AppBuildInfo.version,
    compiledBuild: AppBuildInfo.build,
    compiledSha: AppBuildInfo.sha,
  );
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    unawaited(_probe());
    _timer = Timer.periodic(const Duration(seconds: 60), (_) => unawaited(_probe()));
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _probe() async {
    final Connection? conn = sl.maybe<Connection>();
    final MobileBuildSnapshot next = await AppBuildInfo.probeMobileAsync(conn?.api);
    if (!mounted) return;
    if (next != _snap) setState(() => _snap = next);
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? pal = Theme.of(context).extension<DesktopPalette>();
    final Color bar = pal?.bar ?? Orbita.bar;
    final Color line = pal?.line ?? Orbita.line;
    final Color waiting = pal?.waiting ?? Orbita.waiting;
    final Color faint = pal?.faint ?? Orbita.faint;
    final info = _describe(_snap, pal);
    return SafeArea(
      top: false,
      child: Material(
        color: bar,
        child: InkWell(
          onTap: () => openMobileSettings(context, initialTabId: 'phone'),
          child: Container(
            constraints: const BoxConstraints(minHeight: 36),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              border: Border(top: BorderSide(color: line)),
            ),
            child: Row(
              children: <Widget>[
                Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(color: info.dot, shape: BoxShape.circle),
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    info.footerText,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: Orbita.mono,
                      fontSize: 10.5,
                      color: info.highlight ? waiting : faint,
                      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Detailed version & update status card shared by [PhoneSettingsBody] and
/// Desktop Settings › General.
class MobileBuildStatusTile extends StatefulWidget {
  const MobileBuildStatusTile({super.key, this.compact = false});

  final bool compact;

  @override
  State<MobileBuildStatusTile> createState() => _MobileBuildStatusTileState();
}

class _MobileBuildStatusTileState extends State<MobileBuildStatusTile> {
  MobileBuildSnapshot _snap = const MobileBuildSnapshot(
    status: MobileBuildStatus.checking,
    compiledVersion: AppBuildInfo.version,
    compiledBuild: AppBuildInfo.build,
    compiledSha: AppBuildInfo.sha,
  );
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    unawaited(_probe());
  }

  Future<void> _probe({bool force = false}) async {
    if (_busy) return;
    setState(() => _busy = true);
    final Connection? conn = sl.maybe<Connection>();
    final MobileBuildSnapshot next =
        await AppBuildInfo.probeMobileAsync(conn?.api, forceRefresh: force);
    if (!mounted) return;
    setState(() {
      _snap = next;
      _busy = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? pal = Theme.of(context).extension<DesktopPalette>();
    final Color dim = pal?.dim ?? Orbita.dim;
    final Color faint = pal?.faint ?? Orbita.faint;
    final Color waiting = pal?.waiting ?? Orbita.waiting;
    final info = _describe(_snap, pal);
    return InkWell(
      key: const ValueKey<String>('app-build-status-tile'),
      onTap: () {
        Clipboard.setData(ClipboardData(text: AppBuildInfo.fullLabel));
        ScaffoldMessenger.maybeOf(context)
          ?..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text('Copiado: ${AppBuildInfo.fullLabel}')));
      },
      child: Padding(
        padding: widget.compact
            ? const EdgeInsets.fromLTRB(12, 10, 6, 10)
            : const EdgeInsets.fromLTRB(16, 10, 8, 24),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: <Widget>[
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Container(
                            width: 8,
                            height: 8,
                            decoration: BoxDecoration(color: info.dot, shape: BoxShape.circle),
                          ),
                          const SizedBox(width: 8),
                          Flexible(
                            child: Text(
                              AppBuildInfo.fullLabel,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: Orbita.mono,
                                color: dim,
                                fontSize: 12,
                                fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                              ),
                            ),
                          ),
                        ],
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                        decoration: BoxDecoration(
                          color: info.dot.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(color: info.dot.withValues(alpha: 0.45)),
                        ),
                        child: Text(
                          info.badge,
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                            color: info.dot,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Padding(
                    padding: const EdgeInsets.only(left: 16),
                    child: Text(
                      info.detail,
                      style: TextStyle(
                        fontSize: 12,
                        color: info.highlight ? waiting : faint,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: 'Comprobar versión',
              onPressed: _busy ? null : () => unawaited(_probe(force: true)),
              icon: _busy
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 1.8),
                    )
                  : Icon(Icons.refresh, size: 18, color: faint),
            ),
          ],
        ),
      ),
    );
  }
}
