import 'package:flutter/material.dart';

import '../notifications/handoff_controller.dart';
import '../notifications/handoff_progress_strip.dart';

/// The × of a split's sub-tab. It turns itself off (and says why) while that
/// pane has a handoff or an exit running: closing the split there would kill
/// the pane in the middle of the operation. It listens to its own pane only.
class SplitCloseKey extends StatelessWidget {
  const SplitCloseKey({
    super.key,
    required this.session,
    required this.pane,
    required this.color,
    required this.onClose,
    this.controller,
  });

  final String session;
  final String pane;
  final Color color;
  final VoidCallback onClose;
  final HandoffController? controller;

  static const String busyTip = 'Hay un handoff en curso en este panel: espera a que termine para cerrarlo';

  @override
  Widget build(BuildContext context) {
    return HandoffLock(
      session: session,
      pane: pane,
      controller: controller,
      builder: (BuildContext _, bool locked) => Tooltip(
        message: locked ? busyTip : 'Cerrar split',
        child: InkWell(
          key: ValueKey<String>('desktop-subtab-close-$pane'),
          onTap: locked ? null : onClose,
          borderRadius: BorderRadius.circular(4),
          child: SizedBox(
            width: 20,
            height: 20,
            child: Center(
              child: Icon(Icons.close_rounded, size: 12, color: locked ? color.withValues(alpha: 0.35) : color),
            ),
          ),
        ),
      ),
    );
  }
}
