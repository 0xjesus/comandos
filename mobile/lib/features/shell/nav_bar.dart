import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../core/models/session_feed.dart';
import '../../ui/theme.dart';
import '../../ui/web_kit.dart';
import '../chat/pane_rows.dart';
import '../projects/project_badge.dart';
import '../projects/project_icons.dart';
import '../sessions/feed_row.dart';
import '../sessions/sections.dart';
import '../usage/usage_logos.dart';
import 'tabs_controller.dart';
import 'top_bar.dart' show WebClock;

/// `#app-navigation` at phone width (max-width:747px): one row of 42 px keys —
/// panel, «+» … chat/terminal, «Ver todas las sesiones» — with the tab chips
/// (`#tabbar`) on their own scrolling row underneath. The gap between «+» and
/// the right-hand keys holds the clock, Resúmenes and Ajustes (Remoto is a tab
/// of Ajustes), so the panel needs no toolbar row of its own.
class NavKeys extends StatelessWidget {
  const NavKeys({
    super.key,
    required this.panelOpen,
    required this.chatMode,
    required this.onPanel,
    required this.onNew,
    required this.onChat,
    required this.onOpen,
    this.onCatchUp,
    this.catchUpOn = false,
    this.onNews,
    this.onSettings,
  });

  final bool panelOpen;
  final bool chatMode;
  final VoidCallback onPanel;
  final VoidCallback onNew;
  final VoidCallback onChat;
  final VoidCallback onOpen;

  /// «Ponerse al día» (the phone's own key): hidden when null; lit while on.
  final VoidCallback? onCatchUp;
  final bool catchUpOn;

  /// Resúmenes and Ajustes between «+» and the right-hand keys: each hidden when null.
  final VoidCallback? onNews;
  final VoidCallback? onSettings;

  static Widget _key({
    required WebIconData icon,
    required double iconSize,
    required String tooltip,
    required VoidCallback onTap,
    bool brand = false,
    bool on = false,
    Key? key,
  }) =>
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 1),
        child: WebButton(
          key: key,
          size: 42,
          radius: 12,
          lip: 2,
          face: Orbita.panel,
          ink: brand ? Colors.white : Orbita.text,
          brand: brand,
          on: on,
          tooltip: tooltip,
          onTap: onTap,
          child: WebIcon(icon, size: iconSize),
        ),
      );

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 2, 8, 2),
      child: Row(
        children: <Widget>[
          _key(
            key: const ValueKey<String>('tab-panel'),
            icon: WebIcons.panel,
            iconSize: 20,
            tooltip: 'Panel de sesiones',
            onTap: onPanel,
          ),
          const SizedBox(width: 6),
          _key(
            key: const ValueKey<String>('tab-new'),
            icon: WebIcons.plusBold,
            iconSize: 17,
            tooltip: 'Nueva sesión',
            onTap: onNew,
          ),
          Expanded(
            child: NavTools(onNews: onNews, onSettings: onSettings),
          ),
          if (onCatchUp != null) ...<Widget>[
            _key(
              key: const ValueKey<String>('tab-catchup'),
              icon: WebIcons.deck,
              iconSize: 19,
              tooltip: catchUpOn ? 'Salir de Ponerse al día' : 'Ponerse al día',
              brand: catchUpOn,
              on: catchUpOn,
              onTap: onCatchUp!,
            ),
            const SizedBox(width: 6),
          ],
          _key(
            key: const ValueKey<String>('tab-chat'),
            icon: chatMode ? WebIcons.prompt : WebIcons.bubble,
            iconSize: 18,
            tooltip: chatMode ? 'Ver terminal' : 'Ver como chat',
            brand: chatMode,
            on: chatMode,
            onTap: onChat,
          ),
          const SizedBox(width: 6),
          _key(
            key: const ValueKey<String>('tab-open'),
            icon: WebIcons.tabOpen,
            iconSize: 20,
            tooltip: 'Ver todas las sesiones',
            onTap: onOpen,
          ),
        ],
      ),
    );
  }
}

/// The clock, Resúmenes and Ajustes in the gap of the top row: the two keys
/// are the same 42 px keys as the rest of the row, the clock bare text before
/// them. When the gap is too narrow the clock goes first (the phone's status bar
/// has the time), then Resúmenes; Ajustes always stays.
class NavTools extends StatelessWidget {
  const NavTools({super.key, this.onNews, this.onSettings});

  final VoidCallback? onNews;
  final VoidCallback? onSettings;

  /// A key of the row and the space between two of them.
  static const double keySize = 42;
  static const double gap = 6;

  /// Least room on each side of the group (the row's own gap is 6).
  static const double margin = 4;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (BuildContext context, BoxConstraints box) {
      final double room = box.maxWidth - 2 * margin;
      final double clockWidth = WebClock.width(context);
      bool clock = onSettings != null;
      VoidCallback? news = onNews;
      double need() {
        final int keys = <VoidCallback?>[news, onSettings].where((VoidCallback? f) => f != null).length;
        return keys * keySize + (keys > 1 ? gap : 0) + (clock ? clockWidth + 2 : 0);
      }

      if (need() > room) clock = false;
      if (need() > room) news = null;
      return Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: <Widget>[
          if (clock) ...<Widget>[
            SizedBox(width: clockWidth, child: const Center(child: WebClock())),
            const SizedBox(width: 2),
          ],
          if (news != null)
            NavKeys._key(
              key: const ValueKey<String>('btn-news'),
              icon: WebIcons.sparkles,
              iconSize: 18,
              tooltip: 'Resúmenes',
              onTap: news,
            ),
          if (news != null && onSettings != null) const SizedBox(width: gap),
          if (onSettings != null)
            NavKeys._key(
              key: const ValueKey<String>('btn-settings'),
              icon: WebIcons.settings,
              iconSize: 19,
              tooltip: 'Ajustes',
              onTap: onSettings!,
            ),
        ],
      );
    });
  }
}

/// `#tabbar` on a phone: a strip of 44 px pill chips that slides sideways, with a
/// 1 px `--line` rule on top. The open session's chip has the `--brand` border and
/// its «×»; the feed paints the K5 marks (ask = solid violet chip, unread = dot,
/// working = ring). The active chip is centred whenever it changes.
class TabChips extends StatefulWidget {
  const TabChips({
    super.key,
    required this.tabs,
    required this.feed,
    required this.active,
    this.activeDetail,
    this.activeAccount,
    this.activeAgent,
    this.activePane,
    required this.onTap,
    required this.onClose,
    required this.onLongPress,
  });

  final List<TabEntry> tabs;
  final SessionFeed? feed;
  final String? active;

  /// Under the active chip's name: the split and model the phone talks to.
  final String? activeDetail;

  /// The account that split runs on («signara»), after the detail with a person
  /// mark; null or empty: none shown.
  final String? activeAccount;

  /// The tool of that split (its discreet mark on the active chip); the other
  /// chips take the pane the phone last picked, else the feed's.
  final String? activeAgent;

  /// The split the phone talks to on the active chip when none was picked (its
  /// «cuánto lleva» follows it, like [activeAgent]).
  final String? activePane;
  final ValueChanged<String> onTap;
  final ValueChanged<TabEntry> onClose;
  final ValueChanged<String> onLongPress;

  @override
  State<TabChips> createState() => _TabChipsState();
}

class _TabChipsState extends State<TabChips> {
  final Map<String, GlobalKey> _keys = <String, GlobalKey>{};
  final ScrollController _scroll = ScrollController();
  String? _centered;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _reveal());
  }

  @override
  void didUpdateWidget(TabChips old) {
    super.didUpdateWidget(old);
    // A new active tab, tabs that arrived late or a detail that widened the
    // chip: centre it again.
    if (widget.active != _centered ||
        widget.tabs.length != old.tabs.length ||
        widget.activeDetail != old.activeDetail ||
        widget.activeAccount != old.activeAccount) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _reveal());
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  /// Centre the active chip (`reveal` in app_coordinator_tabs.rs).
  void _reveal() {
    if (!mounted) return;
    final String? a = widget.active;
    final BuildContext? ctx = a == null ? null : _keys[a]?.currentContext;
    if (ctx == null) {
      _centered = null;
      return;
    }
    _centered = a;
    Scrollable.ensureVisible(ctx, alignment: .5, duration: const Duration(milliseconds: 180), curve: Curves.easeOut);
  }

  SessionSummary? _entry(String session) {
    for (final SessionSummary s in widget.feed?.sessions ?? const <SessionSummary>[]) {
      if (s.session == session) return s;
    }
    return null;
  }

  Widget _chip(TabEntry t) {
    final SessionSummary? e = _entry(t.session);
    final bool on = t.session == widget.active;
    final String agent = on && widget.activeAgent != null
        ? widget.activeAgent!
        : e == null
            ? ''
            : splitAgent(e, savedPanes[t.session]);
    final String? pane = savedPanes[t.session] ?? (on ? widget.activePane : null);
    final String? account = on && widget.activeAccount != null
        ? widget.activeAccount
        : (e == null
            ? null
            : (() {
                final String acc = splitAccount(e, pane);
                return acc.isEmpty ? null : acc;
              })());
    return TabChip(
      key: _keys.putIfAbsent(t.session, GlobalKey.new),
      tab: t,
      mark: e == null ? FeedMark.none : feedMark(e),
      on: on,
      detail: on ? widget.activeDetail : null,
      account: account,
      agent: agent,
      workFor: e == null ? null : splitWorkFor(e, pane, widget.feed!.now),
      onTap: () => widget.onTap(t.session),
      onClose: () => widget.onClose(t),
      onLongPress: () => widget.onLongPress(t.session),
    );
  }

  @override
  Widget build(BuildContext context) {
    final Set<String> live = <String>{for (final TabEntry t in widget.tabs) t.session};
    _keys.removeWhere((String k, GlobalKey _) => !live.contains(k));
    return Container(
      decoration: const BoxDecoration(border: Border(top: BorderSide(color: Orbita.line))),
      height: 50,
      // Every chip is built (a lazy list never built the active one when it
      // was far off-screen, so it was never centred).
      child: SingleChildScrollView(
        key: const PageStorageKey<String>('tabbar'),
        controller: _scroll,
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(8, 3, 8, 3),
        child: Row(
          children: <Widget>[
            for (int i = 0; i < widget.tabs.length; i++) ...<Widget>[
              if (i > 0) const SizedBox(width: 8),
              _chip(widget.tabs[i]),
            ],
          ],
        ),
      ),
    );
  }
}

/// One `.apptab` chip: the project's icon (20 px) leads the name; the tool's
/// logo is only a discreet 10 px mark before the model text (after the name on
/// a chip without one). With Ajustes › teñido, the project's color tints the
/// face (13 %) and draws a thin inset ring (30 %). The icon is calm (greyscale,
/// 60 %) and the chip untinted unless it is the open tab or its session is at
/// work ([projectLit]).
class TabChip extends StatelessWidget {
  const TabChip({
    super.key,
    required this.tab,
    required this.mark,
    required this.on,
    this.detail,
    this.account,
    this.agent = '',
    this.workFor,
    required this.onTap,
    required this.onClose,
    required this.onLongPress,
  });

  final TabEntry tab;
  final FeedMark mark;
  final bool on;

  /// Second line («2 · Claude · opus-5.5»), on the active chip only.
  final String? detail;

  /// The account of that split («signara»), after [detail] with a person mark.
  /// Shown only with a [detail]; null or empty: nothing.
  final String? account;

  /// The tool of the session (`claude`, `codex`…): its discreet mark. Empty: a
  /// plain terminal, no mark.
  final String agent;

  /// While it works: how long it has been at it («12 min», [feedWorkFor]),
  /// after the ring. Null: the ring alone.
  final String? workFor;
  final VoidCallback onTap;
  final VoidCallback onClose;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) => ProjectIconsBuilder(builder: _build);

  Widget _build(BuildContext context, ProjectIcons? icons) {
    final ProjectLook? look = icons?.look(tab.session);
    // «En sombra»: full color (and tint) only for the open tab or a session at work;
    // «Halo que respira»: a working one also gets a breathing halo.
    final bool lit = projectLit(open: on, mark: mark);
    final Color? tint = lit ? icons?.tintOf(look) : null;
    final bool ask = mark == FeedMark.waiting;
    final Color ink = ask
        ? Orbita.onBrand
        : (on || mark == FeedMark.unread)
            ? Orbita.text
            : Orbita.dim;
    final Color plain = ask
        ? Orbita.brand
        : on
            ? webMix(Orbita.panel, .65, Orbita.line2)
            : Colors.transparent;
    final Color face = tint == null ? plain : Color.alphaBlend(tint.withValues(alpha: .13), plain);
    final Widget? markWidget = switch (mark) {
      FeedMark.waiting => const _MarkDot(color: Orbita.onBrand),
      FeedMark.unread => const _MarkDot(color: Orbita.brand),
      // Working: [WorkClock], below.
      FeedMark.working || FeedMark.none => null,
    };
    final Widget? logo = agentMark(agent, size: 10);
    final TextStyle detailStyle = TextStyle(
        fontFamily: Orbita.sans,
        fontSize: 11,
        height: 1.15,
        fontWeight: FontWeight.w500,
        color: ask ? Orbita.onBrand.withValues(alpha: .8) : Orbita.dim);
    final TextStyle nameStyle =
        TextStyle(fontFamily: Orbita.sans, fontSize: 14, fontWeight: FontWeight.w600, color: ink);
    final Widget row = Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        ProjectBadge(
          size: 20,
          look: look,
          image: icons?.image(look),
          label: tab.label,
          lit: lit,
          working: mark == FeedMark.working,
        ),
        const SizedBox(width: 8),
        // Flex: the name and model are the part that gives way (the model's
        // line ellipsizes; the name only when even it does not fit); the marks
        // after them never shrink.
        Flexible(
          child: ExcludeSemantics(
            child: detail == null
                ? Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Flexible(
                        child: Text(
                          tab.label,
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.ellipsis,
                          style: nameStyle,
                        ),
                      ),
                      if (tab.launchedByAi) ...<Widget>[
                        const SizedBox(width: 5),
                        Container(
                          key: ValueKey<String>('mobile-tab-ai-origin-${tab.session}'),
                          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                          decoration: BoxDecoration(
                            color: (ask ? Orbita.onBrand : Orbita.brand).withValues(alpha: ask ? 0.22 : 0.16),
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color: (ask ? Orbita.onBrand : Orbita.brand).withValues(alpha: 0.65),
                            ),
                          ),
                          child: Text(
                            'IA',
                            style: TextStyle(
                              fontFamily: Orbita.mono,
                              fontSize: 9,
                              fontWeight: FontWeight.w700,
                              height: 1.1,
                              color: ask ? Orbita.onBrand : Orbita.brand,
                            ),
                          ),
                        ),
                      ],
                      if (account case final String a when a.isNotEmpty) ...<Widget>[
                        const SizedBox(width: 5),
                        Builder(builder: (BuildContext _) {
                          final bool isNamed = a.toLowerCase() != 'main';
                          final Color fg = ask
                              ? Orbita.onBrand
                              : isNamed
                                  ? Orbita.text
                                  : Orbita.dim;
                          final Color bg = ask
                              ? Orbita.onBrand.withValues(alpha: 0.18)
                              : isNamed
                                  ? Orbita.brand.withValues(alpha: 0.20)
                                  : Orbita.panel2;
                          final Color bd = ask
                              ? Orbita.onBrand.withValues(alpha: 0.45)
                              : isNamed
                                  ? Orbita.brand.withValues(alpha: 0.50)
                                  : Orbita.line2;
                          return Container(
                            key: ValueKey<String>('mobile-tab-account-${tab.session}'),
                            padding: const EdgeInsets.symmetric(horizontal: 4.5, vertical: 1),
                            decoration: BoxDecoration(
                              color: bg,
                              borderRadius: BorderRadius.circular(4),
                              border: Border.all(color: bd, width: 0.75),
                            ),
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 58),
                              child: Text(
                                a,
                                maxLines: 1,
                                softWrap: false,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontFamily: Orbita.mono,
                                  fontSize: 9.5,
                                  fontWeight: isNamed ? FontWeight.w700 : FontWeight.w500,
                                  height: 1.1,
                                  color: fg,
                                ),
                              ),
                            ),
                          );
                        }),
                      ],
                      if (logo != null) ...<Widget>[
                        const SizedBox(width: 6),
                        logo,
                      ],
                    ],
                  )
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        tab.label,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontFamily: Orbita.sans,
                            fontSize: 13,
                            height: 1.15,
                            fontWeight: FontWeight.w700,
                            color: ink),
                      ),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          if (logo != null) ...<Widget>[
                            logo,
                            const SizedBox(width: 4),
                          ],
                          Flexible(
                            child: Text(
                              detail!,
                              maxLines: 1,
                              softWrap: false,
                              overflow: TextOverflow.ellipsis,
                              style: detailStyle,
                            ),
                          ),
                          // The account never gives way before the detail does.
                          if (account case final String a when a.isNotEmpty) ...<Widget>[
                            const SizedBox(width: 4),
                            WebIcon(WebIcons.user, size: 10, color: detailStyle.color),
                            const SizedBox(width: 4),
                            Text(
                              a,
                              key: const ValueKey<String>('tab-account'),
                              maxLines: 1,
                              softWrap: false,
                              style: detailStyle,
                            ),
                          ],
                        ],
                      ),
                    ],
                  ),
          ),
        ),
        if (mark == FeedMark.working) ...<Widget>[
          // «F · Anillo del color + cuánto lleva»: ring + time, one group.
          const SizedBox(width: 6),
          WorkClock(key: const ValueKey<String>('work-clock'), color: projectColor(look), ringSize: 9, time: workFor),
        ] else if (markWidget != null) ...<Widget>[
          const SizedBox(width: 6),
          SizedBox.square(dimension: 9, child: Center(child: markWidget)),
        ],
        if (on && tab.closable) ...<Widget>[
          const SizedBox(width: 4),
          Semantics(
            button: true,
            label: 'Cerrar pestaña',
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onClose,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
                child: Text(
                  '×',
                  style: TextStyle(
                    fontSize: 16,
                    height: 1,
                    color: ask ? Orbita.onBrand.withValues(alpha: .62) : Orbita.faint,
                  ),
                ),
              ),
            ),
          ),
        ],
      ],
    );
    final EdgeInsets padding = EdgeInsets.only(left: 11, right: on && tab.closable ? 9 : 17);
    return Semantics(
      button: true,
      selected: on,
      label: tab.label,
      child: RawGestureDetector(
        behavior: HitTestBehavior.opaque,
        gestures: <Type, GestureRecognizerFactory>{
          TapGestureRecognizer: GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
            TapGestureRecognizer.new,
            (TapGestureRecognizer r) => r.onTap = onTap,
          ),
          // The web's LONG_PRESS_MS.
          LongPressGestureRecognizer: GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
            () => LongPressGestureRecognizer(duration: const Duration(milliseconds: 450)),
            (LongPressGestureRecognizer r) => r.onLongPress = onLongPress,
          ),
        },
        child: Container(
          height: 44,
          // Never wider than the strip (inside its 10 px sides), so the flex
          // above has a bound to give way against.
          constraints: BoxConstraints(maxWidth: math.max(0, MediaQuery.sizeOf(context).width - 20)),
          decoration: BoxDecoration(
            color: face,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: on ? Orbita.brand : Orbita.line),
          ),
          // Inside the 1 px border: the tint's inset ring.
          child: tint == null
              ? Padding(padding: padding, child: row)
              : DecoratedBox(
                  key: const ValueKey<String>('tab-tint'),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: tint.withValues(alpha: .30)),
                  ),
                  child: Padding(padding: padding, child: row),
                ),
        ),
      ),
    );
  }
}

class _MarkDot extends StatelessWidget {
  const _MarkDot({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) =>
      Container(width: 7, height: 7, decoration: BoxDecoration(color: color, shape: BoxShape.circle));
}
