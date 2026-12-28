import 'package:flutter/material.dart';

import '../../core/models/usage_limits.dart';
import '../../ui/palettes.dart';

/// Ensures [accent] meets at least [minRatio] WCAG contrast against [surface]
/// by blending smoothly toward [fallbackInk] (or black/white when omitted).
Color ensureContrastColor(
  Color accent,
  Color surface, {
  Color? fallbackInk,
  double minRatio = 4.5,
}) {
  if (wcagContrastRatio(accent, surface) >= minRatio) return accent;
  final Color target =
      fallbackInk ?? (surface.computeLuminance() > 0.5 ? const Color(0xFF0A0D13) : const Color(0xFFEAF0FB));
  for (int step = 1; step <= 10; step++) {
    final Color candidate = Color.lerp(accent, target, step / 10.0)!;
    if (wcagContrastRatio(candidate, surface) >= minRatio) return candidate;
  }
  return target;
}

/// Unified quota severity color (single source of truth across Desktop sidebar,
/// Settings board, and Mobile summary):
/// - `< 70%` used (`> 30%` free) → [normal]
/// - `70..89%` used (`11..30%` free) → [warn]
/// - `>= 90%` used (`<= 10%` free) → [bad]
Color quotaToneColor(
  UsageTone tone, {
  required Color normal,
  required Color warn,
  required Color bad,
}) =>
    switch (tone) {
      UsageTone.bad => bad,
      UsageTone.warn => warn,
      UsageTone.normal => normal,
    };

/// Shared 20-segment discrete meter bar rendered via a single [CustomPaint]
/// inside a [RepaintBoundary] (replaces 60-widget rows on desktop and solid
/// rectangles on mobile with one crisp GPU painter).
class SegmentedQuotaBar extends StatelessWidget {
  const SegmentedQuotaBar({
    super.key,
    required this.lit,
    required this.fillColor,
    required this.trackColor,
    this.segments = 20,
    this.height = 7,
    this.gap = 1.5,
    this.radius = 1.5,
  });

  final int lit;
  final Color fillColor;
  final Color trackColor;
  final int segments;
  final double height;
  final double gap;
  final double radius;

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: SizedBox(
        height: height,
        child: CustomPaint(
          painter: _SegmentedBarPainter(
            lit: lit.clamp(0, segments),
            segments: segments,
            fillColor: fillColor,
            trackColor: trackColor,
            gap: gap,
            radius: radius,
          ),
        ),
      ),
    );
  }
}

class _SegmentedBarPainter extends CustomPainter {
  const _SegmentedBarPainter({
    required this.lit,
    required this.segments,
    required this.fillColor,
    required this.trackColor,
    required this.gap,
    required this.radius,
  });

  final int lit;
  final int segments;
  final Color fillColor;
  final Color trackColor;
  final double gap;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0 || segments <= 0) return;
    final double totalGap = gap * (segments - 1);
    final double cellW = ((size.width - totalGap) / segments).clamp(1.0, size.width);
    final Radius r = Radius.circular(radius);
    final Paint fillPaint = Paint()..color = fillColor;
    final Paint trackPaint = Paint()..color = trackColor;

    for (int i = 0; i < segments; i++) {
      final double x = i * (cellW + gap);
      final RRect rect = RRect.fromRectAndRadius(
        Rect.fromLTWH(x, 0, cellW, size.height),
        r,
      );
      canvas.drawRRect(rect, i < lit ? fillPaint : trackPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _SegmentedBarPainter old) =>
      old.lit != lit ||
      old.segments != segments ||
      old.fillColor != fillColor ||
      old.trackColor != trackColor ||
      old.gap != gap ||
      old.radius != radius;
}
