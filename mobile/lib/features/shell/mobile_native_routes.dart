import 'package:flutter/material.dart';

import '../../core/models/session_feed.dart';
import '../../ui/palettes.dart';
import '../desktop/modals/news_reader_pane.dart';
import '../desktop/modals/servers_manager_dialog.dart';
import '../desktop/modals/settings_dialog.dart';

/// Wraps a full-screen native Flutter route on mobile with live [DesktopPalette]
/// reactivity and safe-area insets (0% WebView).
class _MobileNativeSurface extends StatelessWidget {
  const _MobileNativeSurface({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<DesktopPalette>(
      valueListenable: DesktopPaletteController.instance,
      builder: (BuildContext context, DesktopPalette pal, Widget? _) {
        return Theme(
          data: pal.toThemeData(),
          child: Scaffold(
            backgroundColor: pal.bg,
            resizeToAvoidBottomInset: true,
            body: SafeArea(child: child),
          ),
        );
      },
    );
  }
}

/// Opens the full unified native Flutter Settings view on mobile (all 7 Desktop
/// tabs + «Remoto» + «Este teléfono»).
Future<void> openMobileSettings(
  BuildContext context, {
  String? initialTabId,
  List<SessionSummary> sessions = const <SessionSummary>[],
  String? activeSession,
}) {
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      settings: const RouteSettings(name: '/native/settings'),
      builder: (BuildContext _) => _MobileNativeSurface(
        child: SettingsDialog(
          initialTabId: initialTabId,
          sessions: sessions,
          activeSession: activeSession,
          fullscreen: true,
          includeMobileTabs: true,
        ),
      ),
    ),
  );
}

/// Opens the native Flutter SSH Servers manager on mobile.
Future<void> openMobileServers(
  BuildContext context, {
  void Function(String session, {String? note})? onOpenSession,
}) {
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      settings: const RouteSettings(name: '/native/servers'),
      builder: (BuildContext _) => _MobileNativeSurface(
        child: ServersManagerDialog(
          onOpenSession: onOpenSession,
          fullscreen: true,
        ),
      ),
    ),
  );
}

/// Opens the native Flutter Resúmenes / News Reader on mobile.
Future<void> openMobileNews(BuildContext context) {
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      settings: const RouteSettings(name: '/native/news'),
      builder: (BuildContext routeCtx) => _MobileNativeSurface(
        child: NewsReaderPane(
          showTerminalSplit: false,
          onToggleTerminalSplit: null,
          onClose: () => Navigator.of(routeCtx).maybePop(),
        ),
      ),
    ),
  );
}
