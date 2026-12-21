import 'package:flutter/material.dart';

import '../../core/models/session_feed.dart';
import '../../ui/theme.dart';
import '../../ui/web_kit.dart';

/// User choice from the «Sesión cara (≥200k)» popup.
enum ContextLimitChoice {
  restartCleanWithHandoff,
  terminateWithHandoff,
  snooze50k,
}

/// Shows the sticky modal dialog for a ≥200k context-limit alert with the 3
/// handoff/snooze actions matching desktop (`cc-notifyd`) and web.
Future<ContextLimitChoice?> showContextLimitDialog(
  BuildContext context, {
  required ContextLimitAlert alert,
}) =>
    showDialog<ContextLimitChoice>(
      context: context,
      barrierDismissible: false,
      barrierColor: const Color(0x8C000000),
      builder: (BuildContext ctx) => ContextLimitDialog(alert: alert),
    );

/// Sticky Orbita-styled modal for `context_limit` alerts.
class ContextLimitDialog extends StatelessWidget {
  const ContextLimitDialog({super.key, required this.alert});

  final ContextLimitAlert alert;

  @override
  Widget build(BuildContext context) {
    final int thresholdK = alert.threshold ~/ 1000;
    final int tokensK = alert.tokens ~/ 1000;
    final String modelSuffix = alert.model.isEmpty ? '' : ' · ${alert.model}';
    return Align(
      alignment: const Alignment(0, -.3),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Material(
          type: MaterialType.transparency,
          child: Container(
            constraints: const BoxConstraints(maxWidth: 430),
            padding: const EdgeInsets.fromLTRB(22, 20, 22, 20),
            decoration: BoxDecoration(
              color: Orbita.panel2,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: Orbita.waiting),
              boxShadow: const <BoxShadow>[
                BoxShadow(color: Color(0x80000000), blurRadius: 48, offset: Offset(0, 16)),
              ],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        'Sesión cara (≥${thresholdK}k)',
                        style: const TextStyle(
                          fontFamily: Orbita.mono,
                          fontSize: 13,
                          fontWeight: FontWeight.w800,
                          color: Orbita.waiting,
                        ),
                      ),
                    ),
                    GestureDetector(
                      key: const ValueKey<String>('ctx-limit-close'),
                      onTap: () => Navigator.of(context).pop(),
                      child: const Padding(
                        padding: EdgeInsets.all(4),
                        child: Text(
                          '×',
                          style: TextStyle(fontSize: 18, color: Orbita.faint, height: 1),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  '${alert.project} lleva ${tokensK}k tokens$modelSuffix '
                  '(${alert.session} ${alert.pane}). '
                  'Reinicia limpia con Handoff para ahorrar cuota.',
                  style: const TextStyle(
                    fontFamily: Orbita.sans,
                    fontSize: 12.5,
                    height: 1.5,
                    color: Orbita.text,
                  ),
                ),
                const SizedBox(height: 16),
                WebButton(
                  key: const ValueKey<String>('ctx-limit-reopen'),
                  radius: 8,
                  lip: 2,
                  face: Orbita.brand,
                  ink: Orbita.bg,
                  onTap: () => Navigator.of(context).pop(ContextLimitChoice.restartCleanWithHandoff),
                  child: const Text(
                    'Reiniciar limpia con Handoff',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontFamily: Orbita.mono,
                      fontSize: 11.5,
                      fontWeight: FontWeight.w800,
                      color: Orbita.bg,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                WebButton(
                  key: const ValueKey<String>('ctx-limit-terminate'),
                  radius: 8,
                  lip: 2,
                  face: Orbita.panel,
                  ink: Orbita.text,
                  onTap: () => Navigator.of(context).pop(ContextLimitChoice.terminateWithHandoff),
                  child: const Text(
                    'Solo terminar con Handoff',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontFamily: Orbita.mono, fontSize: 11.5, fontWeight: FontWeight.w700),
                  ),
                ),
                const SizedBox(height: 8),
                WebButton(
                  key: const ValueKey<String>('ctx-limit-snooze'),
                  radius: 8,
                  lip: 1,
                  face: Orbita.panel2,
                  ink: Orbita.faint,
                  onTap: () => Navigator.of(context).pop(ContextLimitChoice.snooze50k),
                  child: const Text(
                    'Posponer +50k',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
