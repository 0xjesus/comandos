import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../ui/palettes.dart';
import '../../ui/stepped_ticker.dart';
import '../../ui/theme.dart';
import '../projects/project_badge.dart';
import '../projects/project_icons.dart';
import '../sessions/sections.dart';
import '../usage/usage_logos.dart';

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
    this.agentBadge = '',
    this.lookOverride,
    this.imageOverride,
  });

  final String session;
  final String label;
  final double size;
  final bool active;
  final bool working;
  final bool hovered;

  /// Optional agent id (`claude`, `codex`, `agy`, `opencode`, `grok`, `omp`, `muse`).
  /// When non-empty on a sidebar avatar (`size >= 28`), renders the 15×15px
  /// circular `.fs-ag` badge overlapping bottom-right (`right: -4, bottom: -4`).
  final String agentBadge;
  final ProjectLook? lookOverride;
  final ProjectImage? imageOverride;

  bool get _lit => active || working || hovered;

  @override
  Widget build(BuildContext context) {
    if (lookOverride != null) {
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
    final bool still = (MediaQuery.maybeDisableAnimationsOf(context) ?? false) || !TickerMode.of(context);

    final Widget face = _buildFace(pal, look, img, radius);
    final Widget filtered = _lit
        ? KeyedSubtree(key: ValueKey<String>('proj-calm-$session'), child: face)
        : ColorFiltered(
            key: ValueKey<String>('proj-calm-$session'),
            colorFilter: calmProjectFilter,
            child: face,
          );

    Widget body;
    if (!working || still) {
      body = DecoratedBox(
        key: ValueKey<String>('proj-halo-$session'),
        decoration: BoxDecoration(borderRadius: radius),
        child: filtered,
      );
    } else {
      body = ListenableBuilder(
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

    if (agentBadge.isEmpty || size < 26 || !hasUsageLogo(agentBadge)) {
      return body;
    }

    return SizedBox(
      width: size,
      height: size,
      child: Stack(
        clipBehavior: Clip.none,
        children: <Widget>[
          body,
          Positioned(
            right: -4,
            bottom: -4,
            child: Container(
              width: 15,
              height: 15,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: pal.panel,
                shape: BoxShape.circle,
                border: Border.all(color: pal.panel, width: 1.5),
              ),
              child: UsageLogo(agentBadge, size: 10, ink: pal.text),
            ),
          ),
        ],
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
/// blended cleanly over base row fill (`radius: 10px`, calm rows stay clean & quiet).
BoxDecoration projectRowDecoration({
  required DesktopPalette pal,
  required bool active,
  required bool hovered,
  required FeedMark mark,
  Color? ptint,
}) {
  final bool ask = mark == FeedMark.waiting;
  final Color baseFill = active
      ? pal.text.withValues(alpha: pal.isLight ? 0.08 : 0.05)
      : ask
          ? pal.brand.withValues(alpha: 0.08)
          : hovered
              ? pal.text.withValues(alpha: 0.045)
              : Colors.transparent;

  final Color borderColor = active
      ? pal.line2
      : ask
          ? pal.brand.withValues(alpha: 0.55)
          : Colors.transparent;

  final bool showTint = ptint != null && (active || mark == FeedMark.working);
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
    borderRadius: BorderRadius.circular(10),
    border: borderColor == Colors.transparent
        ? null
        : Border.all(
            color: borderColor,
            width: pal.isContrast && active ? 1.6 : 1,
          ),
  );
}

/// Exact CSS tab tint decoration:
/// - `rows` mode: `radius: 8px`, active has `border: 1px alpha(text, 0.55)` + `16% --ptint` fill.
/// - `row` mode: `border-right: 1px line`, active has `mix(bar, line2, 0.35)` + `16% --ptint` fill.
/// - Urgent `Ask`/`Limit` tab: solid `@BRAND@` fill with `@ON_BRAND@` dark text.
BoxDecoration projectTabDecoration({
  required DesktopPalette pal,
  required bool active,
  required FeedMark mark,
  Color? ptint,
  bool rowsMode = true,
  bool hovered = false,
}) {
  if (mark == FeedMark.waiting) {
    return BoxDecoration(
      color: pal.brand,
      borderRadius: rowsMode ? BorderRadius.circular(8) : BorderRadius.zero,
      border: rowsMode
          ? Border.all(color: pal.brand, width: pal.isContrast ? 1.5 : 1)
          : Border(right: BorderSide(color: pal.line)),
    );
  }
  final bool lit = active || mark == FeedMark.working;
  final Color? tint = lit ? ptint : null;
  final Color inactiveBase = rowsMode ? pal.panel : Colors.transparent;
  final Color activeBase = rowsMode ? pal.panel2 : Color.lerp(pal.bar, pal.line2, 0.35)!;
  final Color restFill = tint != null
      ? Color.alphaBlend(tint.withValues(alpha: 0.16), active ? activeBase : inactiveBase)
      : (active ? activeBase : inactiveBase);
  // Hover lifts an inactive tab by 6% of the text color (the active one is
  // already the lit one).
  final Color fill =
      hovered && !active ? Color.alphaBlend(pal.text.withValues(alpha: 0.06), restFill) : restFill;
  if (!rowsMode) {
    return BoxDecoration(
      color: fill,
      border: Border(right: BorderSide(color: pal.line)),
    );
  }
  final Color border = active
      ? pal.text.withValues(alpha: 0.55)
      : mark == FeedMark.unread
          ? pal.brand.withValues(alpha: 0.45)
          : tint != null
              ? tint.withValues(alpha: 0.30)
              : pal.line.withValues(alpha: 0.75);
  return BoxDecoration(
    color: fill,
    borderRadius: BorderRadius.circular(8),
    border: Border.all(color: border, width: pal.isContrast && active ? 1.5 : 1),
  );
}
