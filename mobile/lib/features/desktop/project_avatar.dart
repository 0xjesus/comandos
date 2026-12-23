import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../ui/palettes.dart';
import '../../ui/stepped_ticker.dart';
import '../../ui/theme.dart';
import '../projects/project_badge.dart';
import '../projects/project_icons.dart';
import '../sessions/sections.dart';

/// Desktop project avatar (`.proj-ic`) with 100% ComandOS visual parity:
/// - Rounded square with `radius = (size * 0.3).roundToDouble()` (`32px -> 10px`, `20px -> 6px`).
/// - Variants: `full` (`BoxFit.cover`), `bare` (26% `--pc` over `#10141D`, 78% inner logo),
///   `bare.dark` (10% `--pc` over `#EEF1F6`), `mono` (2-letter monogram on `look.mono`).
/// - **Calma total / En sombra:** dimmed via [calmProjectFilter] (`brightness(0.62) saturate(0.8)`)
///   when idle and neither active nor hovered; full color when [active], [working], or [hovered].
/// - **Working halo (`proj-halo`):** subtle breathing glow in `--pc` color driven by the
///   shared low-CPU [SteppedPulseClock] (`2.4s steps(6)` equivalent, zero 60fps tickers).
class ProjectAvatar extends StatelessWidget {
  const ProjectAvatar({
    super.key,
    required this.session,
    required this.label,
    this.size = 32,
    this.active = false,
    this.working = false,
    this.hovered = false,
    this.lookOverride,
    this.imageOverride,
  });

  final String session;
  final String label;
  final double size;
  final bool active;
  final bool working;
  final bool hovered;
  final ProjectLook? lookOverride;
  final ProjectImage? imageOverride;

  bool get _lit => active || working || hovered;

  @override
  Widget build(BuildContext context) {
    if (lookOverride != null || ProjectIcons.current == null) {
      return _buildAvatar(context, lookOverride, imageOverride);
    }
    return ProjectIconsBuilder(
      builder: (BuildContext ctx, ProjectIcons? icons) {
        final ProjectLook? look = icons?.look(session);
        final ProjectImage? img = icons?.image(look);
        return _buildAvatar(ctx, look, img);
      },
    );
  }

  Widget _buildAvatar(BuildContext context, ProjectLook? look, ProjectImage? img) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final double r = projectRadius(size);
    final BorderRadius radius = BorderRadius.circular(r);
    final Color pc = look == null ? pal.brand : (look.tint ?? look.mono);
    final bool still = MediaQuery.maybeDisableAnimationsOf(context) ?? false;

    final Widget face = _buildFace(pal, look, img, radius);
    final Widget filtered = ColorFiltered(
      key: ValueKey<String>('proj-calm-$session'),
      colorFilter: _lit ? litProjectFilter : calmProjectFilter,
      child: face,
    );

    if (!working || still) {
      return DecoratedBox(
        key: ValueKey<String>('proj-halo-$session'),
        decoration: BoxDecoration(borderRadius: radius),
        child: filtered,
      );
    }

    return ListenableBuilder(
      listenable: SteppedPulseClock.instance,
      child: filtered,
      builder: (BuildContext ctx, Widget? child) => DecoratedBox(
        key: ValueKey<String>('proj-halo-$session'),
        decoration: BoxDecoration(
          borderRadius: radius,
          boxShadow: projectHalo(pc, SteppedPulseClock.instance.haloBreath),
        ),
        child: child,
      ),
    );
  }

  Widget _buildFace(DesktopPalette pal, ProjectLook? look, ProjectImage? img, BorderRadius radius) {
    if (look == null || img == null) {
      return _buildMono(pal, look, radius);
    }
    Widget fallback(BuildContext _, Object _, StackTrace? _) => _buildMono(pal, look, radius);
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
      borderRadius: radius,
      child: full
          ? SizedBox.square(dimension: size, child: picture)
          : Container(
              width: size,
              height: size,
              alignment: Alignment.center,
              color: projectBareColor(look),
              child: picture,
            ),
    );
  }

  Widget _buildMono(DesktopPalette pal, ProjectLook? look, BorderRadius radius) {
    final String letters = (look != null && look.letters.isNotEmpty)
        ? look.letters
        : feedInitials(look != null && look.project.isNotEmpty ? look.project : label);
    final Color bg = look != null ? look.mono : pal.panel;
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: radius,
        border: look == null ? Border.all(color: pal.line) : null,
      ),
      child: Text(
        letters,
        maxLines: 1,
        softWrap: false,
        style: TextStyle(
          fontFamily: Orbita.sans,
          fontSize: (size * 0.38).roundToDouble(),
          height: 1,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.2,
          color: look == null ? pal.dim : Colors.white,
        ),
      ),
    );
  }
}

/// Resolves the active project tint color `--ptint` when `project_tint` is enabled
/// (either via server `/project-icons` or [DesktopPaletteController.projectTint]).
Color? resolveProjectTint(String session, {ProjectIcons? icons, bool? forceEnabled}) {
  final ProjectIcons? pi = icons ?? ProjectIcons.current;
  final bool enabled = forceEnabled ?? (DesktopPaletteController.instance.projectTint.value || (pi?.tint ?? false));
  if (!enabled) return null;
  final ProjectLook? look = pi?.look(session);
  return look?.tint ?? look?.mono;
}

/// Resolves `--pc` (project color for working ring/halo): `tint` -> `mono` -> `pal.brand`.
Color resolveProjectColor(String session, DesktopPalette pal, {ProjectIcons? icons}) {
  final ProjectLook? look = (icons ?? ProjectIcons.current)?.look(session);
  if (look == null) return pal.brand;
  return look.tint ?? look.mono;
}

/// Exact CSS row tint decoration: `linear-gradient(90deg, 18% --ptint, transparent 65%)`
/// blended cleanly over base row fill.
BoxDecoration projectRowDecoration({
  required DesktopPalette pal,
  required bool active,
  required bool hovered,
  required FeedMark mark,
  Color? ptint,
}) {
  final bool ask = mark == FeedMark.waiting;
  final bool unread = mark == FeedMark.unread;
  final Color baseFill = active
      ? pal.brand.withValues(alpha: pal.isLight ? 0.14 : 0.12)
      : ask
          ? pal.brand.withValues(alpha: 0.08)
          : hovered
              ? pal.panel2.withValues(alpha: 0.85)
              : pal.panel2.withValues(alpha: 0.50);

  final Color borderColor = active
      ? pal.brand.withValues(alpha: 0.72)
      : ask
          ? pal.brand.withValues(alpha: 0.58)
          : unread
              ? pal.brand.withValues(alpha: 0.55)
              : hovered
                  ? pal.line2
                  : pal.line.withValues(alpha: 0.7);

  final bool showTint = ptint != null && (active || mark == FeedMark.working || hovered);
  return BoxDecoration(
    color: showTint ? null : baseFill,
    gradient: showTint
        ? LinearGradient(
            begin: Alignment.centerLeft,
            end: Alignment.centerRight,
            stops: const <double>[0.0, 0.65, 1.0],
            colors: <Color>[
              Color.alphaBlend(ptint.withValues(alpha: 0.18), baseFill),
              baseFill,
              baseFill,
            ],
          )
        : null,
    borderRadius: BorderRadius.circular(9),
    border: Border.all(
      color: borderColor,
      width: pal.isContrast && active ? 1.8 : 1,
    ),
  );
}

/// Exact CSS tab tint decoration: `16% --ptint` fill + `30%` inner border on tabs
/// (except `Ask`/`Limit` tabs which stay solid `--brand` with `--on-brand` ink!).
BoxDecoration projectTabDecoration({
  required DesktopPalette pal,
  required bool active,
  required FeedMark mark,
  Color? ptint,
}) {
  if (mark == FeedMark.waiting) {
    return BoxDecoration(
      color: pal.brand,
      borderRadius: BorderRadius.circular(7),
      border: Border.all(color: pal.brand, width: pal.isContrast ? 1.5 : 1),
    );
  }
  final bool lit = active || mark == FeedMark.working;
  final Color? tint = lit ? ptint : null;
  final Color fill = tint != null
      ? Color.alphaBlend(tint.withValues(alpha: 0.16), active ? pal.panel2 : pal.panel)
      : (active ? pal.panel2 : Colors.transparent);
  final Color border = mark == FeedMark.unread
      ? pal.brand.withValues(alpha: 0.55)
      : tint != null
          ? tint.withValues(alpha: 0.30)
          : (active ? (pal.isContrast ? pal.brand : pal.line) : Colors.transparent);
  return BoxDecoration(
    color: fill,
    borderRadius: BorderRadius.circular(7),
    border: Border.all(color: border, width: pal.isContrast && active ? 1.5 : 1),
  );
}
