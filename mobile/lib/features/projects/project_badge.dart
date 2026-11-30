import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../ui/theme.dart';
import '../../ui/web_kit.dart';
import '../sessions/sections.dart';
import 'project_icons.dart';

const List<double> _calm = <double>[
  .2126, .7152, .0722, 0, 0, //
  .2126, .7152, .0722, 0, 0, //
  .2126, .7152, .0722, 0, 0, //
  0, 0, 0, .6, 0,
];

const List<double> _lit = <double>[
  1, 0, 0, 0, 0, //
  0, 1, 0, 0, 0, //
  0, 0, 1, 0, 0, //
  0, 0, 0, 1, 0,
];

/// CSS `filter: grayscale(1) opacity(.6)` as one colour matrix: a calm icon.
const ColorFilter calmProjectFilter = ColorFilter.matrix(_calm);
/// The identity matrix: a lit icon in its own colors.
const ColorFilter litProjectFilter = ColorFilter.matrix(_lit);

/// How long a project icon takes to light up or calm down.
const Duration projectLitDuration = Duration(milliseconds: 150);

/// The filter [t] of the way from calm (0) to lit (1).
ColorFilter projectFaceFilter(double t) {
  if (t <= 0) return calmProjectFilter;
  if (t >= 1) return litProjectFilter;
  return ColorFilter.matrix(<double>[for (int i = 0; i < 20; i++) _calm[i] + (_lit[i] - _calm[i]) * t]);
}

/// Whether a session's project shows its color: its tab or row is the open one,
/// or the session is at work. Its tint (Ajustes › teñido) follows the same rule.
bool projectLit({required bool open, required FeedMark mark}) => open || mark == FeedMark.working;

/// `.proj-ic` (crates/comandos-web-view/src/session_feed.rs `project_icon`): the
/// project's icon as a rounded square of [size] (radius a quarter of it): 20 in a
/// tab chip, 32 in a «Sesiones» row. Without an icon, or when it does not decode,
/// its two letters in white bold on its `mono` color. Before the desktop named a
/// look, the initials of [label] on the neutral avatar face. Never blank.
///
/// Design «A · Calma total»: calm by default, in greyscale at 60 % opacity
/// ([calmProjectFilter]); full color only when [lit] (the open tab or row, or a
/// session at work). The change fades in [projectLitDuration].
class ProjectBadge extends StatelessWidget {
  const ProjectBadge({super.key, required this.size, this.look, this.image, this.label = '', this.lit = false});

  final double size;
  final ProjectLook? look;
  final ProjectImage? image;

  /// The session's name, for the initials when there is no [look].
  final String label;

  /// Full color: the open tab/row or a working session. Else calm.
  final bool lit;

  @override
  Widget build(BuildContext context) {
    final Widget face = _face();
    // Always one ColorFiltered (identity when lit), so the image keeps its state.
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(end: lit ? 1 : 0),
      duration: projectLitDuration,
      curve: Curves.easeOut,
      child: face,
      builder: (BuildContext context, double t, Widget? child) => ColorFiltered(
        key: const ValueKey<String>('proj-calm'),
        colorFilter: projectFaceFilter(t),
        child: child,
      ),
    );
  }

  Widget _face() {
    final BorderRadius radius = BorderRadius.circular((size * .25).roundToDouble());
    final ProjectImage? img = look == null ? null : image;
    if (img == null) return _letters(radius);
    Widget fallback(BuildContext context, Object error, StackTrace? stack) => _letters(radius);
    return ClipRRect(
      key: const ValueKey<String>('proj-img'),
      borderRadius: radius,
      child: SizedBox.square(
        dimension: size,
        child: img.svg
            ? SvgPicture.memory(
                img.bytes,
                width: size,
                height: size,
                excludeFromSemantics: true,
                errorBuilder: fallback,
              )
            : Image.memory(
                img.bytes,
                width: size,
                height: size,
                fit: BoxFit.contain,
                gaplessPlayback: true,
                filterQuality: FilterQuality.medium,
                excludeFromSemantics: true,
                errorBuilder: fallback,
              ),
      ),
    );
  }

  Widget _letters(BorderRadius radius) {
    final ProjectLook? l = look;
    final String text = l != null && l.letters.isNotEmpty
        ? l.letters
        : feedInitials(l != null && l.project.isNotEmpty ? l.project : label);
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
