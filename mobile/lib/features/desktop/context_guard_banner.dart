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
    required this.child,
    this.onActionDone,
  });

  final PaneGuardInfo? info;
  final Widget child;
  final VoidCallback? onActionDone;

  @override
  State<ContextGuardBanner> createState() => _ContextGuardBannerState();
}

class _ContextGuardBannerState extends State<ContextGuardBanner> {
  bool _expanded = false;
  String? _busy;
  bool _forceHandoffArmed = false;
  bool _confirmCloseArmed = false;
  Timer? _armReset;
  String? _feedback;
  bool _feedbackError = false;

  @override
  void initState() {
    super.initState();
    _expanded = widget.info?.urgent ?? false;
  }

  @override
  void didUpdateWidget(ContextGuardBanner old) {
    super.didUpdateWidget(old);
    if (old.info?.session != widget.info?.session ||
        old.info?.pane != widget.info?.pane ||
        old.info?.eventKey != widget.info?.eventKey) {
      _expanded = widget.info?.urgent ?? false;
      _forceHandoffArmed = false;
      _confirmCloseArmed = false;
      _feedback = null;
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
    if (info == null) return widget.child;
    final DesktopPalette pal = DesktopPalette.of(context);
    final Color accent = (info.urgent || info.sleepActive) ? pal.err : pal.waiting;
    final int tokK = info.tokens ~/ 1000;

    final Widget collapsedBar = Container(
      key: const ValueKey<String>('desktop-guard-bar'),
      height: 28,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.14),
        border: Border(bottom: BorderSide(color: accent.withValues(alpha: 0.7), width: 1.2)),
      ),
      child: Row(
        children: <Widget>[
          Icon(
            info.urgent || info.sleepActive ? Icons.error_outline_rounded : Icons.warning_amber_rounded,
            size: 14,
            color: accent,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              info.sleepActive
                  ? '${info.project} (${info.pane}) · sleep detectado'
                  : '${info.project}${info.pane.isNotEmpty ? ' (${info.pane})' : ''} · ${tokK}k tokens (~${info.costMultiplier.toStringAsFixed(1)}×)',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w700, color: accent),
            ),
          ),
          if (_feedback != null)
            Flexible(
              child: Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Text(
                  _feedback!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: Orbita.sans,
                    fontSize: 10.5,
                    color: _feedbackError ? pal.err : pal.done,
                  ),
                ),
              ),
            ),
          InkWell(
            key: const ValueKey<String>('desktop-guard-quick-handoff'),
            onTap: _busy != null ? null : () => unawaited(_handoff(info)),
            borderRadius: BorderRadius.circular(5),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              decoration: BoxDecoration(
                color: _forceHandoffArmed ? pal.err : accent,
                borderRadius: BorderRadius.circular(5),
              ),
              child: Text(
                _busy == 'handoff'
                    ? '…'
                    : (_forceHandoffArmed ? 'Forzar Handoff' : 'Handoff'),
                style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w800, color: pal.onBrand),
              ),
            ),
          ),
          const SizedBox(width: 5),
          InkWell(
            key: const ValueKey<String>('desktop-guard-quick-exit'),
            onTap: _busy != null ? null : () => unawaited(_exitPane(info, closeTerminal: false)),
            borderRadius: BorderRadius.circular(5),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              decoration: BoxDecoration(
                color: pal.panel2,
                borderRadius: BorderRadius.circular(5),
                border: Border.all(color: pal.line2),
              ),
              child: Text(
                'Terminar',
                style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w600, color: pal.text),
              ),
            ),
          ),
          const SizedBox(width: 5),
          InkWell(
            key: const ValueKey<String>('desktop-guard-quick-close'),
            onTap: _busy != null ? null : () => unawaited(_exitPane(info, closeTerminal: true)),
            borderRadius: BorderRadius.circular(5),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              decoration: BoxDecoration(
                color: _confirmCloseArmed ? pal.err : pal.err.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(5),
                border: Border.all(color: pal.err.withValues(alpha: 0.55)),
              ),
              child: Text(
                _confirmCloseArmed ? 'Sí, cerrar' : 'Cerrar',
                style: TextStyle(
                  fontFamily: Orbita.mono,
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                  color: _confirmCloseArmed ? pal.onBrand : pal.err,
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          Tooltip(
            message: _expanded ? 'Plegar Guard' : 'Expandir opciones Guard',
            child: InkWell(
              key: const ValueKey<String>('desktop-guard-expand-btn'),
              onTap: () => setState(() => _expanded = !_expanded),
              borderRadius: BorderRadius.circular(5),
              child: Padding(
                padding: const EdgeInsets.all(2),
                child: Icon(_expanded ? Icons.expand_less_rounded : Icons.expand_more_rounded, size: 16, color: accent),
              ),
            ),
          ),
        ],
      ),
    );

    if (!_expanded) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          collapsedBar,
          Expanded(child: widget.child),
        ],
      );
    }

    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            collapsedBar,
            Expanded(child: widget.child),
          ],
        ),
        Positioned.fill(
          top: 28,
          child: Container(
            key: const ValueKey<String>('desktop-guard-veil'),
            color: pal.bg.withValues(alpha: 0.86),
            alignment: Alignment.center,
            padding: const EdgeInsets.all(20),
            child: SingleChildScrollView(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 440),
                child: Container(
                  padding: const EdgeInsets.all(16),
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
                        info.sleepActive ? 'Proceso sleep activo' : 'Contexto en ${tokK}k tokens',
                        style: TextStyle(fontFamily: Orbita.mono, fontSize: 14, fontWeight: FontWeight.w800, color: accent),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        info.sleepActive
                            ? '${info.project} mantiene un proceso sleep activo. Libera la sesión o ejecuta Handoff v2.'
                            : '${info.project} reenvía ${tokK}k tokens por turno (~${info.costMultiplier.toStringAsFixed(1)}×).',
                        style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, color: pal.text),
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
          ),
        ),
      ],
    );
  }
}
