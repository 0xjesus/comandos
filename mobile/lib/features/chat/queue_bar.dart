import 'package:flutter/material.dart';

import '../../ui/palettes.dart';
import '../../ui/theme.dart';
import '../../ui/web_kit.dart';

/// What «Ponerse al día» shows over the message box: «Al día 3 de 9», the
/// session and split, and whether ‹ and the forward key apply (the forward key
/// reads «Terminar ✓» on the last split). Same bar as the web (`.cv-queue`)
/// and the desktop chat page (`#queue`).
@immutable
class QueueBar {
  const QueueBar({required this.at, required this.sub, required this.first, required this.last});

  final String at;
  final String sub;
  final bool first;
  final bool last;

  String get next => last ? 'Terminar ✓' : 'Siguiente ›';
}

/// `.cv-queue`: ‹ · «Al día 3 de 9» over the session · a big «Siguiente ›».
class QueueBarView extends StatelessWidget {
  const QueueBarView({
    super.key,
    required this.bar,
    required this.onPrev,
    required this.onNext,
    this.palette,
    this.margin = const EdgeInsets.fromLTRB(8, 8, 8, 2),
  });

  final QueueBar bar;
  final VoidCallback onPrev, onNext;

  /// Desktop theme; null draws the fixed Noche bar of the mobile dock.
  final DesktopPalette? palette;

  /// The desktop composer column passes zero so the bar lines up with it.
  final EdgeInsets margin;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? p = palette;
    final Color brand = p?.brand ?? Orbita.brand;
    final Color text = p?.text ?? Orbita.text;
    final Color dim = p?.dim ?? Orbita.dim;
    return Container(
      margin: margin,
      padding: const EdgeInsets.fromLTRB(8, 6, 6, 6),
      decoration: BoxDecoration(
        color: webMix(brand, .10, p?.panel ?? Orbita.panel),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: webMix(brand, .45, p?.line2 ?? Orbita.line2)),
      ),
      child: Row(
        children: <Widget>[
          WebButton(
            onTap: bar.first ? null : onPrev,
            tooltip: 'Split anterior',
            size: 44,
            radius: 12,
            lip: 2,
            palette: p,
            face: p?.bg ?? Orbita.bg,
            ink: text,
            child: Text('‹', style: TextStyle(fontFamily: Orbita.sans, fontSize: 22, height: 1, color: text)),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(bar.at,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 14, fontWeight: FontWeight.w700, color: text)),
                if (bar.sub.isNotEmpty)
                  Text(bar.sub,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, fontWeight: FontWeight.w600, color: dim)),
              ],
            ),
          ),
          const SizedBox(width: 8),
          WebButton(
            onTap: onNext,
            palette: p,
            brand: true,
            tooltip: bar.last ? 'Último split: termina Ponerse al día' : 'Pasar al siguiente split',
            radius: 12,
            lip: 2,
            padding: const EdgeInsets.symmetric(horizontal: 18),
            child: Text(bar.next, style: const TextStyle(fontFamily: Orbita.sans, fontSize: 15, fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );
  }
}
