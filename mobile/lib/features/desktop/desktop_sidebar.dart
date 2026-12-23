import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/api/api_client.dart';
import '../../core/api/api_errors.dart';
import '../../core/connection.dart';
import '../../core/locator.dart';
import '../../core/models/json_read.dart';
import '../../core/models/session_feed.dart';
import '../../core/models/usage_limits.dart';
import '../../ui/palettes.dart';
import '../../ui/theme.dart';
import '../../ui/widgets/guard_health_pill.dart';
import '../chat/pane_rows.dart';
import '../projects/project_badge.dart';
import '../projects/project_icons.dart';
import '../sessions/feed_row.dart';
import '../sessions/sections.dart';
import '../sessions/sessions_controller.dart';
import '../usage/usage_logos.dart';

/// Left sidebar tabs in ComandOS Desktop.
enum DesktopSidebarTab { sesiones, consumos, servidores }

/// Resizable left sidebar with 3 live tabs:
/// - `Sesiones`: live `/session-feed`, filter chips (Todas / Sin leer / Permisos / Activas),
///   search bar, pinned `Te espera`, click to select session.
/// - `Consumos`: live `/usage/state` totals & providers, live `/analytics/week` quota bars,
///   and live `/accounts` switcher (`POST /account/switch`).
/// - `Servidores`: live `/ssh` hosts with live status + connect / new-tab actions.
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
  });

  final SessionsController feed;
  final String? activeSession;
  final String? activePane;
  final DesktopSidebarTab tab;
  final ValueChanged<DesktopSidebarTab> onTabChanged;
  final void Function(SessionSummary entry) onSelectSession;
  final void Function(String session, {String? note}) onOpenSshSession;
  final VoidCallback onNewSession;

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
    return Container(
      decoration: BoxDecoration(
        color: pal.isGlass ? pal.panel.withValues(alpha: 0.86) : pal.panel,
        border: Border(right: BorderSide(color: pal.line, width: pal.isContrast ? 1.5 : 1)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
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
                  onNewSession: widget.onNewSession,
                ),
              DesktopSidebarTab.consumos => _ConsumosPane(
                  activeSession: widget.activeSession,
                  activePane: widget.activePane,
                ),
              DesktopSidebarTab.servidores => _ServidoresPane(
                  feed: widget.feed,
                  onOpenSshSession: widget.onOpenSshSession,
                ),
            },
          ),
        ],
      ),
    );
  }
}

class _SidebarTabBar extends StatelessWidget {
  const _SidebarTabBar({
    required this.tab,
    required this.feed,
    required this.onChanged,
  });

  final DesktopSidebarTab tab;
  final SessionsController feed;
  final ValueChanged<DesktopSidebarTab> onChanged;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    Widget btn(DesktopSidebarTab t, String label, IconData icon, {Widget? badge}) {
      final bool on = tab == t;
      return Expanded(
        child: InkWell(
          key: ValueKey<String>('desktop-sb-${t.name}'),
          onTap: () => onChanged(t),
          borderRadius: BorderRadius.circular(7),
          child: Container(
            height: 32,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            decoration: BoxDecoration(
              color: on ? pal.brand.withValues(alpha: pal.isLight ? 0.14 : 0.16) : Colors.transparent,
              borderRadius: BorderRadius.circular(7),
              border: Border.all(
                color: on ? pal.brand.withValues(alpha: 0.55) : Colors.transparent,
                width: pal.isContrast ? 1.5 : 1,
              ),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: <Widget>[
                Icon(icon, size: 13.5, color: on ? pal.brand : pal.dim),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: Orbita.sans,
                      fontSize: 11.5,
                      fontWeight: on ? FontWeight.w700 : FontWeight.w500,
                      color: on ? pal.brand : pal.dim,
                    ),
                  ),
                ),
                if (badge != null) ...<Widget>[const SizedBox(width: 4), badge],
              ],
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: pal.line, width: pal.isContrast ? 1.5 : 1)),
      ),
      child: Row(
        children: <Widget>[
          btn(
            DesktopSidebarTab.sesiones,
            'Sesiones',
            Icons.forum_outlined,
            badge: ListenableBuilder(
              listenable: feed,
              builder: (BuildContext context, Widget? _) {
                final SessionFeed? f = feed.feed;
                final int n = f == null ? 0 : feedCounts(f.sessions).waiting;
                if (n == 0) return const SizedBox.shrink();
                return Container(
                  padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                  decoration: BoxDecoration(
                    color: pal.waiting,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    '$n',
                    style: TextStyle(
                      fontFamily: Orbita.mono,
                      fontSize: 9.5,
                      fontWeight: FontWeight.w800,
                      color: pal.onBrand,
                    ),
                  ),
                );
              },
            ),
          ),
          const SizedBox(width: 4),
          btn(DesktopSidebarTab.consumos, 'Consumos', Icons.speed_rounded),
          const SizedBox(width: 4),
          btn(DesktopSidebarTab.servidores, 'Servidores', Icons.dns_outlined),
        ],
      ),
    );
  }
}

// ============================================================================
// TAB 1: SESIONES
// ============================================================================

class _SesionesPane extends StatelessWidget {
  const _SesionesPane({
    required this.feed,
    required this.chip,
    required this.onChip,
    required this.searchController,
    required this.query,
    required this.activeSession,
    required this.onSelect,
    required this.onNewSession,
  });

  final SessionsController feed;
  final FeedChip chip;
  final ValueChanged<FeedChip> onChip;
  final TextEditingController searchController;
  final String query;
  final String? activeSession;
  final void Function(SessionSummary entry) onSelect;
  final VoidCallback onNewSession;

  static String _chipLabel(FeedChip c) => c == FeedChip.work ? 'Activas' : c.label;

  bool _matchesQuery(SessionSummary s) {
    if (query.isEmpty) return true;
    return s.label.toLowerCase().contains(query) ||
        s.session.toLowerCase().contains(query) ||
        s.agent.toLowerCase().contains(query) ||
        s.model.toLowerCase().contains(query) ||
        s.reply.toLowerCase().contains(query) ||
        s.prompt.toLowerCase().contains(query);
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    return ListenableBuilder(
      listenable: feed,
      builder: (BuildContext context, Widget? _) {
        final SessionFeed? data = feed.feed;
        final ApiException? err = feed.error;
        if (data == null) {
          if (err == null) {
            return Center(
              child: SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2, color: pal.brand),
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
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, color: pal.dim),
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
            // Search bar + New Session shortcut
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 8, 8, 6),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: SizedBox(
                      height: 32,
                      child: TextField(
                        key: const ValueKey<String>('desktop-session-search'),
                        controller: searchController,
                        style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, color: pal.text),
                        decoration: InputDecoration(
                          hintText: 'Buscar sesión…',
                          hintStyle: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.faint),
                          prefixIcon: Icon(Icons.search_rounded, size: 15, color: pal.faint),
                          prefixIconConstraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                          suffixIcon: query.isEmpty
                              ? null
                              : IconButton(
                                  icon: Icon(Icons.close_rounded, size: 14, color: pal.dim),
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
                                  onPressed: searchController.clear,
                                ),
                          filled: true,
                          fillColor: pal.bg,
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
                    message: 'Nueva sesión',
                    child: InkWell(
                      key: const ValueKey<String>('desktop-sidebar-new'),
                      onTap: onNewSession,
                      borderRadius: BorderRadius.circular(8),
                      child: Container(
                        width: 32,
                        height: 32,
                        decoration: BoxDecoration(
                          color: pal.brand.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: pal.brand.withValues(alpha: 0.5)),
                        ),
                        child: Icon(Icons.add_rounded, size: 17, color: pal.brand),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            // Filter chips: Todas / Sin leer / Permisos / Activas
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: <Widget>[
                    for (final FeedChip c in FeedChip.values) ...<Widget>[
                      if (c != FeedChip.all) const SizedBox(width: 5),
                      InkWell(
                        key: ValueKey<String>('desktop-chip-${c.name}'),
                        onTap: () => onChip(c),
                        borderRadius: BorderRadius.circular(999),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                          decoration: BoxDecoration(
                            color: c == chip ? pal.brand.withValues(alpha: 0.16) : pal.panel2,
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color: c == chip ? pal.brand : pal.line,
                              width: pal.isContrast ? 1.4 : 1,
                            ),
                          ),
                          child: Text.rich(
                            TextSpan(
                              children: <InlineSpan>[
                                TextSpan(
                                  text: _chipLabel(c),
                                  style: TextStyle(
                                    color: c == chip ? pal.brand : pal.dim,
                                    fontWeight: c == chip ? FontWeight.w700 : FontWeight.w500,
                                  ),
                                ),
                                TextSpan(
                                  text: ' ${counts.of(c)}',
                                  style: TextStyle(
                                    fontFamily: Orbita.mono,
                                    color: c == chip ? pal.brand : pal.faint,
                                  ),
                                ),
                              ],
                            ),
                            style: const TextStyle(fontFamily: Orbita.sans, fontSize: 11),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            // Pinned "TE ESPERA · N"
            if (lay.pinned.isNotEmpty)
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.28),
                child: Container(
                  margin: const EdgeInsets.fromLTRB(8, 0, 8, 6),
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
                          color: pal.waiting,
                          first: true,
                        );
                      }
                      final SessionSummary e = lay.pinned[i - 1];
                      return Padding(
                        padding: EdgeInsets.only(top: i == 1 ? 0 : 6),
                        child: _DesktopSessionRow(
                          entry: e,
                          now: data.now,
                          active: e.session == activeSession,
                          onTap: () => onSelect(e),
                        ),
                      );
                    },
                  ),
                ),
              ),
            // Time-grouped sessions
            Expanded(
              child: lay.isEmpty
                  ? Center(
                      child: Text(
                        query.isNotEmpty ? 'Sin coincidencias para «$query».' : 'Nada por aquí.',
                        style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, color: pal.faint),
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
                      itemCount: items.length,
                      itemBuilder: (BuildContext context, int i) {
                        final Object it = items[i];
                        if (it is FeedGroup) {
                          return _GroupTitle(text: it.label.toUpperCase(), color: pal.faint, first: i == 0);
                        }
                        final SessionSummary e = it as SessionSummary;
                        return Padding(
                          padding: EdgeInsets.only(top: i > 0 && items[i - 1] is! FeedGroup ? 6 : 0),
                          child: _DesktopSessionRow(
                            entry: e,
                            now: data.now,
                            active: e.session == activeSession,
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
            fontFamily: Orbita.mono,
            fontSize: 10,
            fontWeight: FontWeight.w700,
            letterSpacing: 1.0,
            color: color,
          ),
        ),
      );
}

class _DesktopSessionRow extends StatelessWidget {
  const _DesktopSessionRow({
    required this.entry,
    required this.now,
    required this.active,
    required this.onTap,
  });

  final SessionSummary entry;
  final double now;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final FeedMark mark = feedMark(entry);
    final bool ask = mark == FeedMark.waiting;
    final bool strong = entry.unread || ask || active;
    final String ago = feedAgo(now, entry.ts);
    final String? workFor = mark == FeedMark.working ? splitWorkFor(entry, entry.pane, now) : null;
    final String quote = feedQuote(entry);

    return ProjectIconsBuilder(
      builder: (BuildContext context, ProjectIcons? icons) {
        final ProjectLook? look = icons?.look(entry.session);
        final bool lit = projectLit(open: active, mark: mark);
        return InkWell(
          key: ValueKey<String>('desktop-row-${entry.session}'),
          onTap: onTap,
          borderRadius: BorderRadius.circular(9),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 8),
            decoration: BoxDecoration(
              color: active
                  ? pal.brand.withValues(alpha: pal.isLight ? 0.14 : 0.14)
                  : ask
                      ? pal.waiting.withValues(alpha: 0.08)
                      : pal.panel2.withValues(alpha: 0.55),
              borderRadius: BorderRadius.circular(9),
              border: Border.all(
                color: active
                    ? pal.brand.withValues(alpha: 0.7)
                    : ask
                        ? pal.waiting.withValues(alpha: 0.45)
                        : pal.line.withValues(alpha: 0.7),
                width: pal.isContrast && active ? 1.8 : 1,
              ),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                if (look != null)
                  ProjectBadge(
                    size: 28,
                    look: look,
                    image: icons?.image(look),
                    label: entry.label,
                    lit: lit,
                    working: mark == FeedMark.working,
                  )
                else
                  Container(
                    width: 28,
                    height: 28,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: active ? pal.brand.withValues(alpha: 0.2) : pal.panel,
                      borderRadius: BorderRadius.circular(7),
                      border: Border.all(color: pal.line),
                    ),
                    child: Text(
                      feedInitials(entry.label),
                      style: TextStyle(
                        fontFamily: Orbita.mono,
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: active ? pal.brand : pal.dim,
                      ),
                    ),
                  ),
                const SizedBox(width: 9),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Expanded(
                            child: Text(
                              entry.label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: Orbita.sans,
                                fontSize: 12.5,
                                fontWeight: strong ? FontWeight.w700 : FontWeight.w500,
                                color: strong ? pal.text : pal.dim,
                              ),
                            ),
                          ),
                          const SizedBox(width: 5),
                          GuardHealthPill(health: entry.guardHealth, compact: true),
                          const SizedBox(width: 6),
                          if (mark == FeedMark.working)
                            WorkClock(
                              color: pal.working,
                              ringSize: 8,
                              time: workFor,
                            )
                          else ...<Widget>[
                            Text(
                              ago,
                              style: TextStyle(
                                fontFamily: Orbita.mono,
                                fontSize: 10,
                                color: entry.unread ? pal.text : pal.faint,
                              ),
                            ),
                            if (mark == FeedMark.unread) ...<Widget>[
                              const SizedBox(width: 5),
                              Container(
                                width: 6,
                                height: 6,
                                decoration: BoxDecoration(color: pal.brand, shape: BoxShape.circle),
                              ),
                            ],
                          ],
                        ],
                      ),
                      const SizedBox(height: 2),
                      Row(
                        children: <Widget>[
                          Text(
                            feedVerb(entry),
                            style: TextStyle(
                              fontFamily: Orbita.sans,
                              fontSize: 11,
                              fontWeight: ask ? FontWeight.w700 : FontWeight.w500,
                              color: ask
                                  ? pal.waiting
                                  : mark == FeedMark.working
                                      ? pal.working
                                      : pal.faint,
                            ),
                          ),
                          if (entry.agentModel.isNotEmpty) ...<Widget>[
                            Text(' · ', style: TextStyle(fontSize: 11, color: pal.faint)),
                            Expanded(
                              child: Text(
                                entry.agentModel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint),
                              ),
                            ),
                          ],
                        ],
                      ),
                      if (quote.isNotEmpty) ...<Widget>[
                        const SizedBox(height: 4),
                        Container(
                          padding: const EdgeInsets.only(left: 7),
                          decoration: BoxDecoration(
                            border: Border(
                              left: BorderSide(
                                color: ask
                                    ? pal.waiting
                                    : entry.unread
                                        ? pal.brand
                                        : pal.line2,
                                width: 2,
                              ),
                            ),
                          ),
                          child: Text(
                            quote,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontFamily: Orbita.sans,
                              fontSize: 11.5,
                              height: 1.35,
                              color: strong ? pal.text.withValues(alpha: 0.9) : pal.dim,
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
        );
      },
    );
  }
}

// ============================================================================
// TAB 2: CONSUMOS (/usage/state + /analytics/week + /accounts switcher)
// ============================================================================

class _ProviderStat {
  const _ProviderStat({required this.provider, required this.tokens, required this.activePanes});
  final String provider;
  final double tokens;
  final int activePanes;
}

class _AccountOption {
  const _AccountOption({
    required this.harness,
    required this.alias,
    required this.identity,
    required this.selectable,
    required this.limits,
  });

  final String harness;
  final String alias;
  final String identity;
  final bool selectable;
  final List<(String, int)> limits;
}

class _ConsumosPane extends StatefulWidget {
  const _ConsumosPane({required this.activeSession, required this.activePane});

  final String? activeSession;
  final String? activePane;

  @override
  State<_ConsumosPane> createState() => _ConsumosPaneState();
}

class _ConsumosPaneState extends State<_ConsumosPane> {
  Timer? _timer;
  bool _loading = true;
  bool _switching = false;
  String? _error;

  double _totalTokens = 0;
  List<_ProviderStat> _providers = const <_ProviderStat>[];
  List<UsageAccount> _quotaAccounts = const <UsageAccount>[];
  List<_AccountOption> _switchAccounts = const <_AccountOption>[];
  String _selectedHarness = 'claude';
  String _expandedCardId = '';

  @override
  void initState() {
    super.initState();
    unawaited(_load());
    _timer = Timer.periodic(const Duration(seconds: 30), (_) => unawaited(_load()));
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _load({bool fresh = false}) async {
    final ComandosApi? api = sl.maybe<Connection>()?.api;
    if (api == null) return;
    if (fresh && mounted) setState(() => _loading = true);

    try {
      final List<ApiResponse?> results = await Future.wait<ApiResponse?>(<Future<ApiResponse?>>[
        api.request('GET', '/usage/state').then<ApiResponse?>((ApiResponse r) => r).catchError((Object _) => null),
        api
            .request(
              'GET',
              '/analytics/week',
              query: <String, String>{'offset': '0', 'sidebar': '1', 'live': '1', if (fresh) 'fresh': '1'},
            )
            .then<ApiResponse?>((ApiResponse r) => r)
            .catchError((Object _) => null),
        api
            .request('GET', '/accounts', query: <String, String>{'harness': _selectedHarness})
            .then<ApiResponse?>((ApiResponse r) => r)
            .catchError((Object _) => null),
      ]);

      double totalTokens = _totalTokens;
      List<_ProviderStat> providers = _providers;
      final ApiResponse? stateRes = results[0];
      if (stateRes != null && stateRes.ok && stateRes.json is Map) {
        final Map<String, Object?> m = (stateRes.json as Map).cast<String, Object?>();
        final Map<String, Object?>? totals = asMap(m['totals']);
        if (totals != null) {
          totalTokens = readDouble(totals, 'total_tokens');
        }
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
      final ApiResponse? weekRes = results[1];
      if (weekRes != null && weekRes.ok) {
        quotaAccounts = parseUsageAccounts(weekRes.json) ?? quotaAccounts;
      }

      List<_AccountOption> switchAccounts = _switchAccounts;
      final ApiResponse? accRes = results[2];
      if (accRes != null && accRes.ok && accRes.json is Map) {
        final Map<String, Object?> m = (accRes.json as Map).cast<String, Object?>();
        final String harness = readString(m, 'harness', _selectedHarness);
        switchAccounts = <_AccountOption>[
          for (final Map<String, Object?> a in readMapList(m, 'accounts'))
            _AccountOption(
              harness: harness,
              alias: readString(a, 'alias'),
              identity: readString(a, 'identity'),
              selectable: a['selectable'] != false,
              limits: <(String, int)>[
                for (final Map<String, Object?> l in readMapList(a, 'limits'))
                  (readString(l, 'label'), readInt(l, 'percent').clamp(0, 100)),
              ],
            ),
        ];
      }

      if (!mounted) return;
      setState(() {
        _totalTokens = totalTokens;
        _providers = providers;
        _quotaAccounts = quotaAccounts;
        _switchAccounts = switchAccounts;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = 'No se pudo cargar consumos ($e)';
      });
    }
  }

  Future<void> _switchAccount(_AccountOption acc) async {
    final String? session = widget.activeSession;
    if (session == null || session.isEmpty) {
      _toast('Abre una sesión primero para cambiar de cuenta.');
      return;
    }
    final ComandosApi? api = sl.maybe<Connection>()?.api;
    if (api == null || _switching) return;
    setState(() => _switching = true);
    try {
      final ApiResponse r = await api.request(
        'POST',
        '/account/switch',
        body: <String, Object?>{
          'session': session,
          if (widget.activePane != null && widget.activePane!.isNotEmpty) 'pane': widget.activePane,
          'alias': acc.alias,
        },
        timeout: ApiTimeouts.send,
      );
      if (!mounted) return;
      if (r.ok) {
        _toast('Cuenta cambiada a «${acc.alias}» en $session');
        unawaited(_load(fresh: true));
      } else {
        final Object? why = r.map['error'];
        _toast(why is String && why.isNotEmpty ? why : 'No se pudo cambiar de cuenta (${r.status})');
      }
    } catch (e) {
      if (mounted) _toast('Error cambiando de cuenta: $e');
    } finally {
      if (mounted) setState(() => _switching = false);
    }
  }

  void _toast(String msg) {
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    if (_loading && _quotaAccounts.isEmpty && _providers.isEmpty) {
      return Center(
        child: SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(strokeWidth: 2, color: pal.brand),
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 18),
      children: <Widget>[
        Row(
          children: <Widget>[
            Text(
              'USO VIVO · TOKENS',
              style: TextStyle(
                fontFamily: Orbita.mono,
                fontSize: 10,
                fontWeight: FontWeight.w700,
                letterSpacing: 1.1,
                color: pal.faint,
              ),
            ),
            const Spacer(),
            InkWell(
              key: const ValueKey<String>('desktop-usage-refresh'),
              onTap: () => unawaited(_load(fresh: true)),
              borderRadius: BorderRadius.circular(6),
              child: Padding(
                padding: const EdgeInsets.all(4),
                child: Icon(Icons.refresh_rounded, size: 15, color: pal.dim),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(_error!, style: TextStyle(fontSize: 11.5, color: pal.err)),
          ),
        // Live /usage/state card (no money, only tokens & active panes!)
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: pal.panel2,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: pal.line),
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
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                      color: pal.text,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    'tokens medidos',
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 11.5, color: pal.dim),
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
                            color: p.activePanes > 0 ? pal.brand.withValues(alpha: 0.45) : pal.line,
                          ),
                        ),
                        child: Text(
                          '${p.provider} · ${tokenText(p.tokens)}${p.activePanes > 0 ? ' (${p.activePanes})' : ''}',
                          style: TextStyle(
                            fontFamily: Orbita.mono,
                            fontSize: 10.5,
                            color: p.activePanes > 0 ? pal.text : pal.dim,
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 14),
        Text(
          'CUOTAS POR CUENTA',
          style: TextStyle(
            fontFamily: Orbita.mono,
            fontSize: 10,
            fontWeight: FontWeight.w700,
            letterSpacing: 1.1,
            color: pal.faint,
          ),
        ),
        const SizedBox(height: 6),
        if (_quotaAccounts.isEmpty)
          Text(
            'Sin cuotas reportadas todavía.',
            style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.faint),
          )
        else
          for (final UsageAccount acc in _quotaAccounts)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: _ThemedQuotaCard(
                account: acc,
                open: _expandedCardId == acc.id,
                onToggle: () => setState(() => _expandedCardId = _expandedCardId == acc.id ? '' : acc.id),
              ),
            ),
        const SizedBox(height: 10),
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                'CAMBIAR CUENTA',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: Orbita.mono,
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.1,
                  color: pal.faint,
                ),
              ),
            ),
            const SizedBox(width: 6),
            for (final String h in const <String>['claude', 'codex'])
              Padding(
                padding: const EdgeInsets.only(left: 4),
                child: InkWell(
                  onTap: () {
                    if (_selectedHarness == h) return;
                    setState(() => _selectedHarness = h);
                    unawaited(_load());
                  },
                  borderRadius: BorderRadius.circular(6),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                    decoration: BoxDecoration(
                      color: _selectedHarness == h ? pal.brand.withValues(alpha: 0.16) : pal.panel2,
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: _selectedHarness == h ? pal.brand : pal.line),
                    ),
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
          ],
        ),
        const SizedBox(height: 6),
        if (_switchAccounts.isEmpty)
          Text(
            'No hay cuentas configuradas para $_selectedHarness.',
            style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.faint),
          )
        else
          for (final _AccountOption opt in _switchAccounts)
            Container(
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: pal.panel2,
                borderRadius: BorderRadius.circular(9),
                border: Border.all(color: pal.line),
              ),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          opt.alias,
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
                            padding: const EdgeInsets.only(top: 3),
                            child: Text(
                              opt.limits.map(((String, int) e) => '${e.$1} ${e.$2}%').join(' · '),
                              style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint),
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (opt.selectable)
                    InkWell(
                      key: ValueKey<String>('desktop-switch-acc-${opt.alias}'),
                      onTap: _switching ? null : () => unawaited(_switchAccount(opt)),
                      borderRadius: BorderRadius.circular(7),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                        decoration: BoxDecoration(
                          color: pal.brand.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(7),
                          border: Border.all(color: pal.brand.withValues(alpha: 0.55)),
                        ),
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
                ],
              ),
            ),
      ],
    );
  }
}

class _ThemedQuotaCard extends StatelessWidget {
  const _ThemedQuotaCard({required this.account, required this.open, required this.onToggle});

  final UsageAccount account;
  final bool open;
  final VoidCallback onToggle;

  Color _tone(DesktopPalette pal, UsageTone t) => switch (t) {
        UsageTone.bad => pal.err,
        UsageTone.warn => pal.waiting,
        UsageTone.normal => pal.brand,
      };

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final UsageLimit? main = account.main;
    return InkWell(
      onTap: onToggle,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: pal.panel2,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: pal.line),
        ),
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
                    color: pal.panel,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: pal.line),
                  ),
                  child: hasUsageLogo(account.provider)
                      ? UsageLogo(account.provider)
                      : Text(
                          account.cli.isEmpty ? '?' : account.cli.substring(0, 1),
                          style: TextStyle(
                            fontFamily: Orbita.mono,
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: pal.brand,
                          ),
                        ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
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
                      if (account.plan.isNotEmpty)
                        Text(
                          account.plan,
                          style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint),
                        ),
                    ],
                  ),
                ),
                if (main != null)
                  Text(
                    '${main.used}%',
                    style: TextStyle(
                      fontFamily: Orbita.mono,
                      fontSize: 14.5,
                      fontWeight: FontWeight.w700,
                      color: _tone(pal, usageTone(main.used)),
                    ),
                  )
                else
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: pal.done.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: Text(
                      'SIN CUOTA',
                      style: TextStyle(
                        fontFamily: Orbita.mono,
                        fontSize: 9,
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
                Row(
                  children: <Widget>[
                    SizedBox(
                      width: 68,
                      child: Text(
                        l.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.dim),
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(3),
                        child: LinearProgressIndicator(
                          value: (l.used / 100.0).clamp(0.0, 1.0),
                          minHeight: 6,
                          backgroundColor: pal.line,
                          color: _tone(pal, usageTone(l.used)),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    SizedBox(
                      width: 32,
                      child: Text(
                        '${l.used}%',
                        textAlign: TextAlign.right,
                        style: TextStyle(
                          fontFamily: Orbita.mono,
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                          color: pal.text,
                        ),
                      ),
                    ),
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.only(left: 74, top: 1, bottom: 5),
                  child: Text(
                    l.resetLine,
                    style: TextStyle(fontFamily: Orbita.mono, fontSize: 9.5, color: pal.faint),
                  ),
                ),
              ],
            ] else ...<Widget>[
              const SizedBox(height: 6),
              Text(
                '${account.sessions} ses · ${account.tokens} tokens (semana)',
                style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.dim),
              ),
            ],
            if (open) ...<Widget>[
              Divider(height: 14, color: pal.line),
              for (final (String k, String v) in account.details)
                Padding(
                  padding: const EdgeInsets.only(bottom: 3),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      SizedBox(
                        width: 68,
                        child: Text(k, style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.faint)),
                      ),
                      Expanded(
                        child: Text(v, style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.text)),
                      ),
                    ],
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }
}

// ============================================================================
// TAB 3: SERVIDORES (/ssh)
// ============================================================================

class _SshHost {
  const _SshHost({required this.host, this.hostname = '', this.user = ''});
  final String host;
  final String hostname;
  final String user;

  String get detail {
    if (user.isNotEmpty && hostname.isNotEmpty) return '$user@$hostname';
    if (hostname.isNotEmpty) return hostname;
    return '~/.ssh/config';
  }
}

class _ServidoresPane extends StatefulWidget {
  const _ServidoresPane({required this.feed, required this.onOpenSshSession});

  final SessionsController feed;
  final void Function(String session, {String? note}) onOpenSshSession;

  @override
  State<_ServidoresPane> createState() => _ServidoresPaneState();
}

class _ServidoresPaneState extends State<_ServidoresPane> {
  final TextEditingController _search = TextEditingController();
  List<_SshHost> _hosts = const <_SshHost>[];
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
    final ComandosApi? api = sl.maybe<Connection>()?.api;
    if (api == null) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final ApiResponse r = await api.request('GET', '/ssh');
      if (!r.ok || r.json is! List) {
        if (!mounted) return;
        setState(() {
          _loading = false;
          _error = 'No se pudo leer /ssh (${r.status})';
        });
        return;
      }
      final List<_SshHost> parsed = <_SshHost>[];
      for (final Object? raw in r.json as List<Object?>) {
        final Map<String, Object?>? m = asMap(raw);
        if (m == null) continue;
        final String host = readString(m, 'host');
        if (host.isEmpty) continue;
        parsed.add(_SshHost(
          host: host,
          hostname: readString(m, 'hostname'),
          user: readString(m, 'user'),
        ));
      }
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

  Future<void> _connect(_SshHost h, {bool newTab = false}) async {
    final ComandosApi? api = sl.maybe<Connection>()?.api;
    if (api == null || _connectingHost != null) return;
    setState(() => _connectingHost = h.host);
    try {
      final ApiResponse r = await api.request(
        'POST',
        newTab ? '/ssh-new-tab' : '/ssh-connect',
        body: <String, Object?>{'host': h.host},
        timeout: ApiTimeouts.send,
      );
      if (!mounted) return;
      final String session = readString(r.map, 'session');
      final String? note = readStringOrNull(r.map, 'note');
      if (r.ok && session.isNotEmpty) {
        widget.onOpenSshSession(session, note: note);
      } else {
        final String err = readString(r.map, 'error', 'No se pudo conectar a ${h.host}');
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
    final Set<String> liveSessions = <String>{
      for (final SessionSummary s in widget.feed.feed?.sessions ?? const <SessionSummary>[]) s.session,
    };
    final List<_SshHost> filtered = _query.isEmpty
        ? _hosts
        : _hosts
            .where((_SshHost h) =>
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
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, color: pal.text),
                    decoration: InputDecoration(
                      hintText: 'Filtrar hosts SSH…',
                      hintStyle: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.faint),
                      prefixIcon: Icon(Icons.search_rounded, size: 15, color: pal.faint),
                      prefixIconConstraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                      filled: true,
                      fillColor: pal.bg,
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
                  child: SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2, color: pal.brand),
                  ),
                )
              : _error != null
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Text(_error!, textAlign: TextAlign.center, style: TextStyle(color: pal.err)),
                      ),
                    )
                  : filtered.isEmpty
                      ? Center(
                          child: Text(
                            'Sin hosts SSH.',
                            style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, color: pal.faint),
                          ),
                        )
                      : ListView.builder(
                          padding: const EdgeInsets.fromLTRB(8, 2, 8, 12),
                          itemCount: filtered.length,
                          itemBuilder: (BuildContext context, int i) {
                            final _SshHost h = filtered[i];
                            final bool live = liveSessions.contains('ssh-${h.host}');
                            final bool busy = _connectingHost == h.host;
                            return Container(
                              key: ValueKey<String>('desktop-ssh-${h.host}'),
                              margin: const EdgeInsets.only(bottom: 6),
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                              decoration: BoxDecoration(
                                color: pal.panel2,
                                borderRadius: BorderRadius.circular(9),
                                border: Border.all(
                                  color: live ? pal.done.withValues(alpha: 0.5) : pal.line,
                                ),
                              ),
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
                                          style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  InkWell(
                                    onTap: busy ? null : () => unawaited(_connect(h)),
                                    borderRadius: BorderRadius.circular(6),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                      decoration: BoxDecoration(
                                        color: pal.brand.withValues(alpha: 0.14),
                                        borderRadius: BorderRadius.circular(6),
                                        border: Border.all(color: pal.brand.withValues(alpha: 0.5)),
                                      ),
                                      child: Text(
                                        busy ? '…' : (live ? 'Abrir' : 'SSH'),
                                        style: TextStyle(
                                          fontFamily: Orbita.mono,
                                          fontSize: 10.5,
                                          fontWeight: FontWeight.w700,
                                          color: pal.brand,
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 4),
                                  Tooltip(
                                    message: 'Abrir pestaña nueva SSH',
                                    child: InkWell(
                                      onTap: busy ? null : () => unawaited(_connect(h, newTab: true)),
                                      borderRadius: BorderRadius.circular(6),
                                      child: Container(
                                        padding: const EdgeInsets.all(4),
                                        decoration: BoxDecoration(
                                          color: pal.panel,
                                          borderRadius: BorderRadius.circular(6),
                                          border: Border.all(color: pal.line),
                                        ),
                                        child: Icon(Icons.add_rounded, size: 13, color: pal.dim),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
        ),
      ],
    );
  }
}
