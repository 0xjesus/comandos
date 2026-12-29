import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/api/api_client.dart';
import '../../core/api/api_errors.dart';
import '../../core/connection.dart';
import '../../core/locator.dart';
import '../../core/models/ask_prompt.dart';
import '../../core/models/session_feed.dart';
import '../../ui/palettes.dart';
import '../../ui/theme.dart';
import '../../ui/widgets/guard_health_pill.dart';
import '../chat/pane_rows.dart';
import '../sessions/feed_row.dart';
import '../sessions/sections.dart';
import 'project_avatar.dart';

/// B4/G4 Desktop Hover Peek trigger (350 ms hover delay -> 320 px floating card).
///
/// Keeps the floating card open while the pointer moves over the card itself,
/// allows answering `1–9` options directly (`POST /chat/answer` or `POST /key` +
/// 250 ms `Enter`), and marks the session seen via `POST /session-seen`.
class HoverPeekTrigger extends StatefulWidget {
  const HoverPeekTrigger({
    super.key,
    required this.entry,
    required this.now,
    required this.onOpen,
    required this.child,
    this.onHoverChanged,
    this.delay = const Duration(milliseconds: 350),
  });

  final SessionSummary entry;
  final double now;
  final VoidCallback onOpen;
  final Widget child;
  final ValueChanged<bool>? onHoverChanged;
  final Duration delay;

  @override
  State<HoverPeekTrigger> createState() => _HoverPeekTriggerState();
}

class _HoverPeekTriggerState extends State<HoverPeekTrigger> {
  Timer? _showTimer;
  Timer? _hideTimer;
  OverlayEntry? _overlay;
  bool _rowHovered = false;
  bool _cardHovered = false;

  @override
  void didUpdateWidget(HoverPeekTrigger old) {
    super.didUpdateWidget(old);
    if (_overlay != null &&
        (old.entry.signature != widget.entry.signature || old.now != widget.now)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _overlay?.markNeedsBuild();
      });
    }
  }

  @override
  void dispose() {
    _showTimer?.cancel();
    _hideTimer?.cancel();
    _removeOverlay();
    super.dispose();
  }

  void _onRowEnter() {
    _rowHovered = true;
    widget.onHoverChanged?.call(true);
    _hideTimer?.cancel();
    if (_overlay != null) return;
    _showTimer?.cancel();
    _showTimer = Timer(widget.delay, () {
      if (mounted && _rowHovered) _showOverlay();
    });
  }

  void _onRowExit() {
    _rowHovered = false;
    widget.onHoverChanged?.call(false);
    _showTimer?.cancel();
    _scheduleHide();
  }

  void _onCardEnter() {
    _cardHovered = true;
    _hideTimer?.cancel();
  }

  void _onCardExit() {
    _cardHovered = false;
    _scheduleHide();
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(milliseconds: 140), () {
      if (!_rowHovered && !_cardHovered) _removeOverlay();
    });
  }

  void _removeOverlay() {
    _overlay?.remove();
    _overlay = null;
  }

  void _showOverlay() {
    if (_overlay != null || !mounted) return;
    final RenderBox? box = context.findRenderObject() as RenderBox?;
    final OverlayState? overlay = Overlay.maybeOf(context);
    if (box == null || overlay == null || !box.hasSize) return;

    final Offset pos = box.localToGlobal(Offset.zero);
    final Size screen = MediaQuery.sizeOf(context);
    final double cardW = math.min(320.0, (screen.width - 24).clamp(180.0, 320.0));
    final double maxCardH = (screen.height - 24).clamp(160.0, screen.height);

    // Estimate card height accurately (including up to 9 AskOptions) so it never
    // overflows off the bottom of the window.
    final int optCount = widget.entry.state == SessionState.ask
        ? (widget.entry.ask?.options
                .where((AskOption o) => o.kind == AskKind.option && o.key.isNotEmpty)
                .length ??
            0)
            .clamp(0, 9)
        : 0;
    final bool hasPrompt = feedPrompt(widget.entry).isNotEmpty;
    final bool hasQuote = feedQuote(widget.entry).isNotEmpty;
    final double estH = (86.0 +
            (hasPrompt ? 42.0 : 0.0) +
            (hasQuote ? 88.0 : 0.0) +
            (optCount > 0 ? 16.0 + optCount * 40.0 : 0.0))
        .clamp(120.0, maxCardH);

    double left = pos.dx + box.size.width + 8;
    if (left + cardW > screen.width - 12) {
      left = (pos.dx - cardW - 8).clamp(12.0, math.max(12.0, screen.width - cardW - 12));
    }
    final double maxTop = math.max(12.0, screen.height - estH - 12);
    final double top = pos.dy.clamp(12.0, maxTop);

    // Mark seen when peeking an unread idle session (like the web B4 card).
    if (widget.entry.unread && !widget.entry.state.waitsForHuman) {
      final ComandosApi? api = sl.maybe<Connection>()?.api;
      if (api != null) unawaited(api.sessionSeen(widget.entry.session).catchError((Object _) {}));
    }

    _overlay = OverlayEntry(
      builder: (BuildContext ctx) => Positioned(
        left: left,
        top: top,
        width: cardW,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxCardH),
          child: MouseRegion(
            onEnter: (_) => _onCardEnter(),
            onExit: (_) => _onCardExit(),
            child: Material(
              color: Colors.transparent,
              child: SingleChildScrollView(
                child: HoverPeekCard(
                  entry: widget.entry,
                  now: widget.now,
                  onOpen: () {
                    _removeOverlay();
                    widget.onOpen();
                  },
                  onAnswered: _removeOverlay,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    overlay.insert(_overlay!);
  }

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => _onRowEnter(),
      onExit: (_) => _onRowExit(),
      child: widget.child,
    );
  }
}

/// 320 px floating preview card for a session row (B4/G4 parity).
class HoverPeekCard extends StatefulWidget {
  const HoverPeekCard({
    super.key,
    required this.entry,
    required this.now,
    required this.onOpen,
    this.onAnswered,
  });

  final SessionSummary entry;
  final double now;
  final VoidCallback onOpen;
  final VoidCallback? onAnswered;

  @override
  State<HoverPeekCard> createState() => _HoverPeekCardState();
}

class _HoverPeekCardState extends State<HoverPeekCard> {
  bool _sending = false;
  String? _status;

  List<AskOption> get _options => widget.entry.state == SessionState.ask
      ? <AskOption>[
          for (final AskOption o in widget.entry.ask?.options ?? const <AskOption>[])
            if (o.kind == AskKind.option && o.key.isNotEmpty) o,
        ]
      : const <AskOption>[];

  Future<void> _choose(AskOption opt) async {
    if (_sending) return;
    final ComandosApi? api = sl.maybe<Connection>()?.api;
    if (api == null) return;
    setState(() {
      _sending = true;
      _status = null;
    });
    try {
      final String sig = widget.entry.ask?.sig ?? '';
      bool answered = false;
      if (sig.isNotEmpty && opt.row >= 0) {
        try {
          final String? why = await api.answerRow(
            session: widget.entry.session,
            pane: widget.entry.pane,
            sig: sig,
            row: opt.row,
          );
          if (why == null) {
            answered = true;
          } else {
            if (mounted) setState(() => _status = why);
          }
        } on NotFoundException {
          answered = false;
        }
      }
      if (!answered && _status == null) {
        await api.answerAsk(session: widget.entry.session, pane: widget.entry.pane, option: opt.key);
        answered = true;
      }
      if (answered) {
        unawaited(api.sessionSeen(widget.entry.session).catchError((Object _) {}));
        widget.onAnswered?.call();
      }
    } catch (_) {
      if (mounted) setState(() => _status = 'No se pudo enviar la respuesta.');
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final SessionSummary e = widget.entry;
    final FeedMark mark = feedMark(e);
    final bool ask = mark == FeedMark.waiting;
    final String prompt = feedPrompt(e);
    final String quote = feedQuote(e);
    final String? workFor = mark == FeedMark.working ? splitWorkFor(e, e.pane, widget.now) : null;
    final List<AskOption> opts = _options;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        key: ValueKey<String>('hover-peek-${e.session}'),
        onTap: widget.onOpen,
        behavior: HitTestBehavior.opaque,
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: pal.panel2,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: ask ? pal.brand : pal.line2, width: pal.isContrast ? 1.5 : 1),
          boxShadow: pal.isContrast
              ? null
              : <BoxShadow>[
                  BoxShadow(
                    color: Colors.black.withValues(alpha: pal.isLight ? 0.16 : 0.48),
                    blurRadius: pal.isLight ? 20 : 28,
                    offset: const Offset(0, 10),
                  ),
                ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                ProjectAvatar(
                  session: e.session,
                  label: e.label,
                  size: 32,
                  active: true,
                  working: mark == FeedMark.working,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Expanded(
                            child: Text(
                              e.label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: Orbita.sans,
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                                color: pal.text,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          GuardHealthPill(health: e.guardHealth, compact: true, shieldSvg: true),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Row(
                        children: <Widget>[
                          Flexible(
                            child: Text(
                              feedVerb(e),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: Orbita.sans,
                                fontSize: 11,
                                fontWeight: ask ? FontWeight.w700 : FontWeight.w500,
                                color: ask ? pal.brand : pal.dim,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          if (mark == FeedMark.working)
                            WorkClock(
                              color: resolveProjectColor(e.session, pal),
                              ringSize: 8,
                              time: workFor,
                              stepped: true,
                            )
                          else
                            Text(
                              feedAgo(widget.now, e.ts),
                              style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (prompt.isNotEmpty) ...<Widget>[
              const SizedBox(height: 8),
              Text.rich(
                TextSpan(
                  children: <InlineSpan>[
                    TextSpan(text: 'Tú: ', style: TextStyle(color: pal.faint)),
                    TextSpan(text: prompt, style: TextStyle(color: pal.dim)),
                  ],
                ),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontFamily: Orbita.sans, fontSize: 11, height: 1.35),
              ),
            ],
            if (quote.isNotEmpty) ...<Widget>[
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.only(left: 9, top: 2, bottom: 2),
                decoration: BoxDecoration(
                  border: Border(
                    left: BorderSide(
                      color: ask ? pal.brand : pal.line2,
                      width: 2,
                    ),
                  ),
                ),
                child: Text(
                  quote,
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: Orbita.sans,
                    fontSize: 12,
                    height: 1.4,
                    color: pal.text,
                  ),
                ),
              ),
            ],
            if (opts.isNotEmpty) ...<Widget>[
              const SizedBox(height: 10),
              for (final AskOption opt in opts.take(9))
                Padding(
                  padding: const EdgeInsets.only(bottom: 5),
                  child: InkWell(
                    key: ValueKey<String>('peek-opt-${e.session}-${opt.key}'),
                    onTap: _sending ? null : () => unawaited(_choose(opt)),
                    borderRadius: BorderRadius.circular(8),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
                      decoration: BoxDecoration(
                        color: pal.panel,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: pal.line),
                      ),
                      child: Row(
                        children: <Widget>[
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                            decoration: BoxDecoration(
                              color: pal.panel2,
                              borderRadius: BorderRadius.circular(4),
                              border: Border.all(color: pal.line2),
                            ),
                            child: Text(
                              opt.key,
                              style: TextStyle(
                                fontFamily: Orbita.mono,
                                fontSize: 10,
                                fontWeight: FontWeight.w700,
                                color: pal.brand,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              opt.label.split(RegExp(r'\s+')).join(' '),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.text),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
            if (_status != null) ...<Widget>[
              const SizedBox(height: 6),
              Text(_status!, style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, color: pal.err)),
            ],
          ],
        ),
      ),
      ),
    );
  }
}
