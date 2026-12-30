import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../ui/palettes.dart';
import '../../ui/theme.dart';
import '../notifications/handoff_controller.dart';
import '../notifications/handoff_job.dart';
import '../notifications/handoff_progress_strip.dart';
import '../notifications/pane_guard.dart';

/// Context Guard 3E for desktop panes (Terminal, Splits, Focus):
/// - Collapsed 28px top bar showing guard status, token count, and quick Handoff/Expand.
/// - Expanded danger veil (`>=220k` / `>=350k` / `sleep`) with:
///   * **Handoff v2** (`POST /api/session/handoff-terminate {session, pane, reopen: true, force}`).
///     The key reads «Forzar» only after a 409 `busy_children` of this very pane.
///   * **Terminar (`/exit`)** (`POST /api/session/exit-pane {closeTerminal: false}`).
///   * **Terminar y cerrar terminal** (2-click confirm, `POST /api/session/exit-pane {closeTerminal: true}`).
///
/// The requests and their state belong to [HandoffController], keyed by
/// `session|pane`: this widget only listens to its pane. While that pane has a
/// job running every key here is off and the progress strip shows; the strip
/// also shows with no alert at all ([info] null) when [session] and [pane]
/// say which pane this is.
class ContextGuardBanner extends StatefulWidget {
  const ContextGuardBanner({
    super.key,
    required this.info,
    this.child,
    this.overlayOnly = false,
    this.barHeight = 28,
    this.onActionDone,
    this.holdFolded = false,
    this.session,
    this.pane,
    this.pinBody = false,
    this.handoff,
  });

  final PaneGuardInfo? info;
  final Widget? child;

  /// The pane this banner stands for. Only read while [info] is null or names
  /// no pane: an alert carries its own.
  final String? session;
  final String? pane;

  /// The body is a terminal: the progress strip is painted over its top edge
  /// instead of pushing it, so a handoff never resizes the terminal.
  final bool pinBody;

  /// Defaults to [HandoffController.shared].
  final HandoffController? handoff;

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

  /// Remembers `session|pane|eventKey` pairs that the user explicitly folded
  /// via «Plegar arriba» or the chevron so switching between Chat and Terminal
  /// does not pop the danger veil back in their face.
  static final Set<String> _foldedByUser = <String>{};

  @visibleForTesting
  static void resetFoldedForTest() => _foldedByUser.clear();

  static String? _foldKeyFor(PaneGuardInfo? info, String session, String pane) {
    if (info == null) return null;
    final String s = info.session.isNotEmpty ? info.session : session;
    final String p = info.pane.isNotEmpty ? info.pane : pane;
    return '$s|$p|${info.eventKey}';
  }

  @override
  State<ContextGuardBanner> createState() => _ContextGuardBannerState();
}

class _ContextGuardBannerState extends State<ContextGuardBanner> {
  bool _expanded = false;

  /// The veil is open because the person opened it (not by an urgent alert).
  bool _openedByHand = false;
  bool _confirmCloseArmed = false;

  /// The folded bar's «Terminar» sits right over the terminal: it asks for a
  /// second click before sending `/exit`, like «Cerrar» does.
  bool _quickExitArmed = false;
  Timer? _armReset;

  HandoffController? _controller;
  ValueListenable<HandoffJob?>? _jobs;

  /// The job of this pane, as its controller last told.
  HandoffJob? _job;

  /// The alert went away while this pane's job was running: the room of its
  /// bar is kept until the job ends.
  bool _holdBarRoom = false;

  String get _session {
    final String? s = widget.info?.session;
    return s != null && s.isNotEmpty ? s : (widget.session ?? '');
  }

  String get _pane {
    final String? p = widget.info?.pane;
    return p != null && p.isNotEmpty ? p : (widget.pane ?? '');
  }

  String? get _foldKey => ContextGuardBanner._foldKeyFor(widget.info, _session, _pane);

  bool _shouldAutoExpand(PaneGuardInfo? info) {
    if (widget.holdFolded || !(info?.urgent ?? false)) return false;
    final String? k = ContextGuardBanner._foldKeyFor(info, _session, _pane);
    return k == null || !ContextGuardBanner._foldedByUser.contains(k);
  }

  void _setExpandedByUser(bool next) {
    final String? k = _foldKey;
    if (k != null) {
      if (next) {
        ContextGuardBanner._foldedByUser.remove(k);
      } else {
        ContextGuardBanner._foldedByUser.add(k);
      }
    }
    setState(() {
      _expanded = next;
      _openedByHand = next;
    });
    if (next) _dropFocus();
  }

  @override
  void initState() {
    super.initState();
    _expanded = _shouldAutoExpand(widget.info);
    if (_expanded) _dropFocus();
    _bind();
  }

  /// Listens to this pane's job, and to nothing else.
  void _bind() {
    final HandoffController controller = widget.handoff ?? HandoffController.shared;
    final ValueListenable<HandoffJob?> jobs = controller.listenableFor(_session, _pane);
    if (identical(jobs, _jobs)) return;
    _jobs?.removeListener(_onJob);
    _controller = controller;
    _jobs = jobs..addListener(_onJob);
    _job = jobs.value;
  }

  void _onJob() {
    if (!mounted) return;
    final HandoffJob? prev = _job;
    final HandoffJob? next = _jobs?.value;
    setState(() {
      _job = next;
      if (!(next?.isActive ?? false)) _holdBarRoom = false;
      // One confirmation at a time: «Forzar» on offer disarms the other two.
      if (next != null && next.forceOffered && !(prev?.forceOffered ?? false)) _disarm();
    });
    if (next != null && next.isDone && !(prev?.isDone ?? false)) widget.onActionDone?.call();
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
    _bind();
    if (widget.info != null) {
      _holdBarRoom = false;
    } else if (old.info != null && (_job?.isActive ?? false)) {
      _holdBarRoom = true;
    }
    if (old.info?.session != widget.info?.session ||
        old.info?.pane != widget.info?.pane ||
        old.info?.eventKey != widget.info?.eventKey) {
      _expanded = _shouldAutoExpand(widget.info);
      if (_expanded) _dropFocus();
      _openedByHand = false;
      _disarm();
    } else if (widget.holdFolded && !old.holdFolded && _expanded && !_openedByHand && !(_job?.isActive ?? false)) {
      // A question just opened under a veil nobody asked for: the question wins.
      _expanded = false;
    }
  }

  @override
  void dispose() {
    _jobs?.removeListener(_onJob);
    _armReset?.cancel();
    super.dispose();
  }

  void _disarm() {
    _armReset?.cancel();
    _armReset = null;
    _quickExitArmed = false;
    _confirmCloseArmed = false;
  }

  /// Arms one confirmation and disarms every other one of this pane (the
  /// «Forzar» offer too): a single timer can only watch a single arming.
  void _arm({bool quickExit = false, bool close = false}) {
    _controller?.disarmForce(_session, _pane);
    _armReset?.cancel();
    setState(() {
      _quickExitArmed = quickExit;
      _confirmCloseArmed = close;
    });
    _armReset = Timer(const Duration(seconds: 8), () {
      _armReset = null;
      if (mounted) setState(_disarm);
    });
  }

  Future<void> _handoff() async {
    final HandoffController? controller = _controller;
    final String session = _session;
    final String pane = _pane;
    if (controller == null || (_job?.isActive ?? false)) return;
    setState(_disarm);
    // «Forzar» comes from this pane's own state; the controller sends it only
    // while that offer stands.
    final HandoffStartResult r = await controller.start(
      session,
      pane,
      reopen: true,
      force: _job?.forceOffered ?? false,
    );
    // The answer is already where it belongs (the pane it left for). Here it
    // only folds the veil, and only if this is still that pane.
    if (!mounted || session != _session || pane != _pane) return;
    if (r.accepted && _expanded) setState(() => _expanded = false);
  }

  Future<void> _exitPane({required bool closeTerminal}) async {
    final HandoffController? controller = _controller;
    final String session = _session;
    final String pane = _pane;
    if (controller == null || (_job?.isActive ?? false)) return;
    if (closeTerminal && !_confirmCloseArmed) {
      _arm(close: true);
      return;
    }
    setState(_disarm);
    final HandoffExitResult r = await controller.exitPane(session, pane, closeTerminal: closeTerminal);
    if (!mounted || session != _session || pane != _pane) return;
    if (r.ok && _expanded) setState(() => _expanded = false);
  }

  @override
  Widget build(BuildContext context) {
    final PaneGuardInfo? info = widget.info;
    final bool isOverlay = widget.overlayOnly || widget.child == null;
    final HandoffJob? job = _job;
    final HandoffController? controller = _controller;
    // The strip of this pane's job. It shows with or without an alert.
    final Widget? strip = job == null || controller == null
        ? null
        : HandoffProgressStrip.of(
            controller,
            job,
            key: ValueKey<String>('handoff-strip:${job.key}'),
            palette: DesktopPalette.of(context),
            dense: true,
            // «Handoff» is on this bar only while there is an alert.
            forceHint: info != null,
          );
    if (info == null) {
      if (isOverlay) {
        return widget.child ??
            (strip == null ? const SizedBox.shrink() : Align(alignment: Alignment.topCenter, child: strip));
      }
      // Same tree shape as with an alert, so the body keeps its state
      // (terminal scrollback, chat scroll and focus) when one comes or goes.
      return LayoutBuilder(
        builder: (BuildContext _, BoxConstraints box) {
          // Never taller than most of the pane: a long cause scrolls inside.
          final double room = box.maxHeight.isFinite ? box.maxHeight * 0.7 : 240.0;
          final Widget? fitted = strip == null || room < 24
              ? null
              : ConstrainedBox(constraints: BoxConstraints(maxHeight: room), child: strip);
          // The alert was withdrawn while its pane's job runs: its bar's
          // room stays until the job ends, so the terminal is not resized
          // (rows of the PTY coming and going) in the middle of it.
          final bool gap = _holdBarRoom && (job?.isActive ?? false);
          return widget.pinBody
              ? _frame(
                  bar: gap
                      ? SizedBox(
                          key: const ValueKey<String>('desktop-guard-bar-room'),
                          height: widget.barHeight,
                          child: ColoredBox(color: DesktopPalette.of(context).panel2),
                        )
                      : const SizedBox.shrink(),
                  pinned: fitted,
                )
              : _frame(bar: fitted ?? const SizedBox.shrink());
        },
      );
    }
    final DesktopPalette pal = DesktopPalette.of(context);
    // Work in course on this pane: every key that starts another is off.
    final bool locked = job?.isActive ?? false;
    final bool force = job?.forceOffered ?? false;
    final bool handoffRunning = locked && !job!.isExit;
    final Color accent = (info.urgent || info.sleepActive) ? pal.err : pal.waiting;
    final int tokK = info.tokens ~/ 1000;

    Widget buildCollapsedBar(double availWidth, Widget? stripInBar) {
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
                      Tooltip(message: job == null ? summary : '$summary · ${job.phaseLabel}', child: alertIcon)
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
                      _GuardKey(
                        key: const ValueKey<String>('desktop-guard-quick-handoff'),
                        label: handoffRunning ? '…' : (force ? (compact ? 'Forzar' : 'Forzar Handoff') : 'Handoff'),
                        onTap: locked ? null : () => unawaited(_handoff()),
                        fill: force ? pal.err : accent,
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
                          onTap: locked
                              ? null
                              : () {
                                  if (!_quickExitArmed) {
                                    _arm(quickExit: true);
                                    return;
                                  }
                                  unawaited(_exitPane(closeTerminal: false));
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
                          onTap: locked ? null : () => unawaited(_exitPane(closeTerminal: true)),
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
                          onTap: () => _setExpandedByUser(!_expanded),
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
            // The pane's job, whole, under the bar's row: phase, steps and,
            // on error, the cause with its keys (a 409 `busy_children` says
            // why the key now reads «Forzar»).
            ?stripInBar,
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
                if (strip != null && _expanded) ...<Widget>[
                  const SizedBox(height: 8),
                  ClipRRect(borderRadius: BorderRadius.circular(8), child: strip),
                ],
                const SizedBox(height: 12),
                FilledButton.icon(
                  key: const ValueKey<String>('desktop-guard-veil-handoff'),
                  onPressed: locked ? null : () => unawaited(_handoff()),
                  style: FilledButton.styleFrom(
                    backgroundColor: force ? pal.err : pal.brand,
                    foregroundColor: pal.onBrand,
                  ),
                  icon: const Icon(Icons.restart_alt_rounded, size: 16),
                  label: Text(
                    handoffRunning
                        ? 'Ejecutando Handoff v2…'
                        : (force ? 'Forzar Handoff (tareas activas · clic de nuevo)' : 'Handoff v2 (reabrir limpio)'),
                  ),
                ),
                const SizedBox(height: 6),
                OutlinedButton.icon(
                  key: const ValueKey<String>('desktop-guard-veil-exit'),
                  onPressed: locked ? null : () => unawaited(_exitPane(closeTerminal: false)),
                  icon: Icon(Icons.power_settings_new_rounded, size: 16, color: pal.text),
                  label: Text('Terminar (/exit)', style: TextStyle(color: pal.text)),
                ),
                const SizedBox(height: 6),
                OutlinedButton.icon(
                  key: const ValueKey<String>('desktop-guard-veil-exit-close'),
                  onPressed: locked ? null : () => unawaited(_exitPane(closeTerminal: true)),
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
                  onPressed: () => _setExpandedByUser(false),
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
        // Folded, the strip hangs under the bar's row. Over a terminal body
        // it is painted on top instead (it must not resize the terminal);
        // expanded, it is inside the veil's card.
        final bool pinned = widget.pinBody && !isOverlay;
        // Never taller than most of the pane: a long cause scrolls inside.
        final double room = constraints.maxHeight.isFinite ? (constraints.maxHeight - widget.barHeight) * 0.7 : 240.0;
        final Widget? foldedStrip = _expanded || availW < 120 || strip == null || room < 24
            ? null
            : ConstrainedBox(constraints: BoxConstraints(maxHeight: room), child: strip);
        final Widget collapsedBar = buildCollapsedBar(availW, pinned ? null : foldedStrip);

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

        return _frame(
          bar: collapsedBar,
          veil: _expanded ? veilBody : null,
          pinned: pinned ? foldedStrip : null,
          pinnedTop: widget.barHeight,
        );
      },
    );
  }

  /// Bar over the body, veil on top while expanded. Always a [Stack] over a
  /// [Column] with the body in the same slot: folding, expanding or losing the
  /// alert never remounts the body.
  ///
  /// [pinned] is painted over the top of the body, under the bar: it never
  /// takes room from the body.
  Widget _frame({required Widget bar, Widget? veil, Widget? pinned, double pinnedTop = 0}) {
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
        if (pinned != null) Positioned(top: pinnedTop, left: 0, right: 0, child: pinned),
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
