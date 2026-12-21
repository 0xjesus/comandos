import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/models/session_feed.dart';
import '../../ui/theme.dart';
import '../../ui/web_kit.dart';

export 'pane_guard.dart';

/// User choice from the incisive per-prompt `context_limit` popup.
enum ContextLimitChoice {
  restartCleanWithHandoff,
  terminateWithHandoff,
  exitAndCloseTerminal,
  ignoreThisPrompt,
}

/// Shows the non-dismissible modal dialog for a ≥200k context-limit alert with
/// the 3 handoff / 1-prompt-ignore actions matching desktop (`cc-notifyd`) and web.
Future<ContextLimitChoice?> showContextLimitDialog(
  BuildContext context, {
  required ContextLimitAlert alert,
}) =>
    showDialog<ContextLimitChoice>(
      context: context,
      barrierDismissible: false,
      barrierColor: const Color(0xAD000000),
      builder: (BuildContext ctx) => ContextLimitDialog(alert: alert),
    );

/// Incisive Orbita-styled modal for `context_limit` alerts:
/// - Wrapped in `PopScope(canPop: false)` (blocks Android Back).
/// - NO `×` close button.
/// - Visual saturation bar, severity pill, multiplier `~X.X×`, `Ignorado N veces`.
/// - 3-second anti-reflex countdown disabling «Ignorar SOLO este prompt».
class ContextLimitDialog extends StatefulWidget {
  const ContextLimitDialog({super.key, required this.alert});

  final ContextLimitAlert alert;

  @override
  State<ContextLimitDialog> createState() => _ContextLimitDialogState();
}

class _ContextLimitDialogState extends State<ContextLimitDialog> {
  Timer? _timer;
  Timer? _confirmResetTimer;
  bool _confirmCloseArmed = false;
  late int _remaining = widget.alert.ignoreCooldownSecs.clamp(1, 30);

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (Timer t) {
      if (!mounted) {
        t.cancel();
        return;
      }
      if (_remaining <= 1) {
        t.cancel();
        setState(() => _remaining = 0);
      } else {
        setState(() => _remaining -= 1);
      }
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _confirmResetTimer?.cancel();
    super.dispose();
  }

  void _onExitCloseTap() {
    if (_confirmCloseArmed) {
      _confirmResetTimer?.cancel();
      Navigator.of(context).pop(ContextLimitChoice.exitAndCloseTerminal);
      return;
    }
    setState(() => _confirmCloseArmed = true);
    _confirmResetTimer?.cancel();
    _confirmResetTimer = Timer(const Duration(seconds: 5), () {
      if (mounted) setState(() => _confirmCloseArmed = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final ContextLimitAlert alert = widget.alert;
    final int tokensK = alert.tokens ~/ 1000;
    final bool critical = alert.isCritical;
    final Color accent = critical ? Orbita.err : Orbita.waiting;
    final double mult = alert.effectiveMultiplier;
    final String modelSuffix = alert.model.isEmpty ? '' : ' (${alert.model})';
    final String badgeText = critical ? 'CRÍTICO' : 'ALTO COSTO';
    final String titleText = critical
        ? 'COSTO CRÍTICO · ${tokensK}k tokens'
        : 'SESIÓN QUEMANDO CUOTA · ${tokensK}k tokens';
    final String ignoreLabel = _remaining > 0
        ? 'Ignorar en ${_remaining}s…'
        : 'Ignorar SOLO este prompt';

    return PopScope(
      canPop: false,
      child: Align(
        alignment: const Alignment(0, -.25),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Material(
            type: MaterialType.transparency,
            child: Container(
              constraints: const BoxConstraints(maxWidth: 440),
              padding: const EdgeInsets.fromLTRB(20, 18, 20, 18),
              decoration: BoxDecoration(
                color: Orbita.panel2,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: accent, width: 2.5),
                boxShadow: <BoxShadow>[
                  BoxShadow(
                    color: critical ? const Color(0x4DFF5C6C) : const Color(0x8C000000),
                    blurRadius: 48,
                    offset: const Offset(0, 16),
                  ),
                ],
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          color: accent.withValues(alpha: 0.18),
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(color: accent),
                        ),
                        child: Text(
                          badgeText,
                          style: TextStyle(
                            fontFamily: Orbita.mono,
                            fontSize: 10,
                            fontWeight: FontWeight.w800,
                            letterSpacing: 0.6,
                            color: accent,
                          ),
                        ),
                      ),
                      if (alert.ignoredCount > 0)
                        Container(
                          key: const ValueKey<String>('ctx-limit-ignored-pill'),
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: Orbita.err.withValues(alpha: 0.18),
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(color: Orbita.err),
                          ),
                          child: Text(
                            alert.ignoredCount == 1
                                ? 'Ignorado 1 vez'
                                : 'Ignorado ${alert.ignoredCount} veces',
                            style: const TextStyle(
                              fontFamily: Orbita.mono,
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                              color: Orbita.err,
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Text(
                    titleText,
                    style: TextStyle(
                      fontFamily: Orbita.mono,
                      fontSize: 13.5,
                      fontWeight: FontWeight.w800,
                      color: accent,
                    ),
                  ),
                  const SizedBox(height: 10),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(999),
                    child: LinearProgressIndicator(
                      key: const ValueKey<String>('ctx-limit-progress'),
                      value: alert.saturationFraction,
                      minHeight: 8,
                      backgroundColor: Orbita.bg,
                      valueColor: AlwaysStoppedAnimation<Color>(accent),
                    ),
                  ),
                  const SizedBox(height: 5),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: <Widget>[
                      Text(
                        '${alert.session} ${alert.pane}',
                        style: const TextStyle(
                          fontFamily: Orbita.mono,
                          fontSize: 10.5,
                          color: Orbita.dim,
                        ),
                      ),
                      Text(
                        '${tokensK}k / 250k · ~${mult.toStringAsFixed(1)}×',
                        style: TextStyle(
                          fontFamily: Orbita.mono,
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: accent,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Text(
                    '${alert.project}$modelSuffix reenvía ${tokensK}k tokens en cada turno '
                    '(~${mult.toStringAsFixed(1)}× más caro). Haz Handoff ahora.',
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
                      'Reiniciar limpia con Handoff (0k)',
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
                    key: const ValueKey<String>('ctx-limit-exit-close'),
                    radius: 8,
                    lip: 2,
                    face: _confirmCloseArmed ? Orbita.err : Orbita.panel,
                    ink: _confirmCloseArmed ? Orbita.bg : Orbita.err,
                    onTap: _onExitCloseTap,
                    child: Text(
                      _confirmCloseArmed
                          ? '¿Cerrar terminal? Confirmar'
                          : 'Terminar sesión y cerrar terminal',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontFamily: Orbita.mono,
                        fontSize: 11.5,
                        fontWeight: _confirmCloseArmed ? FontWeight.w800 : FontWeight.w700,
                        color: _confirmCloseArmed ? Orbita.bg : Orbita.err,
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  WebButton(
                    key: const ValueKey<String>('ctx-limit-ignore'),
                    radius: 8,
                    lip: 1,
                    face: Orbita.panel2,
                    ink: _remaining > 0 ? Orbita.faint : Orbita.dim,
                    onTap: _remaining > 0
                        ? null
                        : () => Navigator.of(context).pop(ContextLimitChoice.ignoreThisPrompt),
                    child: Text(
                      ignoreLabel,
                      textAlign: TextAlign.center,
                      style: const TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w600),
                    ),
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'Volverá a salir en el siguiente prompt',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontFamily: Orbita.sans,
                      fontSize: 10.5,
                      color: Orbita.faint,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
