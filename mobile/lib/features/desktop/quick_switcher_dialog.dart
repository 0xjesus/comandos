import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/api/api_client.dart';
import '../../core/connection.dart';
import '../../core/locator.dart';
import '../../core/models/session_feed.dart';
import '../../ui/palettes.dart';
import '../../ui/theme.dart';
import '../../ui/widgets/async_view.dart';
import '../../ui/widgets/skeletons.dart';
import '../sessions/sections.dart';
import 'desktop_api.dart';
import 'desktop_sidebar.dart';
import 'project_avatar.dart';

/// Quick Switcher (`Ctrl+K`): fuzzy search across sessions + `Ctrl+W` to close tab.
///
/// [sessions] es la foto del feed al abrir. Para distinguir «todavía cargando»
/// de «no hay nada»:
/// * [loading] = `true` si el feed aún no ha llegado (se pinta un skeleton, no
///   «Sin coincidencias»); o
/// * [liveSessions]: un listenable con la lista viva (`null` = aún cargando);
///   el diálogo se actualiza solo cuando llega el feed y tiene prioridad sobre
///   [sessions] y [loading].
Future<void> showQuickSwitcher(
  BuildContext context, {
  required List<SessionSummary> sessions,
  required String? activeSession,
  required ValueChanged<SessionSummary> onSelect,
  required ValueChanged<String> onCloseSession,
  bool loading = false,
  ValueListenable<List<SessionSummary>?>? liveSessions,
}) {
  // Enter + clic (o doble clic) no deben cerrar dos rutas ni abrir dos veces.
  bool picked = false;
  return showDialog<void>(
    context: context,
    builder: (BuildContext ctx) => Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 64),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520, maxHeight: 480),
        child: QuickSwitcherDialog(
          sessions: sessions,
          activeSession: activeSession,
          loading: loading,
          liveSessions: liveSessions,
          onSelect: (SessionSummary s) {
            if (picked) return;
            picked = true;
            Navigator.of(ctx).pop();
            onSelect(s);
          },
          onCloseSession: onCloseSession,
        ),
      ),
    ),
  );
}

class QuickSwitcherDialog extends StatefulWidget {
  const QuickSwitcherDialog({
    super.key,
    required this.sessions,
    required this.activeSession,
    required this.onSelect,
    required this.onCloseSession,
    this.loading = false,
    this.liveSessions,
  });

  final List<SessionSummary> sessions;
  final String? activeSession;
  final ValueChanged<SessionSummary> onSelect;
  final ValueChanged<String> onCloseSession;

  /// El feed de sesiones todavía no ha llegado.
  final bool loading;

  /// Lista viva (`null` = cargando). Ver [showQuickSwitcher].
  final ValueListenable<List<SessionSummary>?>? liveSessions;

  /// Fuzzy subsequence + substring score (higher is better, -1 = no match).
  static int fuzzyScore(String query, String haystack) =>
      _fuzzyScoreLower(foldSessionSearch(query), foldSessionSearch(haystack));

  @override
  State<QuickSwitcherDialog> createState() => _QuickSwitcherDialogState();
}

/// Igual que [QuickSwitcherDialog.fuzzyScore] con [h] ya en minúsculas.
int _fuzzyScoreLower(String query, String h) {
  if (query.isEmpty) return 1;
  final int sub = h.indexOf(query);
  if (sub >= 0) return 100 - sub.clamp(0, 80);
  int qi = 0;
  int bonus = 0;
  for (int hi = 0; hi < h.length && qi < query.length; hi++) {
    if (h.codeUnitAt(hi) == query.codeUnitAt(qi)) {
      qi++;
      bonus += (hi == 0) ? 4 : 2;
    }
  }
  return qi == query.length ? bonus : -1;
}

/// Alto fijo de fila: scroll por teclado exacto y lista sin medir cada fila.
const double _kRowExtent = 56;
const double _kListPad = 8;

class _QuickSwitcherDialogState extends State<QuickSwitcherDialog> {
  final TextEditingController _ctrl = TextEditingController();
  final FocusNode _focus = FocusNode(debugLabel: 'quick-switcher-input');
  final ScrollController _scroll = ScrollController();
  String _query = '';
  int _selected = 0;
  bool _closing = false;

  // Búsqueda full-text sobre la conversación real (POST /chat/search).
  Timer? _searchDebounce;
  int _searchGen = 0;
  bool _searching = false;
  Map<String, ChatSearchHit> _remoteHits = const <String, ChatSearchHit>{};
  int _remoteHitsRev = 0;

  // Filtro memoizado: ni se ordena ni se pasa a minúsculas en cada build
  // (mover la selección con ↑/↓ reconstruye, pero no vuelve a filtrar).
  List<SessionSummary>? _memoSource;
  List<String> _memoHaystacks = const <String>[];
  String? _memoQuery;
  int _memoHitsRev = -1;
  List<SessionSummary> _memoOut = const <SessionSummary>[];

  @override
  void initState() {
    super.initState();
    widget.liveSessions?.addListener(_onLive);
  }

  @override
  void didUpdateWidget(QuickSwitcherDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.liveSessions, widget.liveSessions)) {
      oldWidget.liveSessions?.removeListener(_onLive);
      widget.liveSessions?.addListener(_onLive);
    }
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    widget.liveSessions?.removeListener(_onLive);
    _ctrl.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _scheduleRemoteSearch(String raw) {
    _searchDebounce?.cancel();
    final String q = raw.trim();
    if (q.length < 2) {
      _searchGen++;
      if (_searching || _remoteHits.isNotEmpty) {
        _searching = false;
        _remoteHits = const <String, ChatSearchHit>{};
        _remoteHitsRev++;
      }
      return;
    }
    if (sl.maybe<Connection>()?.api == null) return;
    final int gen = ++_searchGen;
    _searching = true;
    _searchDebounce = Timer(const Duration(milliseconds: 220), () => unawaited(_runRemoteSearch(q, gen)));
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
        _remoteHits = <String, ChatSearchHit>{for (final ChatSearchHit h in hits) h.session: h};
        _remoteHitsRev++;
      });
    } catch (_) {
      if (mounted && gen == _searchGen) setState(() => _searching = false);
    }
  }

  void _onLive() {
    if (mounted) setState(() {});
  }

  bool get _isLoading {
    final ValueListenable<List<SessionSummary>?>? live = widget.liveSessions;
    return live != null ? live.value == null : widget.loading;
  }

  List<SessionSummary> get _source => widget.liveSessions?.value ?? widget.sessions;

  void _ensureVisible(int index) {
    if (!_scroll.hasClients) return;
    final ScrollPosition pos = _scroll.position;
    final double targetTop = _kListPad + index * _kRowExtent;
    final double targetBottom = targetTop + _kRowExtent;
    final double viewTop = pos.pixels;
    final double viewBottom = viewTop + pos.viewportDimension;
    if (targetTop < viewTop) {
      _scroll.jumpTo((targetTop - _kListPad).clamp(0.0, pos.maxScrollExtent));
    } else if (targetBottom > viewBottom) {
      _scroll.jumpTo((targetBottom + _kListPad - pos.viewportDimension).clamp(0.0, pos.maxScrollExtent));
    }
  }

  List<SessionSummary> _filtered() {
    final List<SessionSummary> source = _source;
    if (!identical(source, _memoSource)) {
      _memoSource = source;
      _memoHaystacks = <String>[
        for (final SessionSummary s in source)
          foldSessionSearch('${s.label} ${s.session} ${s.agent} ${s.model} ${s.reply} ${s.prompt} ${s.ask?.question ?? ''}'),
      ];
      _memoQuery = null;
    }
    if (_memoQuery != _query || _memoHitsRev != _remoteHitsRev) {
      _memoQuery = _query;
      _memoHitsRev = _remoteHitsRev;
      if (_query.isEmpty) {
        _memoOut = source;
      } else {
        final String foldedQ = foldSessionSearch(_query);
        final List<(int, SessionSummary)> scored = <(int, SessionSummary)>[];
        for (int i = 0; i < source.length; i++) {
          final SessionSummary s = source[i];
          int sc = _fuzzyScoreLower(foldedQ, _memoHaystacks[i]);
          final ChatSearchHit? hit = _remoteHits[s.session];
          if (hit != null) {
            // Boost full-text transcript matches so they surface alongside title matches.
            final int hitScore = 50 + hit.count.clamp(1, 30);
            if (hitScore > sc) sc = hitScore;
          }
          if (sc > 0) scored.add((sc, s));
        }
        scored.sort(((int, SessionSummary) a, (int, SessionSummary) b) => b.$1.compareTo(a.$1));
        _memoOut = <SessionSummary>[for (final (int, SessionSummary) x in scored) x.$2];
      }
    }
    return _memoOut;
  }

  void _closeTab(SessionSummary target) {
    if (_closing || target.session == 'local') return;
    _closing = true;
    widget.onCloseSession(target.session);
    Navigator.of(context).maybePop();
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final List<SessionSummary> items = _isLoading ? const <SessionSummary>[] : _filtered();
    final bool ctrl = HardwareKeyboard.instance.isControlPressed;
    if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
      if (items.isNotEmpty) {
        final int next = (_selected.clamp(0, items.length - 1) + 1) % items.length;
        setState(() => _selected = next);
        _ensureVisible(next);
      }
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
      if (items.isNotEmpty) {
        final int next = (_selected.clamp(0, items.length - 1) - 1 + items.length) % items.length;
        setState(() => _selected = next);
        _ensureVisible(next);
      }
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter || event.logicalKey == LogicalKeyboardKey.numpadEnter) {
      if (items.isNotEmpty) widget.onSelect(items[_selected.clamp(0, items.length - 1)]);
      return KeyEventResult.handled;
    }
    if (ctrl && event.logicalKey == LogicalKeyboardKey.keyW) {
      if (items.isNotEmpty) _closeTab(items[_selected.clamp(0, items.length - 1)]);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final bool loading = _isLoading;
    final List<SessionSummary> items = loading ? const <SessionSummary>[] : _filtered();
    final int idx = items.isEmpty ? 0 : _selected.clamp(0, items.length - 1);

    final Widget body;
    if (loading) {
      // Sin feed todavía: carga, no «Sin coincidencias».
      body = const AsyncLoadingView(
        key: ValueKey<String>('quick-switcher-loading'),
        label: 'Cargando sesiones…',
        padding: EdgeInsets.fromLTRB(16, 12, 16, 12),
        skeleton: SkeletonList(rows: 5, rowHeight: 40, spacing: 16),
      );
    } else if (items.isEmpty) {
      body = Padding(
        padding: const EdgeInsets.all(16),
        child: AsyncEmptyView(
          key: const ValueKey<String>('quick-switcher-empty'),
          message: _query.isEmpty
              ? 'No hay sesiones abiertas todavía.'
              : 'Sin coincidencias para «${_ctrl.text.trim()}».',
        ),
      );
    } else {
      body = ListView.builder(
        controller: _scroll,
        padding: const EdgeInsets.all(_kListPad),
        itemExtent: _kRowExtent,
        itemCount: items.length,
        itemBuilder: (BuildContext _, int i) => _buildRow(pal, items[i], selected: i == idx),
      );
    }

    return Focus(
      onKeyEvent: _onKey,
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(14),
          boxShadow: pal.isContrast
              ? null
              : <BoxShadow>[
                  BoxShadow(
                    color: Colors.black.withValues(alpha: pal.isLight ? 0.18 : 0.5),
                    blurRadius: pal.isLight ? 24 : 32,
                  ),
                ],
        ),
        // Material (no Container opaco): el hover de las filas se ve.
        child: Material(
          key: const ValueKey<String>('desktop-quick-switcher'),
          color: pal.panel,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: pal.line2),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
                child: TextField(
                  key: const ValueKey<String>('quick-switcher-input'),
                  controller: _ctrl,
                  focusNode: _focus,
                  autofocus: true,
                  onChanged: (String v) {
                    final String q = v.trim().toLowerCase();
                    if (q == _query) return;
                    setState(() {
                      _query = q;
                      _selected = 0;
                      _scheduleRemoteSearch(v);
                    });
                    if (_scroll.hasClients) _scroll.jumpTo(0);
                  },
                  onSubmitted: (_) {
                    if (items.isNotEmpty) widget.onSelect(items[idx]);
                  },
                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, color: pal.text),
                  decoration: InputDecoration(
                    hintText: 'Buscar sesión o texto… (↑/↓ Enter abrir · Ctrl+W cerrar)',
                    prefixIcon: _searching
                        ? Padding(
                            padding: const EdgeInsets.all(10),
                            child: SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 1.6, color: pal.brand),
                            ),
                          )
                        : Icon(Icons.search_rounded, size: 16, color: pal.brand),
                    isDense: true,
                  ),
                ),
              ),
              Divider(height: 1, color: pal.line),
              Expanded(child: body),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildRow(DesktopPalette pal, SessionSummary s, {required bool selected}) {
    final bool isCur = s.session == widget.activeSession;
    final FeedMark mark = feedMark(s);
    final ChatSearchHit? hit = _query.length >= 2 ? _remoteHits[s.session] : null;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Material(
        key: ValueKey<String>('qs-item-${s.session}'),
        color: selected ? pal.brand.withValues(alpha: 0.16) : Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: BorderSide(color: selected ? pal.brand.withValues(alpha: 0.6) : Colors.transparent),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => widget.onSelect(s),
          // El foco se queda en el campo de búsqueda: ↑/↓ y Enter mandan.
          canRequestFocus: false,
          hoverColor: pal.text.withValues(alpha: 0.06),
          child: Padding(
            padding: const EdgeInsets.only(left: 12, right: 4),
            child: Row(
              children: <Widget>[
                ProjectAvatar(
                  session: s.session,
                  label: s.label,
                  size: 24,
                  active: selected || isCur,
                  working: mark == FeedMark.working,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Expanded(
                            child: Text(
                              s.label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: Orbita.sans,
                                fontSize: 13,
                                fontWeight: selected || isCur ? FontWeight.w700 : FontWeight.w500,
                                color: pal.text,
                              ),
                            ),
                          ),
                          if (hit != null && hit.count > 1) ...<Widget>[
                            const SizedBox(width: 6),
                            Text(
                              '×${hit.count}',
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
                      if (hit != null && hit.snippet.isNotEmpty)
                        Text.rich(
                          buildHighlightedSnippet(
                            snippet: hit.snippet,
                            query: _ctrl.text.trim(),
                            baseStyle: TextStyle(fontFamily: Orbita.sans, fontSize: 11, color: pal.dim),
                            highlightStyle: TextStyle(
                              fontFamily: Orbita.sans,
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: pal.isLight ? pal.text : pal.brand,
                            ),
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        )
                      else
                        Text(
                          '${feedVerb(s)}${s.agentModel.isNotEmpty ? ' · ${s.agentModel}' : ''}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint),
                        ),
                    ],
                  ),
                ),
                if (s.session != 'local')
                  IconButton(
                    tooltip: 'Cerrar pestaña (Ctrl+W)',
                    visualDensity: VisualDensity.compact,
                    constraints: const BoxConstraints.tightFor(width: 32, height: 32),
                    padding: EdgeInsets.zero,
                    onPressed: () => _closeTab(s),
                    icon: Icon(Icons.close_rounded, size: 14, color: pal.dim),
                  )
                else
                  const SizedBox(width: 8),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
