import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/api/api_client.dart';
import '../../core/api/api_errors.dart';
import '../../core/connection.dart';
import '../../core/locator.dart';
import '../../ui/palettes.dart';
import '../../ui/theme.dart';
import '../notifications/pane_guard.dart';
import 'desktop_api.dart';

/// Context Guard 3E for desktop panes (Terminal, Splits, Focus):
/// - Collapsed 28px top bar showing guard status, token count, and quick Handoff/Expand.
/// - Expanded danger veil (`>=220k` / `>=350k` / `sleep`) with:
///   * **Handoff v2** (`POST /api/session/handoff-terminate {session, pane, reopen: true, force}`)
///     with automatic double-click force confirmation when the backend returns HTTP `409`.
///   * **Terminar (`/exit`)** (`POST /api/session/exit-pane {closeTerminal: false}`).
///   * **Terminar y cerrar terminal** (2-click confirm, `POST /api/session/exit-pane {closeTerminal: true}`).
class ContextGuardBanner extends StatefulWidget {
  const ContextGuardBanner({
    super.key,
    required this.info,
    this.child,
    this.overlayOnly = false,
    this.barHeight = 28,
    this.onActionDone,
    this.holdFolded = false,
  });

  final PaneGuardInfo? info;
  final Widget? child;

  /// When true (or [child] is null), renders as a positioned per-split-pane
  /// overlay inside a [Stack]: while folded only the 28px bar occupies hit-test
  /// area so clicks below pass through to the terminal; while expanded the veil
  /// covers strictly this split pane's bounds.
  final bool overlayOnly;

  /// Height of the folded bar. A per-split overlay that sits on a tmux
  /// separator row passes one cell, so the bar covers no terminal text.
  final double barHeight;
  final VoidCallback? onActionDone;

  /// The agent of this pane is asking the person something: an urgent alert
  /// does not open its veil by itself (it would cover the question), and one
  /// that opened by itself folds. The bar stays, and the person can still
  /// open it by hand.
  final bool holdFolded;

  @override
  State<ContextGuardBanner> createState() => _ContextGuardBannerState();
}

class _ContextGuardBannerState extends State<ContextGuardBanner> {
  bool _expanded = false;

  /// The veil is open because the person opened it (not by an urgent alert).
  bool _openedByHand = false;
  String? _busy;
  bool _forceHandoffArmed = false;
  bool _confirmCloseArmed = false;

  /// The folded bar's «Terminar» sits right over the terminal: it asks for a
  /// second click before sending `/exit`, like «Cerrar» does.
  bool _quickExitArmed = false;
  Timer? _armReset;
  String? _feedback;
  bool _feedbackError = false;

  @override
  void initState() {
    super.initState();
    _expanded = !widget.holdFolded && (widget.info?.urgent ?? false);
    if (_expanded) _dropFocus();
  }

  /// The veil covers the chat: a caret left in its composer would keep the
  /// command list floating over the veil. Only a focus inside this pane.
  void _dropFocus() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_expanded) return;
      final FocusNode? focus = FocusManager.instance.primaryFocus;
      final BuildContext? at = focus?.context;
      if (focus == null || at == null) return;
      bool inside = false;
      at.visitAncestorElements((Element e) {
        if (!identical(e, context)) return true;
        inside = true;
        return false;
      });
      if (inside) focus.unfocus();
    });
  }

  @override
  void didUpdateWidget(ContextGuardBanner old) {
    super.didUpdateWidget(old);
    if (old.info?.session != widget.info?.session ||
        old.info?.pane != widget.info?.pane ||
        old.info?.eventKey != widget.info?.eventKey) {
      _expanded = !widget.holdFolded && (widget.info?.urgent ?? false);
      if (_expanded) _dropFocus();
      _openedByHand = false;
      _forceHandoffArmed = false;
      _confirmCloseArmed = false;
      _quickExitArmed = false;
      _feedback = null;
    } else if (widget.holdFolded && !old.holdFolded && _expanded && !_openedByHand && _busy == null) {
      // A question just opened under a veil nobody asked for: the question wins.
      _expanded = false;
    }
  }

  @override
  void dispose() {
    _armReset?.cancel();
    super.dispose();
  }

  void _armTimer(VoidCallback reset) {
    _armReset?.cancel();
    _armReset = Timer(const Duration(seconds: 8), () {
      if (mounted) setState(reset);
    });
  }

  Future<void> _handoff(PaneGuardInfo info) async {
    final ComandosApi? raw = sl.maybe<Connection>()?.api;
    if (raw == null || _busy != null) return;
    final bool force = _forceHandoffArmed;
    setState(() {
      _busy = 'handoff';
      _feedback = null;
    });
    try {
      final ApiResponse r = await DesktopApi(raw).handoffTerminateRaw(
        session: info.session,
        pane: info.pane,
        reopen: true,
        force: force,
      );
      if (!mounted) return;
      if (r.status == 409 && !force) {
        setState(() {
          _forceHandoffArmed = true;
          _feedback = 'El agente está trabajando (409). Pulsa de nuevo para forzar Handoff v2.';
          _feedbackError = true;
        });
        _armTimer(() => _forceHandoffArmed = false);
        return;
      }
      if (!r.ok) {
        final Object? err = r.map['error'];
        setState(() {
          _feedback = err is String && err.isNotEmpty ? err : 'No se pudo hacer Handoff (${r.status}).';
          _feedbackError = true;
        });
        return;
      }
      setState(() {
        _forceHandoffArmed = false;
        _expanded = false;
        _feedback = 'Handoff v2 listo · sesión limpia abierta.';
        _feedbackError = false;
      });
      widget.onActionDone?.call();
    } on ApiException catch (e) {
      if (mounted) {
        setState(() {
          _feedback = e.userMessage;
          _feedbackError = true;
        });
      }
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  Future<void> _exitPane(PaneGuardInfo info, {required bool closeTerminal}) async {
    final ComandosApi? raw = sl.maybe<Connection>()?.api;
    if (raw == null || _busy != null) return;
    if (closeTerminal && !_confirmCloseArmed) {
      setState(() => _confirmCloseArmed = true);
      _armTimer(() => _confirmCloseArmed = false);
      return;
    }
    setState(() {
      _busy = closeTerminal ? 'exit_close' : 'exit';
      _confirmCloseArmed = false;
      _feedback = null;
    });
    try {
      final Map<String, Object?> res = await DesktopApi(raw).exitPane(
        session: info.session,
        pane: info.pane,
        closeTerminal: closeTerminal,
      );
      if (!mounted) return;
      if (res['ok'] == false) {
        setState(() {
          _feedback = (res['error'] as String?) ?? 'No se pudo terminar el pane.';
          _feedbackError = true;
        });
      } else {
        setState(() {
          _expanded = false;
          _feedback = closeTerminal ? 'Sesión terminada y terminal cerrada.' : 'Sesión terminada (/exit).';
          _feedbackError = false;
        });
        widget.onActionDone?.call();
      }
    } on ApiException catch (e) {
      if (mounted) {
        setState(() {
          _feedback = e.userMessage;
          _feedbackError = true;
        });
      }
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final PaneGuardInfo? info = widget.info;
    final bool isOverlay = widget.overlayOnly || widget.child == null;
    if (info == null) {
      if (isOverlay) return widget.child ?? const SizedBox.shrink();
      // Same tree shape as with an alert, so the body keeps its state
      // (terminal scrollback, chat scroll and focus) when one comes or goes.
      return LayoutBuilder(
        builder: (BuildContext _, BoxConstraints _) => _frame(bar: const SizedBox.shrink()),
      );
    }
    final DesktopPalette pal = DesktopPalette.of(context);
    final Color accent = (info.urgent || info.sleepActive) ? pal.err : pal.waiting;
    final int tokK = info.tokens ~/ 1000;

    Widget buildCollapsedBar(double availWidth) {
      final double barH = widget.barHeight;
      // A bar squeezed onto a tmux separator row (one cell high).
      final bool slim = barH < 24;
      final bool compact = availWidth < 460;
      final bool ultraCompact = availWidth < 320;
      // Under 120 px the fixed pieces no longer fit: icon and expand key only.
      final bool micro = availWidth < 120;
      final String summary = info.sleepActive
          ? (compact ? '${info.pane} · sleep' : '${info.project} (${info.pane}) · sleep detectado')
          : compact
              ? '${info.pane.isNotEmpty ? '${info.pane} · ' : ''}${tokK}k (~${info.costMultiplier.toStringAsFixed(1)}×)'
              : '${info.project}${info.pane.isNotEmpty ? ' (${info.pane})' : ''} · ${tokK}k tokens (~${info.costMultiplier.toStringAsFixed(1)}×)';
      final String? feedback = _feedback;
      final Color feedbackInk = _feedbackError ? pal.err : pal.done;
      final double borderV = (isOverlay ? 1 : 0) + 1.2;
      final Widget alertIcon = Icon(
        info.urgent || info.sleepActive ? Icons.error_outline_rounded : Icons.warning_amber_rounded,
        size: slim ? 12 : 13.5,
        color: accent,
      );

      return Container(
        key: const ValueKey<String>('desktop-guard-bar'),
        constraints: BoxConstraints(minHeight: barH),
        decoration: BoxDecoration(
          color: isOverlay ? pal.panel2.withValues(alpha: 0.96) : accent.withValues(alpha: 0.14),
          border: Border(
            top: isOverlay ? BorderSide(color: accent.withValues(alpha: 0.55), width: 1) : BorderSide.none,
            left: isOverlay ? BorderSide(color: accent.withValues(alpha: 0.45), width: 1) : BorderSide.none,
            right: isOverlay ? BorderSide(color: accent.withValues(alpha: 0.45), width: 1) : BorderSide.none,
            bottom: BorderSide(color: accent.withValues(alpha: 0.78), width: 1.2),
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            SizedBox(
              height: barH - borderV,
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: micro ? 4 : (compact ? 8 : 12)),
                child: Row(
                  children: <Widget>[
                    if (micro)
                      Tooltip(message: feedback == null ? summary : '$summary · $feedback', child: alertIcon)
                    else
                      alertIcon,
                    if (micro)
                      const Spacer()
                    else ...<Widget>[
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          summary,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: Orbita.mono,
                            fontSize: compact ? 10 : 11,
                            fontWeight: FontWeight.w700,
                            color: accent,
                          ),
                        ),
                      ),
                      if (feedback != null && !compact)
                        Flexible(
                          child: Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: Text(
                              feedback,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontFamily: Orbita.sans, fontSize: 10, color: feedbackInk),
                            ),
                          ),
                        ),
                      _GuardKey(
                        key: const ValueKey<String>('desktop-guard-quick-handoff'),
                        label: _busy == 'handoff'
                            ? '…'
                            : (_forceHandoffArmed ? (compact ? 'Forzar' : 'Forzar Handoff') : 'Handoff'),
                        onTap: _busy != null ? null : () => unawaited(_handoff(info)),
                        fill: _forceHandoffArmed ? pal.err : accent,
                        ink: pal.onBrand,
                        weight: FontWeight.w800,
                        compact: compact,
                        slim: slim,
                      ),
                      if (!ultraCompact) ...<Widget>[
                        const SizedBox(width: 4),
                        _GuardKey(
                          key: const ValueKey<String>('desktop-guard-quick-exit'),
                          label: _quickExitArmed
                              ? (compact ? 'Sí, salir' : 'Confirmar salir')
                              : (compact ? 'Salir' : 'Terminar'),
                          onTap: _busy != null
                              ? null
                              : () {
                                  if (!_quickExitArmed) {
                                    setState(() => _quickExitArmed = true);
                                    _armTimer(() => _quickExitArmed = false);
                                    return;
                                  }
                                  setState(() => _quickExitArmed = false);
                                  unawaited(_exitPane(info, closeTerminal: false));
                                },
                          fill: _quickExitArmed ? pal.waiting.withValues(alpha: 0.22) : pal.panel2,
                          ink: pal.text,
                          border: _quickExitArmed ? pal.waiting : pal.line2,
                          weight: FontWeight.w600,
                          compact: compact,
                          slim: slim,
                        ),
                        const SizedBox(width: 4),
                        _GuardKey(
                          key: const ValueKey<String>('desktop-guard-quick-close'),
                          label: _confirmCloseArmed ? (compact ? 'Sí, cerrar' : 'Confirmar cierre') : 'Cerrar',
                          onTap: _busy != null ? null : () => unawaited(_exitPane(info, closeTerminal: true)),
                          fill: _confirmCloseArmed ? pal.err : pal.err.withValues(alpha: 0.14),
                          ink: _confirmCloseArmed ? pal.onBrand : pal.err,
                          border: pal.err.withValues(alpha: 0.55),
                          compact: compact,
                          slim: slim,
                        ),
                      ],
                      const SizedBox(width: 4),
                    ],
                    Tooltip(
                      message: _expanded ? 'Plegar Guard' : 'Expandir opciones Guard',
                      child: Material(
                        type: MaterialType.transparency,
                        child: InkWell(
                          key: const ValueKey<String>('desktop-guard-expand-btn'),
                          onTap: () {
                            setState(() {
                              _expanded = !_expanded;
                              _openedByHand = _expanded;
                            });
                            if (_expanded) _dropFocus();
                          },
                          borderRadius: BorderRadius.circular(5),
                          hoverColor: accent.withValues(alpha: 0.18),
                          focusColor: accent.withValues(alpha: 0.26),
                          child: Padding(
                            padding: EdgeInsets.all(slim ? 0 : 2),
                            child: Icon(
                              _expanded ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                              size: slim ? 14 : 16,
                              color: accent,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            // Narrow panes have no room for the result inline: it gets its own
            // line, whole (a 409 explains why the key now reads «Forzar»).
            if (feedback != null && compact && !micro)
              Material(
                type: MaterialType.transparency,
                child: InkWell(
                  key: const ValueKey<String>('desktop-guard-feedback'),
                  onTap: () => setState(() => _feedback = null),
                  hoverColor: feedbackInk.withValues(alpha: 0.10),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(8, 0, 8, 4),
                    child: Tooltip(
                      message: 'Clic para ocultar',
                      child: Text(
                        feedback,
                        style: TextStyle(
                          fontFamily: Orbita.sans,
                          fontSize: 11,
                          height: 1.3,
                          fontWeight: FontWeight.w600,
                          color: feedbackInk,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      );
    }

    final Widget veilBody = Container(
      key: const ValueKey<String>('desktop-guard-veil'),
      color: pal.bg.withValues(alpha: 0.86),
      alignment: Alignment.center,
      padding: const EdgeInsets.all(16),
      child: SingleChildScrollView(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: pal.panel2,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: accent, width: 1.8),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Text(
                  info.sleepActive
                      ? 'Proceso sleep activo (${info.pane})'
                      : 'Contexto en ${tokK}k tokens${info.pane.isNotEmpty ? ' · ${info.pane}' : ''}',
                  style: TextStyle(fontFamily: Orbita.mono, fontSize: 13, fontWeight: FontWeight.w800, color: accent),
                ),
                const SizedBox(height: 6),
                Text(
                  info.sleepActive
                      ? '${info.project} (${info.pane}) mantiene un proceso sleep activo. Libera este pane o ejecuta Handoff v2.'
                      : '${info.project}${info.pane.isNotEmpty ? ' (${info.pane})' : ''} reenvía ${tokK}k tokens por turno (~${info.costMultiplier.toStringAsFixed(1)}×).',
                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.text),
                ),
                if (_feedback != null) ...<Widget>[
                  const SizedBox(height: 8),
                  Text(
                    _feedback!,
                    style: TextStyle(
                      fontFamily: Orbita.sans,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: _feedbackError ? pal.err : pal.done,
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                FilledButton.icon(
                  key: const ValueKey<String>('desktop-guard-veil-handoff'),
                  onPressed: _busy != null ? null : () => unawaited(_handoff(info)),
                  style: FilledButton.styleFrom(
                    backgroundColor: _forceHandoffArmed ? pal.err : pal.brand,
                    foregroundColor: pal.onBrand,
                  ),
                  icon: const Icon(Icons.restart_alt_rounded, size: 16),
                  label: Text(
                    _busy == 'handoff'
                        ? 'Ejecutando Handoff v2…'
                        : (_forceHandoffArmed ? 'Forzar Handoff (409 · clic de nuevo)' : 'Handoff v2 (reabrir limpio)'),
                  ),
                ),
                const SizedBox(height: 6),
                OutlinedButton.icon(
                  key: const ValueKey<String>('desktop-guard-veil-exit'),
                  onPressed: _busy != null ? null : () => unawaited(_exitPane(info, closeTerminal: false)),
                  icon: Icon(Icons.power_settings_new_rounded, size: 16, color: pal.text),
                  label: Text('Terminar (/exit)', style: TextStyle(color: pal.text)),
                ),
                const SizedBox(height: 6),
                OutlinedButton.icon(
                  key: const ValueKey<String>('desktop-guard-veil-exit-close'),
                  onPressed: _busy != null ? null : () => unawaited(_exitPane(info, closeTerminal: true)),
                  style: OutlinedButton.styleFrom(
                    side: BorderSide(color: pal.err),
                    backgroundColor: _confirmCloseArmed ? pal.err : Colors.transparent,
                  ),
                  icon: Icon(Icons.close_rounded, size: 16, color: _confirmCloseArmed ? pal.onBrand : pal.err),
                  label: Text(
                    _confirmCloseArmed ? '¿Confirmar cerrar terminal?' : 'Terminar y cerrar terminal',
                    style: TextStyle(color: _confirmCloseArmed ? pal.onBrand : pal.err),
                  ),
                ),
                const SizedBox(height: 8),
                TextButton(
                  onPressed: () => setState(() => _expanded = false),
                  child: Text('Plegar arriba', style: TextStyle(color: pal.dim)),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    return LayoutBuilder(
      builder: (BuildContext _, BoxConstraints constraints) {
        final double availW = constraints.maxWidth.isFinite ? constraints.maxWidth : 600.0;
        final Widget collapsedBar = buildCollapsedBar(availW);

        if (isOverlay) {
          if (!_expanded) {
            // Only the bar occupies hit-test area; clicks below pass through to TerminalView.
            return Align(
              alignment: Alignment.topCenter,
              child: collapsedBar,
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              collapsedBar,
              Expanded(child: veilBody),
            ],
          );
        }

        return _frame(bar: collapsedBar, veil: _expanded ? veilBody : null);
      },
    );
  }

  /// Bar over the body, veil on top while expanded. Always a [Stack] over a
  /// [Column] with the body in the same slot: folding, expanding or losing the
  /// alert never remounts the body.
  Widget _frame({required Widget bar, Widget? veil}) {
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            bar,
            Expanded(child: widget.child!),
          ],
        ),
        if (veil != null)
          Positioned.fill(
            top: widget.barHeight,
            child: veil,
          ),
      ],
    );
  }
}

/// A key of the folded bar. A [Material] of its own, so hover, focus and the
/// press splash paint over its fill (an [InkWell] around an opaque box hid them).
class _GuardKey extends StatelessWidget {
  const _GuardKey({
    super.key,
    required this.label,
    required this.onTap,
    required this.fill,
    required this.ink,
    required this.compact,
    required this.slim,
    this.border,
    this.weight = FontWeight.w700,
  });

  final String label;
  final VoidCallback? onTap;
  final Color fill;
  final Color ink;
  final Color? border;
  final bool compact;
  final bool slim;
  final FontWeight weight;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: fill,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(5),
        side: border == null ? BorderSide.none : BorderSide(color: border!),
      ),
      child: InkWell(
        onTap: onTap,
        hoverColor: ink.withValues(alpha: 0.12),
        focusColor: ink.withValues(alpha: 0.20),
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: compact ? 4 : 8, vertical: slim ? 0 : 2),
          child: Text(
            label,
            style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, height: 1.2, fontWeight: weight, color: ink),
          ),
        ),
      ),
    );
  }
}
