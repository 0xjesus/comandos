import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../ui/theme.dart';
import '../../ui/web_kit.dart';
import '../sessions/sections.dart';
import 'project_icons.dart';

// CSS `saturate(.8)` (Filter Effects spec coefficients) times `brightness(.62)`;
// both are linear, so one matrix. Alpha untouched.
const double _shade = .62;
const List<double> _calm = <double>[
  _shade * (.213 + .787 * .8), _shade * (.715 - .715 * .8), _shade * (.072 - .072 * .8), 0, 0, //
  _shade * (.213 - .213 * .8), _shade * (.715 + .285 * .8), _shade * (.072 - .072 * .8), 0, 0, //
  _shade * (.213 - .213 * .8), _shade * (.715 - .715 * .8), _shade * (.072 + .928 * .8), 0, 0, //
  0, 0, 0, 1, 0,
];

const List<double> _lit = <double>[
  1, 0, 0, 0, 0, //
  0, 1, 0, 0, 0, //
  0, 0, 1, 0, 0, //
  0, 0, 0, 1, 0,
];

/// «En sombra»: CSS `filter: brightness(.62) saturate(.8)` as one colour matrix,
/// at full opacity. A calm icon keeps its colours, in shade.
const ColorFilter calmProjectFilter = ColorFilter.matrix(_calm);
/// The identity matrix: a lit icon in its own colors.
const ColorFilter litProjectFilter = ColorFilter.matrix(_lit);

/// How long a project icon takes to light up or calm down.
const Duration projectLitDuration = Duration(milliseconds: 150);

/// «Halo que respira»: one breath of a working session's halo (in and out,
/// ease-in-out).
const Duration projectHaloPeriod = Duration(milliseconds: 2400);

/// The halo at its peak: CSS `box-shadow: 0 0 10px 2px <color 55 %>`.
const double projectHaloBlur = 10;
const double projectHaloSpread = 2;
const double projectHaloAlpha = .55;

/// The filter [t] of the way from calm (0) to lit (1).
ColorFilter projectFaceFilter(double t) {
  if (t <= 0) return calmProjectFilter;
  if (t >= 1) return litProjectFilter;
  return ColorFilter.matrix(<double>[for (int i = 0; i < 20; i++) _calm[i] + (_lit[i] - _calm[i]) * t]);
}

/// The halo of [color] [b] of the way to its peak (0: none at all).
List<BoxShadow>? projectHalo(Color color, double b) => b <= 0
    ? null
    : <BoxShadow>[
        BoxShadow(
          color: color.withValues(alpha: projectHaloAlpha * b.clamp(0.0, 1.0)),
          blurRadius: projectHaloBlur * b.clamp(0.0, 1.0),
          spreadRadius: projectHaloSpread * b.clamp(0.0, 1.0),
        ),
      ];

/// A project's own color: its `tint`, else its `mono`; the brand's before the
/// desktop named a look. The halo, the working ring and its time use it.
Color projectColor(ProjectLook? look) => look == null ? Orbita.brand : look.tint ?? look.mono;

/// «H · como Android»: a project icon is a rounded square whose corner radius is
/// 30 % of its side, in whole pixels like the web (20 → 6, 32 → 10).
double projectRadius(double size) => (size * .3).roundToDouble();

/// A bare (transparent) logo's side, as a share of its square.
const double projectBareScale = .78;

/// The square behind a bare logo: the project's color mixed 26 % into #10141D
/// (CSS `color-mix(in srgb, <color> 26%, #10141d)`). A logo in dark ink goes on
/// a light square instead: 10 % into #EEF1F6, like the web.
Color projectBareColor(ProjectLook? look) => look != null && look.dark
    ? Color.lerp(const Color(0xFFEEF1F6), projectColor(look), .10)!
    : Color.lerp(const Color(0xFF10141D), projectColor(look), .26)!;

/// Whether a session's project shows its color: its tab or row is the open one,
/// or the session is at work. Its tint (Ajustes › teñido) follows the same rule.
bool projectLit({required bool open, required FeedMark mark}) => open || mark == FeedMark.working;

/// `.proj-ic` (crates/comandos-web-view/src/session_feed.rs `project_icon`): the
/// project's icon as a rounded square of [size] ([projectRadius]: 30 % of it): 20
/// in a tab chip, 32 in a «Sesiones» row. «H · como Android»: a `full` icon fills
/// the square edge to edge (cover); a bare logo sits centred at
/// [projectBareScale] of it on [projectBareColor]. Without an icon, or when it does not decode,
/// its two letters in white bold on its `mono` color. Before the desktop named a
/// look, the initials of [label] on the neutral avatar face. Never blank.
///
/// «En sombra»: calm by default, its colours in shade ([calmProjectFilter]);
/// full color only when [lit] (the open tab or row, or a session at work). The
/// change fades in [projectLitDuration]. «Halo que respira»: while [working],
/// the icon stays still in full color and a soft halo of the project's color
/// (its `tint`, else `mono`) fades in and out behind it every
/// [projectHaloPeriod], up to [projectHalo]'s peak; painted outside the square,
/// so the layout never moves. Never with animations turned off.
class ProjectBadge extends StatefulWidget {
  const ProjectBadge({
    super.key,
    required this.size,
    this.look,
    this.image,
    this.label = '',
    this.lit = false,
    this.working = false,
  });

  final double size;
  final ProjectLook? look;
  final ProjectImage? image;

  /// The session's name, for the initials when there is no [look].
  final String label;

  /// Full color: the open tab/row or a working session. Else calm.
  final bool lit;

  /// The session is at work: its halo breathes (unless animations are off).
  final bool working;

  @override
  State<ProjectBadge> createState() => _ProjectBadgeState();
}

class _ProjectBadgeState extends State<ProjectBadge> with TickerProviderStateMixin {
  /// Only while the halo breathes; null (no ticker at all) otherwise.
  AnimationController? _breath;
  CurvedAnimation? _curve;
  bool _still = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _still = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    _sync();
  }

  @override
  void didUpdateWidget(ProjectBadge old) {
    super.didUpdateWidget(old);
    if (old.working != widget.working) _sync();
  }

  void _sync() {
    final bool breathe = widget.working && !_still;
    if (breathe && _breath == null) {
      final AnimationController c = AnimationController(
        vsync: this,
        duration: Duration(microseconds: projectHaloPeriod.inMicroseconds ~/ 2),
      )..repeat(reverse: true);
      _breath = c;
      _curve = CurvedAnimation(parent: c, curve: Curves.easeInOut);
    } else if (!breathe && _breath != null) {
      _curve!.dispose();
      _breath!.dispose();
      _breath = null;
      _curve = null;
    }
  }

  @override
  void dispose() {
    _curve?.dispose();
    _breath?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final Widget face = _face();
    final ProjectLook? look = widget.look;
    final Color halo = projectColor(look);
    final BorderRadius radius = BorderRadius.circular(projectRadius(widget.size));
    // Always one DecoratedBox (no shadow at rest) and one ColorFiltered (identity
    // when lit), so the image keeps its state when the session starts or stops
    // working. The shadow paints outside the box: the layout never changes.
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(end: widget.lit ? 1 : 0),
      duration: projectLitDuration,
      curve: Curves.easeOut,
      child: face,
      builder: (BuildContext context, double t, Widget? child) => AnimatedBuilder(
        animation: _curve ?? kAlwaysDismissedAnimation,
        child: child,
        builder: (BuildContext context, Widget? child) => DecoratedBox(
          key: const ValueKey<String>('proj-halo'),
          decoration: BoxDecoration(borderRadius: radius, boxShadow: projectHalo(halo, _curve?.value ?? 0)),
          child: ColorFiltered(
            key: const ValueKey<String>('proj-calm'),
            colorFilter: projectFaceFilter(t),
            child: child,
          ),
        ),
      ),
    );
  }

  Widget _face() {
    final double size = widget.size;
    final BorderRadius radius = BorderRadius.circular(projectRadius(size));
    final ProjectLook? look = widget.look;
    final ProjectImage? img = look == null ? null : widget.image;
    if (look == null || img == null) return _letters(radius);
    Widget fallback(BuildContext context, Object error, StackTrace? stack) => _letters(radius);
    // «H · como Android»: full → cover, edge to edge; bare → contain at 78 % on
    // the project's color.
    final bool full = look.full;
    final double side = full ? size : size * projectBareScale;
    final BoxFit fit = full ? BoxFit.cover : BoxFit.contain;
    final Widget picture = img.svg
        ? SvgPicture.memory(
            img.bytes,
            width: side,
            height: side,
            fit: fit,
            excludeFromSemantics: true,
            errorBuilder: fallback,
          )
        : Image.memory(
            img.bytes,
            width: side,
            height: side,
            fit: fit,
            gaplessPlayback: true,
            filterQuality: FilterQuality.medium,
            excludeFromSemantics: true,
            errorBuilder: fallback,
          );
    return ClipRRect(
      key: const ValueKey<String>('proj-img'),
      borderRadius: radius,
      child: full
          ? SizedBox.square(dimension: size, child: picture)
          : Container(
              key: const ValueKey<String>('proj-bare'),
              width: size,
              height: size,
              alignment: Alignment.center,
              color: projectBareColor(look),
              child: picture,
            ),
    );
  }

  Widget _letters(BorderRadius radius) {
    final double size = widget.size;
    final ProjectLook? l = widget.look;
    final String text = l != null && l.letters.isNotEmpty
        ? l.letters
        : feedInitials(l != null && l.project.isNotEmpty ? l.project : widget.label);
    return Container(
      key: const ValueKey<String>('proj-letters'),
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: l?.mono ?? webMix(Orbita.text, .09, Orbita.panel2),
        borderRadius: radius,
      ),
      child: Text(
        text,
        maxLines: 1,
        softWrap: false,
        style: TextStyle(
          fontFamily: Orbita.sans,
          fontSize: (size * .4).roundToDouble(),
          height: 1,
          fontWeight: FontWeight.w700,
          letterSpacing: .2,
          color: l == null ? Orbita.dim : Colors.white,
        ),
      ),
    );
  }
}
