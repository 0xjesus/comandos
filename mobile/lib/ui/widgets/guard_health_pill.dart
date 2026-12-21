import 'package:flutter/material.dart';

import '../../core/models/session_feed.dart';
import '../theme.dart';

/// Compact vector guard health badge shown on every terminal header and session card.
/// Strictly emoji-free: uses Material vector icons + Orbita colors (green `#3FB950`,
/// amber `Orbita.waiting`, red `Orbita.err`).
class GuardHealthPill extends StatelessWidget {
  const GuardHealthPill({super.key, required this.health, this.compact = false});

  final GuardHealth health;
  final bool compact;

  static const Color okGreen = Color(0xFF3FB950);

  @override
  Widget build(BuildContext context) {
    final Color color;
    final IconData icon;
    if (health.isDanger) {
      color = Orbita.err;
      icon = Icons.error_outline_rounded;
    } else if (health.isWarn) {
      color = Orbita.waiting;
      icon = Icons.warning_amber_rounded;
    } else {
      color = okGreen;
      icon = Icons.check_circle_outline;
    }
    final int tokK = health.tokens ~/ 1000;
    final String tip = health.sleepActive
        ? 'Alerta Guard · proceso sleep detectado'
        : health.isDanger
            ? 'Alerta Guard · contexto crítico (${tokK}k tok)'
            : health.isWarn
                ? 'Guard activo · contexto alto (${tokK}k tok)'
                : health.tokens >= 1000
                    ? 'Guard activo · sin sleep · ${tokK}k tok'
                    : 'Guard activo · sin sleep';
    return Tooltip(
      message: tip,
      child: Container(
        key: ValueKey<String>('guard-pill-${health.status}'),
        padding: EdgeInsets.symmetric(horizontal: compact ? 5 : 6, vertical: compact ? 1.5 : 2),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: color.withValues(alpha: 0.55)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(icon, size: compact ? 11 : 12, color: color),
            const SizedBox(width: 3),
            Text(
              health.label,
              style: TextStyle(
                fontFamily: Orbita.mono,
                fontSize: compact ? 9.5 : 10,
                fontWeight: FontWeight.w700,
                height: 1.1,
                color: color,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
