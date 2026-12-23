import 'package:flutter/material.dart';

import '../../ui/palettes.dart';
import '../../ui/theme.dart';

/// The «IA» pill: another AI is driving this tab. One spec for the tab strip
/// and the sidebar rows (they used to differ by half a pixel in type and icon).
class AiControlBadge extends StatelessWidget {
  const AiControlBadge({
    super.key,
    required this.tooltip,
    this.onBrandSurface = false,
    this.iconOnly = false,
  });

  final String tooltip;

  /// On a solid brand fill (a tab waiting for input) the pill inverts.
  final bool onBrandSurface;

  /// Narrow chips keep the robot and drop the letters.
  final bool iconOnly;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final Color ink = onBrandSurface ? pal.onBrand : pal.brand;
    return Tooltip(
      message: tooltip,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
        decoration: BoxDecoration(
          color: ink.withValues(alpha: onBrandSurface ? 0.22 : 0.16),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: ink.withValues(alpha: 0.65)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(Icons.smart_toy_outlined, size: 10, color: ink),
            if (!iconOnly) ...<Widget>[
              const SizedBox(width: 4),
              Text(
                'IA',
                style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, height: 1.1, color: ink),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
