import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../core/api/api_client.dart';
import '../../core/api/api_errors.dart';
import '../../core/connection.dart';
import '../../core/locator.dart';
import '../../core/models/json_read.dart';
import '../../core/config/app_build_info.dart';
import '../../core/models/session_feed.dart';
import '../../core/models/usage_limits.dart';
import '../../core/platform/desktop_env.dart';
import '../../core/polling/app_visibility.dart';
import '../../core/polling/poller.dart';
import '../../ui/palettes.dart';
import '../../ui/theme.dart';
import '../../ui/widgets/async_view.dart';
import '../../ui/widgets/guard_health_pill.dart';
import '../chat/pane_rows.dart';
import '../projects/project_icons.dart';
import '../sessions/feed_row.dart';
import '../sessions/sections.dart';
import '../sessions/sessions_controller.dart';
import '../usage/segmented_quota_bar.dart';
import '../usage/usage_logos.dart';
import 'ai_control_badge.dart';
import 'desktop_api.dart';
import 'hover_peek_card.dart';
import 'project_avatar.dart';

/// Left sidebar tabs in ComandOS Desktop.
enum DesktopSidebarTab { sesiones, consumos, servidores }

/// Resizable left sidebar with 100% M1 parity:
/// - `Sesiones`: live `/session-feed`, 4 chips (`Todas`, `Sin leer`, `Permisos`, `Trabajando`),
///   instant search, pinned `Te espera · N` outside scroll, time buckets (`Ahora`, `Última hora`,
///   `Hoy`, `Antes`), 32px `ProjectAvatar` with calm dimming & stepped halo, `project_tint`
///   row gradient, exact 3-line anatomy, and 350ms `HoverPeekCard` with 1-9 quick replies.
/// - `Consumos`: OpenRouter credits strip (only balance allowed; ZERO `$USD` totals!),
///   `Uso de tus cuentas` + live age (amber >180s) + `↻` (`fresh=1`), per-account cards with
///   `--ac` accent, 22px logo, green `este pane` badge, 20-segment discrete bars, expandable
///   detail (`Hoy`/`Semana`/`Plan`), and `Seguir este pane en <alias> →`.
/// - `Servidores`: live `GET /ssh`, search filter, live status dot, click `POST /ssh-connect`,
///   `+` `POST /ssh-new-tab`, and `Gestionar` button callback for Wave 2.
class DesktopSidebar extends StatefulWidget {
  const DesktopSidebar({
    super.key,
    required this.feed,
    required this.activeSession,
    required this.activePane,
    required this.tab,
    required this.onTabChanged,
    required this.onSelectSession,
    required this.onOpenSshSession,
    required this.onNewSession,
    this.onOpenRemote,
    this.onToggleNews,
    this.onOpenSettings,
    this.newsOpen = false,
    this.onManageServers,
    this.activeAccountId = '',
  });

  final SessionsController feed;
  final String? activeSession;
  final String? activePane;
  final DesktopSidebarTab tab;
  final ValueChanged<DesktopSidebarTab> onTabChanged;
  final void Function(SessionSummary entry) onSelectSession;
  final void Function(String session, {String? note}) onOpenSshSession;
  final VoidCallback onNewSession;
  final VoidCallback? onOpenRemote;
  final VoidCallback? onToggleNews;
  final VoidCallback? onOpenSettings;
  final bool newsOpen;
  final VoidCallback? onManageServers;

  /// Active pane account id like `claude:main` (lights up `este pane` badge
  /// and `Seguir este pane en <alias> →` button).
  final String activeAccountId;

  @override
  State<DesktopSidebar> createState() => _DesktopSidebarState();
}

class _DesktopSidebarState extends State<DesktopSidebar> {
  FeedChip _chip = FeedChip.all;
  final TextEditingController _search = TextEditingController();
  String _query = '';

  @override
  void initState() {
    super.initState();
    _search.addListener(() {
      final String q = _search.text.trim().toLowerCase();
      if (q != _query) setState(() => _query = q);
    });
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    return RepaintBoundary(
      child: Material(
        color: pal.isGlass ? pal.bg.withValues(alpha: 0.88) : pal.bg,
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: Border(right: BorderSide(color: pal.line, width: pal.isContrast ? 1.5 : 1)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              _SidebarTopUtilityBar(
                onNewSession: widget.onNewSession,
                onOpenRemote: widget.onOpenRemote,
                onToggleNews: widget.onToggleNews,
                onOpenSettings: widget.onOpenSettings,
                newsOpen: widget.newsOpen,
              ),
              _SidebarTabBar(
                tab: widget.tab,
                feed: widget.feed,
                onChanged: widget.onTabChanged,
              ),
              Expanded(
                child: switch (widget.tab) {
                  DesktopSidebarTab.sesiones => _SesionesPane(
                      feed: widget.feed,
                      chip: _chip,
                      onChip: (FeedChip c) => setState(() => _chip = c),
                      searchController: _search,
                      query: _query,
                      activeSession: widget.activeSession,
                    onSelect: widget.onSelectSession,
                  ),
                DesktopSidebarTab.consumos => _ConsumosPane(
                    activeSession: widget.activeSession,
                    activePane: widget.activePane,
                    activeAccountId: widget.activeAccountId,
                    onOpenBoard: widget.onOpenSettings,
                    onAccountSwitched: widget.feed.poke,
                  ),
                DesktopSidebarTab.servidores => _ServidoresPane(
                    feed: widget.feed,
                    onOpenSshSession: widget.onOpenSshSession,
                    onManageServers: widget.onManageServers,
                  ),
              },
            ),
            const _SidebarBuildFooter(),
          ],
        ),
        ),
      ),
    );
  }
}

/// Discreet 24 px version/build footer at the bottom of the desktop sidebar.
/// Shows build number + short SHA and automatically detects if a newer `cc-app`
/// build was installed on disk (offering a 1-click relaunch) or if the local
/// repository has newer commits.
class _SidebarBuildFooter extends StatefulWidget {
  const _SidebarBuildFooter();

  @override
  State<_SidebarBuildFooter> createState() => _SidebarBuildFooterState();
}

class _SidebarBuildFooterState extends State<_SidebarBuildFooter> {
  DesktopBuildSnapshot _snap = const DesktopBuildSnapshot(
    status: DesktopBuildStatus.upToDate,
    compiledSha: AppBuildInfo.sha,
  );
  Timer? _timer;
  bool _copied = false;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
    _timer = Timer.periodic(const Duration(seconds: 45), (_) => unawaited(_refresh()));
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    final DesktopBuildSnapshot next = await AppBuildInfo.probeDesktopAsync();
    if (!mounted) return;
    if (next != _snap) setState(() => _snap = next);
  }

  void _copyBuild() {
    unawaited(Clipboard.setData(ClipboardData(text: AppBuildInfo.fullLabel)));
    setState(() => _copied = true);
    Timer(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final (Color dot, String text, String tip) = switch (_snap.status) {
      DesktopBuildStatus.upToDate => (
          pal.done.withValues(alpha: 0.72),
          AppBuildInfo.compactLabel,
          '${AppBuildInfo.fullLabel} · Al día (clic para copiar)',
        ),
      DesktopBuildStatus.restartToUpdate => (
          pal.waiting,
          'v${AppBuildInfo.version} · b${AppBuildInfo.build} · nueva versión',
          'Corriendo ${AppBuildInfo.compactLabel} · Instalada ${_snap.installedTag ?? 'nueva'} · Reinicia para actualizar',
        ),
      DesktopBuildStatus.behindRepo => (
          pal.waiting.withValues(alpha: 0.78),
          '${AppBuildInfo.compactLabel} · repo ${_snap.repoSha}',
          'Corriendo ${AppBuildInfo.compactLabel} · Último commit en repo: ${_snap.repoSha} (falta compilar)',
        ),
    };

    return Container(
      constraints: const BoxConstraints(minHeight: 24),
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: pal.bg,
        border: Border(top: BorderSide(color: pal.line, width: pal.isContrast ? 1.5 : 1)),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Tooltip(
              message: tip,
              waitDuration: const Duration(milliseconds: 350),
              child: InkWell(
                onTap: _copyBuild,
                borderRadius: BorderRadius.circular(4),
                hoverColor: pal.text.withValues(alpha: 0.08),
                focusColor: pal.brand.withValues(alpha: 0.18),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 3),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(color: dot, shape: BoxShape.circle),
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          _copied ? 'Copiado · ${AppBuildInfo.compactLabel}' : text,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: Orbita.mono,
                            fontSize: 10.5,
                            color: _snap.status == DesktopBuildStatus.restartToUpdate ? pal.waiting : pal.faint,
                            fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (_snap.status == DesktopBuildStatus.restartToUpdate)
            InkWell(
              onTap: () => unawaited(AppBuildInfo.relaunchDesktop()),
              borderRadius: BorderRadius.circular(4),
              hoverColor: pal.waiting.withValues(alpha: 0.14),
              focusColor: pal.waiting.withValues(alpha: 0.24),
              child: Container(
                constraints: const BoxConstraints(minHeight: 24),
                alignment: Alignment.center,
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                child: Text(
                  '↻ Reiniciar',
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: pal.waiting,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Row 1 — `.sb-top` utility bar (`bg: panel`, `border-bottom: 1px line`, `padding: 6px 8px`, `gap: 4px`):
/// Left: `+ Nueva` (brand tinted pill), `Remoto`, `Resúmenes`.
/// Right: live `HH:MM` mono clock (minute-aligned low-CPU timer) + `⚙` icon button.
class _SidebarTopUtilityBar extends StatefulWidget {
  const _SidebarTopUtilityBar({
    required this.onNewSession,
    this.onOpenRemote,
    this.onToggleNews,
    this.onOpenSettings,
    this.newsOpen = false,
  });

  final VoidCallback onNewSession;
  final VoidCallback? onOpenRemote;
  final VoidCallback? onToggleNews;
  final VoidCallback? onOpenSettings;
  final bool newsOpen;

  @override
  State<_SidebarTopUtilityBar> createState() => _SidebarTopUtilityBarState();
}

class _SidebarTopUtilityBarState extends State<_SidebarTopUtilityBar> {
  Timer? _clockTimer;
  String _time = _formatNow();

  static String _formatNow() {
    final DateTime d = DateTime.now();
    return '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
  }

  @override
  void initState() {
    super.initState();
    _scheduleNextMinute();
  }

  void _scheduleNextMinute() {
    _clockTimer?.cancel();
    final DateTime now = DateTime.now();
    final int secsToNextMin = (60 - now.second).clamp(1, 60);
    _clockTimer = Timer(Duration(seconds: secsToNextMin), () {
      if (!mounted) return;
      final String next = _formatNow();
      if (next != _time) setState(() => _time = next);
      _scheduleNextMinute();
    });
  }

  @override
  void dispose() {
    _clockTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    Widget pill({
      required Key key,
      required String label,
      required VoidCallback? onTap,
      String? tooltip,
      bool primary = false,
      bool active = false,
    }) {
      final Color bg = primary
          ? pal.brand.withValues(alpha: 0.12)
          : active
              ? pal.brand.withValues(alpha: 0.14)
              : Colors.transparent;
      final Color border = primary
          ? pal.brand.withValues(alpha: 0.55)
          : active
              ? pal.brand.withValues(alpha: 0.55)
              : pal.line;
      final Color ink = (primary || active) ? pal.brand : pal.dim;
      final Widget btn = InkWell(
        key: key,
        onTap: onTap,
        borderRadius: BorderRadius.circular(7),
        hoverColor: pal.text.withValues(alpha: 0.08),
        focusColor: pal.brand.withValues(alpha: 0.20),
        child: Ink(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(7),
            border: Border.all(color: border, width: pal.isContrast ? 1.4 : 1),
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 20),
            child: Center(
              widthFactor: 1,
              child: Text(
                label,
                style: TextStyle(
                  fontFamily: Orbita.sans,
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                  color: ink,
                ),
              ),
            ),
          ),
        ),
      );
      return tooltip == null ? btn : Tooltip(message: tooltip, child: btn);
    }

    return Material(
      key: const ValueKey<String>('desktop-sb-top'),
      color: pal.panel,
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: pal.line, width: pal.isContrast ? 1.5 : 1)),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: LayoutBuilder(
            builder: (BuildContext _, BoxConstraints c) {
              final bool showClock = c.maxWidth >= 325;
              return Row(
                children: <Widget>[
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          pill(
                            key: const ValueKey<String>('desktop-sidebar-new'),
                            label: '+ Nueva',
                            tooltip: 'Nueva sesión (${desktopShortcut('N', shift: true)})',
                            onTap: widget.onNewSession,
                            primary: true,
                          ),
                          const SizedBox(width: 4),
                          pill(
                            key: const ValueKey<String>('desktop-top-remote'),
                            label: 'Remoto',
                            tooltip: 'Acceso remoto y QR móvil',
                            onTap: widget.onOpenRemote,
                          ),
                          const SizedBox(width: 4),
                          pill(
                            key: const ValueKey<String>('desktop-top-news'),
                            label: 'Resúmenes',
                            tooltip: 'Lector de Resúmenes diarios',
                            onTap: widget.onToggleNews,
                            active: widget.newsOpen,
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (showClock) ...<Widget>[
                    const SizedBox(width: 4),
                    Text(
                      _time,
                      key: const ValueKey<String>('desktop-sb-clock'),
                      style: TextStyle(
                        fontFamily: Orbita.mono,
                        fontSize: 10,
                        fontWeight: FontWeight.w600,
                        color: pal.faint,
                        fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                  const SizedBox(width: 4),
                  Tooltip(
                    message: 'Ajustes (${desktopShortcut(',')})',
                    child: InkWell(
                      key: const ValueKey<String>('desktop-top-settings'),
                      onTap: widget.onOpenSettings,
                      borderRadius: BorderRadius.circular(7),
                      hoverColor: pal.text.withValues(alpha: 0.08),
                      focusColor: pal.brand.withValues(alpha: 0.20),
                      child: Ink(
                        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(7),
                          border: Border.all(color: pal.line, width: pal.isContrast ? 1.4 : 1),
                        ),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(minWidth: 18, minHeight: 20),
                          child: Center(
                            widthFactor: 1,
                            child: Icon(Icons.settings_outlined, size: 14, color: pal.dim),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

/// Row 2 — `.sb-tabs` (`padding: 6px 8px 4px`, `gap: 4px`, `border-bottom: 1px line`):
/// 3 equal-width tabs (`height: 30px`, `radius: 8px`): `Sesiones` | `Consumos` | `Servidores`.
///
/// `Sesiones` carries two separate numbers: the total (the same one as the
/// `Todas` chip, in grey) and, only when something needs the person, a pill:
/// how many wait for them, else how many are unread. The pill speaks the
/// colours of the chips and rows below: filled `brand` is «espera», an
/// outline of it is «sin leer».
class _SidebarTabBar extends StatelessWidget {
  const _SidebarTabBar({
    required this.tab,
    required this.feed,
    required this.onChanged,
  });

  final DesktopSidebarTab tab;
  final SessionsController feed;
  final ValueChanged<DesktopSidebarTab> onChanged;

  static String _count(int n) => n > 99 ? '99+' : '$n';

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    // [total] null: not known yet, no number. [alert] 0: no pill.
    Widget btn(
      DesktopSidebarTab t,
      String label, {
      int? total,
      int alert = 0,
      bool alertWaits = false,
      String alertTip = '',
    }) {
      final bool on = tab == t;
      final Widget name = Text(
        label,
        maxLines: 1,
        softWrap: false,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontFamily: Orbita.sans,
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: on ? pal.brand : pal.dim,
        ),
      );
      Widget content = name;
      if (total != null || alert > 0) {
        final String totalText = total == null ? '' : _count(total);
        final String alertText = _count(alert);
        // Three characters («99+», «100») take 1 px less on each side, so the
        // name keeps its letters in the 300 px sidebar. The outline is part
        // of that room: both pills are the same size.
        final double pillPad = alertText.length > 2 ? 4 : 5;
        content = LayoutBuilder(
          builder: (BuildContext context, BoxConstraints c) {
            // Estimated widths (no text measuring per build): when the three
            // parts do not fit, the total goes first and the name keeps its
            // letters; the pill is what the person must not miss.
            final double scale = MediaQuery.textScalerOf(context).scale(12) / 12;
            final double nameW = label.length * 6.9 * scale;
            final double pillW = alert > 0 ? 4 + 2 * pillPad + alertText.length * 6.2 * scale : 0;
            final double totalW = total == null ? 0 : 4 + totalText.length * 6.6 * scale;
            final bool showTotal = total != null && nameW + totalW + pillW <= c.maxWidth;
            return Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: <Widget>[
                // The name and its total sit on one baseline (two sizes, two
                // families); the pill is centred on the row.
                Flexible(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    children: <Widget>[
                      Flexible(child: name),
                      if (showTotal) ...<Widget>[
                        const SizedBox(width: 4),
                        Text(
                          totalText,
                          key: ValueKey<String>('desktop-sb-${t.name}-total'),
                          maxLines: 1,
                          softWrap: false,
                          style: TextStyle(
                            fontFamily: Orbita.mono,
                            fontSize: 10.5,
                            fontWeight: FontWeight.w500,
                            color: on ? pal.text : pal.faint,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (alert > 0) ...<Widget>[
                  const SizedBox(width: 4),
                  Tooltip(
                    message: alertTip,
                    waitDuration: const Duration(milliseconds: 400),
                    child: Container(
                      key: ValueKey<String>('desktop-sb-${t.name}-alert'),
                      height: 16,
                      constraints: const BoxConstraints(minWidth: 16),
                      // A Container adds its border to the padding.
                      padding: EdgeInsets.symmetric(horizontal: alertWaits ? pillPad : pillPad - 1),
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: alertWaits ? pal.brand : pal.panel2,
                        borderRadius: BorderRadius.circular(8),
                        border: alertWaits ? null : Border.all(color: pal.brand),
                      ),
                      child: Text(
                        alertText,
                        maxLines: 1,
                        softWrap: false,
                        semanticsLabel: alertTip,
                        style: TextStyle(
                          fontFamily: Orbita.mono,
                          fontSize: 10,
                          height: 1,
                          fontWeight: FontWeight.w700,
                          color: alertWaits ? pal.onBrand : pal.text,
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            );
          },
        );
      }
      return Expanded(
        child: Semantics(
          button: true,
          selected: on,
          child: InkWell(
            key: ValueKey<String>('desktop-sb-${t.name}'),
            onTap: () => onChanged(t),
            borderRadius: BorderRadius.circular(8),
            hoverColor: pal.text.withValues(alpha: 0.08),
            focusColor: pal.brand.withValues(alpha: 0.20),
            child: Ink(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
              decoration: BoxDecoration(
                color: on ? pal.brand.withValues(alpha: 0.11) : Colors.transparent,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: on ? pal.brand.withValues(alpha: 0.45) : pal.line.withValues(alpha: 0.55),
                  width: pal.isContrast ? 1.4 : 1,
                ),
              ),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 22),
                child: Center(child: content),
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: pal.line, width: pal.isContrast ? 1.5 : 1)),
      ),
      child: ListenableBuilder(
        listenable: feed,
        builder: (BuildContext context, Widget? _) {
          final SessionFeed? f = feed.feed;
          final FeedCounts? counts = f == null ? null : feedCounts(f.sessions);
          // Waiting on the person is more urgent than unread; «working» is
          // not something to attend to, so it never shows here.
          final int waiting = counts?.waiting ?? 0;
          final int unread = counts?.unread ?? 0;
          final bool urgent = waiting > 0;
          final int alert = urgent ? waiting : unread;
          final String tip = urgent
              ? (waiting == 1 ? '1 sesión te espera' : '$waiting sesiones te esperan')
              : '$unread sin leer';
          return Row(
            children: <Widget>[
              btn(
                DesktopSidebarTab.sesiones,
                'Sesiones',
                total: counts?.all,
                alert: alert,
                alertWaits: urgent,
                alertTip: tip,
              ),
              const SizedBox(width: 4),
              btn(DesktopSidebarTab.consumos, 'Consumos'),
              const SizedBox(width: 4),
              btn(DesktopSidebarTab.servidores, 'Servidores'),
            ],
          );
        },
      ),
    );
  }
}

// ============================================================================
// TAB 1: SESIONES (M1 Exact Parity)
// ============================================================================

/// Accent- and case-insensitive folding so `cotizacion` matches `cotización`.
String foldSessionSearch(String input) {
  final StringBuffer sb = StringBuffer();
  for (final int rune in input.toLowerCase().runes) {
    sb.writeCharCode(switch (rune) {
      0xE1 || 0xE0 || 0xE2 || 0xE4 || 0xE3 => 0x61, // a
      0xE9 || 0xE8 || 0xEA || 0xEB => 0x65, // e
      0xED || 0xEC || 0xEE || 0xEF => 0x69, // i
      0xF3 || 0xF2 || 0xF4 || 0xF6 || 0xF5 => 0x6F, // o
      0xFA || 0xF9 || 0xFB || 0xFC => 0x75, // u
      0xF1 => 0x6E, // n
      0xE7 => 0x63, // c
      _ => rune,
    });
  }
  return sb.toString();
}

/// Renders [snippet] with accent-insensitive highlighted matches for [query].
TextSpan buildHighlightedSnippet({
  required String snippet,
  required String query,
  required TextStyle baseStyle,
  required TextStyle highlightStyle,
}) {
  final List<String> terms = foldSessionSearch(query)
      .split(RegExp(r'\s+'))
      .where((String t) => t.isNotEmpty)
      .toList();
  if (terms.isEmpty || snippet.isEmpty) {
    return TextSpan(text: snippet, style: baseStyle);
  }
  final String folded = foldSessionSearch(snippet);
  final List<bool> mark = List<bool>.filled(snippet.length, false);
  for (final String t in terms) {
    int start = 0;
    while (start < folded.length) {
      final int idx = folded.indexOf(t, start);
      if (idx == -1) break;
      final int end = (idx + t.length).clamp(0, snippet.length);
      for (int i = idx; i < end; i++) {
        mark[i] = true;
      }
      start = idx + t.length;
    }
  }
  final List<InlineSpan> spans = <InlineSpan>[];
  int i = 0;
  while (i < snippet.length) {
    final bool hl = mark[i];
    int j = i + 1;
    while (j < snippet.length && mark[j] == hl) {
      j++;
    }
    spans.add(TextSpan(text: snippet.substring(i, j), style: hl ? highlightStyle : baseStyle));
    i = j;
  }
  return TextSpan(children: spans, style: baseStyle);
}

class _SesionesPane extends StatefulWidget {
  const _SesionesPane({
    required this.feed,
    required this.chip,
    required this.onChip,
    required this.searchController,
    required this.query,
    required this.activeSession,
    required this.onSelect,
  });

  final SessionsController feed;
  final FeedChip chip;
  final ValueChanged<FeedChip> onChip;
  final TextEditingController searchController;
  final String query;
  final String? activeSession;
  final void Function(SessionSummary entry) onSelect;

  static String _chipLabel(FeedChip c) => switch (c) {
        FeedChip.all => 'Todas',
        FeedChip.unread => 'Sin leer',
        FeedChip.perm => 'Permisos',
        FeedChip.work => 'Activas',
      };

  @override
  State<_SesionesPane> createState() => _SesionesPaneState();
}

class _SesionesPaneState extends State<_SesionesPane> {
  Timer? _debounce;
  int _searchGen = 0;
  bool _searching = false;
  String _lastRemoteQuery = '';
  Map<String, ChatSearchHit> _remoteHits = const <String, ChatSearchHit>{};

  @override
  void initState() {
    super.initState();
    _scheduleSearchIfNeeded(widget.query);
  }

  @override
  void didUpdateWidget(_SesionesPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.query != widget.query) {
      _scheduleSearchIfNeeded(widget.query);
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    super.dispose();
  }

  void _scheduleSearchIfNeeded(String rawQuery) {
    _debounce?.cancel();
    final String q = rawQuery.trim();
    if (q.length < 2) {
      _searchGen++;
      if (_searching || _remoteHits.isNotEmpty || _lastRemoteQuery.isNotEmpty) {
        setState(() {
          _searching = false;
          _lastRemoteQuery = '';
          _remoteHits = const <String, ChatSearchHit>{};
        });
      }
      return;
    }
    if (q == _lastRemoteQuery && !_searching) return;
    if (sl.maybe<Connection>()?.api == null) return;
    final int gen = ++_searchGen;
    if (!_searching) setState(() => _searching = true);
    _debounce = Timer(const Duration(milliseconds: 220), () => unawaited(_runRemoteSearch(q, gen)));
  }

  Future<void> _runRemoteSearch(String q, int gen) async {
    final ComandosApi? raw = sl.maybe<Connection>()?.api;
    if (raw == null) {
      if (mounted && gen == _searchGen) setState(() => _searching = false);
      return;
    }
    try {
      final List<ChatSearchHit> hits = await DesktopApi(raw).searchChats(q);
      if (!mounted || gen != _searchGen) return;
      setState(() {
        _searching = false;
        _lastRemoteQuery = q;
        _remoteHits = <String, ChatSearchHit>{for (final ChatSearchHit h in hits) h.session: h};
      });
    } catch (_) {
      if (mounted && gen == _searchGen) setState(() => _searching = false);
    }
  }

  bool _matchesQuery(SessionSummary s) {
    final String q = widget.query.trim();
    if (q.isEmpty) return true;
    if (_remoteHits.containsKey(s.session)) return true;
    final List<String> terms = foldSessionSearch(q).split(RegExp(r'\s+')).where((String t) => t.isNotEmpty).toList();
    if (terms.isEmpty) return true;
    final String hay = foldSessionSearch(
      '${s.label} ${s.session} ${s.agent} ${s.model} ${s.reply} ${s.prompt} ${s.ask?.question ?? ''}',
    );
    return terms.every(hay.contains);
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final SessionsController feed = widget.feed;
    final FeedChip chip = widget.chip;
    final ValueChanged<FeedChip> onChip = widget.onChip;
    final TextEditingController searchController = widget.searchController;
    final String query = widget.query;
    final String? activeSession = widget.activeSession;
    final void Function(SessionSummary entry) onSelect = widget.onSelect;
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[feed, DesktopPaletteController.instance.projectTint]),
      builder: (BuildContext context, Widget? _) {
        final SessionFeed? data = feed.feed;
        final ApiException? err = feed.error;
        if (data == null) {
          if (err == null) {
            return Center(
              child: Text(
                'Cargando sesiones…',
                style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.faint),
              ),
            );
          }
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(Icons.cloud_off_rounded, size: 28, color: pal.faint),
                  const SizedBox(height: 10),
                  Text(
                    err.userMessage,
                    textAlign: TextAlign.center,
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.dim),
                  ),
                  const SizedBox(height: 12),
                  OutlinedButton(
                    onPressed: feed.refresh,
                    child: const Text('Reintentar'),
                  ),
                ],
              ),
            ),
          );
        }

        final List<SessionSummary> filtered =
            query.isEmpty ? data.sessions : data.sessions.where(_matchesQuery).toList();
        final FeedCounts counts = feedCounts(filtered);
        final double dayStart = localDayStart(data.now);
        final FeedLayout lay = feedLayout(filtered, chip, data.now, dayStart);

        final List<Object> items = <Object>[];
        for (final (FeedGroup g, List<SessionSummary> rows) in lay.groups) {
          items.add(g);
          items.addAll(rows);
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            // Row 3 — Filter chips (.fs-chips, single horizontal scrollable row — NEVER clipped!)
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 8, 8, 6),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: <Widget>[
                    for (final FeedChip c in FeedChip.values) ...<Widget>[
                      if (c != FeedChip.all) const SizedBox(width: 6),
                      InkWell(
                        key: ValueKey<String>('desktop-chip-${c.name}'),
                        onTap: () => onChip(c),
                        borderRadius: BorderRadius.circular(999),
                        hoverColor: pal.text.withValues(alpha: 0.08),
                        focusColor: pal.brand.withValues(alpha: 0.20),
                        child: Ink(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                          decoration: BoxDecoration(
                            color: c == chip
                                ? Color.alphaBlend(pal.text.withValues(alpha: 0.10), pal.panel2)
                                : Colors.transparent,
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color: c == chip ? pal.line2 : pal.line,
                              width: pal.isContrast ? 1.4 : 1,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Text(
                                _SesionesPane._chipLabel(c),
                                style: TextStyle(
                                  fontFamily: Orbita.sans,
                                  fontSize: 11,
                                  fontWeight: c == chip ? FontWeight.w600 : FontWeight.w500,
                                  color: c == chip ? pal.text : pal.dim,
                                ),
                              ),
                              const SizedBox(width: 4),
                              Text(
                                '${counts.of(c)}',
                                style: TextStyle(
                                  fontFamily: Orbita.mono,
                                  fontSize: 11,
                                  color: c == chip ? pal.text.withValues(alpha: 0.85) : pal.faint,
                                  fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            // Row 4 — Full-width search input (`Filtrar sesiones…`, NO + button!)
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 6),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 28),
                child: TextField(
                  key: const ValueKey<String>('desktop-session-search'),
                  controller: searchController,
                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.text),
                  decoration: InputDecoration(
                    hintText: 'Filtrar sesiones o texto…',
                    hintStyle: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.faint),
                    prefixIcon: _searching
                        ? Padding(
                            padding: const EdgeInsets.all(7),
                            child: SizedBox(
                              width: 12,
                              height: 12,
                              child: CircularProgressIndicator(strokeWidth: 1.6, color: pal.brand),
                            ),
                          )
                        : Icon(Icons.search_rounded, size: 14, color: pal.faint),
                    prefixIconConstraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                    suffixIcon: query.isEmpty
                        ? null
                        : IconButton(
                            tooltip: 'Limpiar búsqueda',
                            icon: Icon(Icons.close_rounded, size: 13, color: pal.dim),
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
                            onPressed: searchController.clear,
                          ),
                    filled: true,
                    fillColor: pal.panel,
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(7),
                      borderSide: BorderSide(color: pal.line),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(7),
                      borderSide: BorderSide(color: pal.line),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(7),
                      borderSide: BorderSide(color: pal.brand),
                    ),
                  ),
                ),
              ),
            ),
            // Pinned "TE ESPERA · N" OUTSIDE the main scroll area (oldest-first)
            if (lay.pinned.isNotEmpty)
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.45),
                child: Container(
                  margin: const EdgeInsets.fromLTRB(8, 0, 8, 4),
                  padding: const EdgeInsets.only(bottom: 6),
                  decoration: BoxDecoration(
                    border: Border(bottom: BorderSide(color: pal.line)),
                  ),
                  child: ListView.builder(
                    shrinkWrap: true,
                    padding: EdgeInsets.zero,
                    itemCount: lay.pinned.length + 1,
                    itemBuilder: (BuildContext context, int i) {
                      if (i == 0) {
                        return _GroupTitle(
                          text: 'TE ESPERA · ${lay.pinned.length}',
                          color: pal.brand,
                          first: true,
                        );
                      }
                      final SessionSummary e = lay.pinned[i - 1];
                      return Padding(
                        padding: EdgeInsets.only(top: i == 1 ? 0 : 10),
                        child: _DesktopSessionRow(
                          entry: e,
                          now: data.now,
                          active: e.session == activeSession,
                          searchHit: query.trim().length >= 2 ? _remoteHits[e.session] : null,
                          searchQuery: query,
                          onTap: () => onSelect(e),
                        ),
                      );
                    },
                  ),
                ),
              ),
            // Time-grouped sessions (Ahora / Última hora / Hoy / Antes, newest-first)
            Expanded(
              child: lay.isEmpty
                  ? Center(
                      child: Text(
                        query.isNotEmpty ? 'Sin coincidencias para «$query».' : 'Nada por aquí.',
                        style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.faint),
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.fromLTRB(8, 0, 8, 10),
                      itemCount: items.length,
                      itemBuilder: (BuildContext context, int i) {
                        final Object it = items[i];
                        if (it is FeedGroup) {
                          return _GroupTitle(text: it.label.toUpperCase(), color: pal.faint, first: i == 0);
                        }
                        final SessionSummary e = it as SessionSummary;
                        return Padding(
                          padding: EdgeInsets.only(top: i > 0 && items[i - 1] is! FeedGroup ? 10 : 0),
                          child: _DesktopSessionRow(
                            entry: e,
                            now: data.now,
                            active: e.session == activeSession,
                            searchHit: query.trim().length >= 2 ? _remoteHits[e.session] : null,
                            searchQuery: query,
                            onTap: () => onSelect(e),
                          ),
                        );
                      },
                    ),
            ),
          ],
        );
      },
    );
  }
}

class _GroupTitle extends StatelessWidget {
  const _GroupTitle({required this.text, required this.color, this.first = false});

  final String text;
  final Color color;
  final bool first;

  @override
  Widget build(BuildContext context) => Padding(
        padding: EdgeInsets.fromLTRB(4, first ? 2 : 12, 4, 6),
        child: Text(
          text,
          style: TextStyle(
            fontFamily: Orbita.sans,
            fontSize: 10,
            fontWeight: FontWeight.w600,
            letterSpacing: 0.85,
            color: color,
          ),
        ),
      );
}

const String _kRowShieldSvg =
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" '
    'stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round">'
    '<path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"/>'
    '</svg>';

class _DesktopSessionRow extends StatefulWidget {
  const _DesktopSessionRow({
    required this.entry,
    required this.now,
    required this.active,
    required this.onTap,
    this.searchHit,
    this.searchQuery = '',
  });

  final SessionSummary entry;
  final double now;
  final bool active;
  final VoidCallback onTap;
  final ChatSearchHit? searchHit;
  final String searchQuery;

  @override
  State<_DesktopSessionRow> createState() => _DesktopSessionRowState();
}

class _DesktopSessionRowState extends State<_DesktopSessionRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final SessionSummary e = widget.entry;
    final FeedMark mark = feedMark(e);
    final bool ask = mark == FeedMark.waiting;
    final bool unread = mark == FeedMark.unread;
    final bool strong = e.unread || ask || widget.active;
    final String ago = feedAgo(widget.now, e.ts);
    final String? workFor = mark == FeedMark.working ? splitWorkFor(e, e.pane, widget.now) : null;
    final String prompt = feedPrompt(e);
    final String quote = feedQuote(e);

    return ProjectIconsBuilder(
      builder: (BuildContext context, ProjectIcons? icons) {
        final Color? ptint = resolveProjectTint(e.session, icons: icons);
        final Color pc = resolveProjectColor(e.session, pal, icons: icons);

        return HoverPeekTrigger(
          entry: e,
          now: widget.now,
          onOpen: widget.onTap,
          onHoverChanged: (bool h) {
            if (_hovered != h && mounted) setState(() => _hovered = h);
          },
          child: Semantics(
            selected: widget.active,
            child: InkWell(
              key: ValueKey<String>('desktop-row-${e.session}'),
              onTap: widget.onTap,
              borderRadius: BorderRadius.circular(10),
              hoverColor: pal.text.withValues(alpha: 0.06),
              focusColor: pal.brand.withValues(alpha: 0.18),
              child: Ink(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                decoration: projectRowDecoration(
                  pal: pal,
                  active: widget.active,
                  hovered: _hovered,
                  mark: mark,
                  ptint: ptint,
                ),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 40),
                  child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  // 32px rounded square avatar (radius 10px) + 15px circular agent mini-badge
                  ProjectAvatar(
                    session: e.session,
                    label: e.label,
                    size: 32,
                    active: widget.active,
                    working: mark == FeedMark.working,
                    hovered: _hovered,
                    agentBadge: e.agent,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        // Line 1: title + subtle verb + tiny SVG shield ONLY on warn/danger + dot/ring + tabular time
                        Row(
                          children: <Widget>[
                            Expanded(
                              child: Row(
                                children: <Widget>[
                                  Flexible(
                                    child: Text(
                                      e.label,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontFamily: Orbita.sans,
                                        fontSize: 12,
                                        height: 1.35,
                                        fontWeight: (unread || ask || widget.active) ? FontWeight.w600 : FontWeight.w500,
                                        color: strong ? pal.text : pal.text.withValues(alpha: 0.78),
                                      ),
                                    ),
                                  ),
                                  if (e.aiControl != null) ...<Widget>[
                                    const SizedBox(width: 4),
                                    AiControlBadge(
                                      key: ValueKey<String>('desktop-row-ai-control-${e.session}'),
                                      tooltip: e.launchedByAi
                                          ? '${e.aiOriginTooltip} · ${e.aiControl!.tooltip}'
                                          : e.aiControl!.tooltip,
                                    ),
                                  ] else if (e.launchedByAi) ...<Widget>[
                                    const SizedBox(width: 4),
                                    AiControlBadge(
                                      key: ValueKey<String>('desktop-row-ai-origin-${e.session}'),
                                      tooltip: e.aiOriginTooltip,
                                    ),
                                  ],
                                  if (ask) ...<Widget>[
                                    const SizedBox(width: 4),
                                    Text(
                                      feedVerb(e),
                                      maxLines: 1,
                                      softWrap: false,
                                      style: TextStyle(
                                        fontFamily: Orbita.sans,
                                        fontSize: 11,
                                        height: 1.35,
                                        fontWeight: FontWeight.w600,
                                        color: pal.brand,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                            if (e.guardHealth.isWarn || e.guardHealth.isDanger || e.guardHealth.sleepActive) ...<Widget>[
                              const SizedBox(width: 4),
                              Tooltip(
                                message: GuardVisual.of(e.guardHealth).tooltip,
                                child: SvgPicture.string(
                                  _kRowShieldSvg,
                                  width: 12,
                                  height: 12,
                                  colorFilter: ColorFilter.mode(
                                    (e.guardHealth.isDanger || e.guardHealth.sleepActive) ? pal.err : pal.waiting,
                                    BlendMode.srcIn,
                                  ),
                                  excludeFromSemantics: true,
                                ),
                              ),
                            ],
                            const SizedBox(width: 6),
                            if (mark == FeedMark.working)
                              WorkClock(
                                color: pc,
                                ringSize: 8,
                                time: workFor ?? ago,
                                stepped: true,
                              )
                            else ...<Widget>[
                              Text(
                                ago,
                                style: TextStyle(
                                  fontFamily: Orbita.sans,
                                  fontSize: 11,
                                  fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                                  color: e.unread ? pal.text : pal.faint,
                                ),
                              ),
                              if (unread) ...<Widget>[
                                const SizedBox(width: 4),
                                Container(
                                  width: 6,
                                  height: 6,
                                  decoration: BoxDecoration(color: pal.brand, shape: BoxShape.circle),
                                ),
                              ],
                            ],
                          ],
                        ),
                        // Line 2: Tú: <prompt> (or harness · Np when no prompt)
                        if (prompt.isNotEmpty || e.agent.isNotEmpty) ...<Widget>[
                          const SizedBox(height: 4),
                          if (prompt.isNotEmpty)
                            Text.rich(
                              TextSpan(
                                children: <InlineSpan>[
                                  TextSpan(text: 'Tú: ', style: TextStyle(color: pal.faint)),
                                  TextSpan(text: prompt, style: TextStyle(color: pal.dim)),
                                ],
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontFamily: Orbita.sans, fontSize: 11, height: 1.35),
                            )
                          else
                            Text(
                              e.panes > 1 ? '${e.agent} · ${e.panes}p' : e.agent,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, height: 1.35, color: pal.faint),
                            ),
                        ],
                        // Line 3: full-text search snippet when matched, else ask/reply quote.
                        if (widget.searchHit != null && widget.searchHit!.snippet.isNotEmpty) ...<Widget>[
                          const SizedBox(height: 4),
                          Container(
                            key: ValueKey<String>('desktop-row-hit-${e.session}'),
                            padding: const EdgeInsets.fromLTRB(8, 2, 4, 2),
                            decoration: BoxDecoration(
                              color: pal.brand.withValues(alpha: pal.isLight ? 0.08 : 0.11),
                              borderRadius: const BorderRadius.only(
                                topRight: Radius.circular(5),
                                bottomRight: Radius.circular(5),
                              ),
                              border: Border(
                                left: BorderSide(color: pal.brand, width: 2),
                              ),
                            ),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Expanded(
                                  child: Text.rich(
                                    buildHighlightedSnippet(
                                      snippet: widget.searchHit!.snippet,
                                      query: widget.searchQuery,
                                      baseStyle: TextStyle(
                                        fontFamily: Orbita.sans,
                                        fontSize: 11,
                                        height: 1.35,
                                        color: pal.dim,
                                      ),
                                      highlightStyle: TextStyle(
                                        fontFamily: Orbita.sans,
                                        fontSize: 11,
                                        height: 1.35,
                                        fontWeight: FontWeight.w700,
                                        color: pal.isLight ? pal.text : pal.brand,
                                      ),
                                    ),
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                if (widget.searchHit!.count > 1) ...<Widget>[
                                  const SizedBox(width: 4),
                                  Text(
                                    '×${widget.searchHit!.count}',
                                    style: TextStyle(
                                      fontFamily: Orbita.mono,
                                      fontSize: 10,
                                      fontWeight: FontWeight.w600,
                                      color: pal.brand,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ] else if (quote.isNotEmpty) ...<Widget>[
                          const SizedBox(height: 4),
                          Container(
                            padding: const EdgeInsets.fromLTRB(8, 1, 0, 1),
                            decoration: BoxDecoration(
                              border: Border(
                                left: BorderSide(
                                  color: ask
                                      ? pal.brand
                                      : unread
                                          ? pal.brand.withValues(alpha: 0.55)
                                          : pal.line2,
                                  width: 2,
                                ),
                              ),
                            ),
                            child: Text(
                              quote,
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: Orbita.sans,
                                fontSize: 12,
                                height: 1.4,
                                color: strong ? pal.text.withValues(alpha: 0.90) : pal.dim,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        ),
        );
      },
    );
  }
}

// ============================================================================
// TAB 2: CONSUMOS (et-lim Exact Parity · ZERO $USD totals · OpenRouter credits)
// ============================================================================

class _ProviderStat {
  const _ProviderStat({required this.provider, required this.tokens, required this.activePanes});
  final String provider;
  final double tokens;
  final int activePanes;
}

class _ConsumosPane extends StatefulWidget {
  const _ConsumosPane({
    required this.activeSession,
    required this.activePane,
    required this.activeAccountId,
    this.onOpenBoard,
    this.onAccountSwitched,
  });

  final String? activeSession;
  final String? activePane;
  final String activeAccountId;
  final VoidCallback? onOpenBoard;
  final VoidCallback? onAccountSwitched;

  @override
  State<_ConsumosPane> createState() => _ConsumosPaneState();
}

class _ConsumosPaneState extends State<_ConsumosPane> {
  static const Duration _basePoll = Duration(seconds: 30);
  static const Duration _unfocusedPoll = Duration(seconds: 90);
  static const Duration _pendingPoll = Duration(seconds: 5);

  late final Poller _poller = Poller(interval: _basePoll, task: _pollTick);
  AppVisibility? _visibility;
  Timer? _ageTimer;
  final ValueNotifier<String> _ageText = ValueNotifier<String>('% usado');
  final ValueNotifier<bool> _staleAge = ValueNotifier<bool>(false);

  bool _loading = true;
  bool _refreshing = false;
  bool _forceFresh = false;
  bool _switching = false;
  bool _savingOrKey = false;
  bool _editingOrKey = false;
  bool _orCheckedOnce = false;
  String? _error;
  String? _limitsError;

  double _totalTokens = 0;
  List<_ProviderStat> _providers = const <_ProviderStat>[];
  List<UsageAccount> _quotaAccounts = const <UsageAccount>[];
  List<AccountEntry> _switchAccounts = const <AccountEntry>[];
  OpenRouterCredits? _openRouter;
  int _limitsReadAtMs = 0;
  String _selectedHarness = 'claude';
  String _expandedCardId = '';

  final TextEditingController _orKeyCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _visibility = sl.maybe<AppVisibility>();
    _visibility?.addListener(_onVisibilityChanged);
    if (_visibility?.value ?? true) {
      _startWatching();
    } else {
      // Load once if mounted while visibility flag hasn't settled.
      _poller.start();
    }
  }

  @override
  void dispose() {
    _visibility?.removeListener(_onVisibilityChanged);
    _poller.stop();
    _ageTimer?.cancel();
    _ageText.dispose();
    _staleAge.dispose();
    _orKeyCtrl.dispose();
    super.dispose();
  }

  void _startWatching() {
    _poller.start();
    _ageTimer ??= Timer.periodic(const Duration(seconds: 10), (_) => _paintAge());
    _paintAge();
  }

  void _onVisibilityChanged() {
    if (_visibility?.value ?? true) {
      _startWatching();
      _poller.poke();
    } else {
      _poller.stop();
      _ageTimer?.cancel();
      _ageTimer = null;
    }
  }

  void _paintAge() {
    final bool hasErr = _limitsError != null && _limitsError!.isNotEmpty;
    if (_limitsReadAtMs <= 0) {
      _staleAge.value = hasErr;
      _ageText.value = hasErr ? 'sin respuesta' : '% usado';
      return;
    }
    final int s = ((DateTime.now().millisecondsSinceEpoch - _limitsReadAtMs) / 1000).floor().clamp(0, 86400 * 7);
    final String age = s < 5
        ? 'ahora'
        : s < 90
            ? 'hace $s s'
            : s < 3600
                ? 'hace ${s ~/ 60} min'
                : 'hace ${s ~/ 3600} h';
    _staleAge.value = hasErr || s > 180;
    _ageText.value = '${hasErr ? 'sin respuesta' : '% usado'} · $age';
  }

  void _triggerRefresh() {
    if (_refreshing) return;
    _forceFresh = true;
    setState(() => _refreshing = true);
    if (_poller.isRunning) {
      _poller.poke();
    } else {
      unawaited(_load(fresh: true));
    }
  }

  Future<Duration?> _pollTick() async {
    final bool fresh = _forceFresh;
    _forceFresh = false;
    final Duration next = await _load(fresh: fresh);
    if (_visibility?.focused.value == false) {
      return next < _unfocusedPoll ? _unfocusedPoll : next;
    }
    return next;
  }

  Future<Duration> _load({bool fresh = false}) async {
    final ComandosApi? rawApi = sl.maybe<Connection>()?.api;
    if (rawApi == null) {
      if (mounted) {
        setState(() {
          _loading = false;
          _refreshing = false;
          _error = 'Sin conexión con el servidor';
        });
      }
      return const Duration(seconds: 15);
    }
    final DesktopApi api = DesktopApi(rawApi);
    final bool fetchOpenRouter = fresh || !_orCheckedOnce || (_openRouter?.connected == true);

    String? weekErr;
    String? stateErr;

    final Future<Map<String, Object?>?> stateFut = api
        .getUsageState(summary: true)
        .then<Map<String, Object?>?>((Map<String, Object?> m) => m)
        .catchError((Object e) {
      stateErr = asyncErrorText(e);
      return null;
    });
    final Future<AnalyticsWeekData?> weekFut = api
        .getAnalyticsWeek(fresh: fresh)
        .then<AnalyticsWeekData?>((AnalyticsWeekData d) => d)
        .catchError((Object e) {
      weekErr = asyncErrorText(e);
      return null;
    });
    final Future<List<AccountEntry>?> accountsFut = api
        .getAccounts(_selectedHarness)
        .then<List<AccountEntry>?>((List<AccountEntry> l) => l)
        .catchError((Object _) => null);
    final Future<OpenRouterCredits?> orFut = fetchOpenRouter
        ? api
            .getOpenRouterCredits()
            .then<OpenRouterCredits?>((OpenRouterCredits c) => c)
            .catchError((Object _) => null)
        : Future<OpenRouterCredits?>.value(null);

    final List<Object?> results = await Future.wait<Object?>(<Future<Object?>>[
      stateFut,
      weekFut,
      accountsFut,
      orFut,
    ]);

    double totalTokens = _totalTokens;
    List<_ProviderStat> providers = _providers;
    if (results[0] case final Map<String, Object?> m) {
      final Map<String, Object?>? totals = asMap(m['totals']);
      if (totals != null) totalTokens = readDouble(totals, 'total_tokens');
      providers = <_ProviderStat>[
        for (final Map<String, Object?> p in readMapList(m, 'providers'))
          _ProviderStat(
            provider: readString(p, 'provider'),
            tokens: readDouble(p, 'total_tokens'),
            activePanes: readInt(p, 'active_panes'),
          ),
      ];
    }

    List<UsageAccount> quotaAccounts = _quotaAccounts;
    int readAtMs = _limitsReadAtMs;
    String? limitsErr = _limitsError;
    Duration nextWait = _basePoll;
    if (results[1] case final AnalyticsWeekData w) {
      quotaAccounts = w.accounts;
      final int nowMs = DateTime.now().millisecondsSinceEpoch;
      if (w.limitsAgeSec >= 0) {
        readAtMs = nowMs - w.limitsAgeSec * 1000;
      } else if (w.fetchedAtEpochSec > 0) {
        readAtMs = w.fetchedAtEpochSec * 1000;
      }
      limitsErr = w.limitsError.isNotEmpty ? w.limitsError : null;
      if (w.refreshing) {
        nextWait = _pendingPoll;
      } else if (w.limitsNextSec > 0) {
        nextWait = Duration(seconds: (w.limitsNextSec + 2).clamp(20, 180));
      }
    }

    List<AccountEntry> switchAccounts = _switchAccounts;
    if (results[2] case final List<AccountEntry> l) {
      switchAccounts = l;
    }

    // Ensure every authenticated/selectable account discovered by /accounts
    // (e.g. a newly added setup-token or API-key Claude account with 0 recorded
    // turns and no /api/oauth/usage scope) still appears in Consumos so the user
    // can see and switch to it immediately.
    if (switchAccounts.isNotEmpty) {
      final Set<String> present = <String>{for (final UsageAccount a in quotaAccounts) a.id};
      final List<UsageAccount> merged = List<UsageAccount>.of(quotaAccounts);
      for (final AccountEntry e in switchAccounts) {
        if (!e.selectable) continue;
        final String id = '${e.harness}:${e.alias}';
        if (present.contains(id)) continue;
        present.add(id);
        final String cli = switch (e.harness) {
          'claude' => 'Claude',
          'codex' => 'Codex',
          'grok' => 'Grok',
          _ => e.harness,
        };
        final UsageAccount synthetic = UsageAccount(
          id: id,
          provider: e.harness,
          cli: cli,
          alias: e.alias,
          plan: e.identity.isNotEmpty ? e.identity : 'Token',
          sessions: '0',
          tokens: '0',
          models: 'Lista para usar',
        );
        final int lastSame = merged.lastIndexWhere((UsageAccount a) => a.provider == e.harness);
        if (lastSame >= 0) {
          merged.insert(lastSame + 1, synthetic);
        } else {
          merged.add(synthetic);
        }
      }
      quotaAccounts = merged;
    }

    OpenRouterCredits? openRouter = _openRouter;
    if (fetchOpenRouter) {
      _orCheckedOnce = true;
      if (results[3] case final OpenRouterCredits c) {
        openRouter = c;
      }
    }

    final String? combinedErr = weekErr ?? (quotaAccounts.isEmpty ? stateErr : null);

    if (!mounted) return nextWait;
    setState(() {
      _totalTokens = totalTokens;
      _providers = providers;
      _quotaAccounts = quotaAccounts;
      _switchAccounts = switchAccounts;
      _openRouter = openRouter;
      _limitsReadAtMs = readAtMs;
      _limitsError = limitsErr;
      _loading = false;
      _refreshing = false;
      _error = combinedErr;
    });
    _paintAge();
    return combinedErr != null ? const Duration(seconds: 15) : nextWait;
  }

  Future<void> _loadAccountsOnly(String harness) async {
    final ComandosApi? rawApi = sl.maybe<Connection>()?.api;
    if (rawApi == null) return;
    try {
      final List<AccountEntry> list = await DesktopApi(rawApi).getAccounts(harness);
      if (!mounted || _selectedHarness != harness) return;
      setState(() => _switchAccounts = list);
    } catch (_) {
      // Keep previous list if transient failure occurs.
    }
  }

  Future<void> _saveOpenRouterKey() async {
    final ComandosApi? rawApi = sl.maybe<Connection>()?.api;
    if (rawApi == null || _savingOrKey) return;
    final String key = _orKeyCtrl.text.trim();
    if (key.isEmpty) return;
    setState(() => _savingOrKey = true);
    try {
      final OpenRouterCredits res = await DesktopApi(rawApi).setOpenRouterKey(key);
      if (!mounted) return;
      setState(() {
        _openRouter = res;
        _orCheckedOnce = true;
        _editingOrKey = !res.connected;
      });
      if (res.connected) {
        _orKeyCtrl.clear();
        _toast('OpenRouter conectado');
      } else {
        _toast(res.error.isNotEmpty ? res.error : 'Llave inválida');
      }
    } catch (e) {
      if (mounted) _toast('Error guardando llave OpenRouter: $e');
    } finally {
      if (mounted) setState(() => _savingOrKey = false);
    }
  }

  Future<void> _switchToAlias(String alias) async {
    final String? session = widget.activeSession;
    if (session == null || session.isEmpty) {
      _toast('Abre una sesión primero para cambiar de cuenta.');
      return;
    }
    final ComandosApi? rawApi = sl.maybe<Connection>()?.api;
    if (rawApi == null || _switching) return;

    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) {
        final DesktopPalette pal = DesktopPalette.of(ctx);
        return AlertDialog(
          backgroundColor: pal.panel,
          title: Text(
            'Cambiar cuenta en «$session»',
            style: TextStyle(fontFamily: Orbita.sans, fontSize: 15, fontWeight: FontWeight.w700, color: pal.text),
          ),
          content: Text(
            'Este pane pasará a usar la cuenta «$alias». Si el agente está respondiendo, se interrumpirá el turno en curso para reiniciar con la nueva cuenta.',
            style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, height: 1.4, color: pal.dim),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: Text('Cancelar', style: TextStyle(color: pal.dim)),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              style: FilledButton.styleFrom(backgroundColor: pal.brand, foregroundColor: pal.onBrand),
              child: const Text('Cambiar cuenta'),
            ),
          ],
        );
      },
    );
    if (confirmed != true || !mounted) return;

    setState(() => _switching = true);
    try {
      final DesktopApi api = DesktopApi(rawApi);
      final Map<String, Object?> init = await api.switchAccount(
        session: session,
        pane: widget.activePane,
        alias: alias,
        interrupt: true,
      );
      await api.waitForOperation(
        session: session,
        pane: widget.activePane,
        initialResponse: init,
        timeout: const Duration(seconds: 60),
      );
      if (!mounted) return;
      _toast('Pane cambiado a «$alias» en $session');
      widget.onAccountSwitched?.call();
      _triggerRefresh();
    } catch (e) {
      if (mounted) _toast('No se pudo cambiar de cuenta: $e');
    } finally {
      if (mounted) setState(() => _switching = false);
    }
  }

  void _toast(String msg) {
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  bool _canSwitchCard(UsageAccount acc) {
    if (widget.activeSession == null || widget.activeSession!.isEmpty) return false;
    final String cur = widget.activeAccountId;
    if (cur.isNotEmpty && acc.id == cur) return false;
    if (cur.isNotEmpty && cur.split(':').first != acc.provider) return false;
    if (!const <String>{'claude', 'codex', 'grok'}.contains(acc.provider)) return false;
    if (acc.limits.isEmpty) {
      // Token / API-key accounts (e.g. `claude setup-token`) have no OAuth quota
      // rows, so check `/accounts` selectability instead of blocking switching.
      return _switchAccounts.any(
        (AccountEntry e) => e.harness == acc.provider && e.alias == acc.alias && e.selectable,
      );
    }
    return acc.limits.every((UsageLimit l) => l.used < 100);
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final Color cardBorder = pal.isContrast ? pal.line2 : pal.line;
    final double borderW = pal.isContrast ? 1.5 : 1.0;

    if (_loading && _quotaAccounts.isEmpty && _providers.isEmpty) {
      return Center(
        child: Text(
          'Cargando consumos…',
          style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.faint),
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 18),
      children: <Widget>[
        // Header: Uso de tus cuentas + live age + Ver tablero + refresh
        Row(
          children: <Widget>[
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Semantics(
                    header: true,
                    child: Text(
                      'Uso de tus cuentas',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: Orbita.sans,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: pal.text,
                      ),
                    ),
                  ),
                  ValueListenableBuilder<String>(
                    valueListenable: _ageText,
                    builder: (BuildContext _, String text, Widget? _) => ValueListenableBuilder<bool>(
                      valueListenable: _staleAge,
                      builder: (BuildContext _, bool stale, Widget? _) => Text(
                        text,
                        key: const ValueKey<String>('desktop-limits-age'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: Orbita.mono,
                          fontSize: 10.5,
                          color: stale ? pal.waiting : pal.faint,
                          fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (widget.onOpenBoard != null) ...<Widget>[
              Tooltip(
                message: 'Abrir tablero completo de consumos',
                child: Material(
                  color: pal.panel2,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(6),
                    side: BorderSide(color: cardBorder, width: borderW),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    key: const ValueKey<String>('desktop-usage-open-board'),
                    onTap: widget.onOpenBoard,
                    child: Container(
                      height: 28,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      alignment: Alignment.center,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Icon(Icons.analytics_outlined, size: 13, color: pal.brand),
                          const SizedBox(width: 4),
                          Text(
                            'Tablero',
                            style: TextStyle(
                              fontFamily: Orbita.mono,
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              color: pal.text,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
            ],
            Tooltip(
              message: 'Actualizar cuotas ahora',
              child: Semantics(
                button: true,
                enabled: !_refreshing,
                label: 'Actualizar cuotas ahora',
                child: Material(
                  color: pal.panel2,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(6),
                    side: BorderSide(color: cardBorder, width: borderW),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    key: const ValueKey<String>('desktop-usage-refresh'),
                    onTap: _refreshing ? null : _triggerRefresh,
                    child: SizedBox(
                      width: 28,
                      height: 28,
                      child: Center(
                        child: _refreshing
                            ? SizedBox(
                                width: 12,
                                height: 12,
                                child: CircularProgressIndicator(strokeWidth: 1.6, color: pal.brand),
                              )
                            : Icon(Icons.refresh_rounded, size: 15, color: pal.dim),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        if (_error != null)
          Container(
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
            decoration: BoxDecoration(
              color: pal.err.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: pal.err.withValues(alpha: 0.45)),
            ),
            child: Row(
              children: <Widget>[
                Icon(Icons.error_outline_rounded, size: 14, color: pal.err),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    _error!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, color: pal.text),
                  ),
                ),
                const SizedBox(width: 6),
                Material(
                  color: Colors.transparent,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(5)),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: _refreshing ? null : _triggerRefresh,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                      child: Text(
                        'Reintentar',
                        style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, color: pal.brand),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        if (_limitsError != null && _limitsError!.isNotEmpty)
          Container(
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
            decoration: BoxDecoration(
              color: pal.waiting.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: pal.waiting.withValues(alpha: 0.45)),
            ),
            child: Row(
              children: <Widget>[
                Icon(Icons.schedule_rounded, size: 13, color: pal.waiting),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    'Última lectura del proveedor falló; mostrando datos previos.',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 10.5, color: pal.text),
                  ),
                ),
              ],
            ),
          ),
        // Per-account quota cards with 20-segment discrete bars (primary hero)
        if (_quotaAccounts.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(
              'Sin límites que mostrar',
              style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.faint),
            ),
          )
        else
          for (final UsageAccount acc in _quotaAccounts)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: _SegmentedQuotaCard(
                account: acc,
                isCurrentPane: widget.activeAccountId.isNotEmpty && acc.id == widget.activeAccountId,
                canSwitch: _canSwitchCard(acc),
                switching: _switching,
                open: _expandedCardId == acc.id,
                onToggle: () => setState(() => _expandedCardId = _expandedCardId == acc.id ? '' : acc.id),
                onSwitch: () => unawaited(_switchToAlias(acc.alias)),
              ),
            ),
        const SizedBox(height: 8),
        // OpenRouter Credits Strip (placed below primary quota cards; ZERO $USD plan totals)
        _buildOpenRouterStrip(pal, cardBorder, borderW),
        const SizedBox(height: 12),
        // Live /usage/state?summary=1 token summary (strictly tokens & active panes, ZERO money)
        Semantics(
          header: true,
          child: Text(
            'USO VIVO · TOKENS',
            style: TextStyle(
              fontFamily: Orbita.mono,
              fontSize: 10,
              fontWeight: FontWeight.w700,
              letterSpacing: 1.1,
              color: pal.faint,
            ),
          ),
        ),
        const SizedBox(height: 6),
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: pal.panel2,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: cardBorder, width: borderW),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Text(
                    tokenText(_totalTokens),
                    style: TextStyle(
                      fontFamily: Orbita.mono,
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: pal.text,
                      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      'tokens medidos',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, color: pal.dim),
                    ),
                  ),
                ],
              ),
              if (_providers.isNotEmpty) ...<Widget>[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: <Widget>[
                    for (final _ProviderStat p in _providers)
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        decoration: BoxDecoration(
                          color: pal.panel,
                          borderRadius: BorderRadius.circular(7),
                          border: Border.all(
                            color: p.activePanes > 0 ? pal.brand.withValues(alpha: 0.45) : cardBorder,
                          ),
                        ),
                        child: Text(
                          '${p.provider} · ${tokenText(p.tokens)}${p.activePanes > 0 ? ' (${p.activePanes})' : ''}',
                          style: TextStyle(
                            fontFamily: Orbita.mono,
                            fontSize: 10,
                            color: p.activePanes > 0 ? pal.text : pal.dim,
                            fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 12),
        // Quick account switcher list (claude / codex / grok)
        Wrap(
          spacing: 6,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          alignment: WrapAlignment.spaceBetween,
          children: <Widget>[
            Semantics(
              header: true,
              child: Text(
                'CAMBIAR CUENTA',
                style: TextStyle(
                  fontFamily: Orbita.mono,
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.1,
                  color: pal.faint,
                ),
              ),
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                for (final String h in const <String>['claude', 'codex', 'grok'])
                  Padding(
                    padding: const EdgeInsets.only(left: 4),
                    child: Material(
                      color: _selectedHarness == h ? pal.brand.withValues(alpha: 0.16) : pal.panel2,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(6),
                        side: BorderSide(color: _selectedHarness == h ? pal.brand : cardBorder),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: () {
                          if (_selectedHarness == h) return;
                          setState(() => _selectedHarness = h);
                          unawaited(_loadAccountsOnly(h));
                        },
                        child: Container(
                          constraints: const BoxConstraints(minHeight: 26),
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                          alignment: Alignment.center,
                          child: Text(
                            h,
                            style: TextStyle(
                              fontFamily: Orbita.mono,
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              color: _selectedHarness == h ? pal.brand : pal.dim,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 6),
        if (_switchAccounts.isEmpty)
          Text(
            'No hay cuentas configuradas para $_selectedHarness.',
            style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.faint),
          )
        else
          for (final AccountEntry opt in _switchAccounts)
            Container(
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: pal.panel2,
                borderRadius: BorderRadius.circular(9),
                border: Border.all(
                  color: opt.active ? pal.done.withValues(alpha: 0.55) : cardBorder,
                  width: borderW,
                ),
              ),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          opt.alias,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: Orbita.mono,
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: pal.text,
                          ),
                        ),
                        if (opt.identity.isNotEmpty)
                          Text(
                            opt.identity,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, color: pal.dim),
                          ),
                        if (opt.limits.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              opt.limits.map(((String, int) e) => '${e.$1} ${e.$2}%').join(' · '),
                              style: TextStyle(
                                fontFamily: Orbita.mono,
                                fontSize: 10,
                                color: pal.faint,
                                fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (opt.selectable) ...<Widget>[
                    const SizedBox(width: 8),
                    Material(
                      color: pal.brand.withValues(alpha: 0.14),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(7),
                        side: BorderSide(color: pal.brand.withValues(alpha: 0.55)),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        key: ValueKey<String>('desktop-switch-acc-${opt.alias}'),
                        onTap: _switching ? null : () => unawaited(_switchToAlias(opt.alias)),
                        child: Container(
                          constraints: const BoxConstraints(minHeight: 28),
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                          alignment: Alignment.center,
                          child: Text(
                            _switching ? '…' : 'Usar',
                            style: TextStyle(
                              fontFamily: Orbita.mono,
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              color: pal.brand,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
      ],
    );
  }

  Widget _buildOpenRouterStrip(DesktopPalette pal, Color cardBorder, double borderW) {
    final OpenRouterCredits? or = _openRouter;
    final bool connected = or?.connected == true;
    return Container(
      key: const ValueKey<String>('desktop-openrouter-strip'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: pal.panel2,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(
          color: connected ? pal.done.withValues(alpha: 0.45) : cardBorder,
          width: borderW,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.account_balance_wallet_outlined, size: 14, color: connected ? pal.done : pal.dim),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  connected
                      ? 'OpenRouter · \$${or!.remaining.toStringAsFixed(2)} disponibles'
                      : 'Créditos OpenRouter',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: Orbita.mono,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: connected ? pal.text : pal.dim,
                    fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                  ),
                ),
              ),
              Material(
                color: Colors.transparent,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(5)),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  key: const ValueKey<String>('desktop-openrouter-edit'),
                  onTap: () => setState(() => _editingOrKey = !_editingOrKey),
                  child: Container(
                    constraints: const BoxConstraints(minHeight: 28),
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                    alignment: Alignment.center,
                    child: Text(
                      _editingOrKey ? 'Cerrar' : (connected ? 'Cambiar' : 'Conectar'),
                      style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.brand, fontWeight: FontWeight.w600),
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (_editingOrKey) ...<Widget>[
            const SizedBox(height: 8),
            Row(
              children: <Widget>[
                Expanded(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 28),
                    child: TextField(
                      key: const ValueKey<String>('desktop-openrouter-key-input'),
                      controller: _orKeyCtrl,
                      obscureText: true,
                      onSubmitted: (_) => unawaited(_saveOpenRouterKey()),
                      style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.text),
                      decoration: InputDecoration(
                        hintText: 'sk-or-v1-… (management key)',
                        hintStyle: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint),
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Material(
                  color: pal.brand,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    key: const ValueKey<String>('desktop-openrouter-save'),
                    onTap: _savingOrKey ? null : () => unawaited(_saveOpenRouterKey()),
                    child: Container(
                      constraints: const BoxConstraints(minHeight: 28),
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                      alignment: Alignment.center,
                      child: Text(
                        _savingOrKey ? '…' : 'Guardar',
                        style: TextStyle(
                          fontFamily: Orbita.mono,
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          color: pal.onBrand,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// Account quota card with contrast-verified accent, 22px logo, `este pane` badge,
/// **20-segment discrete bars** (CustomPaint + RepaintBoundary), expandable detail
/// (`Hoy`/`Semana`/`Plan`), and `Seguir este pane en <alias> →` button.
class _SegmentedQuotaCard extends StatelessWidget {
  const _SegmentedQuotaCard({
    required this.account,
    required this.isCurrentPane,
    required this.canSwitch,
    required this.switching,
    required this.open,
    required this.onToggle,
    required this.onSwitch,
  });

  final UsageAccount account;
  final bool isCurrentPane;
  final bool canSwitch;
  final bool switching;
  final bool open;
  final VoidCallback onToggle;
  final VoidCallback onSwitch;

  Color _accent(DesktopPalette pal) {
    final Color raw = tryParseHexColor(account.colorHex) ?? pal.brand;
    return ensureContrastColor(raw, pal.panel2, fallbackInk: pal.text, minRatio: 4.5);
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final Color ac = _accent(pal);
    final UsageLimit? main = account.main;
    final Color borderColor = isCurrentPane
        ? pal.done.withValues(alpha: 0.7)
        : (pal.isContrast ? pal.line2 : pal.line);

    return Semantics(
      button: true,
      expanded: open,
      label: account.semanticsLabel,
      child: Material(
        color: pal.panel2,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: borderColor, width: pal.isContrast ? 1.5 : 1.0),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: ValueKey<String>('quota-card-${account.id}'),
          onTap: onToggle,
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Container(
                      width: 22,
                      height: 22,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: ac.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(color: ac.withValues(alpha: 0.35)),
                      ),
                      child: hasUsageLogo(account.provider)
                          ? UsageLogo(account.provider, ink: pal.text)
                          : Text(
                              account.cli.isEmpty ? '?' : String.fromCharCode(account.cli.runes.first),
                              style: TextStyle(
                                fontFamily: Orbita.mono,
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: ac,
                              ),
                            ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Row(
                            children: <Widget>[
                              Flexible(
                                child: Text(
                                  '${account.cli} · ${account.alias}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontFamily: Orbita.sans,
                                    fontSize: 12,
                                    fontWeight: FontWeight.w700,
                                    color: pal.text,
                                  ),
                                ),
                              ),
                              if (isCurrentPane) ...<Widget>[
                                const SizedBox(width: 4),
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                                  decoration: BoxDecoration(
                                    color: pal.done.withValues(alpha: 0.16),
                                    borderRadius: BorderRadius.circular(4),
                                    border: Border.all(color: pal.done.withValues(alpha: 0.55)),
                                  ),
                                  child: Text(
                                    'este pane',
                                    style: TextStyle(
                                      fontFamily: Orbita.mono,
                                      fontSize: 10,
                                      fontWeight: FontWeight.w700,
                                      color: pal.done,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                          if (account.plan.isNotEmpty)
                            Text(
                              account.plan,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    if (main != null)
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: <Widget>[
                          Text(
                            '${main.used}%',
                            style: TextStyle(
                              fontFamily: Orbita.mono,
                              fontSize: 14.5,
                              fontWeight: FontWeight.w800,
                              color: quotaToneColor(
                                usageTone(main.used),
                                normal: ac,
                                warn: pal.waiting,
                                bad: pal.err,
                              ),
                              fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                            ),
                          ),
                          Text(
                            account.mainCaption,
                            style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint),
                          ),
                        ],
                      )
                    else
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: pal.done.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          'sin cuota',
                          style: TextStyle(
                            fontFamily: Orbita.mono,
                            fontSize: 10,
                            fontWeight: FontWeight.w700,
                            color: pal.done,
                          ),
                        ),
                      ),
                  ],
                ),
                if (account.limits.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 8),
                  for (final UsageLimit l in account.limits) ...<Widget>[
                    _TwentySegmentMeter(
                      limit: l,
                      color: quotaToneColor(
                        usageTone(l.used),
                        normal: pal.done,
                        warn: pal.waiting,
                        bad: pal.err,
                      ),
                      trackColor: pal.line.withValues(alpha: pal.isLight ? 0.9 : 0.8),
                      textColor: quotaToneColor(
                        usageTone(l.used),
                        normal: pal.text,
                        warn: pal.waiting,
                        bad: pal.err,
                      ),
                      dimColor: pal.dim,
                      faintColor: pal.faint,
                    ),
                    const SizedBox(height: 4),
                  ],
                ] else ...<Widget>[
                  const SizedBox(height: 6),
                  Text(
                    '${account.sessions} ses · ${account.tokens} tokens (semana)',
                    style: TextStyle(
                      fontFamily: Orbita.mono,
                      fontSize: 10,
                      color: pal.dim,
                      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                    ),
                  ),
                ],
                if (open) ...<Widget>[
                  Divider(height: 14, color: pal.line),
                  for (final (String k, String v) in account.details)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          SizedBox(
                            width: 68,
                            child: Text(k, style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint)),
                          ),
                          Expanded(
                            child: Text(
                              v,
                              style: TextStyle(
                                fontFamily: Orbita.mono,
                                fontSize: 10,
                                color: pal.text,
                                fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (canSwitch) ...<Widget>[
                    const SizedBox(height: 8),
                    Material(
                      color: pal.brand,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(7)),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        key: ValueKey<String>('quota-switch-btn-${account.alias}'),
                        onTap: switching ? null : onSwitch,
                        child: Container(
                          constraints: const BoxConstraints(minHeight: 32),
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                          alignment: Alignment.center,
                          child: Text(
                            switching ? 'Cambiando…' : 'Seguir este pane en ${account.alias} →',
                            style: TextStyle(
                              fontFamily: Orbita.mono,
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: pal.onBrand,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 20-segment discrete meter bar rendered via shared [SegmentedQuotaBar].
class _TwentySegmentMeter extends StatelessWidget {
  const _TwentySegmentMeter({
    required this.limit,
    required this.color,
    required this.trackColor,
    required this.textColor,
    required this.dimColor,
    required this.faintColor,
  });

  final UsageLimit limit;
  final Color color;
  final Color trackColor;
  final Color textColor;
  final Color dimColor;
  final Color faintColor;

  @override
  Widget build(BuildContext context) {
    final double scale = MediaQuery.textScalerOf(context).scale(1.0);
    final Widget bar = SegmentedQuotaBar(
      lit: limit.segments,
      fillColor: color,
      trackColor: trackColor,
      height: 7,
      gap: 1.5,
      radius: 1.5,
      paceFraction: limit.paceFraction,
      paceColor: textColor,
    );
    if (scale > 1.35) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  limit.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: dimColor),
                ),
              ),
              const SizedBox(width: 6),
              Text(
                '${limit.used}%',
                maxLines: 1,
                softWrap: false,
                style: TextStyle(
                  fontFamily: Orbita.mono,
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                  fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                  color: textColor,
                ),
              ),
            ],
          ),
          const SizedBox(height: 3),
          bar,
          if (limit.resetLine.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                limit.resetLine,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: faintColor),
              ),
            ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            SizedBox(
              width: 62,
              child: Text(
                limit.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: dimColor),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(child: bar),
            const SizedBox(width: 6),
            ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 38),
              child: Text(
                '${limit.used}%',
                maxLines: 1,
                softWrap: false,
                textAlign: TextAlign.right,
                style: TextStyle(
                  fontFamily: Orbita.mono,
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                  fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                  color: textColor,
                ),
              ),
            ),
          ],
        ),
        if (limit.resetLine.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(left: 68, top: 2),
            child: Text(
              limit.resetLine,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: faintColor),
            ),
          ),
      ],
    );
  }
}

// ============================================================================
// TAB 3: SERVIDORES (/ssh)
// ============================================================================

class _ServidoresPane extends StatefulWidget {
  const _ServidoresPane({
    required this.feed,
    required this.onOpenSshSession,
    this.onManageServers,
  });

  final SessionsController feed;
  final void Function(String session, {String? note}) onOpenSshSession;
  final VoidCallback? onManageServers;

  @override
  State<_ServidoresPane> createState() => _ServidoresPaneState();
}

class _ServidoresPaneState extends State<_ServidoresPane> {
  final TextEditingController _search = TextEditingController();
  List<SshHostEntry> _hosts = const <SshHostEntry>[];
  bool _loading = true;
  String? _connectingHost;
  String? _error;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _search.addListener(() {
      final String q = _search.text.trim().toLowerCase();
      if (q != _query) setState(() => _query = q);
    });
    unawaited(_load());
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final ComandosApi? rawApi = sl.maybe<Connection>()?.api;
    if (rawApi == null) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = 'Sin conexión con el servidor';
        });
      }
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final List<SshHostEntry> parsed = await DesktopApi(rawApi).getSshHosts();
      if (!mounted) return;
      setState(() {
        _hosts = parsed;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = 'Error cargando servidores: $e';
      });
    }
  }

  Future<void> _connect(SshHostEntry h, {bool newTab = false}) async {
    final ComandosApi? rawApi = sl.maybe<Connection>()?.api;
    if (rawApi == null || _connectingHost != null) return;
    setState(() => _connectingHost = h.host);
    try {
      final DesktopApi api = DesktopApi(rawApi);
      final Map<String, Object?> m = newTab ? await api.newTabSsh(h.host) : await api.connectSsh(h.host);
      if (!mounted) return;
      final String session = readString(m, 'session');
      final String? note = readStringOrNull(m, 'note');
      if (session.isNotEmpty) {
        widget.onOpenSshSession(session, note: note);
      } else {
        final String err = readString(m, 'error', 'No se pudo conectar a ${h.host}');
        ScaffoldMessenger.maybeOf(context)
          ?..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text(err)));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)
          ?..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text('Error conectando a ${h.host}: $e')));
      }
    } finally {
      if (mounted) setState(() => _connectingHost = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final List<SshHostEntry> filtered = _query.isEmpty
        ? _hosts
        : _hosts
            .where((SshHostEntry h) =>
                h.host.toLowerCase().contains(_query) ||
                h.hostname.toLowerCase().contains(_query) ||
                h.user.toLowerCase().contains(_query))
            .toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 6),
          child: Row(
            children: <Widget>[
              Expanded(
                child: SizedBox(
                  height: 32,
                  child: TextField(
                    key: const ValueKey<String>('desktop-ssh-search'),
                    controller: _search,
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.text),
                    decoration: InputDecoration(
                      hintText: 'Filtrar hosts SSH…',
                      hintStyle: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.faint),
                      prefixIcon: Icon(Icons.search_rounded, size: 15, color: pal.faint),
                      prefixIconConstraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                      suffixIcon: _query.isEmpty
                          ? null
                          : IconButton(
                              icon: Icon(Icons.close_rounded, size: 13, color: pal.dim),
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
                              onPressed: _search.clear,
                            ),
                      filled: true,
                      fillColor: pal.panel,
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(8),
                        borderSide: BorderSide(color: pal.line),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(8),
                        borderSide: BorderSide(color: pal.line),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(8),
                        borderSide: BorderSide(color: pal.brand),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Tooltip(
                message: 'Recargar hosts SSH',
                child: InkWell(
                  onTap: _load,
                  borderRadius: BorderRadius.circular(8),
                  child: Container(
                    width: 32,
                    height: 32,
                    decoration: BoxDecoration(
                      color: pal.panel2,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: pal.line),
                    ),
                    child: Icon(Icons.refresh_rounded, size: 15, color: pal.dim),
                  ),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: _loading
              ? Center(
                  child: Text(
                    'Cargando hosts SSH…',
                    style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.faint),
                  ),
                )
              : _error != null
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            Text(_error!, textAlign: TextAlign.center, style: TextStyle(color: pal.err, fontSize: 12)),
                            const SizedBox(height: 8),
                            OutlinedButton(onPressed: _load, child: const Text('Reintentar')),
                          ],
                        ),
                      ),
                    )
                  : filtered.isEmpty
                      ? Center(
                          child: Text(
                            _query.isNotEmpty ? 'Sin servidores para «$_query».' : 'No hay hosts en ~/.ssh/config.',
                            style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.faint),
                          ),
                        )
                      : ListenableBuilder(
                          listenable: widget.feed,
                          builder: (BuildContext context, Widget? _) {
                            final Set<String> liveSessions = <String>{
                              for (final SessionSummary s in widget.feed.feed?.sessions ?? const <SessionSummary>[])
                                s.session,
                            };
                            return ListView.separated(
                              padding: const EdgeInsets.fromLTRB(8, 2, 8, 10),
                              itemCount: filtered.length,
                              separatorBuilder: (_, _) => const SizedBox(height: 6),
                              itemBuilder: (BuildContext context, int i) {
                                final SshHostEntry h = filtered[i];
                                final bool live = h.live ||
                                    liveSessions.contains('ssh-${h.host}') ||
                                    liveSessions.contains(h.host);
                                final bool busy = _connectingHost == h.host;
                                return Container(
                                  key: ValueKey<String>('desktop-ssh-${h.host}'),
                                  decoration: BoxDecoration(
                                    color: pal.panel2,
                                    borderRadius: BorderRadius.circular(9),
                                    border: Border.all(
                                      color: live ? pal.done.withValues(alpha: 0.5) : pal.line,
                                    ),
                                  ),
                                  child: Row(
                                    children: <Widget>[
                                      Expanded(
                                        child: Tooltip(
                                          message: 'Conectar a ${h.host} (${h.detail})',
                                          child: InkWell(
                                            onTap: busy ? null : () => unawaited(_connect(h)),
                                            borderRadius: BorderRadius.circular(9),
                                            child: Padding(
                                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                                              child: Row(
                                                children: <Widget>[
                                                  Container(
                                                    width: 7,
                                                    height: 7,
                                                    decoration: BoxDecoration(
                                                      color: live ? pal.done : pal.faint,
                                                      shape: BoxShape.circle,
                                                    ),
                                                  ),
                                                  const SizedBox(width: 8),
                                                  Expanded(
                                                    child: Column(
                                                      crossAxisAlignment: CrossAxisAlignment.start,
                                                      children: <Widget>[
                                                        Text(
                                                          h.host,
                                                          maxLines: 1,
                                                          overflow: TextOverflow.ellipsis,
                                                          style: TextStyle(
                                                            fontFamily: Orbita.mono,
                                                            fontSize: 12,
                                                            fontWeight: FontWeight.w700,
                                                            color: pal.text,
                                                          ),
                                                        ),
                                                        Text(
                                                          h.detail,
                                                          maxLines: 1,
                                                          overflow: TextOverflow.ellipsis,
                                                          style: TextStyle(
                                                            fontFamily: Orbita.mono,
                                                            fontSize: 10,
                                                            color: pal.faint,
                                                          ),
                                                        ),
                                                      ],
                                                    ),
                                                  ),
                                                  if (busy)
                                                    Text(
                                                      '…',
                                                      style: TextStyle(
                                                          fontFamily: Orbita.mono, fontSize: 11, color: pal.brand),
                                                    ),
                                                ],
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                      Tooltip(
                                        message: 'Abrir nueva pestaña SSH en ${h.host}',
                                        child: InkWell(
                                          key: ValueKey<String>('desktop-ssh-newtab-${h.host}'),
                                          onTap: busy ? null : () => unawaited(_connect(h, newTab: true)),
                                          borderRadius: BorderRadius.circular(7),
                                          child: Padding(
                                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
                                            child: Icon(Icons.add_rounded, size: 15, color: pal.dim),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                );
                              },
                            );
                          },
                        ),
        ),
        // Bottom Gestionar button (wired to Wave 2's Server Manager modal)
        Container(
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(border: Border(top: BorderSide(color: pal.line))),
          child: OutlinedButton.icon(
            key: const ValueKey<String>('desktop-ssh-manage'),
            onPressed: widget.onManageServers,
            icon: Icon(Icons.settings_ethernet_rounded, size: 14, color: pal.brand),
            label: Text(
              'Gestionar',
              style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.text),
            ),
            style: OutlinedButton.styleFrom(
              side: BorderSide(color: pal.line),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
              padding: const EdgeInsets.symmetric(vertical: 8),
            ),
          ),
        ),
      ],
    );
  }
}
