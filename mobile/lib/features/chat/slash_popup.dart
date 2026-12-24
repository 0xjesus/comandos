import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/commands/slash_catalog.dart';
import '../../ui/palettes.dart';
import '../../ui/theme.dart';
import '../../ui/web_kit.dart';
import '../usage/usage_logos.dart';
import 'slash_controller.dart';

DesktopPalette? _pal(BuildContext context) => Theme.of(context).extension<DesktopPalette>();

/// «Claude Code», «Antigravity»… for the strip and the list's footer.
String slashAgentName(String agent) => switch (agent) {
      'claude' => 'Claude Code',
      'codex' => 'Codex',
      'agy' => 'Antigravity',
      'opencode' => 'OpenCode',
      'grok' => 'Grok',
      'omp' => 'Oh My Pi',
      'muse' => 'Muse Code',
      '' => 'este pane',
      _ => agent[0].toUpperCase() + agent.substring(1),
    };

/// The first word of [text] when it reads as a slash command («/compact» of
/// «/compact ahora»): one line, a slash, a name, then a space or the end. A
/// path («/home/x») is not one. Null otherwise.
String? slashWordOf(String text) {
  if (text.length < 2 || text.codeUnitAt(0) != 0x2F) return null;
  // No regex: this runs for each waiting message when the feed builds.
  int end = 1;
  for (; end < text.length; end++) {
    final int u = text.codeUnitAt(end);
    if (u == 0x20 || u == 0x09) break;
    final bool ok = (u >= 0x30 && u <= 0x39) ||
        (u >= 0x41 && u <= 0x5A) ||
        (u >= 0x61 && u <= 0x7A) ||
        (end > 1 && (u == 0x5F || u == 0x3A || u == 0x2E || u == 0x2D));
    if (!ok || end > 64) return null;
  }
  if (end < 2) return null;
  // A message of several lines that starts with a slash is text.
  if (text.indexOf('\n', end) >= 0) return null;
  return text.substring(0, end);
}

/// Wraps the composer's field: while the person writes a `/command` the list
/// of the agent's commands shows right over it (over [stripKey]'s strip when
/// there is one, so what the strip says is not covered), in the app's
/// overlay (never clipped by the dock), following the field as it moves.
///
/// Its own [ValueListenableBuilder] and [RepaintBoundary]: a key typed
/// repaints the list, not the composer nor the feed. A tap on a row does not
/// take the focus from the field ([TextFieldTapRegion]).
class SlashAnchor extends StatefulWidget {
  const SlashAnchor({
    super.key,
    required this.controller,
    required this.agent,
    required this.child,
    this.stripKey,
  });

  final SlashController controller;

  /// The pane's agent (`claude`, `agy`…): its mark leads each row.
  final String Function() agent;

  /// The [SlashStrip] drawn above the field, if any: the list opens over it.
  final GlobalKey? stripKey;
  final Widget child;

  @override
  State<SlashAnchor> createState() => _SlashAnchorState();
}

/// Where the command list goes: its width, its shift from the field's left,
/// how far it is lifted over the strip, and the whole rows that fit above.
class _Spot {
  const _Spot({required this.width, required this.dx, required this.lift, required this.rows});
  final double width;
  final double dx;
  final double lift;
  final int rows;

  bool get fits => width >= 200 && rows >= 1;
}

class _SlashAnchorState extends State<SlashAnchor> with WidgetsBindingObserver {
  final OverlayPortalController _portal = OverlayPortalController(debugLabel: 'slash-popup');
  final LayerLink _link = LayerLink();
  final ScrollController _scroll = ScrollController();

  static const double _rowHeight = 44;
  static const double _footHeight = 28;
  static const int _rowsShown = 8;
  static const double _gap = 6;

  int _keyMovesSeen = 0;
  List<SlashCommand>? _matchesSeen;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_sync);
    widget.controller.hasRoom = _fits;
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didUpdateWidget(SlashAnchor old) {
    super.didUpdateWidget(old);
    if (!identical(old.controller, widget.controller)) {
      old.controller.removeListener(_sync);
      if (old.controller.hasRoom == _fits) old.controller.hasRoom = null;
      widget.controller.addListener(_sync);
      widget.controller.hasRoom = _fits;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.controller.removeListener(_sync);
    if (widget.controller.hasRoom == _fits) widget.controller.hasRoom = null;
    _scroll.dispose();
    super.dispose();
  }

  /// The window changed size or the keyboard moved: the list is placed again
  /// now, and once more after the field has been laid out in its new place.
  @override
  void didChangeMetrics() {
    if (!mounted) return;
    final bool showing = _portal.isShowing;
    // Nothing written as a command: nothing to place.
    if (!showing && !widget.controller.value.reserved) return;
    if (showing) setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // A row fits now, or none does any more: the list opens or closes.
      if (_fitsNow() != _fitSeen) widget.controller.reflow();
      if (_portal.isShowing) setState(() {});
    });
  }

  bool _fitSeen = true;

  /// [SlashController.hasRoom]: whether a row fits over the field as it is.
  bool _fits() => _fitSeen = _fitsNow();

  bool _fitsNow() {
    if (!mounted) return true;
    final BuildContext at = Overlay.maybeOf(context)?.context ?? context;
    final MediaQueryData? media = at.getInheritedWidgetOfExactType<MediaQuery>()?.data;
    if (media == null) return true;
    final _Spot? spot = _measure(media.size, media.padding.top);
    // Not laid out yet: the list decides when it is placed.
    return spot == null || spot.fits;
  }

  /// Where the list goes for the field as last laid out; null before that.
  _Spot? _measure(Size window, double topInset) {
    final RenderObject? ro = context.findRenderObject();
    if (ro is! RenderBox || !ro.hasSize || !ro.attached) return null;
    final Offset origin = ro.localToGlobal(Offset.zero);
    double lift = 0;
    final RenderObject? strip = widget.stripKey?.currentContext?.findRenderObject();
    if (strip is RenderBox && strip.hasSize && strip.attached) {
      final double stripTop = strip.localToGlobal(Offset.zero).dy;
      if (stripTop < origin.dy) lift = origin.dy - stripTop;
    }
    final bool phone = window.width < 600 || ro.size.width < 320;
    final double room = math.max(0, window.width - 16);
    final double width = phone ? math.min(room, 720) : math.min(ro.size.width.clamp(320.0, 720.0), room);
    final double left = origin.dx.clamp(8.0, math.max(8.0, window.width - 8 - width));
    final double above = origin.dy - lift - _gap - topInset - 8;
    return _Spot(
      width: width,
      dx: left - origin.dx,
      lift: lift,
      rows: ((above - _footHeight) / _rowHeight).floor(),
    );
  }

  /// Shows or hides the list, and keeps the row the keys moved to on screen.
  void _sync() {
    if (!mounted) return;
    final SlashState s = widget.controller.value;
    if (s.open != _portal.isShowing) {
      // A listener may run while the tree builds (the text was set in a
      // build): the overlay changes after this frame.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final bool open = widget.controller.value.open;
        if (open == _portal.isShowing) return;
        open ? _portal.show() : _portal.hide();
      });
      WidgetsBinding.instance.scheduleFrame();
    }
    // Only the keys (or a new list) scroll it: a pointer resting on a row
    // that is half out must not drag the list under it.
    final int moves = widget.controller.keyMoves;
    final bool byKey = moves != _keyMovesSeen;
    final bool newList = !identical(s.matches, _matchesSeen);
    _keyMovesSeen = moves;
    _matchesSeen = s.matches;
    if (s.open && (byKey || newList) && _scroll.hasClients) {
      final double top = s.selected * _rowHeight;
      final ScrollPosition p = _scroll.position;
      if (top < p.pixels) {
        _scroll.jumpTo(top);
      } else if (top + _rowHeight > p.pixels + p.viewportDimension) {
        _scroll.jumpTo((top + _rowHeight - p.viewportDimension).clamp(0.0, p.maxScrollExtent));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return CompositedTransformTarget(
      link: _link,
      child: OverlayPortal(
        controller: _portal,
        overlayChildBuilder: _overlay,
        child: widget.child,
      ),
    );
  }

  Widget _overlay(BuildContext overlayContext) {
    // The window, so a resize or the keyboard places the list again.
    final Size window = MediaQuery.sizeOf(overlayContext);
    final double topInset = MediaQuery.paddingOf(overlayContext).top;
    return ValueListenableBuilder<SlashState>(
      valueListenable: widget.controller,
      builder: (BuildContext context, SlashState s, Widget? _) => _place(context, s, window, topInset),
    );
  }

  /// The list where it fits: over the strip and the field, as wide as the
  /// field (the window less 16 on a phone), as tall as whole rows fit above.
  Widget _place(BuildContext overlayContext, SlashState s, Size window, double topInset) {
    if (!s.open) return const SizedBox.shrink();
    final _Spot? spot = _measure(window, topInset);
    // Not even one row fits over the field: nothing is better than a sliver.
    if (spot == null || !spot.fits) return const SizedBox.shrink();
    final double width = spot.width;
    final int n = s.loading || s.matches.isEmpty ? 1 : s.matches.length;
    final int rows = math.min(n, math.min(_rowsShown, spot.rows));
    return CompositedTransformFollower(
      link: _link,
      showWhenUnlinked: false,
      targetAnchor: Alignment.topLeft,
      followerAnchor: Alignment.bottomLeft,
      offset: Offset(spot.dx, -(_gap + spot.lift)),
      child: Align(
        alignment: Alignment.bottomLeft,
        child: TextFieldTapRegion(
          child: RepaintBoundary(
            child: SizedBox(
              width: width,
              // Whole rows and the foot, exactly: never half a row showing.
              height: rows * _rowHeight + _footHeight,
              child: _list(overlayContext, s, width, rows),
            ),
          ),
        ),
      ),
    );
  }

  Widget _list(BuildContext context, SlashState s, double width, int rows) {
    final DesktopPalette? p = _pal(context);
    final Color panel = p?.panel2 ?? Orbita.panel2;
    final Color line = p?.line2 ?? Orbita.line2;
    final Color dim = p?.dim ?? Orbita.dim;
    final String agent = widget.agent();
    final int n = s.matches.length;
    final bool waiting = s.loading || n == 0;
    // A phone's width: the name and what it does; no keyboard to hint at.
    final bool narrow = width < 520;
    final TextStyle foot = TextStyle(fontFamily: Orbita.sans, fontSize: 11, color: dim);
    final Widget body;
    if (waiting) {
      body = Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Align(
          alignment: Alignment.centerLeft,
          child: Text(
            'Cargando comandos de ${slashAgentName(agent)}…',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, color: dim),
          ),
        ),
      );
    } else {
      body = ListView.builder(
        key: const ValueKey<String>('slash-list'),
        controller: _scroll,
        padding: EdgeInsets.zero,
        itemExtent: _rowHeight,
        itemCount: n,
        itemBuilder: (BuildContext _, int i) {
          final SlashCommand c = s.matches[i];
          return _Row(
            key: ValueKey<String>('slash-row-${c.name}'),
            command: c,
            agent: agent,
            narrow: narrow,
            width: width,
            on: i == s.selected,
            onHover: () => widget.controller.select(i),
            onTap: () => widget.controller.accept(c),
          );
        },
      );
    }
    final String count = waiting ? '' : (n == 1 ? '1 comando' : '$n comandos');
    return Material(
      key: const ValueKey<String>('slash-popup'),
      color: panel,
      elevation: 8,
      shadowColor: p?.isLight == true ? Colors.black26 : Colors.black54,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: BorderSide(color: line)),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          SizedBox(height: rows * _rowHeight, child: body),
          Container(
            height: _footHeight,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(border: Border(top: BorderSide(color: line))),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: narrow
                      ? const SizedBox.shrink()
                      : Text(
                          '↑↓ elegir · Tab completar · Enter completa o envía · Esc cerrar',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: foot,
                        ),
                ),
                if (count.isNotEmpty) Text(count, key: const ValueKey<String>('slash-count'), maxLines: 1, style: foot),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// One command of the list: the agent's mark, «/name», its argument hint, the
/// description on the same line, and where it comes from (skill, plugin…).
/// The row under the cursor: a tinted ground and a brand bar at its left (the
/// name keeps the text ink, readable on the tint).
class _Row extends StatelessWidget {
  const _Row({
    super.key,
    required this.command,
    required this.agent,
    required this.narrow,
    required this.width,
    required this.on,
    required this.onHover,
    required this.onTap,
  });

  final SlashCommand command;
  final String agent;

  /// Name and description only (a phone).
  final bool narrow;

  /// The list's width: each part gets a share, so no name or hint, however
  /// long, pushes the row past it.
  final double width;
  final bool on;
  final VoidCallback onHover;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? p = _pal(context);
    final Color brand = p?.brand ?? Orbita.brand;
    final Color panel = p?.panel2 ?? Orbita.panel2;
    final Color textCol = p?.text ?? Orbita.text;
    final Color dim = p?.dim ?? Orbita.dim;
    final Widget? mark = agentMark(agent, size: 13);
    final String kind = command.kindLabel;
    final String? hint = command.argHint;
    final double inner = math.max(0, width - 26);
    return Semantics(
      button: true,
      selected: on,
      label: '${command.name}. ${command.description}',
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onHover: (_) => onHover(),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: on ? webMix(brand, .14, panel) : panel,
              border: Border(left: BorderSide(color: on ? brand : panel, width: 2)),
            ),
            child: Padding(
              padding: const EdgeInsets.only(left: 10, right: 12),
              child: Row(
                children: <Widget>[
                  SizedBox(width: 13, child: mark),
                  const SizedBox(width: 9),
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: inner * (narrow ? .55 : .42)),
                    child: Text(
                      command.name,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontFamily: Orbita.mono, fontSize: 13, fontWeight: FontWeight.w600, color: textCol),
                    ),
                  ),
                  if (hint != null && !narrow) ...<Widget>[
                    const SizedBox(width: 6),
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: inner * .22),
                      child: Text(
                        hint,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontFamily: Orbita.mono, fontSize: 12, color: dim),
                      ),
                    ),
                  ],
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      command.description,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, color: dim),
                    ),
                  ),
                  if (kind.isNotEmpty && !narrow) ...<Widget>[
                    const SizedBox(width: 8),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 84),
                      child: Text(
                        kind,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, color: dim),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Over the composer's field while its text is a `/command`: the command as a
/// pill with the agent's mark, what it does and what it takes; or the note
/// that the word is no command of this agent. Its line is kept (empty) from
/// the slash on, so the conversation does not jump as the word is written;
/// with any other text it takes no room.
class SlashStrip extends StatelessWidget {
  const SlashStrip({super.key, required this.controller, required this.agent, this.padding = EdgeInsets.zero});

  final SlashController controller;
  final String Function() agent;
  final EdgeInsets padding;

  static const double height = 24;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<SlashState>(
      valueListenable: controller,
      builder: (BuildContext context, SlashState s, Widget? _) {
        if (!s.reserved) return const SizedBox.shrink();
        final SlashCommand? c = s.recognized;
        final Widget row;
        if (c == null && !s.unknown) {
          row = const SizedBox.shrink();
        } else {
          row = LayoutBuilder(
            builder: (BuildContext context, BoxConstraints box) => _line(context, s, c, box.maxWidth),
          );
        }
        return Padding(
          padding: padding,
          child: SizedBox(height: height, child: Align(alignment: Alignment.centerLeft, child: row)),
        );
      },
    );
  }

  Widget _line(BuildContext context, SlashState s, SlashCommand? c, double width) {
    final DesktopPalette? p = _pal(context);
    final Color dim = p?.dim ?? Orbita.dim;
    final String who = agent();
    if (c == null) {
      return Text(
        'No es un comando de ${slashAgentName(who)}: se enviará como texto',
        key: const ValueKey<String>('slash-unknown'),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: dim),
      );
    }
    final Widget? mark = agentMark(who, size: 12);
    final String? hint = c.argHint;
    final double w = width.isFinite ? width : 320;
    return Row(
      key: const ValueKey<String>('slash-recognized'),
      children: <Widget>[
        // Each part has its share: a long name or hint is cut, never the row.
        ConstrainedBox(constraints: BoxConstraints(maxWidth: w * .5), child: SlashPill(c.name, palette: p)),
        if (mark != null) ...<Widget>[const SizedBox(width: 8), mark],
        if (hint != null && w >= 360) ...<Widget>[
          const SizedBox(width: 8),
          ConstrainedBox(
            constraints: BoxConstraints(maxWidth: w * .22),
            child: Text(
              hint,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontFamily: Orbita.mono, fontSize: 11.5, color: dim),
            ),
          ),
        ],
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            c.description.isEmpty ? 'Comando de ${slashAgentName(who)}' : c.description,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: dim),
          ),
        ),
      ],
    );
  }
}

/// «/compact» as a pill: monospace on a soft brand fill. With [ink] (inside
/// the person's brand bubble) it has no fill: a border and the name in the
/// bubble's own ink, so it reads as the text around it does.
class SlashPill extends StatelessWidget {
  const SlashPill(this.name, {super.key, this.palette, this.ink, this.fontSize = 12});

  final String name;
  final DesktopPalette? palette;

  /// The ink of the text around it, in a filled bubble.
  final Color? ink;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? p = palette;
    final Color brand = p?.brand ?? Orbita.brand;
    final Color? over = ink;
    final Color text = over ?? webMix(brand, .7, p?.text ?? Orbita.text);
    final Color? fill = over != null ? null : webMix(brand, .16, p?.panel ?? Orbita.panel);
    final Color edge = over != null ? over.withValues(alpha: .6) : webMix(brand, .4, p?.line ?? Orbita.line);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: edge),
      ),
      child: Text(
        name,
        maxLines: 1,
        softWrap: false,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontFamily: Orbita.mono, fontSize: fontSize, height: 1.3, fontWeight: FontWeight.w600, color: text),
      ),
    );
  }
}

/// A sent slash command in a bubble: the pill, then its arguments as plain
/// text in [style], both on the same baseline. [onBrand]: a filled bubble;
/// the pill takes the ink of [style], whatever the bubble uses.
class SlashPillText extends StatelessWidget {
  const SlashPillText({
    super.key,
    required this.name,
    required this.args,
    required this.style,
    this.palette,
    this.onBrand = false,
  });

  final String name;
  final String args;
  final TextStyle style;
  final DesktopPalette? palette;
  final bool onBrand;

  @override
  Widget build(BuildContext context) {
    final String rest = args.trim();
    return Text.rich(
      TextSpan(
        style: style,
        children: <InlineSpan>[
          WidgetSpan(
            alignment: PlaceholderAlignment.baseline,
            baseline: TextBaseline.alphabetic,
            child: SlashPill(
              name,
              palette: palette,
              ink: onBrand ? style.color : null,
              fontSize: (style.fontSize ?? 14) - 1.5,
            ),
          ),
          if (rest.isNotEmpty) TextSpan(text: ' $rest'),
        ],
      ),
    );
  }
}
