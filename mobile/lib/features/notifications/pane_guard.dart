import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/api/api_client.dart';
import '../../core/api/api_errors.dart';
import '../../core/connection.dart';
import '../../core/locator.dart';
import '../../core/models/session_feed.dart';
import '../../ui/theme.dart';
import '../../ui/web_kit.dart';

/// Computed pane-scoped guard alert state for **3E · Guardia de Pane plegable**.
@immutable
class PaneGuardInfo {
  const PaneGuardInfo({
    required this.session,
    required this.pane,
    required this.project,
    required this.tokens,
    required this.threshold,
    required this.sleepActive,
    required this.urgent,
    required this.critical,
    required this.eventKey,
    this.model = '',
    this.ignoredCount = 0,
    this.costMultiplier = 1.0,
  });

  final String session;
  final String pane;
  final String project;
  final String model;
  final int tokens;
  final int threshold;
  final bool sleepActive;

  /// True for `>=200k` or `sleep` (starts expanded as translucent veil over the pane).
  /// False for `>=120k` warning (starts folded as slim top bar inside the pane).
  final bool urgent;
  final bool critical;

  /// Changes on every new prompt alert (`eventId`) so a folded `>=200k` guard
  /// re-expands automatically on the next prompt.
  final String eventKey;
  final int ignoredCount;
  final double costMultiplier;

  double get saturationFraction => (tokens / 420000.0).clamp(0.0, 1.0);

  /// Derives the active pane-scoped guard info from matching feed alerts/warnings
  /// and live [GuardHealth]. Returns null when the pane is healthy (`OK`).
  static PaneGuardInfo? resolve({
    required String session,
    required String? pane,
    required String project,
    required GuardHealth guardHealth,
    List<ContextLimitAlert> alerts = const <ContextLimitAlert>[],
    List<ContextLimitAlert> warnings = const <ContextLimitAlert>[],
  }) {
    bool matches(ContextLimitAlert a) =>
        a.session == session && (pane == null || pane.isEmpty || a.pane == pane);

    ContextLimitAlert? matchedAlert;
    for (final ContextLimitAlert a in alerts) {
      if (matches(a)) {
        matchedAlert = a;
        break;
      }
    }
    ContextLimitAlert? matchedWarning;
    for (final ContextLimitAlert w in warnings) {
      if (matches(w)) {
        matchedWarning = w;
        break;
      }
    }

    final String effectivePane = (pane != null && pane.isNotEmpty)
        ? pane
        : (matchedAlert?.pane ?? matchedWarning?.pane ?? '');

    if (guardHealth.sleepActive) {
      final int tokens = guardHealth.tokens > (matchedAlert?.tokens ?? 0)
          ? guardHealth.tokens
          : (matchedAlert?.tokens ?? matchedWarning?.tokens ?? 0);
      return PaneGuardInfo(
        session: session,
        pane: effectivePane,
        project: matchedAlert?.project ?? matchedWarning?.project ?? project,
        model: matchedAlert?.model ?? matchedWarning?.model ?? '',
        tokens: tokens,
        threshold: matchedAlert?.threshold ?? 350000,
        sleepActive: true,
        urgent: true,
        critical: true,
        eventKey: 'sleep|$session|$effectivePane|${matchedAlert?.key ?? ''}',
        ignoredCount: matchedAlert?.ignoredCount ?? 0,
        costMultiplier: matchedAlert?.effectiveMultiplier ?? 1.0,
      );
    }

    if (matchedAlert != null) {
      return PaneGuardInfo(
        session: matchedAlert.session,
        pane: matchedAlert.pane,
        project: matchedAlert.project,
        model: matchedAlert.model,
        tokens: matchedAlert.tokens,
        threshold: matchedAlert.threshold,
        sleepActive: false,
        urgent: true,
        critical: matchedAlert.isCritical,
        eventKey: matchedAlert.key,
        ignoredCount: matchedAlert.ignoredCount,
        costMultiplier: matchedAlert.effectiveMultiplier,
      );
    }

    if (guardHealth.isDanger) {
      final int tokens = guardHealth.tokens >= 350000 ? guardHealth.tokens : 350000;
      final double mult = (((tokens / 100000.0).clamp(1.0, 99.0) * 10).round() / 10.0);
      return PaneGuardInfo(
        session: session,
        pane: effectivePane,
        project: matchedWarning?.project ?? project,
        model: matchedWarning?.model ?? '',
        tokens: tokens,
        threshold: 350000,
        sleepActive: false,
        urgent: true,
        critical: tokens >= 420000,
        eventKey: matchedWarning?.key ?? 'danger|$session|$effectivePane',
        ignoredCount: matchedWarning?.ignoredCount ?? 0,
        costMultiplier: matchedWarning?.effectiveMultiplier ?? mult,
      );
    }

    if (matchedWarning != null) {
      return PaneGuardInfo(
        session: matchedWarning.session,
        pane: matchedWarning.pane,
        project: matchedWarning.project,
        model: matchedWarning.model,
        tokens: matchedWarning.tokens,
        threshold: matchedWarning.threshold,
        sleepActive: false,
        urgent: matchedWarning.isHighOrCritical,
        critical: matchedWarning.isCritical,
        eventKey: matchedWarning.key,
        ignoredCount: matchedWarning.ignoredCount,
        costMultiplier: matchedWarning.effectiveMultiplier,
      );
    }

    if (guardHealth.isWarn) {
      final int tokens = guardHealth.tokens >= 220000 ? guardHealth.tokens : 220000;
      final double mult = (((tokens / 100000.0).clamp(1.0, 99.0) * 10).round() / 10.0);
      return PaneGuardInfo(
        session: session,
        pane: effectivePane,
        project: project,
        tokens: tokens,
        threshold: 350000,
        sleepActive: false,
        urgent: false,
        critical: false,
        eventKey: 'warn|$session|$effectivePane',
        costMultiplier: mult,
      );
    }

    return null;
  }
}

/// **3E · Guardia de Pane plegable**:
/// Scoped ONLY to the affected chat pane (`child`):
/// - When `>=200k` or `sleep`: translucent veil over ONLY that chat pane with a
///   «Ver chat (plegar arriba)» button that collapses it into a slim top bar
///   inside the pane, re-expanding on the next prompt ([promptEpoch] or new
///   [info.eventKey]).
/// - When `>=120k`: starts folded as the slim top bar inside the pane.
/// - Every action button («Handoff y abrir sesión limpia», «Terminar sesión»,
///   «Terminar y cerrar terminal» with 2-click inline micro-confirm) shows clear
///   loading + success/error feedback (never silent failures).
/// - Strictly emoji-free.
class PaneGuardOverlay extends StatefulWidget {
  const PaneGuardOverlay({
    super.key,
    required this.info,
    required this.child,
    this.promptEpoch = 0,
    this.api,
    this.onActionDone,
    this.onExpanded,
  });

  final PaneGuardInfo? info;
  final Widget child;

  /// Incremented by the chat composer whenever a new prompt is sent, causing a
  /// folded `>=200k` / `sleep` guard to re-expand automatically.
  final int promptEpoch;

  /// Optional override for tests (defaults to `sl.maybe<Connection>()?.api`).
  final ComandosApi? api;

  /// Called after a successful handoff/exit so the shell can refresh feed/tabs.
  final VoidCallback? onActionDone;

  /// The veil was opened over the pane (the chat drops its composer's focus).
  final VoidCallback? onExpanded;

  @override
  State<PaneGuardOverlay> createState() => _PaneGuardOverlayState();
}

class _PaneGuardOverlayState extends State<PaneGuardOverlay> {
  // Fold state keyed by `session|pane`, recording the eventKey + promptEpoch
  // at the moment the user folded it.
  final Map<String, ({bool folded, String eventKey, int promptEpoch})> _foldState =
      <String, ({bool folded, String eventKey, int promptEpoch})>{};

  String? _busyAction; // 'handoff' | 'exit' | 'exit_close'
  bool _confirmCloseArmed = false;
  Timer? _confirmResetTimer;
  String? _feedbackText;
  bool _feedbackError = false;

  String _paneKey(PaneGuardInfo info) => '${info.session}|${info.pane}';

  bool _isFolded(PaneGuardInfo info) {
    final String k = _paneKey(info);
    final ({bool folded, String eventKey, int promptEpoch})? saved = _foldState[k];
    if (saved == null) {
      // Non-blocking by default: never cover the screen with a modal veil automatically;
      // user can still expand manually or trigger Handoff from the slim top bar.
      return true;
    }
    return saved.folded;
  }

  void _setFolded(PaneGuardInfo info, bool folded) {
    _disarmConfirm();
    setState(() {
      _foldState[_paneKey(info)] = (
        folded: folded,
        eventKey: info.eventKey,
        promptEpoch: widget.promptEpoch,
      );
    });
    if (!folded) widget.onExpanded?.call();
  }

  @override
  void didUpdateWidget(PaneGuardOverlay old) {
    super.didUpdateWidget(old);
    final PaneGuardInfo? next = widget.info;
    if (next == null) {
      _disarmConfirm();
      return;
    }
    if (old.info?.session != next.session || old.info?.pane != next.pane) {
      _disarmConfirm();
      _feedbackText = null;
      _feedbackError = false;
    }
    // If promptEpoch increased or a brand-new eventKey arrived for an urgent pane,
    // clear its folded state so the veil re-expands cleanly.
    final String k = _paneKey(next);
    final ({bool folded, String eventKey, int promptEpoch})? saved = _foldState[k];
    if (next.urgent && saved != null && (saved.eventKey != next.eventKey || saved.promptEpoch != widget.promptEpoch)) {
      _foldState.remove(k);
    }
  }

  @override
  void dispose() {
    _confirmResetTimer?.cancel();
    super.dispose();
  }

  void _disarmConfirm() {
    _confirmResetTimer?.cancel();
    _confirmResetTimer = null;
    _confirmCloseArmed = false;
  }

  ComandosApi? _resolveApi() => widget.api ?? sl.maybe<Connection>()?.api;

  Future<void> _runAction({
    required String actionKey,
    required String successMessage,
    required Future<Map<String, Object?>> Function(ComandosApi api) run,
  }) async {
    if (_busyAction != null) return;
    _disarmConfirm();
    final ComandosApi? api = _resolveApi();
    if (api == null) {
      const String msg = 'Sin conexión con el servidor. Verifica tu vínculo.';
      setState(() {
        _feedbackText = msg;
        _feedbackError = true;
      });
      if (mounted) showWebToast(context, msg, error: true);
      return;
    }
    setState(() {
      _busyAction = actionKey;
      _feedbackText = null;
      _feedbackError = false;
    });
    try {
      final Map<String, Object?> res = await run(api);
      if (!mounted) return;
      if (res['ok'] == false) {
        final String err = (res['error'] as String?)?.trim().isNotEmpty == true
            ? res['error'] as String
            : 'No se pudo completar la acción.';
        setState(() {
          _feedbackText = err;
          _feedbackError = true;
        });
        showWebToast(context, err, error: true);
        return;
      }
      setState(() {
        _feedbackText = successMessage;
        _feedbackError = false;
      });
      showWebToast(context, successMessage);
      widget.onActionDone?.call();
    } on ApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _feedbackText = e.userMessage;
        _feedbackError = true;
      });
      showWebToast(context, e.userMessage, error: true);
    } catch (_) {
      if (!mounted) return;
      const String msg = 'No se pudo completar la acción de guardia.';
      setState(() {
        _feedbackText = msg;
        _feedbackError = true;
      });
      showWebToast(context, msg, error: true);
    } finally {
      if (mounted) setState(() => _busyAction = null);
    }
  }

  void _onTapExitClose(PaneGuardInfo info) {
    if (_busyAction != null) return;
    if (_confirmCloseArmed) {
      unawaited(_runAction(
        actionKey: 'exit_close',
        successMessage: 'Sesión terminada y terminal cerrada',
        run: (ComandosApi api) => api.exitPane(
          session: info.session,
          pane: info.pane,
          closeTerminal: true,
        ),
      ));
      return;
    }
    setState(() => _confirmCloseArmed = true);
    _confirmResetTimer?.cancel();
    _confirmResetTimer = Timer(const Duration(seconds: 5), () {
      if (mounted) setState(() => _confirmCloseArmed = false);
    });
  }

  Widget _btnContent({
    required bool busy,
    required String busyLabel,
    required String label,
    required IconData icon,
    required Color color,
  }) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      children: <Widget>[
        if (busy)
          SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: color))
        else
          Icon(icon, size: 15, color: color),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            busy ? busyLabel : label,
            textAlign: TextAlign.center,
            style: TextStyle(fontFamily: Orbita.mono, fontSize: 11.5, fontWeight: FontWeight.w700, color: color),
          ),
        ),
      ],
    );
  }

  Widget _buildFeedbackBanner() {
    final String? text = _feedbackText;
    if (text == null) return const SizedBox.shrink();
    final Color c = _feedbackError ? Orbita.err : Orbita.done;
    return Container(
      key: const ValueKey<String>('pane-guard-feedback'),
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: c.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: c.withValues(alpha: 0.55)),
      ),
      child: Row(
        children: <Widget>[
          Icon(_feedbackError ? Icons.error_outline_rounded : Icons.check_circle_outline, size: 15, color: c),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              text,
              style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, fontWeight: FontWeight.w600, color: c),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSlimBar(PaneGuardInfo info) {
    final Color accent = info.urgent ? Orbita.err : Orbita.waiting;
    final int tokK = info.tokens ~/ 1000;
    final bool busy = _busyAction != null;
    final String label = info.sleepActive
        ? 'Proceso sleep detectado'
        : '${tokK}k tok (~${info.costMultiplier.toStringAsFixed(1)}×) · ${info.urgent ? 'contexto crítico' : 'haz handoff antes de 200k'}';
    return Container(
      key: const ValueKey<String>('pane-guard-bar'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.13),
        border: Border(bottom: BorderSide(color: accent.withValues(alpha: 0.75), width: 1.5)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                info.urgent ? Icons.error_outline_rounded : Icons.warning_amber_rounded,
                size: 16,
                color: accent,
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w700, color: accent),
                ),
              ),
              const SizedBox(width: 6),
              WebButton(
                key: const ValueKey<String>('pane-guard-bar-handoff'),
                radius: 7,
                lip: 1,
                minHeight: 30,
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                face: accent,
                ink: Orbita.bg,
                onTap: busy
                    ? null
                    : () => unawaited(_runAction(
                          actionKey: 'handoff',
                          successMessage: 'Handoff guardado y sesión reiniciada limpia',
                          run: (ComandosApi api) => api.handoffTerminate(
                            session: info.session,
                            pane: info.pane,
                            reopen: true,
                          ),
                        )),
                child: _busyAction == 'handoff'
                    ? const SizedBox(
                        width: 12,
                        height: 12,
                        child: CircularProgressIndicator(strokeWidth: 2, color: Orbita.bg),
                      )
                    : const Text(
                        'Handoff',
                        style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, fontWeight: FontWeight.w800, color: Orbita.bg),
                      ),
              ),
              const SizedBox(width: 5),
              WebButton(
                key: const ValueKey<String>('pane-guard-expand'),
                tooltip: 'Expandir guardia del pane',
                radius: 7,
                lip: 1,
                minHeight: 30,
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
                face: Orbita.panel,
                ink: Orbita.text,
                onTap: () => _setFolded(info, false),
                child: const Icon(Icons.expand_more_rounded, size: 16, color: Orbita.text),
              ),
            ],
          ),
          _buildFeedbackBanner(),
        ],
      ),
    );
  }

  Widget _buildVeil(PaneGuardInfo info) {
    final Color accent = info.urgent ? Orbita.err : Orbita.waiting;
    final int tokK = info.tokens ~/ 1000;
    final bool busy = _busyAction != null;
    final String badgeText = info.sleepActive
        ? 'SLEEP DETECTADO'
        : (info.critical ? 'CRÍTICO' : (info.urgent ? 'ALTO COSTO' : 'CONTEXTO ALTO'));
    final String titleText = info.sleepActive
        ? 'Proceso sleep activo en este pane'
        : 'Contexto en ${tokK}k tokens';
    final String modelSuffix = info.model.isEmpty ? '' : ' (${info.model})';
    final String detailText = info.sleepActive
        ? '${info.project}$modelSuffix mantiene un proceso sleep activo. Libera la sesión o haz Handoff.'
        : '${info.project}$modelSuffix reenvía ${tokK}k tokens en cada turno (~${info.costMultiplier.toStringAsFixed(1)}× más caro). Haz Handoff ahora.';

    return Positioned.fill(
      child: Container(
        key: const ValueKey<String>('pane-guard-veil'),
        color: Orbita.bg.withValues(alpha: 0.84),
        alignment: Alignment.center,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: SingleChildScrollView(
          child: Container(
            constraints: const BoxConstraints(maxWidth: 430),
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
            decoration: BoxDecoration(
              color: Orbita.panel2,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: accent, width: 2),
              boxShadow: <BoxShadow>[
                BoxShadow(
                  color: accent.withValues(alpha: 0.24),
                  blurRadius: 32,
                  offset: const Offset(0, 12),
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
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Icon(
                            info.urgent ? Icons.error_outline_rounded : Icons.warning_amber_rounded,
                            size: 12,
                            color: accent,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            badgeText,
                            style: TextStyle(
                              fontFamily: Orbita.mono,
                              fontSize: 10,
                              fontWeight: FontWeight.w800,
                              letterSpacing: 0.5,
                              color: accent,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (info.ignoredCount > 0)
                      Container(
                        key: const ValueKey<String>('pane-guard-ignored-pill'),
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          color: Orbita.err.withValues(alpha: 0.16),
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(color: Orbita.err),
                        ),
                        child: Text(
                          info.ignoredCount == 1
                              ? 'Ignorado 1 vez'
                              : 'Ignorado ${info.ignoredCount} veces',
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
                const SizedBox(height: 8),
                Text(
                  titleText,
                  style: TextStyle(
                    fontFamily: Orbita.mono,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w800,
                    color: accent,
                  ),
                ),
                if (!info.sleepActive || info.tokens > 0) ...<Widget>[
                  const SizedBox(height: 7),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(999),
                    child: LinearProgressIndicator(
                      key: const ValueKey<String>('pane-guard-progress'),
                      value: info.saturationFraction,
                      minHeight: 6,
                      backgroundColor: Orbita.bg,
                      valueColor: AlwaysStoppedAnimation<Color>(accent),
                    ),
                  ),
                  const SizedBox(height: 4),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: <Widget>[
                      Text(
                        '${info.session} ${info.pane}'.trim(),
                        style: const TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: Orbita.dim),
                      ),
                      Text(
                        '${tokK}k / 250k · ~${info.costMultiplier.toStringAsFixed(1)}×',
                        style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, fontWeight: FontWeight.w700, color: accent),
                      ),
                    ],
                  ),
                ],
                const SizedBox(height: 8),
                Text(
                  detailText,
                  style: const TextStyle(fontFamily: Orbita.sans, fontSize: 12, height: 1.4, color: Orbita.text),
                ),
                _buildFeedbackBanner(),
                const SizedBox(height: 10),
                WebButton(
                  key: const ValueKey<String>('pane-guard-handoff'),
                  radius: 8,
                  lip: 2,
                  minHeight: 38,
                  face: Orbita.brand,
                  ink: Orbita.onBrand,
                  onTap: busy
                      ? null
                      : () => unawaited(_runAction(
                            actionKey: 'handoff',
                            successMessage: 'Handoff guardado y sesión reiniciada limpia',
                            run: (ComandosApi api) => api.handoffTerminate(
                              session: info.session,
                              pane: info.pane,
                              reopen: true,
                            ),
                          )),
                  child: _btnContent(
                    busy: _busyAction == 'handoff',
                    busyLabel: 'Ejecutando handoff…',
                    label: 'Handoff y abrir sesión limpia',
                    icon: Icons.restart_alt_rounded,
                    color: Orbita.onBrand,
                  ),
                ),
                const SizedBox(height: 6),
                WebButton(
                  key: const ValueKey<String>('pane-guard-exit'),
                  radius: 8,
                  lip: 2,
                  minHeight: 38,
                  face: Orbita.panel,
                  ink: Orbita.text,
                  onTap: busy
                      ? null
                      : () => unawaited(_runAction(
                            actionKey: 'exit',
                            successMessage: 'Sesión terminada · terminal libre',
                            run: (ComandosApi api) => api.exitPane(
                              session: info.session,
                              pane: info.pane,
                              closeTerminal: false,
                            ),
                          )),
                  child: _btnContent(
                    busy: _busyAction == 'exit',
                    busyLabel: 'Terminando sesión…',
                    label: 'Terminar sesión',
                    icon: Icons.power_settings_new_rounded,
                    color: Orbita.text,
                  ),
                ),
                const SizedBox(height: 6),
                WebButton(
                  key: const ValueKey<String>('pane-guard-exit-close'),
                  radius: 8,
                  lip: 2,
                  minHeight: 38,
                  face: _confirmCloseArmed ? Orbita.err : Orbita.panel,
                  ink: _confirmCloseArmed ? Orbita.bg : Orbita.err,
                  onTap: busy ? null : () => _onTapExitClose(info),
                  child: _btnContent(
                    busy: _busyAction == 'exit_close',
                    busyLabel: 'Cerrando terminal…',
                    label: _confirmCloseArmed ? '¿Cerrar terminal? Confirmar' : 'Terminar y cerrar terminal',
                    icon: Icons.close_rounded,
                    color: _confirmCloseArmed ? Orbita.bg : Orbita.err,
                  ),
                ),
                const SizedBox(height: 7),
                WebButton(
                  key: const ValueKey<String>('pane-guard-fold'),
                  radius: 8,
                  lip: 1,
                  minHeight: 36,
                  face: Orbita.bg,
                  ink: Orbita.dim,
                  onTap: busy ? null : () => _setFolded(info, true),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: <Widget>[
                      Icon(Icons.keyboard_arrow_up_rounded, size: 17, color: Orbita.dim),
                      SizedBox(width: 4),
                      Text(
                        'Ver chat (plegar arriba)',
                        style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w600, color: Orbita.dim),
                      ),
                    ],
                  ),
                ),
                if (info.urgent) ...<Widget>[
                  const SizedBox(height: 5),
                  const Text(
                    'Volverá a desplegarse en el siguiente prompt si sigue en límite',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 10.5, color: Orbita.faint),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final PaneGuardInfo? info = widget.info;
    if (info == null) return widget.child;
    final bool folded = _isFolded(info);
    if (folded) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _buildSlimBar(info),
          Expanded(child: widget.child),
        ],
      );
    }
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        widget.child,
        _buildVeil(info),
      ],
    );
  }
}
