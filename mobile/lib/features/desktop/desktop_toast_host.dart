import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../core/api/api_client.dart';
import '../../core/api/api_errors.dart';
import '../../core/connection.dart';
import '../../core/locator.dart';
import '../../core/models/json_read.dart';
import '../../core/util/clock.dart';
import '../../ui/palettes.dart';
import '../../ui/theme.dart';
import '../notifications/notice.dart';
import '../notifications/notice_watcher.dart';

/// Toasts on screen at once; the rest wait their turn.
const int kToastMaxVisible = 3;

/// Toasts kept (on screen + waiting). Past it the oldest one is dropped.
const int kToastMaxQueue = 20;

/// Event ids remembered so a notice is never shown twice.
const int kToastSeenCap = 128;

const double kToastWidth = 360;
const double kToastMaxHeight = 260;
const double kToastMinHeight = 96;
const double kToastGap = 8;

const Duration kToastLife = Duration(seconds: 6);
const Duration kToastErrorLife = Duration(seconds: 10);

/// Least time a toast stays once the pointer leaves it.
const Duration kToastResumeFloor = Duration(milliseconds: 1500);

const Duration kToastIn = Duration(milliseconds: 160);
const Duration kToastOut = Duration(milliseconds: 140);

/// `/notices` answer without the notices the server says not to float
/// (`float.show == false`: avisos silenciados, categoría desactivada, `info`).
Object? floatingOnly(Object? json) {
  final Map<String, Object?>? m = asMap(json);
  final Object? list = m?['notices'];
  if (m == null || list is! List) return json;
  return <String, Object?>{
    ...m,
    'notices': <Object?>[
      for (final Object? n in list)
        if (asMap(asMap(n)?['float'])?['show'] != false) n,
    ],
  };
}

/// [NoticeTransport] over the local server that keeps only what floats.
class FloatingNoticeTransport implements NoticeTransport {
  FloatingNoticeTransport(this.api) : _plain = ApiNoticeTransport(api);

  final ComandosApi? Function() api;
  final ApiNoticeTransport _plain;

  @override
  Future<NoticeWatch> watch(String rev, {required int waitSec, Future<void>? cancel}) =>
      _plain.watch(rev, waitSec: waitSec, cancel: cancel);

  @override
  Future<NoticePage> list(int after, {required int limit, Future<void>? cancel}) async {
    final ComandosApi client = api() ?? (throw const NetworkException());
    final ApiResponse r = await client.requestOk('GET', '/notices',
        query: <String, String>{'after': '$after', 'limit': '$limit'}, cancel: cancel);
    return NoticePage.tryParse(floatingOnly(r.json), after: after) ?? (throw const BadResponseException());
  }
}

/// The server's notices as a stream, for [DesktopToastHost].
///
/// One `/notices/watch` long-poll (the existing [NoticeWatcher]) that exists
/// only while somebody listens: no listener, no request and no timer. Every
/// new listen starts from the server's current position, so what happened
/// while nobody listened (the window was not focused: `comandos-notifyd`
/// showed it) is never replayed.
class DesktopNoticeFeed {
  DesktopNoticeFeed(
    ComandosApi? Function() api, {
    NoticeTransport? transport,
    TimerFactory timer = systemTimer,
  })  : _transport = transport ?? FloatingNoticeTransport(api),
        _timer = timer;

  final NoticeTransport _transport;
  final TimerFactory _timer;
  NoticeWatcher? _watcher;
  late final StreamController<List<Notice>> _out =
      StreamController<List<Notice>>.broadcast(onListen: _start, onCancel: _stop);

  /// New notices, oldest first.
  Stream<List<Notice>> get notices => _out.stream;

  bool get isWatching => _watcher?.isRunning ?? false;

  void _start() {
    _watcher?.stop();
    _watcher = NoticeWatcher(
      transport: _transport,
      cursor: null,
      saveCursor: (NoticeCursor _) async {},
      onNotices: (List<Notice> notices, Set<String> _) {
        if (!_out.isClosed) _out.add(notices);
      },
      onPending: (Set<String> _) {},
      onUnauthorized: () {},
      timer: _timer,
    )..start();
  }

  void _stop() {
    _watcher?.stop();
    _watcher = null;
  }

  void dispose() {
    _stop();
    unawaited(_out.close());
  }
}

/// Shows the informative notices (done, error, news/info) as toasts over
/// [child] while the ComandOS window has the focus; out of focus it shows
/// nothing and listens to nothing (`comandos-notifyd` paints them outside).
///
/// * "Needs a human" and context-limit notices are never shown here: the
///   session's own prompt, the tab colour and the Context Guard banner do it.
/// * A `done` of the session on screen ([visibleSession]) is skipped.
/// * At most [kToastMaxVisible] on screen, oldest first; the rest wait
///   (at most [kToastMaxQueue] in all, the oldest dropped).
/// * Each closes by itself ([kToastLife], errors [kToastErrorLife]); the
///   pointer over one pauses it. No sound.
/// * At rest (no toasts) it holds no timer, no ticker and builds only [child].
class DesktopToastHost extends StatefulWidget {
  const DesktopToastHost({
    super.key,
    required this.child,
    required this.onOpen,
    this.notices,
    this.visibleSession,
    this.focused,
    this.timer = systemTimer,
    this.now = systemNowMs,
    this.alignment = Alignment.topRight,
    this.margin = const EdgeInsets.fromLTRB(16, 46, 16, 16),
  });

  final Widget child;

  /// A click on a toast that names a session.
  final void Function(String session, String? pane) onOpen;

  /// New notices, oldest first. Listened to only while focused. Null: the
  /// host owns a [DesktopNoticeFeed] on the app's [Connection].
  final Stream<List<Notice>>? notices;

  /// Session on screen (`AppNavigator.visibleChat`).
  final ValueListenable<String?>? visibleSession;

  /// True while the window is visible and focused. Null: the app lifecycle
  /// (`AppLifecycleState.resumed`).
  final ValueListenable<bool>? focused;

  final TimerFactory timer;
  final NowMs now;

  /// Corner of [child] the toasts stack from.
  final Alignment alignment;

  /// Room kept to the edges of [child]; also caps the width to the room left.
  /// The default top clears the workspace's 34 px context header, so the
  /// stack sits over the oldest lines of the chat or terminal.
  final EdgeInsets margin;

  @override
  State<DesktopToastHost> createState() => _DesktopToastHostState();
}

class _Toast {
  _Toast(this.notice, this.kind)
      : remainingMs = (kind == NoticeKind.error ? kToastErrorLife : kToastLife).inMilliseconds;

  final Notice notice;
  final NoticeKind kind;
  Timer? timer;
  int deadlineMs = 0;
  int remainingMs;
  bool hovered = false;
  bool leaving = false;
}

class _DesktopToastHostState extends State<DesktopToastHost> with WidgetsBindingObserver {
  final List<_Toast> _items = <_Toast>[];
  final LinkedHashSet<String> _seen = LinkedHashSet<String>();
  StreamSubscription<List<Notice>>? _sub;
  DesktopNoticeFeed? _ownFeed;
  bool _active = false;
  bool _noMotion = false;

  Stream<List<Notice>> get _stream =>
      widget.notices ??
      (_ownFeed ??= DesktopNoticeFeed(() => sl.maybe<Connection>()?.api, timer: widget.timer)).notices;

  bool get _focusedNow {
    final ValueListenable<bool>? f = widget.focused;
    if (f != null) return f.value;
    final AppLifecycleState? s = WidgetsBinding.instance.lifecycleState;
    return s == null || s == AppLifecycleState.resumed;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.focused?.addListener(_syncActive);
    _syncActive();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // A muted ticker never finishes the way out: remove at once instead.
    _noMotion = MediaQuery.disableAnimationsOf(context) || !TickerMode.of(context);
  }

  @override
  void didUpdateWidget(DesktopToastHost old) {
    super.didUpdateWidget(old);
    if (old.focused != widget.focused) {
      old.focused?.removeListener(_syncActive);
      widget.focused?.addListener(_syncActive);
    }
    if (old.notices != widget.notices && _active) {
      unawaited(_sub?.cancel());
      _sub = _stream.listen(_onNotices);
    }
    _syncActive();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => _syncActive();

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.focused?.removeListener(_syncActive);
    unawaited(_sub?.cancel());
    _sub = null;
    for (final _Toast t in _items) {
      t.timer?.cancel();
    }
    _items.clear();
    _ownFeed?.dispose();
    super.dispose();
  }

  /// Listens while focused; out of focus drops the stream and every toast.
  void _syncActive() {
    final bool on = _focusedNow;
    if (on == _active) return;
    _active = on;
    if (on) {
      _sub = _stream.listen(_onNotices);
      return;
    }
    unawaited(_sub?.cancel());
    _sub = null;
    if (_items.isEmpty) return;
    for (final _Toast t in _items) {
      t.timer?.cancel();
    }
    setState(_items.clear);
  }

  void _onNotices(List<Notice> batch) {
    if (!mounted || !_active) return;
    final String? onScreen = widget.visibleSession?.value;
    bool added = false;
    for (final Notice n in batch) {
      final NoticeKind kind = n.phoneKind;
      if (kind == NoticeKind.needsHuman || kind == NoticeKind.contextLimit) continue;
      if (n.read) continue;
      if (kind == NoticeKind.done && n.sessionKey != null && n.sessionKey == onScreen) continue;
      if (!_seen.add(n.eventId)) continue;
      _items.add(_Toast(n, kind));
      added = true;
    }
    while (_seen.length > kToastSeenCap) {
      _seen.remove(_seen.first);
    }
    if (!added) return;
    while (_items.length > kToastMaxQueue) {
      _items.removeAt(0).timer?.cancel();
    }
    setState(_arm);
  }

  /// Starts the clock of every toast on screen that is not paused.
  void _arm() {
    for (int i = 0; i < _items.length && i < kToastMaxVisible; i++) {
      final _Toast t = _items[i];
      if (t.leaving || t.hovered || t.timer != null) continue;
      t.deadlineMs = widget.now() + t.remainingMs;
      t.timer = widget.timer(Duration(milliseconds: t.remainingMs), () {
        t.timer = null;
        _dismiss(t);
      });
    }
  }

  void _hover(_Toast t, bool over) {
    if (t.hovered == over || t.leaving || !_items.contains(t)) return;
    t.hovered = over;
    if (over) {
      if (t.timer == null) return;
      t.timer!.cancel();
      t.timer = null;
      t.remainingMs = math.max(t.deadlineMs - widget.now(), kToastResumeFloor.inMilliseconds);
    } else {
      _arm();
    }
  }

  void _dismiss(_Toast t) {
    if (!mounted || t.leaving || !_items.contains(t)) return;
    t.timer?.cancel();
    t.timer = null;
    if (_noMotion) {
      _remove(t);
    } else {
      setState(() => t.leaving = true);
    }
  }

  void _remove(_Toast t) {
    if (!mounted) return;
    t.timer?.cancel();
    t.timer = null;
    if (!_items.remove(t)) return;
    setState(_arm);
  }

  void _open(_Toast t) {
    final String? session = t.notice.sessionKey;
    if (session == null) return;
    widget.onOpen(session, t.notice.paneId);
    _dismiss(t);
  }

  @override
  Widget build(BuildContext context) {
    // `passthrough`: [child] is laid out exactly as without the host, and it
    // stays the first child whether or not there are toasts (never remounted).
    return Stack(
      fit: StackFit.passthrough,
      children: <Widget>[
        widget.child,
        if (_items.isNotEmpty)
          Positioned.fill(
            child: Padding(
              padding: widget.margin,
              child: Align(
                alignment: widget.alignment,
                child: RepaintBoundary(child: LayoutBuilder(builder: _buildStack)),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildStack(BuildContext context, BoxConstraints box) {
    final int count = math.min(_items.length, kToastMaxVisible);
    final double each = box.maxHeight.isFinite
        ? (box.maxHeight / count - kToastGap).clamp(kToastMinHeight, kToastMaxHeight)
        : kToastMaxHeight;
    return SizedBox(
      width: math.min(kToastWidth, box.maxWidth),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          for (final _Toast t in _items.take(count))
            _ToastCard(
              key: ValueKey<String>('desktop-toast:${t.notice.eventId}'),
              notice: t.notice,
              kind: t.kind,
              maxHeight: each,
              animate: !_noMotion,
              leaving: t.leaving,
              onOpen: t.notice.sessionKey == null ? null : () => _open(t),
              onClose: () => _dismiss(t),
              onHover: (bool over) => _hover(t, over),
              onGone: () => _remove(t),
            ),
        ],
      ),
    );
  }
}

class _ToastCard extends StatefulWidget {
  const _ToastCard({
    super.key,
    required this.notice,
    required this.kind,
    required this.maxHeight,
    required this.animate,
    required this.leaving,
    required this.onOpen,
    required this.onClose,
    required this.onHover,
    required this.onGone,
  });

  final Notice notice;
  final NoticeKind kind;
  final double maxHeight;
  final bool animate;
  final bool leaving;

  /// Null: the notice names no session, the card is not a button.
  final VoidCallback? onOpen;
  final VoidCallback onClose;
  final ValueChanged<bool> onHover;

  /// The way out finished: take the card away.
  final VoidCallback onGone;

  @override
  State<_ToastCard> createState() => _ToastCardState();
}

class _ToastCardState extends State<_ToastCard> with SingleTickerProviderStateMixin {
  late final AnimationController _motion = AnimationController(
    vsync: this,
    duration: kToastIn,
    reverseDuration: kToastOut,
    value: widget.animate ? 0 : 1,
  );
  late final CurvedAnimation _curve =
      CurvedAnimation(parent: _motion, curve: Curves.easeOutCubic, reverseCurve: Curves.easeInCubic);
  final ScrollController _scroll = ScrollController();
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _motion.addStatusListener(_onStatus);
    if (widget.animate) _motion.forward();
  }

  @override
  void didUpdateWidget(_ToastCard old) {
    super.didUpdateWidget(old);
    if (widget.leaving && !old.leaving) _motion.reverse();
  }

  void _onStatus(AnimationStatus status) {
    if (status == AnimationStatus.dismissed && widget.leaving) widget.onGone();
  }

  @override
  void dispose() {
    _curve.dispose();
    _motion.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// «Terminó», «Falló», «Noticias»…
  String get _label {
    final Notice n = widget.notice;
    switch (widget.kind) {
      case NoticeKind.error:
        return 'Falló';
      case NoticeKind.done:
        return n.kind == 'turn_cancelled' ? 'Se detuvo' : 'Terminó';
      case NoticeKind.needsHuman:
      case NoticeKind.contextLimit:
      case NoticeKind.other:
        break;
    }
    switch (n.category) {
      case 'news':
        return 'Noticias';
      case 'usage':
        return 'Consumo';
      case 'focus':
        return 'Enfoque';
    }
    return 'Aviso';
  }

  Color _tone(DesktopPalette pal) {
    switch (widget.kind) {
      case NoticeKind.error:
        return pal.err;
      case NoticeKind.done:
        return pal.done;
      case NoticeKind.needsHuman:
      case NoticeKind.contextLimit:
      case NoticeKind.other:
        return widget.notice.category == 'usage' ? pal.waiting : pal.brand;
    }
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final Notice n = widget.notice;
    final Color tone = _tone(pal);
    final String who = (n.project ?? n.sessionKey ?? '').trim();
    final String title = n.title.trim();
    String body = n.excerpt.trim();
    if (body == title) body = '';
    if (title.isEmpty && body.isEmpty) {
      body = switch (widget.kind) {
        NoticeKind.error => 'Revisa la sesión.',
        NoticeKind.done => 'Terminó su turno.',
        _ => '',
      };
    }
    final bool opens = widget.onOpen != null;

    final Widget header = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.only(top: 8, right: 8),
          child: Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(color: tone, shape: BoxShape.circle),
          ),
        ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.only(top: 5),
            child: Text.rich(
              TextSpan(
                children: <InlineSpan>[
                  TextSpan(text: _label, style: TextStyle(color: tone, fontWeight: FontWeight.w700)),
                  if (who.isNotEmpty) TextSpan(text: '  ·  $who', style: TextStyle(color: pal.dim)),
                ],
              ),
              style: const TextStyle(
                fontFamily: Orbita.sans,
                fontSize: 11,
                height: 1.3,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
        const SizedBox(width: 6),
        Semantics(
          button: true,
          label: 'Cerrar aviso',
          child: InkResponse(
            key: ValueKey<String>('desktop-toast-close:${n.eventId}'),
            onTap: widget.onClose,
            radius: 14,
            containedInkWell: true,
            customBorder: const CircleBorder(),
            hoverColor: pal.text.withValues(alpha: 0.10),
            focusColor: pal.brand.withValues(alpha: 0.22),
            child: SizedBox(
              width: 24,
              height: 24,
              child: Icon(Icons.close_rounded, size: 14, color: pal.dim),
            ),
          ),
        ),
      ],
    );

    // The whole text, never cut: past the card's height it scrolls inside.
    final Widget text = ScrollConfiguration(
      behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
      child: Scrollbar(
        controller: _scroll,
        thumbVisibility: true,
        thickness: 4,
        radius: const Radius.circular(2),
        child: SingleChildScrollView(
          controller: _scroll,
          padding: const EdgeInsets.only(right: 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              if (title.isNotEmpty)
                Text(
                  title,
                  style: TextStyle(
                    fontFamily: Orbita.sans,
                    fontSize: 13,
                    height: 1.3,
                    fontWeight: FontWeight.w600,
                    color: pal.text,
                  ),
                ),
              if (title.isNotEmpty && body.isNotEmpty) const SizedBox(height: 4),
              if (body.isNotEmpty)
                Text(
                  body,
                  style: TextStyle(
                    fontFamily: Orbita.sans,
                    fontSize: 12,
                    height: 1.4,
                    color: title.isEmpty ? pal.text : pal.dim,
                  ),
                ),
            ],
          ),
        ),
      ),
    );

    final Widget card = MouseRegion(
      onEnter: (_) => widget.onHover(true),
      onExit: (_) => widget.onHover(false),
      child: Semantics(
        container: true,
        liveRegion: true,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: widget.maxHeight),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: pal.panel2,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: _focused ? pal.brand : pal.line2,
                width: pal.isContrast ? 1.5 : 1,
              ),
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
            child: ClipRRect(
              borderRadius: BorderRadius.circular(11),
              child: Material(
                type: MaterialType.transparency,
                child: InkWell(
                  onTap: widget.onOpen,
                  onFocusChange: (bool f) {
                    if (f != _focused) setState(() => _focused = f);
                  },
                  mouseCursor: opens ? SystemMouseCursors.click : SystemMouseCursors.basic,
                  hoverColor: pal.text.withValues(alpha: 0.04),
                  focusColor: pal.brand.withValues(alpha: 0.08),
                  splashColor: pal.brand.withValues(alpha: 0.10),
                  highlightColor: pal.brand.withValues(alpha: 0.06),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 6, 8, 12),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        header,
                        if (title.isNotEmpty || body.isNotEmpty) ...<Widget>[
                          const SizedBox(height: 4),
                          Flexible(child: text),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    // Fades and takes its room as it comes and goes, so the stack below
    // slides instead of jumping. Not clipped: the shadow stays whole.
    return FadeTransition(
      opacity: _curve,
      child: AnimatedBuilder(
        animation: _curve,
        builder: (BuildContext context, Widget? child) => Align(
          alignment: Alignment.topCenter,
          heightFactor: _curve.value.clamp(0.0, 1.0),
          child: child,
        ),
        child: Padding(
          padding: const EdgeInsets.only(bottom: kToastGap),
          child: SizedBox(width: double.infinity, child: card),
        ),
      ),
    );
  }
}
