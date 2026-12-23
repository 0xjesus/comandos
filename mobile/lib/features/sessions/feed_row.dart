import 'package:flutter/material.dart';

import '../../core/models/session_feed.dart';
import '../../ui/stepped_ticker.dart';
import '../../ui/theme.dart';
import '../../ui/web_kit.dart';
import '../../ui/widgets/guard_health_pill.dart';
import '../projects/project_badge.dart';
import '../projects/project_icons.dart';
import 'sections.dart';

/// One G4 row of the «Sesiones» feed (`.fs-row`, coarse pointer): the project's
/// icon (32 px; `row_with_look` in session_feed.rs), name + verb + age + K5 mark,
/// «Tú: …» in one line and the quoted question or reply (3 lines). Before the
/// desktop named the project, the avatar with initials and agent badge. With
/// Ajustes › teñido, the project's color fades from the left (18 % → 0 at 65 %).
/// The icon is calm (greyscale, 60 %) and the row untinted unless it is the open
/// one or its session is at work ([projectLit]).
/// Immutable: the feed reuses the same instance while nothing it draws changed,
/// so Flutter skips its rebuild; only a change of project icons rebuilds it.
class FeedRow extends StatelessWidget {
  const FeedRow({
    super.key,
    required this.entry,
    required this.ago,
    required this.onTap,
    this.active = false,
    this.quoteLines = 3,
    this.workFor,
  });

  final SessionSummary entry;

  /// Already formatted («ahora», «5 min», «3 h»).
  final String ago;

  /// While it works: how long it has been at it («12 min», [feedWorkFor]),
  /// shown instead of [ago] after the ring. Null: [ago] as always.
  final String? workFor;
  final bool active;
  final VoidCallback onTap;

  /// `-webkit-line-clamp` of the quote: 3 in the feed, 4 in the preview card.
  final int quoteLines;

  @override
  Widget build(BuildContext context) => ProjectIconsBuilder(builder: _build);

  Widget _build(BuildContext context, ProjectIcons? icons) {
    final SessionSummary e = entry;
    final ProjectLook? look = icons?.look(e.session);
    final FeedMark mark = feedMark(e);
    // «En sombra»: full color (and tint) only for the open row or a session at work;
    // «Halo que respira»: a working one also gets a breathing halo.
    final bool lit = projectLit(open: active, mark: mark);
    final Color? tint = lit ? icons?.tintOf(look) : null;
    final bool ask = mark == FeedMark.waiting;
    final bool strong = e.unread || ask;
    final String quote = feedQuote(e);
    final String prompt = feedPrompt(e);
    final String? working = mark == FeedMark.working ? workFor : null;
    final Color quoteBar = switch (mark) {
      FeedMark.waiting => Orbita.brand,
      FeedMark.unread => Orbita.brand.withValues(alpha: .55),
      _ => Orbita.line2,
    };
    final Widget head = Row(
      crossAxisAlignment: CrossAxisAlignment.baseline,
      textBaseline: TextBaseline.alphabetic,
      children: <Widget>[
        Expanded(
          child: Text.rich(
            TextSpan(children: <InlineSpan>[
              TextSpan(
                text: e.label,
                style: TextStyle(
                  color: strong ? Orbita.text : webMix(Orbita.text, .78, Orbita.dim),
                  fontWeight: strong ? FontWeight.w600 : FontWeight.w500,
                ),
              ),
              const TextSpan(text: ' '),
              TextSpan(
                text: feedVerb(e),
                style: ask ? const TextStyle(color: Orbita.brand, fontWeight: FontWeight.w600) : null,
              ),
            ]),
            style: const TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, height: 1.35, color: Orbita.dim),
          ),
        ),
        // Guard health check pill (vector icon, zero emojis).
        const SizedBox(width: 6),
        GuardHealthPill(health: e.guardHealth, compact: true),
        // At work, «cuánto lleva» takes the place of the age: ring + time,
        // one group 6 px after the name that never shrinks.
        if (working == null) ...<Widget>[
          const SizedBox(width: 8),
          Text(
            ago,
            style: TextStyle(
              fontFamily: Orbita.sans,
              fontSize: 11.5,
              color: e.unread
                  ? Orbita.text
                  : mark == FeedMark.working
                      ? Orbita.dim
                      : Orbita.faint,
            ),
          ),
        ],
        if (mark == FeedMark.unread) ...<Widget>[
          const SizedBox(width: 6),
          const _Dot(size: 6),
        ] else if (mark == FeedMark.working) ...<Widget>[
          const SizedBox(width: 6),
          WorkClock(key: const ValueKey<String>('work-clock'), color: projectColor(look), time: working),
        ],
      ],
    );
    return Semantics(
      button: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 44),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
          decoration: _face(tint),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              if (look == null)
                FeedAvatar(label: e.label, agent: e.agent)
              else
                ProjectBadge(
                  size: 32,
                  look: look,
                  image: icons?.image(look),
                  label: e.label,
                  lit: lit,
                  working: mark == FeedMark.working,
                ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    head,
                    if (prompt.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 5),
                      Text.rich(
                        TextSpan(children: <InlineSpan>[
                          const TextSpan(text: 'Tú: '),
                          TextSpan(text: prompt, style: const TextStyle(color: Orbita.dim)),
                        ]),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontFamily: Orbita.sans, fontSize: 11.5, height: 1.35, color: Orbita.faint),
                      ),
                    ],
                    if (quote.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 5),
                      Container(
                        padding: const EdgeInsets.fromLTRB(9, 1, 0, 1),
                        decoration: BoxDecoration(border: Border(left: BorderSide(color: quoteBar, width: 2))),
                        child: Text(
                          quote,
                          maxLines: quoteLines,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: Orbita.sans,
                            fontSize: 12.5,
                            height: 1.4,
                            color: strong ? Orbita.text : Orbita.dim,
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
    );
  }
  /// `.on` (5 % text) and the tint's gradient (`row_tint` in session_feed.rs).
  BoxDecoration? _face(Color? tint) {
    final Color? on = active ? Orbita.text.withValues(alpha: .05) : null;
    if (tint == null) {
      return on == null ? null : BoxDecoration(color: on, borderRadius: BorderRadius.circular(10));
    }
    final Color end = on ?? tint.withValues(alpha: 0);
    return BoxDecoration(
      borderRadius: BorderRadius.circular(10),
      gradient: LinearGradient(
        colors: <Color>[Color.alphaBlend(tint.withValues(alpha: .18), on ?? Colors.transparent), end],
        stops: const <double>[0, .65],
      ),
    );
  }
}

/// `.fs-av`: 28 px rounded square with the initials and the agent glyph badge.
class FeedAvatar extends StatelessWidget {
  const FeedAvatar({super.key, required this.label, required this.agent});

  final String label;
  final String agent;

  @override
  Widget build(BuildContext context) {
    final String? glyph = feedGlyph(agent);
    return SizedBox(
      width: 28,
      height: 28,
      child: Stack(
        clipBehavior: Clip.none,
        children: <Widget>[
          Container(
            width: 28,
            height: 28,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: webMix(Orbita.text, .09, Orbita.panel2),
              borderRadius: BorderRadius.circular(9),
            ),
            child: Text(
              feedInitials(label),
              style: const TextStyle(
                fontFamily: Orbita.sans,
                fontSize: 10,
                fontWeight: FontWeight.w600,
                letterSpacing: .2,
                color: Orbita.dim,
              ),
            ),
          ),
          if (glyph != null)
            Positioned(
              right: -4,
              bottom: -4,
              child: Container(
                width: 15,
                height: 15,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: Orbita.panel,
                  shape: BoxShape.circle,
                  border: Border.all(color: Orbita.panel, width: 1.5),
                ),
                child: Text(
                  glyph,
                  style: const TextStyle(
                      fontFamily: Orbita.sans, fontSize: 9, height: 1, fontWeight: FontWeight.w600, color: Orbita.faint),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _Dot extends StatelessWidget {
  const _Dot({required this.size});

  final double size;

  @override
  Widget build(BuildContext context) => Container(
        width: size,
        height: size,
        decoration: const BoxDecoration(color: Orbita.brand, shape: BoxShape.circle),
      );
}

/// The «working» K5 mark: a ring with a gap at the top, in [color] (the
/// project's, [projectColor]; else the faint violet). It turns once every
/// [workRingPeriod] while it is on screen, which is only while its session
/// works; still when animations are turned off.
class WorkRing extends StatefulWidget {
  const WorkRing({super.key, this.size = 8, this.color, this.stepped = false});

  final double size;
  final Color? color;

  /// When true (desktop), uses the shared low-CPU [SteppedPulseClock] (~4.5 FPS,
  /// zero 60fps ticker) instead of an independent `AnimationController`.
  final bool stepped;

  @override
  State<WorkRing> createState() => _WorkRingState();
}

/// One turn of the working ring (the web's `fs-spin 1.1s linear infinite`).
const Duration workRingPeriod = Duration(milliseconds: 1100);

class _WorkRingState extends State<WorkRing> with SingleTickerProviderStateMixin {
  /// Only while it spins in smooth mode; null (no ticker at all) when stepped or still.
  AnimationController? _turn;
  bool _still = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _still = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    _sync();
  }

  @override
  void didUpdateWidget(WorkRing old) {
    super.didUpdateWidget(old);
    if (old.stepped != widget.stepped) _sync();
  }

  void _sync() {
    final bool smooth = !widget.stepped && !_still;
    if (smooth && _turn == null) {
      _turn = AnimationController(vsync: this, duration: workRingPeriod)..repeat();
    } else if (!smooth && _turn != null) {
      _turn!.dispose();
      _turn = null;
    }
  }

  @override
  void dispose() {
    _turn?.dispose();
    super.dispose();
  }

  // The turn only repaints the ring (CustomPaint's `repaint`): no widget
  // rebuilds while it spins.
  @override
  Widget build(BuildContext context) {
    final Color c = widget.color ?? Orbita.brand.withValues(alpha: .6);
    if (widget.stepped && !_still) {
      return SizedBox.square(
        dimension: widget.size,
        child: CustomPaint(painter: _SteppedRingPainter(c, SteppedPulseClock.instance)),
      );
    }
    return SizedBox.square(
      dimension: widget.size,
      child: CustomPaint(painter: _RingPainter(c, _turn)),
    );
  }
}

/// «F · Anillo del color + cuánto lleva»: a working session's mark — the
/// spinning [WorkRing] in the project's [color] and, 4 px after it, how long it
/// has been working ([feedWorkFor]) in the same color. One group that never
/// shrinks or wraps; the text before it gives way instead.
class WorkClock extends StatelessWidget {
  const WorkClock({super.key, required this.color, this.ringSize = 8, this.time, this.stepped = false});

  final Color color;
  final double ringSize;
  final bool stepped;

  /// «<1 min», «7 min», «1 h 05»; null: the ring alone.
  final String? time;

  /// 10.5 px mono with tabular figures, so the minutes never shift the layout.
  static TextStyle style(Color color) => TextStyle(
        fontFamily: Orbita.mono,
        fontSize: 10.5,
        height: 1.2,
        color: color,
        fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
      );

  /// The widest time under an hour: the text keeps at least its width.
  static const String widest = '59 min';

  @override
  Widget build(BuildContext context) {
    final String? t = time;
    final Widget ring = SizedBox.square(
      dimension: ringSize,
      child: Center(
        child: WorkRing(
          key: const ValueKey<String>('work-ring'),
          size: ringSize,
          color: color,
          stepped: stepped,
        ),
      ),
    );
    if (t == null) return ring;
    final TextStyle st = style(color);
    final TextPainter tp = TextPainter(
      // Measured as the Text below lays it out: over the inherited style.
      text: TextSpan(text: widest, style: DefaultTextStyle.of(context).style.merge(st)),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    final double minWidth = tp.width.ceilToDouble();
    tp.dispose();
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        ring,
        const SizedBox(width: 4),
        ConstrainedBox(
          constraints: BoxConstraints(minWidth: minWidth),
          child: Text(
            t,
            key: const ValueKey<String>('work-time'),
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.visible,
            style: st,
          ),
        ),
      ],
    );
  }
}

class _SteppedRingPainter extends CustomPainter {
  _SteppedRingPainter(this.color, this.clock) : super(repaint: clock);

  final Color color;
  final SteppedPulseClock clock;

  @override
  void paint(Canvas canvas, Size size) {
    const double w = 1.5;
    const double pi = 3.141592653589793;
    final double a = clock.ringTurn * 2 * pi;
    if (a != 0) {
      final Offset c = size.center(Offset.zero);
      canvas
        ..translate(c.dx, c.dy)
        ..rotate(a)
        ..translate(-c.dx, -c.dy);
    }
    final Rect r = (Offset.zero & size).deflate(w / 2);
    final Paint p = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = w;
    canvas.drawArc(r, -pi / 4, pi * 1.5, false, p);
  }

  @override
  bool shouldRepaint(_SteppedRingPainter old) => old.color != color || old.clock != clock;
}

class _RingPainter extends CustomPainter {
  _RingPainter(this.color, this.turn) : super(repaint: turn);

  final Color color;

  /// How far into its turn (0–1); null: still, the gap at the top.
  final Animation<double>? turn;

  @override
  void paint(Canvas canvas, Size size) {
    const double w = 1.5;
    const double pi = 3.141592653589793;
    final double a = (turn?.value ?? 0) * 2 * pi;
    if (a != 0) {
      final Offset c = size.center(Offset.zero);
      canvas
        ..translate(c.dx, c.dy)
        ..rotate(a)
        ..translate(-c.dx, -c.dy);
    }
    final Rect r = (Offset.zero & size).deflate(w / 2);
    final Paint p = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = w;
    // border-top transparent: the quarter around 12 o'clock is missing.
    canvas.drawArc(r, -pi / 4, pi * 1.5, false, p);
  }

  @override
  bool shouldRepaint(_RingPainter old) => old.color != color || old.turn != turn;
}
