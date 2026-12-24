import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../core/locator.dart';
import '../../core/polling/app_visibility.dart';
import '../../core/util/clock.dart';
import '../../ui/palettes.dart';
import '../../ui/theme.dart';
import 'handoff_controller.dart';
import 'handoff_job.dart';

/// Runs `retry`, `force_close` or `dismiss`. Null when it went through, else
/// what to tell the person.
typedef HandoffStripAction = Future<String?> Function(String action);

/// The compact progress strip of one pane's handoff (or exit) job: the steps
/// the server listed, the current phase in words, its note, the seconds it
/// has run, what was kept alive and, on error, the cause as the server wrote
/// it with the actions it allows.
///
/// It paints inside its own [RepaintBoundary], and its seconds clock only
/// exists while it is mounted, on screen (tickers on), the app is visible and
/// the job is running. Its keys stay in view whatever the length of the
/// cause: only the text above them scrolls.
class HandoffProgressStrip extends StatefulWidget {
  const HandoffProgressStrip({
    super.key,
    required this.job,
    this.palette,
    this.onAction,
    this.dense = false,
    this.maxHeight = 240,
    this.paneLabel,
    this.forceHint = false,
    this.now = systemNowMs,
    this.visibility,
  });

  /// The strip of [job] wired to [controller]: its keys act on that very job
  /// of that very pane.
  factory HandoffProgressStrip.of(
    HandoffController controller,
    HandoffJob job, {
    Key? key,
    DesktopPalette? palette,
    bool dense = false,
    double maxHeight = 240,
    String? paneLabel,
    bool forceHint = false,
  }) =>
      HandoffProgressStrip(
        key: key,
        job: job,
        palette: palette,
        dense: dense,
        maxHeight: maxHeight,
        paneLabel: paneLabel,
        forceHint: forceHint,
        onAction: (String action) => controller.act(job.session, job.pane, action, job.id),
      );

  /// The room a neighbour (the question dock of a phone) leaves a strip.
  static const double reserveHeight = 72;

  final HandoffJob job;

  /// The desktop theme to draw with. Null keeps the phone's fixed colours.
  final DesktopPalette? palette;
  final HandoffStripAction? onAction;

  /// Desktop bars: tighter keys and paddings.
  final bool dense;

  /// It never grows past this (nor past what its parent allows): a long cause
  /// scrolls inside instead of pushing the pane out or being cut.
  final double maxHeight;

  /// Names the pane in the title («Handoff · %3 · …») where the strip is not
  /// drawn inside that pane's own rectangle.
  final String? paneLabel;

  /// The surface around has a Handoff key that now reads «Forzar»: say so.
  /// Off where no such key exists (the hint would point at nothing).
  final bool forceHint;
  final NowMs now;

  /// Defaults to the app's [AppVisibility].
  final ValueListenable<bool>? visibility;

  @override
  State<HandoffProgressStrip> createState() => _HandoffProgressStripState();
}

class _HandoffProgressStripState extends State<HandoffProgressStrip> {
  final ValueNotifier<int> _seconds = ValueNotifier<int>(0);
  Timer? _clock;
  ValueListenable<bool>? _visibility;
  bool _onScreen = true;

  /// The action in flight (its key dims and every key is off).
  String? _acting;
  String? _actionError;

  /// True while the seconds clock exists. For tests.
  @visibleForTesting
  bool get clockRunning => _clock != null;

  @override
  void initState() {
    super.initState();
    _visibility = widget.visibility ?? sl.maybe<AppVisibility>();
    _visibility?.addListener(_syncClock);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // A surface kept alive off screen turns its tickers off: no clock there.
    _onScreen = TickerMode.of(context);
    _syncClock();
  }

  @override
  void didUpdateWidget(HandoffProgressStrip old) {
    super.didUpdateWidget(old);
    if (old.visibility != widget.visibility) {
      _visibility?.removeListener(_syncClock);
      _visibility = widget.visibility ?? sl.maybe<AppVisibility>();
      _visibility?.addListener(_syncClock);
    }
    if (!identical(old.job, widget.job)) {
      if (old.job.id != widget.job.id || old.job.phase != widget.job.phase) _actionError = null;
      _syncClock();
    }
  }

  @override
  void dispose() {
    _visibility?.removeListener(_syncClock);
    _clock?.cancel();
    _clock = null;
    _seconds.dispose();
    super.dispose();
  }

  void _syncClock() {
    _seconds.value = widget.job.elapsedSeconds(widget.now());
    final bool run = widget.job.isActive && _onScreen && (_visibility?.value ?? true);
    if (run && _clock == null) {
      _clock = Timer.periodic(const Duration(seconds: 1), (_) {
        _seconds.value = widget.job.elapsedSeconds(widget.now());
      });
    } else if (!run && _clock != null) {
      _clock!.cancel();
      _clock = null;
    }
  }

  Future<void> _run(String action) async {
    final HandoffStripAction? act = widget.onAction;
    if (act == null || _acting != null) return;
    setState(() {
      _acting = action;
      _actionError = null;
    });
    String? failed;
    try {
      failed = await act(action);
    } catch (_) {
      failed = 'No se pudo completar la acción.';
    }
    if (!mounted) return;
    setState(() {
      _acting = null;
      _actionError = failed;
    });
  }

  @override
  Widget build(BuildContext context) {
    final HandoffJob job = widget.job;
    final _Tones t = _Tones.of(widget.palette);
    final bool dense = widget.dense;
    // Delivered but not confirmed is a warning, not a plain success.
    final bool unsure = job.deliveryUnconfirmed && !job.isError;
    final bool warn = unsure && job.isDone;
    final Color tone = job.isError ? t.err : (warn ? t.waiting : (job.isDone ? t.done : t.brand));
    final String kind = job.isExit ? 'Cierre' : 'Handoff';
    final String? paneLabel = widget.paneLabel;
    final String title = <String>[
      kind,
      if (paneLabel != null && paneLabel.isNotEmpty) paneLabel,
      job.phaseLabel,
    ].join(' · ');
    final HandoffJobError? error = job.error;
    final String cause = error?.message ?? '';
    final bool stepsKnown = job.steps > 0 && job.step > 0;
    final String semantics = <String>[
      '$kind: ${job.phaseLabel}',
      if (job.isActive && stepsKnown) 'paso ${job.step} de ${job.steps}',
      if (job.isError && cause.isNotEmpty) cause,
      if (unsure) 'entrega sin confirmar',
    ].join(', ');
    final double small = dense ? 10 : 11;
    final double body = dense ? 11 : 12;
    final bool canAct = _acting == null && widget.onAction != null;

    final List<Widget> keys = <Widget>[
      if (job.isError && !job.local && job.can('retry'))
        _StripKey(
          key: const ValueKey<String>('handoff-strip-retry'),
          label: 'Reintentar',
          busy: _acting == 'retry',
          onTap: canAct ? () => unawaited(_run('retry')) : null,
          fill: t.brand,
          ink: t.onBrand,
          dense: dense,
        ),
      if (job.isError && !job.local && job.can('force_close'))
        _StripKey(
          key: const ValueKey<String>('handoff-strip-force-close'),
          label: 'Forzar cierre',
          busy: _acting == 'force_close',
          onTap: canAct ? () => unawaited(_run('force_close')) : null,
          fill: t.err,
          ink: t.onBrand,
          dense: dense,
        ),
      if (job.isError)
        _StripKey(
          key: const ValueKey<String>('handoff-strip-dismiss'),
          label: 'Cerrar aviso',
          busy: _acting == 'dismiss',
          onTap: canAct ? () => unawaited(_run('dismiss')) : null,
          fill: t.panel,
          ink: t.text,
          border: t.line2,
          dense: dense,
        ),
    ];

    final Widget head = Row(
      children: <Widget>[
        ExcludeSemantics(
          child: Icon(
            job.isError
                ? Icons.error_outline_rounded
                : (warn
                    ? Icons.warning_amber_rounded
                    : (job.isDone ? Icons.check_circle_outline : Icons.sync_rounded)),
            key: const ValueKey<String>('handoff-strip-icon'),
            size: dense ? 13 : 15,
            color: tone,
          ),
        ),
        SizedBox(width: dense ? 5 : 7),
        Expanded(
          child: ExcludeSemantics(
            // The title reads in the theme's text ink (AA on every theme);
            // the state's tone stays in the icon, the steps, the rule and
            // the tint.
            child: Text(
              title,
              key: const ValueKey<String>('handoff-strip-phase'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontFamily: Orbita.mono, fontSize: body, fontWeight: FontWeight.w700, color: t.text),
            ),
          ),
        ),
        const SizedBox(width: 6),
        // Its own listenable: a second passing repaints these digits only.
        ExcludeSemantics(
          child: ValueListenableBuilder<int>(
            valueListenable: _seconds,
            builder: (BuildContext _, int s, Widget? _) => Text(
              <String>[
                if (job.isActive && stepsKnown) '${job.step}/${job.steps}',
                // Minutes past ten of them: the text keeps a bounded width.
                if (job.isActive || s > 0) s < 600 ? '$s s' : '${s ~/ 60} min',
              ].join(' · '),
              key: const ValueKey<String>('handoff-strip-clock'),
              maxLines: 1,
              style: TextStyle(fontFamily: Orbita.mono, fontSize: small, color: t.dim),
            ),
          ),
        ),
        if (job.isDone && widget.onAction != null)
          Tooltip(
            message: 'Cerrar aviso',
            child: Semantics(
              button: true,
              label: 'Cerrar aviso',
              child: Material(
                type: MaterialType.transparency,
                child: InkResponse(
                  key: const ValueKey<String>('handoff-strip-close'),
                  onTap: _acting != null ? null : () => unawaited(_run('dismiss')),
                  radius: dense ? 12 : 20,
                  child: SizedBox(
                    // A 40 px target on a phone; a tight one in a desktop bar.
                    width: dense ? 20 : 40,
                    height: dense ? 18 : 40,
                    child: Icon(Icons.close_rounded, size: dense ? 13 : 16, color: t.dim),
                  ),
                ),
              ),
            ),
          ),
      ],
    );

    final List<Widget> texts = <Widget>[
      // While it runs the note keeps one fixed line, with or without text:
      // the strip does not change height from phase to phase.
      if (job.isActive) ...<Widget>[
        SizedBox(height: dense ? 2 : 4),
        Tooltip(
          message: job.detail.isEmpty ? job.phaseLabel : job.detail,
          child: Text(
            job.detail.isEmpty ? ' ' : job.detail,
            key: const ValueKey<String>('handoff-strip-detail'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontFamily: Orbita.sans, fontSize: small, height: 1.3, color: t.text),
          ),
        ),
      ] else if (job.detail.isNotEmpty) ...<Widget>[
        SizedBox(height: dense ? 2 : 4),
        _Note(key: const ValueKey<String>('handoff-strip-detail'), text: job.detail, size: small, color: t.text),
      ],
      if (cause.isNotEmpty) ...<Widget>[
        SizedBox(height: dense ? 2 : 4),
        // The cause is never cut: it is what the person needs to act.
        Text(
          cause,
          key: const ValueKey<String>('handoff-strip-error'),
          style: TextStyle(fontFamily: Orbita.sans, fontSize: body, height: 1.3, fontWeight: FontWeight.w600, color: t.text),
        ),
      ],
      if (job.activeChildren.isNotEmpty) ...<Widget>[
        const SizedBox(height: 2),
        _Note(
          key: const ValueKey<String>('handoff-strip-children'),
          text: 'Tareas activas: ${job.activeChildren.join(', ')}',
          size: small,
          color: t.text,
        ),
      ],
      if (job.forceOffered && widget.forceHint) ...<Widget>[
        const SizedBox(height: 2),
        Text(
          'Pulsa Handoff de nuevo para forzarlo.',
          key: const ValueKey<String>('handoff-strip-force-hint'),
          style: TextStyle(fontFamily: Orbita.sans, fontSize: small, height: 1.3, fontWeight: FontWeight.w600, color: t.text),
        ),
      ],
      if (job.survivors.isNotEmpty) ...<Widget>[
        const SizedBox(height: 2),
        _Note(
          key: const ValueKey<String>('handoff-strip-survivors'),
          text: 'Siguen vivos: ${job.survivors.join(', ')}',
          size: small,
          color: t.dim,
        ),
      ],
      if (unsure) ...<Widget>[
        const SizedBox(height: 2),
        Row(
          key: const ValueKey<String>('handoff-strip-delivery'),
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            ExcludeSemantics(child: Icon(Icons.warning_amber_rounded, size: small + 2, color: t.waiting)),
            const SizedBox(width: 4),
            Expanded(
              child: Text(
                'Entrega sin confirmar: revisa que la sesión nueva recibió el handoff.',
                style: TextStyle(fontFamily: Orbita.sans, fontSize: small, height: 1.3, fontWeight: FontWeight.w600, color: t.text),
              ),
            ),
          ],
        ),
      ],
      if (_actionError != null) ...<Widget>[
        const SizedBox(height: 2),
        Text(
          _actionError!,
          key: const ValueKey<String>('handoff-strip-action-error'),
          style: TextStyle(fontFamily: Orbita.sans, fontSize: small, height: 1.3, fontWeight: FontWeight.w600, color: t.text),
        ),
      ],
    ];

    final Widget steps = job.steps > 0
        ? Padding(
            padding: EdgeInsets.only(top: dense ? 3 : 5),
            child: ExcludeSemantics(
              child: _Steps(job: job, tone: tone, done: warn ? t.waiting : t.done, idle: t.line2),
            ),
          )
        : const SizedBox.shrink();
    final Widget keyRow = Padding(
      padding: EdgeInsets.only(top: dense ? 4 : 6),
      child: Wrap(key: const ValueKey<String>('handoff-strip-keys'), spacing: 6, runSpacing: 4, children: keys),
    );

    return Semantics(
      container: true,
      liveRegion: true,
      label: semantics,
      child: RepaintBoundary(
        child: Container(
          key: const ValueKey<String>('handoff-strip'),
          padding: EdgeInsets.symmetric(horizontal: dense ? 8 : 10, vertical: dense ? 4 : 7),
          constraints: BoxConstraints(maxHeight: widget.maxHeight),
          decoration: BoxDecoration(
            // Opaque: over a terminal it must not let the text under it through.
            color: Color.alphaBlend(tone.withValues(alpha: 0.12), t.panel2),
            border: Border(bottom: BorderSide(color: tone.withValues(alpha: 0.6))),
          ),
          child: LayoutBuilder(
            builder: (BuildContext _, BoxConstraints box) {
              // With room, the keys sit under the text and never scroll away.
              // In a sliver of a pane everything scrolls together instead of
              // overflowing.
              final bool pinKeys = keys.isNotEmpty && (!box.maxHeight.isFinite || box.maxHeight >= (dense ? 96 : 132));
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Flexible(
                    child: SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: <Widget>[
                          head,
                          steps,
                          ...texts,
                          if (keys.isNotEmpty && !pinKeys) keyRow,
                        ],
                      ),
                    ),
                  ),
                  if (pinKeys) keyRow,
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

/// The strip of one pane, read from the controller: nothing while the pane
/// has no job. Only this widget rebuilds when the job changes.
class HandoffPaneStrip extends StatelessWidget {
  const HandoffPaneStrip({
    super.key,
    required this.session,
    required this.pane,
    this.controller,
    this.palette,
    this.dense = false,
    this.maxHeight = 240,
    this.paneLabel,
  });

  final String session;
  final String pane;

  /// Defaults to [HandoffController.shared].
  final HandoffController? controller;
  final DesktopPalette? palette;
  final bool dense;
  final double maxHeight;
  final String? paneLabel;

  @override
  Widget build(BuildContext context) {
    final HandoffController c = controller ?? HandoffController.shared;
    return ValueListenableBuilder<HandoffJob?>(
      valueListenable: c.listenableFor(session, pane),
      builder: (BuildContext _, HandoffJob? job, Widget? _) => job == null
          ? const SizedBox.shrink()
          : HandoffProgressStrip.of(
              c,
              job,
              palette: palette,
              dense: dense,
              maxHeight: maxHeight,
              paneLabel: paneLabel,
            ),
    );
  }
}

/// [child] (a terminal) with its pane's strip painted over its top edge: the
/// job shows without the terminal being resized, moved or remounted.
class HandoffStripOver extends StatelessWidget {
  const HandoffStripOver({
    super.key,
    required this.session,
    required this.pane,
    required this.child,
    this.controller,
    this.palette,
  });

  final String session;
  final String pane;
  final Widget child;
  final HandoffController? controller;
  final DesktopPalette? palette;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext _, BoxConstraints box) => Stack(
        fit: StackFit.expand,
        children: <Widget>[
          child,
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: HandoffPaneStrip(
              session: session,
              pane: pane,
              controller: controller,
              palette: palette,
              maxHeight: box.maxHeight.isFinite ? (box.maxHeight * 0.6).clamp(0.0, 240.0) : 240,
            ),
          ),
        ],
      ),
    );
  }
}

/// Rebuilds [builder] with whether [pane] has a handoff or exit running:
/// what must not be done to a pane in the middle of one turns itself off.
class HandoffLock extends StatelessWidget {
  const HandoffLock({super.key, required this.session, required this.pane, required this.builder, this.controller});

  final String session;
  final String pane;
  final HandoffController? controller;
  final Widget Function(BuildContext context, bool locked) builder;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<HandoffJob?>(
      valueListenable: (controller ?? HandoffController.shared).listenableFor(session, pane),
      builder: (BuildContext c, HandoffJob? job, Widget? _) => builder(c, job?.isActive ?? false),
    );
  }
}

/// One segment per step the server listed: done, current (or failed), pending.
class _Steps extends StatelessWidget {
  const _Steps({required this.job, required this.tone, required this.done, required this.idle});

  final HandoffJob job;
  final Color tone;
  final Color done;
  final Color idle;

  @override
  Widget build(BuildContext context) {
    final int n = job.steps;
    final int at = job.isDone ? n : job.step;
    return Row(
      children: <Widget>[
        for (int i = 1; i <= n; i++) ...<Widget>[
          if (i > 1) const SizedBox(width: 3),
          Expanded(
            child: Container(
              key: ValueKey<String>('handoff-step-$i'),
              height: 3,
              decoration: BoxDecoration(
                color: i < at || job.isDone ? done : (i == at ? tone : idle),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

/// A secondary line that may be long: two lines at most, whole in its tooltip.
class _Note extends StatelessWidget {
  const _Note({super.key, required this.text, required this.size, required this.color});

  final String text;
  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: text,
      child: Text(
        text,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontFamily: Orbita.sans, fontSize: size, height: 1.3, color: color),
      ),
    );
  }
}

class _StripKey extends StatelessWidget {
  const _StripKey({
    super.key,
    required this.label,
    required this.onTap,
    required this.fill,
    required this.ink,
    required this.dense,
    this.border,
    this.busy = false,
  });

  final String label;
  final VoidCallback? onTap;
  final Color fill;
  final Color ink;
  final Color? border;
  final bool dense;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final bool off = onTap == null;
    return Semantics(
      button: true,
      enabled: !off,
      label: busy ? '$label, en curso' : label,
      child: Material(
        color: off ? fill.withValues(alpha: 0.5) : fill,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(dense ? 5 : 7),
          side: border == null ? BorderSide.none : BorderSide(color: border!),
        ),
        child: InkWell(
          onTap: onTap,
          hoverColor: ink.withValues(alpha: 0.12),
          focusColor: ink.withValues(alpha: 0.20),
          child: ConstrainedBox(
            // A 40 px target on a phone; a tight key in a desktop bar.
            constraints: BoxConstraints(minHeight: dense ? 20 : 40),
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: dense ? 8 : 12, vertical: dense ? 2 : 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  ExcludeSemantics(
                    // In flight the label stays (dimmed): the key keeps its
                    // width and its neighbours do not jump.
                    child: Text(
                      label,
                      style: TextStyle(
                        fontFamily: Orbita.mono,
                        fontSize: dense ? 10 : 11.5,
                        height: 1.2,
                        fontWeight: FontWeight.w700,
                        color: busy ? ink.withValues(alpha: 0.55) : ink,
                      ),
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

/// The theme tokens the strip draws with.
class _Tones {
  const _Tones({
    required this.panel,
    required this.panel2,
    required this.line2,
    required this.text,
    required this.dim,
    required this.brand,
    required this.onBrand,
    required this.waiting,
    required this.done,
    required this.err,
  });

  factory _Tones.of(DesktopPalette? p) => p == null
      ? _phone
      : _Tones(
          panel: p.panel,
          panel2: p.panel2,
          line2: p.line2,
          text: p.text,
          dim: p.dim,
          brand: p.brand,
          onBrand: p.onBrand,
          waiting: p.waiting,
          done: p.done,
          err: p.err,
        );

  static const _Tones _phone = _Tones(
    panel: Orbita.panel,
    panel2: Orbita.panel2,
    line2: Orbita.line2,
    text: Orbita.text,
    dim: Orbita.dim,
    brand: Orbita.brand,
    onBrand: Orbita.onBrand,
    waiting: Orbita.waiting,
    done: Orbita.done,
    err: Orbita.err,
  );

  final Color panel;
  final Color panel2;
  final Color line2;
  final Color text;
  final Color dim;
  final Color brand;
  final Color onBrand;
  final Color waiting;
  final Color done;
  final Color err;
}
