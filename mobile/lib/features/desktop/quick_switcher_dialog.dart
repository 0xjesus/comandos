import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/models/session_feed.dart';
import '../../ui/palettes.dart';
import '../../ui/theme.dart';
import '../sessions/sections.dart';
import 'project_avatar.dart';

/// Quick Switcher (`Ctrl+K`): fuzzy search across sessions + `Ctrl+W` to close tab.
Future<void> showQuickSwitcher(
  BuildContext context, {
  required List<SessionSummary> sessions,
  required String? activeSession,
  required ValueChanged<SessionSummary> onSelect,
  required ValueChanged<String> onCloseSession,
}) {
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
          onSelect: (SessionSummary s) {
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
  });

  final List<SessionSummary> sessions;
  final String? activeSession;
  final ValueChanged<SessionSummary> onSelect;
  final ValueChanged<String> onCloseSession;

  @override
  State<QuickSwitcherDialog> createState() => _QuickSwitcherDialogState();
}

class _QuickSwitcherDialogState extends State<QuickSwitcherDialog> {
  final TextEditingController _ctrl = TextEditingController();
  final FocusNode _focus = FocusNode();
  final ScrollController _scroll = ScrollController();
  String _query = '';
  int _selected = 0;

  @override
  void dispose() {
    _ctrl.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _ensureVisible(int index) {
    if (!_scroll.hasClients) return;
    const double rowH = 54.0;
    final double targetTop = index * rowH;
    final double targetBottom = targetTop + rowH;
    final double viewTop = _scroll.offset;
    final double viewBottom = viewTop + _scroll.position.viewportDimension;
    if (targetTop < viewTop) {
      _scroll.jumpTo(targetTop.clamp(0.0, _scroll.position.maxScrollExtent));
    } else if (targetBottom > viewBottom) {
      _scroll.jumpTo((targetBottom - _scroll.position.viewportDimension).clamp(0.0, _scroll.position.maxScrollExtent));
    }
  }

  /// Fuzzy subsequence + substring score (higher is better, -1 = no match).
  static int fuzzyScore(String query, String haystack) {
    if (query.isEmpty) return 1;
    final String h = haystack.toLowerCase();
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

  List<SessionSummary> _filtered() {
    if (_query.isEmpty) return widget.sessions;
    final List<(int, SessionSummary)> scored = <(int, SessionSummary)>[];
    for (final SessionSummary s in widget.sessions) {
      final int sc = fuzzyScore(_query, '${s.label} ${s.session} ${s.agent} ${s.model} ${s.reply}');
      if (sc > 0) scored.add((sc, s));
    }
    scored.sort(((int, SessionSummary) a, (int, SessionSummary) b) => b.$1.compareTo(a.$1));
    return <SessionSummary>[for (final (int, SessionSummary) x in scored) x.$2];
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent event, List<SessionSummary> items) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final bool ctrl = HardwareKeyboard.instance.isControlPressed;
    if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
      if (items.isNotEmpty) {
        final int next = (_selected + 1) % items.length;
        setState(() => _selected = next);
        _ensureVisible(next);
      }
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
      if (items.isNotEmpty) {
        final int next = (_selected - 1 + items.length) % items.length;
        setState(() => _selected = next);
        _ensureVisible(next);
      }
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter) {
      if (items.isNotEmpty) widget.onSelect(items[_selected.clamp(0, items.length - 1)]);
      return KeyEventResult.handled;
    }
    if (ctrl && event.logicalKey == LogicalKeyboardKey.keyW) {
      if (items.isNotEmpty) {
        final SessionSummary target = items[_selected.clamp(0, items.length - 1)];
        if (target.session != 'local') {
          widget.onCloseSession(target.session);
          Navigator.of(context).pop();
        }
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final List<SessionSummary> items = _filtered();
    final int idx = items.isEmpty ? 0 : _selected.clamp(0, items.length - 1);

    return Focus(
      onKeyEvent: (FocusNode node, KeyEvent e) => _onKey(node, e, items),
      child: Container(
        key: const ValueKey<String>('desktop-quick-switcher'),
        decoration: BoxDecoration(
          color: pal.panel,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: pal.line2),
          boxShadow: pal.isContrast
              ? null
              : <BoxShadow>[
                  BoxShadow(
                    color: Colors.black.withValues(alpha: pal.isLight ? 0.18 : 0.5),
                    blurRadius: pal.isLight ? 24 : 32,
                  ),
                ],
        ),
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
                onChanged: (String v) => setState(() {
                  _query = v.trim().toLowerCase();
                  _selected = 0;
                }),
                onSubmitted: (_) {
                  if (items.isNotEmpty) widget.onSelect(items[idx]);
                },
                style: TextStyle(fontFamily: Orbita.sans, fontSize: 13.5, color: pal.text),
                decoration: InputDecoration(
                  hintText: 'Ir a sesión… (↑/↓ Enter abrir · Ctrl+W cerrar)',
                  prefixIcon: Icon(Icons.search_rounded, size: 17, color: pal.brand),
                  isDense: true,
                ),
              ),
            ),
            Divider(height: 1, color: pal.line),
            Expanded(
              child: items.isEmpty
                  ? Center(
                      child: Text(
                        'Sin coincidencias.',
                        style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, color: pal.faint),
                      ),
                    )
                  : ListView.builder(
                      controller: _scroll,
                      padding: const EdgeInsets.all(8),
                      itemCount: items.length,
                      itemBuilder: (BuildContext _, int i) {
                        final SessionSummary s = items[i];
                        final bool sel = i == idx;
                        final bool isCur = s.session == widget.activeSession;
                        final FeedMark mark = feedMark(s);
                        return InkWell(
                          key: ValueKey<String>('qs-item-${s.session}'),
                          onTap: () => widget.onSelect(s),
                          borderRadius: BorderRadius.circular(8),
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                            decoration: BoxDecoration(
                              color: sel ? pal.brand.withValues(alpha: 0.16) : Colors.transparent,
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(color: sel ? pal.brand.withValues(alpha: 0.6) : Colors.transparent),
                            ),
                            child: Row(
                              children: <Widget>[
                                ProjectAvatar(
                                  session: s.session,
                                  label: s.label,
                                  size: 24,
                                  active: sel || isCur,
                                  working: mark == FeedMark.working,
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: <Widget>[
                                      Text(
                                        s.label,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontFamily: Orbita.sans,
                                          fontSize: 13,
                                          fontWeight: sel || isCur ? FontWeight.w700 : FontWeight.w500,
                                          color: pal.text,
                                        ),
                                      ),
                                      Text(
                                        '${feedVerb(s)}${s.agentModel.isNotEmpty ? ' · ${s.agentModel}' : ''}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.faint),
                                      ),
                                    ],
                                  ),
                                ),
                                if (s.session != 'local')
                                  Tooltip(
                                    message: 'Cerrar pestaña (Ctrl+W)',
                                    child: IconButton(
                                      onPressed: () {
                                        widget.onCloseSession(s.session);
                                        Navigator.of(context).pop();
                                      },
                                      icon: Icon(Icons.close_rounded, size: 14, color: pal.dim),
                                      splashRadius: 14,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
