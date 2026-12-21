import 'package:flutter/material.dart';

import '../../core/models/session_feed.dart';
import '../theme.dart';

/// Shared vector visual mapping for [GuardHealth] across session cards and the
/// unified 2B chat header chip. Strictly emoji-free.
class GuardVisual {
  const GuardVisual({
    required this.color,
    required this.icon,
    required this.label,
    required this.tooltip,
    required this.statusLabel,
  });

  final Color color;
  final IconData icon;
  final String label;
  final String tooltip;
  final String statusLabel;

  static const Color okGreen = Color(0xFF3FB950);

  static GuardVisual of(GuardHealth health) {
    final int tokK = health.tokens ~/ 1000;
    if (health.sleepActive) {
      return GuardVisual(
        color: Orbita.err,
        icon: Icons.error_outline_rounded,
        label: health.label.isNotEmpty ? health.label : 'sleep',
        tooltip: 'Alerta Guard · proceso sleep detectado',
        statusLabel: 'Proceso sleep detectado',
      );
    }
    if (health.isDanger) {
      return GuardVisual(
        color: Orbita.err,
        icon: Icons.error_outline_rounded,
        label: health.label.isNotEmpty ? health.label : '${tokK}k',
        tooltip: 'Alerta Guard · contexto crítico (${tokK}k tok)',
        statusLabel: 'Contexto crítico',
      );
    }
    if (health.isWarn) {
      return GuardVisual(
        color: Orbita.waiting,
        icon: Icons.warning_amber_rounded,
        label: health.label.isNotEmpty ? health.label : '${tokK}k',
        tooltip: 'Guard activo · contexto alto (${tokK}k tok)',
        statusLabel: 'Contexto alto',
      );
    }
    return GuardVisual(
      color: okGreen,
      icon: Icons.check_circle_outline,
      label: health.label.isNotEmpty ? health.label : 'OK',
      tooltip: health.tokens >= 1000
          ? 'Guard activo · sin sleep · ${tokK}k tok'
          : 'Guard activo · sin sleep',
      statusLabel: 'Guard activo',
    );
  }
}

/// Compact vector guard health badge shown on session cards.
/// Strictly emoji-free: uses Material vector icons + Orbita colors (green `#3FB950`,
/// amber `Orbita.waiting`, red `Orbita.err`).
class GuardHealthPill extends StatelessWidget {
  const GuardHealthPill({super.key, required this.health, this.compact = false});

  final GuardHealth health;
  final bool compact;

  static const Color okGreen = GuardVisual.okGreen;

  @override
  Widget build(BuildContext context) {
    final GuardVisual v = GuardVisual.of(health);
    return Tooltip(
      message: v.tooltip,
      child: Container(
        key: ValueKey<String>('guard-pill-${health.status}'),
        padding: EdgeInsets.symmetric(horizontal: compact ? 5 : 6, vertical: compact ? 1.5 : 2),
        decoration: BoxDecoration(
          color: v.color.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: v.color.withValues(alpha: 0.55)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(v.icon, size: compact ? 11 : 12, color: v.color),
            const SizedBox(width: 3),
            Text(
              v.label,
              style: TextStyle(
                fontFamily: Orbita.mono,
                fontSize: compact ? 9.5 : 10,
                fontWeight: FontWeight.w700,
                height: 1.1,
                color: v.color,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
