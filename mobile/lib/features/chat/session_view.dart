import 'dart:async';
import 'dart:io' show File;
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart' show PointerScrollEvent, PointerSignalEvent;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart'
    show RenderSliverMultiBoxAdaptor, ScrollDirection, SelectedContent, SliverMultiBoxAdaptorParentData;
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;
import 'package:flutter/services.dart';

import '../../app_navigator.dart';
import '../../core/api/api_client.dart';
import '../../core/api/api_errors.dart';
import '../../core/commands/slash_catalog.dart';
import '../../core/connection.dart';
import '../../core/locator.dart';
import '../../core/models/ask_prompt.dart';
import '../../core/models/session_feed.dart';
import '../../core/models/transcript.dart';
import '../../core/outbox/drafts.dart';
import '../../core/outbox/outbox.dart';
import '../../core/outbox/outbox_item.dart';
import '../../core/platform/desktop_env.dart';
import '../../core/platform/native_channel.dart';
import '../../core/polling/app_visibility.dart';
import '../../ui/palettes.dart';
import '../../ui/style_prefs.dart';
import '../../ui/theme.dart';
import '../../ui/web_kit.dart';
import '../call/call_screen.dart';
import '../desktop/desktop_audio.dart';
import '../notifications/handoff_controller.dart';
import '../notifications/handoff_job.dart';
import '../notifications/handoff_progress_strip.dart';
import '../notifications/pane_guard.dart';
import '../usage/usage_logos.dart';
import '../voice/chat_voice.dart';
import '../webpanel/terminal_pane.dart';
import 'ask_dock.dart';
import 'chat_controller.dart';
import 'chat_media.dart';
import 'composer.dart';
import 'dock.dart';
import 'markdown.dart';
import 'message_view.dart';
import 'outbox_bubble.dart';
import 'pane_extensions.dart';
import 'pane_rows.dart';
import 'queue_bar.dart';
import 'pinned_scroll.dart';
import 'slash_controller.dart';
import 'slash_popup.dart';
import 'term_keys.dart';
import 'terminal_tools.dart';
import 'transcript_merge.dart';

/// Where the collapsed view starts (`chat_view.rs` `cut`): the last agent
/// answer (and what followed it), or the last prompt while no answer exists.
int foldIndex(List<ChatMessage> messages) {
  final int a = messages.lastIndexWhere((ChatMessage m) => m.role == ChatRole.assistant);
  if (a >= 0) return a;
  final int u = messages.lastIndexWhere((ChatMessage m) => m.role == ChatRole.user);
  return u >= 0 ? u : 0;
}

/// Style-aware initial visible window when collapsed:
/// - `lectura`: untouched (`foldIndex` — starts at last agent answer).
/// - `documento` / `tarjetas`: includes the user prompt paired with the latest answer.
/// - `terminal`: last 6 messages so commands, tool outputs and answers show together.
/// - `denso`: last 12 messages so the high-signal log immediately uses the viewport.
int styleFoldIndex(List<ChatMessage> messages, ChatMarkdownStyle style) {
  if (messages.isEmpty || style == ChatMarkdownStyle.lectura) return foldIndex(messages);
  switch (style) {
    case ChatMarkdownStyle.lectura:
      return foldIndex(messages);
    case ChatMarkdownStyle.documento:
    case ChatMarkdownStyle.tarjetas:
      final int a = messages.lastIndexWhere((ChatMessage m) => m.role == ChatRole.assistant);
      if (a <= 0) return foldIndex(messages);
      for (int i = a - 1; i >= 0; i--) {
        if (messages[i].role == ChatRole.user) return i;
        if (messages[i].role == ChatRole.assistant) break;
      }
      return a;
    case ChatMarkdownStyle.terminal:
      return math.max(0, messages.length - 6);
    case ChatMarkdownStyle.denso:
      return math.max(0, messages.length - 12);
  }
}

/// «Ver 9 mensajes anteriores» / «Ver 1 mensaje anterior» / «Ocultar mensajes anteriores».
/// [more]: older ones can still be loaded, so no count is the whole of them.
String moreLabel(int folded, {required bool expanded, bool more = false}) {
  if (expanded) return 'Ocultar mensajes anteriores';
  if (more) return 'Ver mensajes anteriores';
  return folded == 1 ? 'Ver 1 mensaje anterior' : 'Ver $folded mensajes anteriores';
}

/// How the feed was last laid out: which message sat in which sliver slot.
/// Read when the list changes, to find on screen a message of the old list.
class _FeedShape {
  _FeedShape({
    required this.msgs,
    required this.index,
    required this.from,
    required this.anchor,
    required this.lead,
    required this.gapSlot,
    required this.padTop,
    required this.padBottom,
  });

  final List<ChatMessage> msgs;
  final Map<ChatMessage, int> index;

  /// First message drawn, and the one the lower sliver starts with.
  final int from;
  final int anchor;

  /// Slots of the lower sliver before its first message (the «Ver N» pill).
  final int lead;

  /// Messages of the lower sliver before the «missing messages» row; -1 without one.
  final int gapSlot;

  /// Top and bottom padding of the lower sliver.
  final double padTop;
  final double padBottom;

  int get below => msgs.length - anchor;

  int lowerSlot(int i) {
    final int j = i - anchor;
    return lead + j + (gapSlot >= 0 && j >= gapSlot ? 1 : 0);
  }

  /// The message at a lower slot; null for the pill, the row and the tail.
  ChatMessage? atLowerSlot(int slot) {
    int j = slot - lead;
    if (j < 0) return null;
    if (gapSlot >= 0) {
      if (j == gapSlot) return null;
      if (j > gapSlot) j--;
    }
    return j < below ? msgs[anchor + j] : null;
  }
}

/// A finger that moved mostly sideways and far enough changes session:
/// +1 next, −1 back, 0 for a scroll, a tap or a hesitant drag (`swipe`).
int swipeStep(double dx, double dy) {
  if (dx.abs() > 70 && dx.abs() > dy.abs() * 2) return dx < 0 ? 1 : -1;
  return 0;
}

/// Background of the desktop chat feed and its dock. Light themes read on
/// `panel`: on Día's `bg` links give 3.86:1 and `faint` 3.75:1, on `panel`
/// about 5.9:1. Dark themes keep `bg`.
Color desktopChatSurface(DesktopPalette pal) => pal.isLight ? pal.panel : pal.bg;

/// One session as the mobile web shows it (`#cv-head`, `#chat-view`,
/// `#cv-dock`): the header with ‹ title ›, the agent's conversation (or the
/// live terminal), and the dock with the pane chips, the key row and the
/// composer. The header shows only in chat mode, as on the web.
class SessionView extends StatefulWidget {
  const SessionView({
    super.key,
    required this.session,
    this.initialPane,
    required this.title,
    this.subtitle,
    this.agent = '',
    this.account = '',
    this.guardHealth = const GuardHealth(),
    this.contextAlerts = const <ContextLimitAlert>[],
    this.contextWarnings = const <ContextLimitAlert>[],
    this.onGuardActionDone,
    required this.terminal,
    this.terminalBuilder,
    this.desktopPalette,
    this.onPrev,
    this.onNext,
    this.onDone,
    this.queue,
    this.onOpenTerminal,
    this.onAsking,
    this.lockToInitialPane = false,
  });

  /// tmux session name, e.g. "term-r23327".
  final String session;

  /// Explicit split pane selected by the host shell (prevents sending `/exit`
  /// or messages to the wrong split before `PaneTracker` resolves).
  final String? initialPane;

  /// When true (multi-pane «Ver todos» Markdown split view), locks this view
  /// strictly to [initialPane] instead of tracking global `savedPanes[session]`.
  final bool lockToInitialPane;

  /// Tab label.
  final String title;

  /// Model line under the title, e.g. "fable-5-2 +1".
  final String? subtitle;

  /// The tool of the pane shown (`claude`, `codex`…), from the feed until the
  /// live pane rows arrive: its discreet mark leads the model line. Empty: a terminal.
  final String agent;

  /// The account of that split as the tabs name it («signara»), after the model
  /// line with a person mark. Empty: not shown.
  final String account;

  /// Guard health of the active pane (from feed, updated by live PaneRow).
  final GuardHealth guardHealth;

  /// Active `>=200k` context alerts from the feed (filtered to this session/pane).
  final List<ContextLimitAlert> contextAlerts;

  /// Active `>=120k` warnings from the feed (filtered to this session/pane).
  final List<ContextLimitAlert> contextWarnings;

  /// Called after a pane-guard action completes so the shell refreshes feed/tabs.
  final VoidCallback? onGuardActionDone;

  /// false = chat feed, true = live terminal.
  final bool terminal;

  /// Optional override for the terminal surface (used by DesktopShell to mount
  /// pure Flutter/GPU [NativeTerminalPane] with zero WebView).
  final Widget Function(BuildContext context, String session, String? pane, String title)? terminalBuilder;

  /// Optional active desktop palette (null on Android -> exact [Orbita] colors).
  final DesktopPalette? desktopPalette;

  /// The ‹ › buttons of cv-head (and a sideways swipe on the feed).
  final VoidCallback? onPrev, onNext;

  /// A message went out or a permission prompt was answered here
  /// («Ponerse al día» moves to the next split).
  final VoidCallback? onDone;

  /// «Ponerse al día» is on: the bar with ‹ and «Siguiente» over the message
  /// box (they call [onPrev] and [onNext]).
  final QueueBar? queue;

  /// «Ver en Terminal» on a question that cannot be answered from the chat:
  /// the shell shows this session's terminal. Null: the button is not shown.
  final VoidCallback? onOpenTerminal;

  /// The chat shows (true) or no longer shows (false) something the person
  /// must answer: a question of any source or a pending approval.
  final ValueChanged<bool>? onAsking;

  @override
  State<SessionView> createState() => _SessionViewState();
}

class _SessionViewState extends State<SessionView> {
  @override
  Widget build(BuildContext context) {
    // Everything that belongs to one session (or locked split pane) is rebuilt
    // cleanly when its identity changes.
    final String bodyKey = widget.lockToInitialPane
        ? '${widget.session}:${widget.initialPane ?? ''}'
        : widget.session;
    return _SessionBody(key: ValueKey<String>(bodyKey), view: widget);
  }
}

enum _TerminalOpsFilter { all, commands, errors }

class _SessionBody extends StatefulWidget {
  const _SessionBody({super.key, required this.view});
  final SessionView view;

  @override
  State<_SessionBody> createState() => _SessionBodyState();
}

class _SessionBodyState extends State<_SessionBody> with RouteAware {
  SessionView get w => widget.view;
  String get session => w.session;

  final Connection _connection = sl.get<Connection>();
  final Outbox _outbox = sl.get<Outbox>();
  final DraftStore _drafts = sl.get<DraftStore>();
  final AppVisibility _appVisible = sl.get<AppVisibility>();
  bool _inView = true;
  bool _ownsVisibleChat = false;

  late final ChatController _chat = ChatController(
    session: session,
    pane: w.lockToInitialPane ? w.initialPane : (savedPanes[session] ?? w.initialPane),
    connection: _connection,
    outbox: _outbox,
    maxRetained: w.desktopPalette != null ? ChatHistory.maxRetainedDesktop : ChatHistory.maxRetainedMobile,
    maxOlderChars: w.desktopPalette != null ? ChatHistory.maxOlderCharsDesktop : ChatHistory.maxOlderCharsMobile,
  );
  late final PaneTracker _panes = PaneTracker(session: session, connection: _connection);
  late final PaneExtensions _ext = PaneExtensions(_connection);
  late final TermKeys _keys = TermKeys(connection: _connection);
  late final SlashTextController _text = SlashTextController(text: _drafts.get(session));
  final FocusNode _focus = FocusNode(debugLabel: 'cv-compose');

  /// The slash commands of the pane's agent, and what the composer shows of
  /// the one being written (its own notifier: a key repaints the list and the
  /// strip, never this view).
  late final SlashCatalog _slashCatalog = SlashCatalog.of(_connection);
  late final SlashController _slash = SlashController(
    text: _text,
    catalog: _slashCatalog,
    focus: _focus,
    target: () => (session: session, pane: _pane, agent: _agent, account: _account),
  );

  /// The digit the composer holds alone while it names a row of the open
  /// question: that row shows «Enter para elegir» ([AskDock] listens).
  final ValueNotifier<String?> _armed = ValueNotifier<String?>(null);

  /// The strip over the desktop box: the command list opens above it.
  final GlobalKey _stripKey = GlobalKey(debugLabel: 'slash-strip');
  late final PinnedScrollController _scroll =
      PinnedScrollController(shouldPin: () => _stick && _edits.editing == null, trailingExtent: _afterCentre);
  final BubbleEdits _edits = BubbleEdits();

  /// One widget instance per message object: an unchanged message returns
  /// the identical widget, so Flutter skips rebuilding it on every poll.
  final Expando<Widget> _views = Expando<Widget>('cv-views');

  // The feed is two lazy slivers around the viewport's centre: the messages
  // from [_anchor] on grow down, the ones before it grow up. Older messages
  // added above never move what is on screen, whatever their height, and no
  // message is built until it is near the screen.
  static const Key _centerKey = ValueKey<String>('cv-center');
  GlobalKey _upperKey = GlobalKey(debugLabel: 'cv-older');
  final GlobalKey _lowerKey = GlobalKey(debugLabel: 'cv-latest');

  /// The centre the upper sliver was last built around.
  ChatMessage? _centred;

  /// The first message of the lower sliver: where the feed's offset 0 is.
  ChatMessage? _anchor;
  _FeedShape? _shape;

  /// Desktop, folded: the first message shown. What the reader already sees
  /// is not folded away again when the next answer starts ([_stableFold]).
  ChatMessage? _foldFloor;
  ChatMarkdownStyle? _foldFloorStyle;

  /// One end-of-frame move to the bottom is waiting ([_jumpToBottomSoon]).
  bool _bottomQueued = false;
  List<ChatMessage>? _indexed;
  Map<ChatMessage, int> _index = Map<ChatMessage, int>.identity();
  int _olderAskedMs = 0;
  int _autoExpandAtMs = 0;
  int _unreadWhileUp = 0;
  int _lastSeenMsgCount = 0;
  bool _manualFold = false;
  Timer? _railIdleTimer;
  // In-chat Ctrl+F search state (highlights without AST reparse).
  bool _searchOpen = false;
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode(debugLabel: 'cv-search');
  String _searchQuery = '';
  List<_SearchHit> _searchMatches = const <_SearchHit>[];
  int _searchCursor = 0;
  int _searchGen = 0;
  final GlobalKey _activeMatchKey = GlobalKey(debugLabel: 'cv-active-match');

  // Terminal Ops view filter (`all` | `commands` | `errors`).
  _TerminalOpsFilter _opsFilter = _TerminalOpsFilter.all;

  String get _paneStyleKey => '$session:${_pane ?? ''}';
  ChatMarkdownStyle get _activeChatStyle => StylePrefs.instance.chatStyleForPane(_paneStyleKey);

  final ValueNotifier<({bool showUp, bool showDown, bool hasLiveBelow, int unreadCount, bool quiet})> _jumpNav =
      ValueNotifier<({bool showUp, bool showDown, bool hasLiveBelow, int unreadCount, bool quiet})>(
    (showUp: false, showDown: false, hasLiveBelow: false, unreadCount: 0, quiet: false),
  );

  /// Closer than this to the top of what is loaded, the page above is asked for.
  static const double _olderNear = 600;

  /// At most one automatic page per this long, however the reader scrolls.
  static const int _olderEveryMs = 700;

  /// Messages between the centre and the first one laid out below it before
  /// the centre moves next to the reader (a change of the list then walks
  /// that many messages at most, not hundreds).
  static const int _recentreAfter = 30;

  bool _covered = false;
  bool _stick = true;
  bool _expanded = false;
  bool _answering = false;
  bool _sendingBox = false;
  bool _appWasVisible = true;
  bool _ctrlArmed = false;
  bool _direct = false;
  bool _dockKeysOpen = false;
  bool _uploadingFile = false;
  String _lastText = '';
  String? _pushedPane;
  int _seenVersion = 0;
  int _outboxCount = 0;
  int _promptEpoch = 0;
  Offset? _swipeFrom;
  bool _swipeCancelled = false;
  bool _linkMenuOpen = false;

  Widget _view(ChatMessage m) =>
      _views[m] ??= RepaintBoundary(child: MessageView(m, edits: _edits, desktop: w.desktopPalette != null));

  /// The pane the dock targets: locked to [initialPane] in multi-pane split
  /// mode, else chosen here, else host shell's active pane, else server's.
  String? get _pane => w.lockToInitialPane
      ? (w.initialPane ?? _chat.pane)
      : (savedPanes[session] ?? w.initialPane ?? _chat.pane);
  bool get _split => _panes.rows.length > 1;

  /// The tool of [_pane] (the header's mark): the live row's, else the feed's.
  String get _agent {
    final String? p = _pane;
    for (final PaneRow r in _panes.rows) {
      if (r.pane == p) return r.agent;
    }
    return w.agent;
  }

  /// The account of [_pane] («main», «jesus-signara»): its skills and plugins
  /// are the ones the slash list offers.
  String get _account {
    final String? p = _pane;
    for (final PaneRow r in _panes.rows) {
      if (r.pane == p) return r.account;
    }
    return w.account;
  }

  GuardHealth get _guardHealth {
    final String? p = _pane;
    for (final PaneRow r in _panes.rows) {
      if (r.pane == p) return r.guardHealth;
    }
    return w.guardHealth;
  }

  @override
  void initState() {
    super.initState();
    _pushedPane = w.lockToInitialPane ? w.initialPane : (savedPanes[session] ?? w.initialPane);
    _lastText = _text.text;
    _appVisible.addListener(_syncVisible);
    _chat.listVersion.addListener(_onListChanged);
    _chat.addListener(_onChatChanged);
    _outbox.addListener(_onOutboxChanged);
    _panes.addListener(_onPanes);
    _ext.addListener(_onExt);
    _text.addListener(_onText);
    _slash.retarget();
    panePicks.addListener(_onPanePick);
    _outboxCount = _outboxHere();
    _scroll.addListener(_onScroll);
    _syncVisible();
    unawaited(StylePrefs.instance.load());
  }

  Future<void> _showRenderedLinkMenu({
    required String target,
    required bool isFile,
    Offset? at,
  }) async {
    if (!mounted || _linkMenuOpen) return;
    _linkMenuOpen = true;
    try {
      // Wait for the current PointerUp / SelectionArea gesture frame to finish
      // so the ModalBarrier does not race with or get dismissed by the same click.
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      final DesktopPalette pal = DesktopPalette.of(context);
      final RenderBox? overlay = Overlay.maybeOf(context)?.context.findRenderObject() as RenderBox?;
      final Size screen = overlay?.size ?? MediaQuery.sizeOf(context);
      final Offset anchor = at ?? Offset(screen.width / 2, screen.height / 2);
      final double dx = anchor.dx.clamp(12.0, (screen.width - 12.0).clamp(12.0, double.infinity));
      final double dy = anchor.dy.clamp(12.0, (screen.height - 12.0).clamp(12.0, double.infinity));

      final String? action = await showMenu<String>(
        context: context,
        color: pal.panel2,
        elevation: 8,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: pal.line2),
        ),
        position: RelativeRect.fromLTRB(
          dx,
          dy + 4,
          (screen.width - dx).clamp(0.0, screen.width),
          (screen.height - (dy + 4)).clamp(0.0, screen.height),
        ),
        items: <PopupMenuEntry<String>>[
          PopupMenuItem<String>(
            enabled: false,
            height: 28,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 340),
              child: Text(
                target,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.dim),
              ),
            ),
          ),
          const PopupMenuDivider(height: 6),
          PopupMenuItem<String>(
            key: const ValueKey<String>('md-link-menu-open'),
            value: 'open',
            height: 36,
            child: Row(
              children: <Widget>[
                Icon(Icons.open_in_new_rounded, size: 15, color: pal.brand),
                const SizedBox(width: 8),
                Text(
                  'Ir directo',
                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, fontWeight: FontWeight.w600, color: pal.text),
                ),
              ],
            ),
          ),
          if (isFile)
            PopupMenuItem<String>(
              key: const ValueKey<String>('md-link-menu-folder'),
              value: 'folder',
              height: 36,
              child: Row(
                children: <Widget>[
                  Icon(Icons.folder_open_rounded, size: 15, color: pal.dim),
                  const SizedBox(width: 8),
                  Text(
                    'Abrir carpeta',
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, color: pal.text),
                  ),
                ],
              ),
            ),
          PopupMenuItem<String>(
            key: const ValueKey<String>('md-link-menu-copy'),
            value: 'copy',
            height: 36,
            child: Row(
              children: <Widget>[
                Icon(Icons.content_copy_rounded, size: 15, color: pal.dim),
                const SizedBox(width: 8),
                Text(
                  isFile ? 'Copiar ruta' : 'Copiar enlace',
                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, color: pal.text),
                ),
              ],
            ),
          ),
        ],
      );
      if (!mounted || action == null) return;
      switch (action) {
        case 'open':
          final bool ok = await DesktopAudio.openExternal(target);
          if (!ok && mounted) {
            unawaited(Clipboard.setData(ClipboardData(text: target)));
            _say(isFile ? 'No se pudo abrir · ruta copiada: $target' : 'No se pudo abrir · enlace copiado: $target');
          }
        case 'folder':
          final bool ok = await DesktopAudio.openParentFolder(target);
          if (!ok && mounted) {
            unawaited(Clipboard.setData(ClipboardData(text: target)));
            _say('No se pudo abrir carpeta · ruta copiada: $target');
          }
        case 'copy':
          await Clipboard.setData(ClipboardData(text: target));
          if (mounted) _say(isFile ? 'Ruta copiada: $target' : 'Enlace copiado: $target');
      }
    } finally {
      _linkMenuOpen = false;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final ModalRoute<void>? route = ModalRoute.of(context);
    if (route != null) AppNavigator.routes.subscribe(this, route);
    // The desktop shell keeps recent chats mounted but hidden, with tickers
    // off: hidden, this chat stops polling like a covered route does.
    final bool inView = TickerMode.of(context);
    if (inView != _inView) {
      _inView = inView;
      _syncVisible();
      if (inView && w.desktopPalette != null) {
        // Back on screen on desktop: typing goes to the composer again.
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _inView && !w.terminal) _focus.requestFocus();
        });
      }
    }
  }

  @override
  void didUpdateWidget(_SessionBody old) {
    super.didUpdateWidget(old);
    if (old.view.terminal != w.terminal) {
      // Back from the terminal: open on the latest message and force a fresh
      // transcript poll so any turns or delivered outbox bubbles from tmux mode
      // reconcile in exact chronological order.
      if (!w.terminal) {
        _stick = true;
        _chat.refreshFromTerminal();
        _jumpToBottomSoon();
      }
      _syncVisible();
    }
  }

  @override
  void dispose() {
    _freeFill?.cancel();
    AppNavigator.routes.unsubscribe(this);
    if (AppNavigator.visibleChat.value == session) AppNavigator.visibleChat.value = null;
    _appVisible.removeListener(_syncVisible);
    _chat.listVersion.removeListener(_onListChanged);
    _chat.removeListener(_onChatChanged);
    _outbox.removeListener(_onOutboxChanged);
    _panes.removeListener(_onPanes);
    _ext.removeListener(_onExt);
    _ext.dispose();
    _text.removeListener(_onText);
    panePicks.removeListener(_onPanePick);
    unawaited(_drafts.flush());
    _chat.dispose();
    _panes.dispose();
    _keys.close();
    _slash.dispose();
    _armed.dispose();
    _railIdleTimer?.cancel();
    _jumpNav.dispose();
    _searchCtrl.dispose();
    _searchFocus.dispose();
    _text.dispose();
    _focus.dispose();
    _scroll.dispose();
    _edits.dispose();
    super.dispose();
  }

  @override
  void didPushNext() {
    _covered = true;
    _syncVisible();
    unawaited(StylePrefs.instance.load());
  }

  @override
  void didPopNext() {
    _covered = false;
    _syncVisible();
    unawaited(StylePrefs.instance.load());
  }

  /// Links and file paths of the messages of this chat ([MarkdownLinkScope]
  /// around its feed): the desktop opens a menu where the link was pressed,
  /// the phone opens the address or copies the path.
  late final MarkdownLinkHandler _links = MarkdownLinkHandler(web: _onWebLink, file: _onFileLink);

  bool _openMediaInApp(String rawTarget, {required bool isFile}) {
    final MediaKind? kind = isFile ? localMediaOf(rawTarget) : mediaOf(rawTarget);
    if (kind == null) return false;
    final String url = isFile ? localMediaUrl(rawTarget) : rawTarget;
    final ResolvedMedia resolved = ChatMediaScope.resolveWith(_connection.server, url);
    final String title = rawTarget.split(RegExp(r'[?#]')).first.split('/').last;
    if (kind == MediaKind.image) {
      unawaited(Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => ImageViewerPage(
            url: resolved.url,
            title: title.isEmpty ? 'Imagen' : title,
            headers: resolved.headers,
          ),
        ),
      ));
      return true;
    }
    unawaited(MediaViewerPage.open(
      context,
      title: title.isEmpty ? 'Multimedia' : title,
      kind: kind,
      url: resolved.url,
      server: resolved.server,
      headers: resolved.headers,
    ));
    return true;
  }

  void _onWebLink(String url, Offset? at) {
    if (!mounted) return;
    if (isDesktopPlatform) {
      unawaited(_showRenderedLinkMenu(target: url, isFile: false, at: at));
      return;
    }
    if (_openMediaInApp(url, isFile: false)) return;
    unawaited(
      NativeChannel.instance.openUrl(url).then((bool opened) {
        if (!opened) {
          unawaited(Clipboard.setData(ClipboardData(text: url)));
          if (mounted) _say('Enlace copiado: $url');
        }
      }),
    );
  }

  void _onFileLink(String pathTarget, Offset? at) {
    if (!mounted) return;
    if (isDesktopPlatform) {
      unawaited(_showRenderedLinkMenu(target: pathTarget, isFile: true, at: at));
      return;
    }
    if (_openMediaInApp(pathTarget, isFile: true)) return;
    unawaited(Clipboard.setData(ClipboardData(text: pathTarget)));
    _say('Ruta copiada: $pathTarget');
  }

  /// Polls only while shown: the transcript in chat mode, the pane rows in both.
  void _syncVisible() {
    // Back from the background: the slash catalogue is checked again (one
    // etag request) the next time a `/` is typed, not now.
    final bool app = _appVisible.value;
    if (app && !_appWasVisible) _slashCatalog.markStale();
    _appWasVisible = app;
    final bool visible = _appVisible.value && !_covered && _inView;
    _chat.setVisible(visible && !w.terminal);
    _panes.setVisible(visible);
    if (visible) {
      AppNavigator.visibleChat.value = session;
      _ownsVisibleChat = true;
    } else if (_ownsVisibleChat) {
      // Only what this chat claimed: a hidden chat must not clear the mark of
      // the surface that is on screen for the same session.
      _ownsVisibleChat = false;
      if (AppNavigator.visibleChat.value == session) AppNavigator.visibleChat.value = null;
    }
  }

  // ---- Panes ---------------------------------------------------------------

  void _onExt() {
    if (mounted) setState(() {});
  }

  void _openChatStylePicker() {
    FocusManager.instance.primaryFocus?.unfocus();
    final DesktopPalette? pal = w.desktopPalette;
    final Color panel = pal?.panel ?? Orbita.panel;
    final Color panel2 = pal?.panel2 ?? Orbita.panel2;
    final Color line = pal?.line ?? Orbita.line;
    final Color line2 = pal?.line2 ?? Orbita.line2;
    final Color brand = pal?.brand ?? Orbita.brand;
    final Color textCol = pal?.text ?? Orbita.text;
    final Color dim = pal?.dim ?? Orbita.dim;
    final Color faint = pal?.faint ?? Orbita.faint;

    unawaited(showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      backgroundColor: panel,
      barrierColor: Colors.black54,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(14)),
        side: BorderSide(color: line2),
      ),
      builder: (BuildContext ctx) => ListenableBuilder(
        listenable: Listenable.merge(<Listenable>[StylePrefs.instance.chatStyle, StylePrefs.instance.chatFontStep]),
        builder: (BuildContext _, Widget? _) {
          final ChatMarkdownStyle current = StylePrefs.instance.chatStyle.value;
          final int step = StylePrefs.instance.chatFontStep.value;
          final int pct = (StylePrefs.chatScaleFactors[step.clamp(0, StylePrefs.maxZoomSteps)] * 100).round();
          return SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Text(
                  'ESTILO DE LECTURA',
                  style: TextStyle(
                    fontFamily: Orbita.mono,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 1.2,
                    color: faint,
                  ),
                ),
                const SizedBox(height: 10),
                for (final ChatMarkdownStyle s in ChatMarkdownStyle.values)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Material(
                      color: s == current ? brand.withValues(alpha: 0.14) : panel2,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                        side: BorderSide(color: s == current ? brand : line),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        key: ValueKey<String>('chat-style-opt-${s.id}'),
                        onTap: () {
                          StylePrefs.instance.setChatStyle(s);
                          Navigator.of(ctx).pop();
                        },
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                          child: Row(
                            children: <Widget>[
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: <Widget>[
                                    Text(
                                      s.label,
                                      style: TextStyle(
                                        fontFamily: Orbita.sans,
                                        fontSize: 14,
                                        fontWeight: FontWeight.w700,
                                        color: s == current ? (pal?.isLight == true ? textCol : brand) : textCol,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      s.subtitle,
                                      style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: dim),
                                    ),
                                  ],
                                ),
                              ),
                              if (s == current) Icon(Icons.check_rounded, size: 18, color: brand),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                const SizedBox(height: 6),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: panel2,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: line),
                  ),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          'Tamaño de texto · $pct%',
                          style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, fontWeight: FontWeight.w600, color: textCol),
                        ),
                      ),
                      WebButton(
                        key: const ValueKey<String>('mobile-chat-zoom-dec'),
                        onTap: step > 0 ? StylePrefs.instance.stepChatFontDown : null,
                        palette: pal,
                        face: panel,
                        ink: textCol,
                        radius: 8,
                        lip: 1,
                        minHeight: 36,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        child: const Text('A−', style: TextStyle(fontFamily: Orbita.mono, fontSize: 12, fontWeight: FontWeight.w700)),
                      ),
                      const SizedBox(width: 6),
                      WebButton(
                        key: const ValueKey<String>('mobile-chat-zoom-reset'),
                        onTap: step > 0 ? StylePrefs.instance.resetChatFontStep : null,
                        palette: pal,
                        face: panel,
                        ink: textCol,
                        radius: 8,
                        lip: 1,
                        minHeight: 36,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        child: Text(step == 0 ? '100%' : '↺', style: const TextStyle(fontFamily: Orbita.mono, fontSize: 12, fontWeight: FontWeight.w700)),
                      ),
                      const SizedBox(width: 6),
                      WebButton(
                        key: const ValueKey<String>('mobile-chat-zoom-inc'),
                        onTap: StylePrefs.instance.stepChatFontUp,
                        palette: pal,
                        face: step >= StylePrefs.maxZoomSteps ? brand.withValues(alpha: 0.2) : panel,
                        ink: textCol,
                        radius: 8,
                        lip: 1,
                        minHeight: 36,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                        child: Text(step >= StylePrefs.maxZoomSteps ? 'A↺' : 'A+', style: const TextStyle(fontFamily: Orbita.mono, fontSize: 12, fontWeight: FontWeight.w700)),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          );
        },
      ),
    ));
  }

  Widget _headStyleChip() {
    final DesktopPalette? pal = w.desktopPalette;
    final Color bg = pal != null ? pal.panel2 : Orbita.bg.withValues(alpha: 0.55);
    final Color line2 = pal?.line2 ?? Orbita.line2;
    final Color textCol = pal?.text ?? Orbita.text;
    final Color dim = pal?.dim ?? Orbita.dim;
    return ValueListenableBuilder<ChatMarkdownStyle>(
      valueListenable: StylePrefs.instance.chatStyle,
      builder: (BuildContext _, ChatMarkdownStyle current, Widget? _) => Tooltip(
        message: 'Estilo de Markdown: ${current.label}',
        child: Semantics(
          button: true,
          label: 'Cambiar estilo de lectura del chat',
          child: Material(
            color: bg,
            shape: StadiumBorder(side: BorderSide(color: line2)),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              key: const ValueKey<String>('chat-style-switcher'),
              onTap: _openChatStylePicker,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 36),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                  child: Center(
                    widthFactor: 1,
                    heightFactor: 1,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(Icons.format_size_rounded, size: 13, color: dim),
                        const SizedBox(width: 4),
                        Text(
                          current.label,
                          style: TextStyle(
                            fontFamily: Orbita.mono,
                            fontSize: 10.5,
                            height: 1.2,
                            fontWeight: FontWeight.w600,
                            color: textCol,
                          ),
                        ),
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
  }

  /// Unified 2B right chip: merges guard status (colored left segment + border tint)
  /// directly into the account / MCP / skills chip (no duplicate floating pill).
  Widget _headRightChip() {
    final String paneId = _pane ?? '';
    final PaneRow row = _panes.rows.where((PaneRow r) => r.pane == paneId).firstOrNull ??
        PaneRow(
          pane: paneId,
          agent: _agent,
          account: w.account,
          guardHealth: _guardHealth,
        );
    return AcctChip(
      row: row,
      summary: _ext.summary(session, row.pane),
      guardHealth: _guardHealth,
      onTap: () => _openAccount(row),
    );
  }

  void _openAccount(PaneRow r) {
    _ext.want(session, <PaneRow>[r], fresh: const Duration(minutes: 1));
    unawaited(showPaneExtensions(
      context,
      r,
      _ext,
      session,
      guardHealth: _guardHealth,
      onActionDone: () {
        unawaited(_panes.refresh());
        w.onGuardActionDone?.call();
      },
    ));
  }

  void _onPanes() {
    _ext.want(session, _panes.rows);
    final ({String pane, bool closed}) c = choosePane(_panes.rows, savedPanes[session] ?? '');
    if (c.closed) {
      final PaneRow? row = _panes.rows.where((PaneRow r) => r.pane == c.pane).firstOrNull;
      _say('El pane que veías se cerró; ahora estás en ${row == null ? c.pane : paneLabel(row)}');
    }
    if (_panes.rows.isNotEmpty && c.pane.isNotEmpty) savePane(session, c.pane);
    _pushPane();
    _slash.retarget();
    if (mounted) setState(() {});
  }

  void _pushPane() {
    if (w.lockToInitialPane) return;
    String? p = savedPanes[session];
    if (p == null) {
      final String fallback = _panes.rows.isNotEmpty
          ? choosePane(_panes.rows, '').pane
          : (w.initialPane ?? '');
      if (fallback.isEmpty) return;
      p = fallback;
    }
    if (p == _pushedPane) return;
    final bool sameLivePane = _pushedPane == null && p == _chat.pane;
    _pushedPane = p;
    if (sameLivePane) return;
    _expanded = false;
    _anchor = null;
    _shape = null;
    _foldFloor = null;
    _stick = true;
    if (_edits.editing case final ChatMessage m) _edits.restore(m);
    _chat.setPane(p);
  }

  /// The split was chosen elsewhere («Ponerse al día», the tab bar).
  void _onPanePick() {
    _pushPane();
    _slash.retarget();
    if (mounted) setState(() {});
  }

  void _selectPane(String pane) {
    if (savedPanes[session] == pane) return;
    savePane(session, pane);
    _pushPane();
    _slash.retarget();
    _syncArmed();
    setState(() {});
  }

  Future<void> _confirmClosePane(PaneRow row) async {
    final String label = paneWord(row);
    // Desktop themes the dialog with its palette; the phone keeps the fixed
    // Orbita colours it always had.
    final DesktopPalette? pal = w.desktopPalette;
    final Color ink = pal?.text ?? Orbita.text;
    final Color dim = pal?.dim ?? Orbita.dim;
    final Color danger = pal?.err ?? const Color(0xFFF85149);
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        backgroundColor: pal?.panel2 ?? Orbita.panel,
        shape: pal == null
            ? null
            : RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: BorderSide(color: pal.line2),
              ),
        title: Text(
          '¿Cerrar split «$label»?',
          style: TextStyle(fontFamily: Orbita.sans, color: ink, fontSize: 16, fontWeight: FontWeight.w700),
        ),
        content: Text(
          'Termina el proceso de este panel. Los demás splits siguen abiertos.',
          style: TextStyle(fontFamily: Orbita.sans, color: dim, fontSize: 13.5),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text('Cancelar', style: TextStyle(color: dim)),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('Cerrar split', style: TextStyle(color: danger, fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    // Through the handoff controller: a handoff running on that pane refuses
    // it there, and the body's `ok` is what counts as closed.
    final HandoffExitResult res = await HandoffController.shared.exitPane(
      session,
      row.pane,
      closeTerminal: true,
    );
    if (!mounted) return;
    if (res.ok) {
      showWebToast(context, 'Split cerrado');
      unawaited(_panes.refresh());
      w.onGuardActionDone?.call();
    } else {
      showWebToast(
        context,
        res.message.isEmpty ? 'No se pudo cerrar el split' : 'No se pudo cerrar el split: ${res.message}',
        error: true,
      );
    }
  }

  // ---- Scroll: stick to the bottom only when already there -----------------

  bool get _atBottom {
    if (!_scroll.hasClients) return true;
    final ScrollPosition p = _scroll.position;
    if (!p.hasContentDimensions) return true;
    // The feed scrolls from `minScrollExtent`, below 0 while older messages
    // sit above the centre.
    final double end = _scroll.bottom;
    final double reach = end - p.minScrollExtent;
    if (reach <= 0) return true;
    // Cap the stickiness slop to 25% of what can be scrolled so feeds with
    // small overflow (<120 px) can always unpin when the user scrolls up.
    final double slop = math.min(48.0, math.max(4.0, reach * 0.25));
    return p.pixels >= end - slop;
  }

  bool _hasHiddenOlder() {
    final ChatMarkdownStyle chatStyle = _activeChatStyle;
    final List<ChatMessage> rawMsgs = _chat.messages;
    final List<ChatMessage> msgs = (chatStyle == ChatMarkdownStyle.terminal && _opsFilter != _TerminalOpsFilter.all)
        ? rawMsgs
            .where((ChatMessage m) =>
                _opsFilter == _TerminalOpsFilter.errors ? messageHasError(m) : messageHasCommand(m))
            .toList()
        : rawMsgs;
    if (msgs.isEmpty) return _chat.hasOlder;
    final _FeedShape? s = _shape;
    final int from = s != null && identical(s.msgs, msgs) ? s.from : foldIndex(msgs);
    return from > 0 || _chat.hasOlder;
  }

  void _maybeAutoExpandOnScrollUp() {
    if (_expanded || _manualFold || !_hasHiddenOlder()) return;
    final int now = WidgetsBinding.instance.currentSystemFrameTimeStamp.inMilliseconds;
    if (_autoExpandAtMs != 0 && now - _autoExpandAtMs < 400) return;
    _autoExpandAtMs = now;
    // Defer out of synchronous ScrollNotification/overscroll dispatch so
    // Android's StretchingOverscrollIndicator never hits "Build scheduled during frame".
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _expanded || _manualFold || !_hasHiddenOlder()) return;
      _toggleMore();
    });
  }

  void _scheduleRailQuiet() {
    _railIdleTimer?.cancel();
    _railIdleTimer = Timer(const Duration(milliseconds: 2200), () {
      if (!mounted) return;
      final ({bool showUp, bool showDown, bool hasLiveBelow, int unreadCount, bool quiet}) cur = _jumpNav.value;
      if (!cur.quiet && (cur.showUp || cur.showDown) && !cur.hasLiveBelow) {
        _jumpNav.value = (
          showUp: cur.showUp,
          showDown: cur.showDown,
          hasLiveBelow: cur.hasLiveBelow,
          unreadCount: cur.unreadCount,
          quiet: true,
        );
      }
    });
  }

  void _syncJumpNav({bool activeScroll = false}) {
    if (!_scroll.hasClients) return;
    final ScrollPosition p = _scroll.position;
    if (!p.hasContentDimensions) return;
    final double above = p.pixels - p.minScrollExtent;
    final double below = _scroll.bottom - p.pixels;
    if (_stick || below <= 48) {
      _unreadWhileUp = 0;
    }
    // Never float controls when sitting comfortably at the bottom of the chat.
    final bool showDown = (!_stick && below > 180) || _chat.gapIndex != null;
    final bool showUp = showDown && (above > 280 || (!_expanded && _hasHiddenOlder()));
    final bool hasLiveBelow = _unreadWhileUp > 0 || _chat.gapIndex != null;
    final bool quiet = activeScroll ? false : (_jumpNav.value.quiet && !hasLiveBelow);
    final ({bool showUp, bool showDown, bool hasLiveBelow, int unreadCount, bool quiet}) next = (
      showUp: showUp,
      showDown: showDown,
      hasLiveBelow: hasLiveBelow,
      unreadCount: _unreadWhileUp,
      quiet: quiet,
    );
    if (_jumpNav.value != next) _jumpNav.value = next;
    if ((showUp || showDown) && activeScroll && !hasLiveBelow) {
      _scheduleRailQuiet();
    } else if (!showUp && !showDown) {
      _railIdleTimer?.cancel();
    }
  }

  void _openSearch() {
    if (!_searchOpen) {
      setState(() => _searchOpen = true);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _searchFocus.requestFocus();
        _searchCtrl.selection = TextSelection(baseOffset: 0, extentOffset: _searchCtrl.text.length);
      }
    });
  }

  void _closeSearch() {
    if (!_searchOpen && _searchQuery.isEmpty) return;
    setState(() {
      _searchOpen = false;
      _searchQuery = '';
      _searchMatches = const <_SearchHit>[];
      _searchCursor = 0;
      _searchGen++;
    });
    _searchCtrl.clear();
  }

  List<ChatMessage> _visibleSearchMessages() {
    final ChatMarkdownStyle chatStyle = _activeChatStyle;
    final List<ChatMessage> rawMsgs = _chat.messages;
    return (chatStyle == ChatMarkdownStyle.terminal && _opsFilter != _TerminalOpsFilter.all)
        ? rawMsgs
            .where((ChatMessage m) =>
                _opsFilter == _TerminalOpsFilter.errors ? messageHasError(m) : messageHasCommand(m))
            .toList()
        : rawMsgs;
  }

  void _updateSearchQuery(String raw) {
    final String q = raw.trim();
    final List<_SearchHit> matches = <_SearchHit>[];
    if (q.isNotEmpty) {
      final String low = q.toLowerCase();
      final List<ChatMessage> msgs = _visibleSearchMessages();
      for (int i = 0; i < msgs.length; i++) {
        final String hay = plainOf(msgs[i]).toLowerCase();
        final String effectiveId = msgs[i].id.isNotEmpty ? msgs[i].id : '#$i';
        int at = hay.indexOf(low);
        int occ = 0;
        while (at >= 0) {
          matches.add(_SearchHit(
            msgIndex: i,
            msgId: effectiveId,
            occurrenceInMsg: occ,
          ));
          occ++;
          at = hay.indexOf(low, at + low.length);
        }
      }
    }
    setState(() {
      _searchQuery = q;
      _searchMatches = matches;
      _searchCursor = matches.isEmpty ? 0 : matches.length - 1;
      _searchGen++;
    });
    if (matches.isNotEmpty) {
      _jumpToSearchHit(matches[_searchCursor]);
    }
  }

  void _stepSearchMatch(int delta) {
    if (_searchMatches.isEmpty) return;
    final int next = (_searchCursor + delta) % _searchMatches.length;
    setState(() {
      _searchCursor = next < 0 ? next + _searchMatches.length : next;
      _searchGen++;
    });
    _jumpToSearchHit(_searchMatches[_searchCursor]);
  }

  void _centerActiveMatch({required int retries}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final BuildContext? matchCtx = _activeMatchKey.currentContext;
      if (matchCtx != null && matchCtx.mounted) {
        final bool reduced = MediaQuery.disableAnimationsOf(context);
        unawaited(Scrollable.ensureVisible(
          matchCtx,
          alignment: 0.45,
          duration: reduced ? Duration.zero : const Duration(milliseconds: 180),
          curve: Curves.easeOutCubic,
        ));
        _syncJumpNav(activeScroll: true);
        return;
      }
      if (retries > 0) {
        _centerActiveMatch(retries: retries - 1);
        return;
      }
      // Fallback if match sits in a non-searchable widget: center message top
      // comfortably below the floating search bar instead of edge-pinning at 0.
      if (_scroll.hasClients && _scroll.position.hasContentDimensions) {
        final ScrollPosition p = _scroll.position;
        final double centered = (0.0 - p.viewportDimension * 0.28)
            .clamp(p.minScrollExtent, p.maxScrollExtent);
        _scroll.jumpTo(centered);
        _syncJumpNav(activeScroll: true);
      }
    });
  }

  void _jumpToSearchHit(_SearchHit hit) {
    final List<ChatMessage> msgs = _visibleSearchMessages();
    if (hit.msgIndex < 0 || hit.msgIndex >= msgs.length) return;
    final ChatMessage targetMsg = msgs[hit.msgIndex];
    final bool sameAnchor = _expanded &&
        _anchor != null &&
        (identical(_anchor, targetMsg) ||
            (_anchor!.id.isNotEmpty && _anchor!.id == targetMsg.id));
    _edits.finishOpen();
    _manualFold = false;
    _stick = false;
    if (!sameAnchor) {
      setState(() {
        _expanded = true;
        _anchor = targetMsg;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_scroll.hasClients) return;
        final ScrollPosition p = _scroll.position;
        if (p.hasContentDimensions) {
          final double initial = (0.0 - p.viewportDimension * 0.28)
              .clamp(p.minScrollExtent, p.maxScrollExtent);
          _scroll.jumpTo(initial);
        }
        _centerActiveMatch(retries: 3);
      });
    } else {
      _centerActiveMatch(retries: 2);
    }
  }

  void _jumpToMessageIndex(int idx) {
    final List<ChatMessage> msgs = _visibleSearchMessages();
    if (idx < 0 || idx >= msgs.length) return;
    _edits.finishOpen();
    _manualFold = false;
    _stick = false;
    setState(() {
      _expanded = true;
      _anchor = msgs[idx];
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final ScrollPosition p = _scroll.position;
      if (p.hasContentDimensions) {
        final double centered = (0.0 - p.viewportDimension * 0.22)
            .clamp(p.minScrollExtent, p.maxScrollExtent);
        _scroll.jumpTo(centered);
      }
      _syncJumpNav(activeScroll: true);
    });
  }

  KeyEventResult _handleSessionShortcut(FocusNode _, KeyEvent ev) {
    if (ev is! KeyDownEvent) return KeyEventResult.ignored;
    final bool primary = defaultTargetPlatform == TargetPlatform.macOS
        ? (HardwareKeyboard.instance.isMetaPressed && !HardwareKeyboard.instance.isControlPressed)
        : HardwareKeyboard.instance.isControlPressed;
    if (primary &&
        ev.logicalKey == LogicalKeyboardKey.keyF &&
        !HardwareKeyboard.instance.isShiftPressed &&
        !HardwareKeyboard.instance.isAltPressed &&
        !w.terminal) {
      _openSearch();
      return KeyEventResult.handled;
    }
    if (ev.logicalKey == LogicalKeyboardKey.escape && _searchOpen) {
      _closeSearch();
      return KeyEventResult.handled;
    }
    // Alt+Left / Alt+Right steps across multi-question AskCard tabs in Markdown view.
    if (!w.terminal &&
        HardwareKeyboard.instance.isAltPressed &&
        !HardwareKeyboard.instance.isShiftPressed &&
        !HardwareKeyboard.instance.isControlPressed &&
        !HardwareKeyboard.instance.isMetaPressed &&
        (_chat.ask?.tabs.length ?? 0) > 1) {
      if (ev.logicalKey == LogicalKeyboardKey.arrowLeft) {
        unawaited(_stepAskTab(-1));
        return KeyEventResult.handled;
      }
      if (ev.logicalKey == LogicalKeyboardKey.arrowRight) {
        unawaited(_stepAskTab(1));
        return KeyEventResult.handled;
      }
    }
    // Alt+Shift+1..5 switches the active chat reading view quickly.
    if (!w.terminal &&
        HardwareKeyboard.instance.isAltPressed &&
        HardwareKeyboard.instance.isShiftPressed &&
        !HardwareKeyboard.instance.isControlPressed &&
        !HardwareKeyboard.instance.isMetaPressed) {
      final int? idx = switch (ev.logicalKey) {
        LogicalKeyboardKey.digit1 => 0,
        LogicalKeyboardKey.digit2 => 1,
        LogicalKeyboardKey.digit3 => 2,
        LogicalKeyboardKey.digit4 => 3,
        LogicalKeyboardKey.digit5 => 4,
        _ => null,
      };
      if (idx != null && idx < ChatMarkdownStyle.values.length) {
        final ChatMarkdownStyle chosen = ChatMarkdownStyle.values[idx];
        if (StylePrefs.instance.hasPaneOverride(_paneStyleKey)) {
          StylePrefs.instance.setPaneChatStyle(_paneStyleKey, chosen);
        } else {
          StylePrefs.instance.setChatStyle(chosen);
        }
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  void _jumpToTop() {
    _edits.finishOpen();
    _manualFold = false;
    _stick = false;
    final bool reduced = mounted && MediaQuery.disableAnimationsOf(context);
    void go(ScrollPosition p) {
      if (reduced) {
        _scroll.jumpTo(p.minScrollExtent);
      } else {
        unawaited(_scroll.animateTo(
          p.minScrollExtent,
          duration: const Duration(milliseconds: 240),
          curve: Curves.easeOutCubic,
        ));
      }
    }

    if (!_expanded && _hasHiddenOlder()) {
      _toggleMore();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_scroll.hasClients) return;
        final ScrollPosition p = _scroll.position;
        if (!p.hasContentDimensions) return;
        go(p);
        if (_chat.hasOlder && !_chat.loadingOlder) _loadOlder();
      });
      return;
    }
    if (!_scroll.hasClients) return;
    final ScrollPosition p = _scroll.position;
    if (!p.hasContentDimensions) return;
    go(p);
    if (_chat.hasOlder && !_chat.loadingOlder) _loadOlder();
  }

  void _jumpToBottomManual() {
    _unreadWhileUp = 0;
    if (_chat.gapIndex != null) {
      _backToLatest();
      return;
    }
    _edits.finishOpen();
    _stick = true;
    if (!_scroll.hasClients) return;
    final ScrollPosition p = _scroll.position;
    if (!p.hasContentDimensions) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      _scroll.jumpTo(_scroll.bottom);
    } else {
      unawaited(_scroll.animateTo(
        _scroll.bottom,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      ));
    }
    _syncJumpNav(activeScroll: true);
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    final ScrollPosition p = _scroll.position;
    if (p.userScrollDirection == ScrollDirection.forward) {
      _stick = false;
    } else {
      _stick = _atBottom;
    }
    _syncJumpNav(activeScroll: true);
    if (!p.hasContentDimensions) return;
    final double above = p.pixels - p.minScrollExtent;
    // Automatically unfold older buffered messages when the reader scrolls up
    // near the top of a folded view, so pagination feels seamless without
    // forcing a click on «Ver N mensajes anteriores».
    if (!_expanded) {
      if (above <= 220 && p.userScrollDirection != ScrollDirection.reverse) {
        _maybeAutoExpandOnScrollUp();
      }
      return;
    }
    // Which end gives way when the kept messages go over their bound.
    _chat.readingOlder = !_stick && above < p.maxScrollExtent - p.pixels;
    // Near the top of what is loaded and not going down: the page above, at
    // most one on its way and one per `_olderEveryMs`.
    if (above > _olderNear || p.userScrollDirection == ScrollDirection.reverse) return;
    if (!_chat.hasOlder || _chat.loadingOlder || _chat.olderError != null) return;
    // Frame time: scrolling only happens in frames, and no clock is read per scroll event.
    final int now = WidgetsBinding.instance.currentSystemFrameTimeStamp.inMilliseconds;
    if (_olderAskedMs != 0 && now - _olderAskedMs < _olderEveryMs) return;
    _olderAskedMs = now;
    _loadOlder();
  }

  void _loadOlder() => unawaited(_chat.loadOlder());

  void _backToLatest() {
    _edits.finishOpen();
    _anchor = null;
    _shape = null;
    _foldFloor = null;
    _stick = true;
    _chat.backToLatest();
    _jumpToBottomSoon();
  }

  void _onListChanged() {
    final int v = _chat.listVersion.value;
    if (v == _seenVersion) return;
    _seenVersion = v;
    final int count = _chat.messages.length;
    if (!_stick && _lastSeenMsgCount > 0 && count > _lastSeenMsgCount) {
      _unreadWhileUp += count - _lastSeenMsgCount;
    }
    _lastSeenMsgCount = count;
    _settleAnchor();
    if (_stick && _edits.editing == null) _jumpToBottomSoon();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncJumpNav();
    });
  }

  // ---- Feed geometry: the centre follows the reader -------------------------

  int _indexIn(List<ChatMessage> msgs, ChatMessage m) {
    if (!identical(_indexed, msgs)) {
      _indexed = msgs;
      _index = Map<ChatMessage, int>.identity();
      for (int i = 0; i < msgs.length; i++) {
        _index[msgs[i]] = i;
      }
    }
    final int? i = _index[m];
    if (i != null) return i;
    // The same message with new content (a tool group that grew) is another object.
    return m.id.isEmpty ? -1 : msgs.indexWhere((ChatMessage x) => x.id == m.id);
  }

  /// Where the folded desktop feed starts. A fresh feed starts at [folded]
  /// (the last answer). From then on its first message stays the first one:
  /// when the next answer begins, the prompt just sent and the answer before
  /// it stay on screen and the conversation grows downwards, instead of
  /// everything above the new answer folding away under the reader's eyes.
  int _stableFold(List<ChatMessage> msgs, int folded, ChatMarkdownStyle style) {
    if (_foldFloorStyle != style) {
      _foldFloorStyle = style;
      _foldFloor = null;
    }
    if (msgs.isEmpty) return folded;
    int from = folded;
    final ChatMessage? floor = _foldFloor;
    if (floor != null) {
      final int at = _indexIn(msgs, floor);
      if (at >= 0) {
        if (at < folded) from = at;
      } else {
        // The floor left the top of what is kept in memory while the same
        // conversation went on: start at the first message kept. Another
        // list altogether (a cleared conversation) folds as a fresh one.
        final _FeedShape? s = _shape;
        if (s != null && s.msgs.isNotEmpty && _indexIn(msgs, s.msgs.last) >= 0) from = 0;
      }
    }
    _foldFloor = msgs[from];
    return from;
  }

  /// Unified horizontal feed & composer gutter so content, mode bars and dock
  /// align on the exact same vertical axis at every viewport width.
  double _feedSidePadding(double maxWidth, {required bool isDesktop, required ChatMarkdownStyle style}) {
    if (style == ChatMarkdownStyle.lectura) {
      return isDesktop ? (maxWidth < 520 ? 12.0 : 32.0) : 12.0;
    }
    if (!isDesktop) return style == ChatMarkdownStyle.denso ? 8.0 : 10.0;
    if (maxWidth < 520) return 10.0;
    if (maxWidth < 820) return 16.0;
    return 20.0;
  }

  double _dockMaxWidth(ChatMarkdownStyle style, double side) {
    if (style == ChatMarkdownStyle.lectura) return 794.0;
    return style.wideMaxWidth + side * 2;
  }

  /// Length of the feed from its centre to its end ([PinnedScrollController.trailingExtent]).
  double? _afterCentre() {
    final _FeedShape? s = _shape;
    final double? extent = _sliver(_lowerKey)?.geometry?.scrollExtent;
    return s == null || extent == null ? null : s.padTop + extent + s.padBottom;
  }

  RenderSliverMultiBoxAdaptor? _sliver(GlobalKey key) {
    final RenderObject? ro = key.currentContext?.findRenderObject();
    return ro is RenderSliverMultiBoxAdaptor ? ro : null;
  }

  /// Layout offset and height of the child at [slot], if it is laid out.
  (double, double)? _laidOut(GlobalKey key, int slot) {
    final RenderSliverMultiBoxAdaptor? list = _sliver(key);
    if (list == null) return null;
    for (RenderBox? c = list.firstChild; c != null; c = list.childAfter(c)) {
      final SliverMultiBoxAdaptorParentData pd = c.parentData! as SliverMultiBoxAdaptorParentData;
      if (pd.index != slot) continue;
      final double? at = pd.layoutOffset;
      return at == null || !c.hasSize ? null : (at, c.size.height);
    }
    return null;
  }

  /// Where the top of [m] is, in pixels from the feed's offset 0, in the
  /// layout on screen. Null when it is not laid out (far from the screen).
  double? _edgeOf(ChatMessage m) {
    final _FeedShape? s = _shape;
    final int? i = s?.index[m];
    if (s == null || i == null || i < s.from) return null;
    if (i < s.anchor) {
      // The upper sliver grows up from the centre: slot 0 is right above it.
      final (double, double)? c = _laidOut(_upperKey, s.anchor - 1 - i);
      return c == null ? null : -(c.$1 + c.$2);
    }
    final (double, double)? c = _laidOut(_lowerKey, s.lowerSlot(i));
    return c == null ? null : s.padTop + c.$1;
  }

  /// Makes [m] the centre of the feed without moving what is on screen. Only
  /// when its place is known: a message far from the screen stays where it is.
  /// [shift]: how much shorter the gap above [m] gets in the next layout.
  bool _recentreOn(ChatMessage m, {double shift = 0}) {
    final double? edge = _edgeOf(m);
    if (edge == null) return false;
    _anchor = m;
    _scroll.moveOrigin(edge + shift);
    return true;
  }

  /// A message laid out next to the reader: the first one below the centre,
  /// else the nearest one above it.
  ChatMessage? _nearReader(_FeedShape s) {
    final RenderBox? low = _sliver(_lowerKey)?.firstChild;
    if (low != null) {
      final ChatMessage? m = s.atLowerSlot((low.parentData! as SliverMultiBoxAdaptorParentData).index ?? -1);
      if (m != null) return m;
    }
    final RenderBox? up = _sliver(_upperKey)?.firstChild;
    if (up == null) return null;
    final int i = s.anchor - 1 - ((up.parentData! as SliverMultiBoxAdaptorParentData).index ?? -1);
    return i >= s.from && i < s.anchor ? s.msgs[i] : null;
  }

  /// The list changed (a poll, a page of older messages) and the old layout
  /// is still on screen: choose the centre of the next one so that nothing
  /// the reader sees moves and the next layout starts next to them.
  void _settleAnchor() {
    final _FeedShape? s = _shape;
    if (!_expanded || s == null || s.msgs.isEmpty) return;
    final List<ChatMessage> now = _chat.messages;
    if (now.isEmpty || identical(now, s.msgs)) return;
    // Older messages came in above the first one shown: it becomes the
    // centre and they go above it. (Already the centre: nothing to do.)
    final ChatMessage top = s.msgs[s.from];
    final int at = _indexIn(now, top);
    if (at > 0) {
      // A tool line under an answer sits closer to it (8 px) than the first
      // message did to the row above it: its text must not move either.
      final ChatMarkdownStyle st = _activeChatStyle;
      final double gap = w.desktopPalette != null ? st.turnGap : math.min(st.turnGap, 12.0);
      final bool docks = top.role == ChatRole.tool && now[at - 1].role == ChatRole.assistant;
      final double toolShift = math.max(0.0, gap - 8.0);
      if (s.anchor != s.from) {
        _recentreOn(top, shift: docks ? toolShift : 0);
      } else if (docks && toolShift > 0) {
        _scroll.moveOrigin(toolShift);
      }
      return;
    }
    final ChatMessage? anchor = _anchor;
    final bool lost = anchor == null || _indexIn(now, anchor) < 0;
    final ChatMessage? near = _nearReader(s);
    if (near == null || _indexIn(now, near) < 0) return;
    if (lost || (s.index[near] ?? s.anchor) - s.anchor > _recentreAfter) _recentreOn(near);
  }

  String? _askSeen;
  bool _workingSeen = false;

  /// A prompt or the typing dots appearing below the last message keep a
  /// reader who was at the bottom there.
  void _onChatChanged() {
    final String? ask = _chat.ask?.signature;
    final bool working = _chat.working;
    // The digit waiting in the box names a row of the menu as it is now.
    _syncArmed();
    _reportAsking();
    if (ask == _askSeen && working == _workingSeen) return;
    _askSeen = ask;
    _workingSeen = working;
    if (_stick && _edits.editing == null) _jumpToBottomSoon();
  }

  bool? _askingReported;

  /// Tells the shell whether this chat shows something to answer (a question
  /// of any source, a pending approval): its alert veil then stays folded.
  void _reportAsking() {
    final ValueChanged<bool>? tell = w.onAsking;
    if (tell == null) return;
    final bool asking = _chat.ask != null || _chat.hubApproval != null;
    if (asking == _askingReported) return;
    _askingReported = asking;
    // The shell rebuilds: never from inside a build or a layout.
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) tell(asking);
      });
    } else {
      tell(asking);
    }
  }

  /// After a click on the question card the caret is back in the desktop
  /// box, so the next «3» + Enter or Alt+3 lands where the person expects.
  void _refocusBox() {
    if (w.desktopPalette == null || w.terminal || !mounted) return;
    if (!_focus.hasFocus) _focus.requestFocus();
  }

  int _outboxHere() =>
      _outbox.itemsForPane(session, _pane, livePanes: _panes.rows.map((PaneRow r) => r.pane)).length;

  void _onOutboxChanged() {
    final int n = _outboxHere();
    if (n > _outboxCount) _stick = true; // our own new message: follow it
    _outboxCount = n;
    if (_stick) _jumpToBottomSoon();
  }

  /// Layout already keeps a reader who is at the end there
  /// ([PinnedScrollController]); this brings back one who is not (their own
  /// message just went out, the keyboard came up).
  ///
  /// Several things ask for it in the same frame (the outbox, the list, the
  /// typing dots, the send itself): they share one move.
  void _jumpToBottomSoon() {
    if (_bottomQueued) return;
    _bottomQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _bottomQueued = false;
      if (!mounted || !_scroll.hasClients || !_stick) return;
      final ScrollPosition p = _scroll.position;
      if (p.isScrollingNotifier.value) return;
      final double end = _scroll.bottom;
      if ((p.pixels - end).abs() > 0.5) _scroll.jumpTo(end);
    });
  }

  Future<void> _attachDesktopFile() async {
    final String? path = await DesktopAudio.pickLocalFile();
    if (path == null || path.isEmpty || !mounted) return;
    final String cur = _text.text;
    final String next = cur.trim().isEmpty ? path : '$cur $path';
    _text.value = TextEditingValue(text: next, selection: TextSelection.collapsed(offset: next.length));
    _focus.requestFocus();
  }

  Future<void> _attachMobileFile() async {
    if (_uploadingFile) return;
    final ComandosApi? api = _connection.api;
    if (api == null) {
      _say('Sin conexión con el equipo para subir archivos');
      return;
    }
    PickedFile? picked;
    try {
      picked = await NativeChannel.instance.pickFile();
    } on StateError catch (e) {
      if (mounted) _say(e.message);
      return;
    } catch (_) {
      if (mounted) _say('No se pudo abrir el selector de archivos');
      return;
    }
    if (picked == null || !mounted) return;

    final File localFile = File(picked.path);
    setState(() => _uploadingFile = true);
    _say('Subiendo ${picked.name} a R2…');
    try {
      final UploadedFile uploaded = await api.uploadFile(
        file: localFile,
        name: picked.name,
        contentType: picked.mime,
      );
      if (!mounted) return;
      final String cur = _text.text;
      final String next = cur.trim().isEmpty ? uploaded.path : '$cur ${uploaded.path}';
      _text.value = TextEditingValue(text: next, selection: TextSelection.collapsed(offset: next.length));
      _focus.requestFocus();
      _say(uploaded.storage == 'r2' ? 'Subido a R2: ${uploaded.name}' : 'Adjuntado: ${uploaded.name}');
    } on ApiException catch (e) {
      if (mounted) _say('Error al subir: ${e.userMessage}');
    } catch (_) {
      if (mounted) _say('No se pudo subir ${picked.name}');
    } finally {
      unawaited(localFile.delete().catchError((Object _) => localFile));
      if (mounted) setState(() => _uploadingFile = false);
    }
  }

  /// Handles `Ctrl+V` in the desktop Chat composer: if the system clipboard
  /// currently holds an image (`image/png`, `image/jpeg`, `image/webp`), saves
  /// it to a temp file and appends its path; otherwise falls back to pasting
  /// plain text at the current cursor/selection.
  Future<void> _pasteDesktopClipboard() async {
    final String? imgPath = await DesktopAudio.pasteClipboardImage();
    if (!mounted) return;
    if (imgPath != null && imgPath.isNotEmpty) {
      final String cur = _text.text;
      final String next = cur.trim().isEmpty ? imgPath : '$cur $imgPath';
      _text.value = TextEditingValue(text: next, selection: TextSelection.collapsed(offset: next.length));
      _focus.requestFocus();
      _say('Imagen pegada: ${imgPath.split('/').last}');
      return;
    }
    final ClipboardData? clip = await Clipboard.getData(Clipboard.kTextPlain);
    final String text = clip?.text ?? '';
    if (!mounted || text.isEmpty) return;
    final TextSelection sel = _text.selection;
    final String cur = _text.text;
    if (sel.isValid) {
      final int start = sel.start.clamp(0, cur.length);
      final int end = sel.end.clamp(start, cur.length);
      final String next = cur.replaceRange(start, end, text);
      _text.value = TextEditingValue(
        text: next,
        selection: TextSelection.collapsed(offset: start + text.length),
      );
    } else {
      final String next = '$cur$text';
      _text.value = TextEditingValue(text: next, selection: TextSelection.collapsed(offset: next.length));
    }
    _focus.requestFocus();
  }

  Future<void> _toggleDesktopDictation() async {
    if (DesktopAudio.instance.recording.value) {
      final ({String text, String? error}) res = await DesktopAudio.instance.stopAndTranscribe();
      if (!mounted) return;
      if (res.error != null) {
        _say(res.error!);
      } else if (res.text.isNotEmpty) {
        final String cur = _text.text;
        final String next = cur.trim().isEmpty ? res.text : '$cur ${res.text}';
        _text.value = TextEditingValue(text: next, selection: TextSelection.collapsed(offset: next.length));
        _focus.requestFocus();
      }
      return;
    }
    final String? err = await DesktopAudio.instance.startRecording();
    if (err != null && mounted) _say(err);
  }

  Future<void> _toggleDesktopSpeak() async {
    if (DesktopAudio.instance.speaking.value) {
      await DesktopAudio.instance.stopSpeaking();
      return;
    }
    String text = '';
    for (final ChatMessage m in _chat.messages.reversed) {
      if (m.role == ChatRole.assistant && m.text.trim().isNotEmpty) {
        text = m.text.trim();
        break;
      }
    }
    if (text.isEmpty) {
      _say('No hay respuesta del agente para leer.');
      return;
    }
    final String? err = await DesktopAudio.instance.speak(text);
    if (err != null && mounted) _say(err);
  }

  // ---- Messages to the person ---------------------------------------------

  void _say(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  // ---- Composer: Ctrl and Teclado directo ----------------------------------

  /// The open question's «Type something» row, when the agent asks with one
  /// (not a permission nor a panel the person opened).
  /// Why the box does not send while a question is open: with rows to tap,
  /// answer it first; with none, its keys or the terminal are the way.
  String get _blockedWhy {
    final AskPrompt? a = _chat.ask;
    return a != null && (a.onlyPanel || !a.answerable) ? kAnswerWithKeys : kAnswerPromptFirst;
  }

  AskOption? get _freeRow {
    final AskPrompt? a = _chat.ask;
    // A question read from the transcript has its «Other» in the terminal
    // only: the desktop refuses text for it, so the box never writes there.
    if (a == null || a.opened || !a.answerable || a.freeInTerminal || w.terminal) return null;
    for (final AskOption o in a.options) {
      if (o.kind == AskKind.free) return o;
    }
    return null;
  }

  Timer? _freeFill;

  /// The box under a question with «Type something» writes in that row: the
  /// terminal's row fills a moment after the last key, as on the card.
  void _mirrorFree(String t) {
    final AskPrompt? a = _chat.ask;
    final AskOption? o = _freeRow;
    _freeFill?.cancel();
    if (a == null || o == null || !_focus.hasFocus) return;
    if (_freeText(t) == o.value) return;
    _freeFill = Timer(const Duration(milliseconds: 450), () {
      _freeFill = null;
      // Read again now: the commands of this agent may have arrived since.
      final String want = _freeText(_text.text);
      if (want != o.value) unawaited(_chat.fillPrompt(a, o, want.trim()));
    });
  }

  /// What the box's text means for «Type something». Nothing when it is a
  /// lone digit that names a row (Enter picks that row; and what the row held
  /// before is emptied, so «25» minus a key does not leave «25» there), and
  /// nothing when it is a slash command or one being picked from the list:
  /// a command is never an answer.
  String _freeText(String t) {
    if (_armedOption(t) != null) return '';
    final SlashState s = _slash.value;
    if (s.open || s.recognized != null || _commandOf(t) != null) return '';
    return t;
  }

  /// The row of the open question that [text] names when it is one digit and
  /// nothing else («2»): Enter picks it. Null for any other text, a question
  /// that cannot be answered from here, or a digit with no row.
  AskOption? _armedOption(String text) {
    final AskPrompt? a = _chat.ask;
    if (a == null || !a.answerable || w.terminal) return null;
    final String t = text.trim();
    if (t.length != 1) return null;
    final int u = t.codeUnitAt(0);
    if (u < 0x31 || u > 0x39) return null;
    for (final AskOption o in a.options) {
      if (o.key == t && o.kind != AskKind.free) return o;
    }
    return null;
  }

  void _syncArmed() => _armed.value = _armedOption(_text.text)?.key;

  /// Alt+digit: picks that row of the open question at once. True when a row
  /// was picked (the key is then not the composer's).
  bool _answerDigit(String digit) {
    final AskPrompt? a = _chat.ask;
    if (a == null || !a.answerable || w.terminal || _answering) return false;
    for (final AskOption o in a.options) {
      if (o.key == digit && o.kind != AskKind.free) {
        unawaited(_answer(a, o));
        return true;
      }
    }
    return false;
  }

  /// Keys the composer hands over before it reads them: the slash list's
  /// (↑ ↓ Tab Esc, Enter on a partial word) and Alt+digit for a question.
  KeyEventResult _composerKey(KeyEvent ev) {
    final KeyEventResult slash = _slash.handleKey(ev);
    if (slash != KeyEventResult.ignored) return slash;
    final String? digit = AskDock.altDigit(ev);
    if (digit != null && _answerDigit(digit)) return KeyEventResult.handled;
    return KeyEventResult.ignored;
  }

  /// A key of the question card's key row: it goes to the pane.
  Future<void> _askKey(String key) async {
    final TermKey? term = switch (key) {
      'Up' => TermKey.up,
      'Down' => TermKey.down,
      'Left' => TermKey.left,
      'Right' => TermKey.right,
      'Tab' => TermKey.tab,
      'Space' => TermKey.space,
      'Enter' => TermKey.enter,
      'Escape' => TermKey.escape,
      _ => null,
    };
    final String? e = term != null
        ? await _keys.press(term, session: session, pane: _pane, split: _split)
        : await _keys.httpKey(key, session: session, pane: _pane);
    if (e != null) _say(e);
    _chat.poke();
    // TUI menus (Claude Code / AGY) take ~100–250ms to redraw the new tab or
    // selection; follow-up pokes ensure AskCard updates immediately.
    Future<void>.delayed(const Duration(milliseconds: 220), () {
      if (mounted) _chat.poke();
    });
    Future<void>.delayed(const Duration(milliseconds: 520), () {
      if (mounted) _chat.poke();
    });
  }

  Future<void> _stepAskTab(int step) async {
    if (step == 0) return;
    final int count = step.abs().clamp(1, 12);
    final TermKey dir = step < 0 ? TermKey.left : TermKey.right;
    for (int i = 0; i < count; i++) {
      final String? e = await _keys.press(dir, session: session, pane: _pane, split: _split);
      if (e != null) {
        _say(e);
        break;
      }
      if (i + 1 < count) {
        await Future<void>.delayed(const Duration(milliseconds: 70));
      }
    }
    if (!mounted) return;
    _chat.poke();
    Future<void>.delayed(const Duration(milliseconds: 220), () {
      if (mounted) _chat.poke();
    });
    Future<void>.delayed(const Duration(milliseconds: 520), () {
      if (mounted) _chat.poke();
    });
  }

  void _onText() {
    final String t = _text.text;
    final String before = _lastText;
    _lastText = t;
    if (t != before) {
      _syncArmed();
      _mirrorFree(t);
      // The desktop chat box has no [Composer] under it to keep the draft.
      if (w.desktopPalette != null && !w.terminal) _drafts.set(session, t);
    }
    if (!_ctrlArmed || t.length != before.length + 1) return;
    // The next letter typed while «Ctrl» is armed goes to the pane as Ctrl+letter.
    int at = 0;
    while (at < before.length && before.codeUnitAt(at) == t.codeUnitAt(at)) {
      at++;
    }
    final String ch = t[at];
    _lastText = before;
    _text.value = TextEditingValue(text: before, selection: TextSelection.collapsed(offset: at.clamp(0, before.length)));
    setState(() => _ctrlArmed = false);
    unawaited(_keys.ctrl(ch, session: session, pane: _pane, split: _split).then((String? e) {
      if (e != null) _say(e);
    }));
  }

  Future<void> _sendEnter() async {
    // With anything open in the pane (a menu, or a screen this app cannot
    // read as one) an Enter would accept whatever row the cursor is on. The
    // card's own keys and «Ver en Terminal» are the way.
    if (_chat.ask != null && !w.terminal) {
      _say(_blockedWhy);
      return;
    }
    final String? e = await _keys.press(TermKey.enter, session: session, pane: _pane, split: _split);
    if (e != null) _say(e);
    _chat.poke();
  }

  // ---- Dock keys -----------------------------------------------------------

  Future<void> _onKey(DockKey k) async {
    final TermKey? term = switch (k) {
      DockKey.escape => TermKey.escape,
      DockKey.ctrlc => TermKey.ctrlc,
      DockKey.backspace => TermKey.backspace,
      DockKey.tab => TermKey.tab,
      DockKey.left => TermKey.left,
      DockKey.up => TermKey.up,
      DockKey.down => TermKey.down,
      DockKey.right => TermKey.right,
      DockKey.space => TermKey.space,
      DockKey.enter => TermKey.enter,
      _ => null,
    };
    if (term != null) {
      final String? e = await _keys.press(term, session: session, pane: _pane, split: _split);
      if (e != null) _say(e);
      if (term == TermKey.escape ||
          term == TermKey.ctrlc ||
          term == TermKey.space ||
          term == TermKey.enter) {
        _chat.poke();
      }
      return;
    }
    switch (k) {
      case DockKey.one || DockKey.two:
        final String? e = await _keys.httpKey(k == DockKey.one ? '1' : '2', session: session, pane: _pane);
        if (e != null) _say(e);
        _chat.poke();
      case DockKey.select || DockKey.history:
        await showTerminalHistory(context, session: session, pane: _pane);
      case DockKey.copy:
        await showTerminalHistory(context,
            session: session, pane: _pane, status: 'Selecciona texto para copiar, o pulsa Copiar todo.');
      case DockKey.panes:
        final String? p = await showPanes(context, session: session);
        if (p != null && p.startsWith('%')) {
          _selectPane(p);
          unawaited(_panes.refresh());
        }
      case DockKey.paste:
        await _paste();
      case DockKey.keyboard:
        setState(() {
          _direct = !_direct;
          _ctrlArmed = false;
        });
      case DockKey.ctrl:
        setState(() => _ctrlArmed = !_ctrlArmed);
        if (_ctrlArmed && !_direct) _focus.requestFocus();
      default:
        break;
    }
  }

  /// «Pegar»: in the chat it fills the draft; over the terminal it pastes into
  /// the pane (bracketed, no Enter), as the web does.
  Future<void> _paste() async {
    final ClipboardData? clip = await Clipboard.getData(Clipboard.kTextPlain);
    final String text = clip?.text ?? '';
    if (text.isEmpty) {
      _say('No se pudo leer el portapapeles; mantén presionado el campo para pegar');
      return;
    }
    if (!w.terminal) {
      final String next = '${_text.text}$text';
      _text.value = TextEditingValue(text: next, selection: TextSelection.collapsed(offset: next.length));
      _focus.requestFocus();
      return;
    }
    final ComandosApi? api = _connection.api;
    if (api == null) return;
    try {
      await api.requestOk('POST', '/paste', body: <String, Object?>{'session': session, 'pane': ?_pane, 'text': text});
    } on ApiException catch (e) {
      _say(e.userMessage);
    }
  }

  // ---- Feed actions -------------------------------------------------------

  /// True when answered.
  Future<bool> _answer(AskPrompt shown, AskOption o, {String? text}) async {
    // One answer at a time: a second tap while the first is on its way would
    // land on whatever menu comes next.
    if (_answering) return false;
    setState(() => _answering = true);
    final String? err;
    try {
      err = await _chat.answerPrompt(shown, o, text: text);
    } catch (_) {
      // Whatever went wrong, the card must not stay dimmed and dead.
      if (mounted) {
        setState(() => _answering = false);
        _say('No se pudo responder. Inténtalo de nuevo.');
      }
      return false;
    }
    if (!mounted) return err == null;
    setState(() => _answering = false);
    if (err != null) {
      _say(err);
    } else if (!ChatController.staysOpen(shown, o)) {
      // Hidden by now (the person moved on while this was sent): stepping
      // «ponerse al día» from here would skip the session they are on.
      if (_inView) w.onDone?.call();
    }
    return err == null;
  }

  Future<void> _decideHub(HubApproval approval, {required bool approve}) async {
    if (_answering) return;
    setState(() => _answering = true);
    final String? err;
    try {
      err = await _chat.decideHubApproval(approval, approve: approve);
    } catch (_) {
      // The question card shares this flag: it must not stay dead.
      if (mounted) {
        setState(() => _answering = false);
        _say('No se pudo responder. Inténtalo de nuevo.');
      }
      return;
    }
    if (!mounted) return;
    setState(() => _answering = false);
    if (err != null) {
      _say(err);
    } else {
      _say(approve ? 'Confirmado' : 'Cancelado');
      if (_inView) w.onDone?.call();
    }
  }

  /// Prefills the composer with a command (from shell blocks, slash bubbles,
  /// or `_ToolLines`) without auto-sending so the user stays in control.
  void _prefillCommand(String cmd) {
    final String clean = cmd.trim();
    if (clean.isEmpty) return;
    _text.text = clean;
    _text.selection = TextSelection.collapsed(offset: clean.length);
    unawaited(_drafts.setNow(session, clean));
    _focus.requestFocus();
    _say('Comando cargado en la caja de texto');
  }

  /// "Editar" on a failed message: the text goes back to the composer. If
  /// later messages of this session wait behind it, the item stays in the
  /// queue holding them until the edited text is sent (it takes the item's
  /// place) or the person discards the edit.
  Future<void> _editOutbox(OutboxItem item) async {
    final String cur = _text.text;
    final String merged = cur.trim().isEmpty ? item.text : '${item.text}\n${cur.trimLeft()}';
    _text.text = merged;
    _text.selection = TextSelection.collapsed(offset: merged.length);
    await _drafts.setNow(session, merged);
    final List<OutboxItem> all = _outbox.itemsFor(session);
    final int at = all.indexWhere((OutboxItem i) => i.id == item.id);
    final bool holdsOthers = at >= 0 && all.skip(at + 1).any((OutboxItem i) => i.isPending || i.needsHuman);
    if (holdsOthers) {
      await _outbox.beginEdit(item.id);
    } else {
      await _outbox.discard(item.id);
    }
  }

  /// «Descartar»: a failed or uncertain message goes; one still waiting its
  /// turn goes unless a request for it just went out.
  Future<void> _discardOutbox(OutboxItem item) async {
    if (!item.isPending) return _outbox.discard(item.id);
    final bool gone = await _outbox.cancelQueued(item.id);
    if (!gone) _say('Ya se está enviando; espera a ver si llega.');
  }

  void _toggleMore() {
    _edits.finishOpen();
    final ChatMarkdownStyle chatStyle = _activeChatStyle;
    final List<ChatMessage> rawMsgs = _chat.messages;
    final List<ChatMessage> msgs = (chatStyle == ChatMarkdownStyle.terminal && _opsFilter != _TerminalOpsFilter.all)
        ? rawMsgs
            .where((ChatMessage m) =>
                _opsFilter == _TerminalOpsFilter.errors ? messageHasError(m) : messageHasCommand(m))
            .toList()
        : rawMsgs;
    if (!_expanded) {
      // Older messages open above the last answer, which becomes the centre
      // (the pill and the padding above it leave): it stays where it is.
      // On desktop the folded feed may start before the last answer
      // ([_stableFold]): its first message is the one that stays put, or one
      // next to the reader when that one is far above the screen.
      final _FeedShape? s = _shape;
      final int folded =
          s != null && identical(s.msgs, msgs) && s.from < msgs.length ? s.from : foldIndex(msgs);
      if (msgs.isNotEmpty) {
        final ChatMessage top = msgs[folded];
        if (!_recentreOn(top)) {
          final ChatMessage? near = s == null ? null : _nearReader(s);
          if (near == null || _indexIn(msgs, near) < 0 || !_recentreOn(near)) _anchor = top;
        }
      }
      setState(() {
        _expanded = true;
        _manualFold = false;
      });
      // Nothing kept above the first message shown: the first page comes now.
      if (folded == 0 && _chat.hasOlder) _loadOlder();
      return;
    }
    // Folded again: the feed starts at the pill above the last answer. Not
    // pinned while it changes shape: the offset set here is the one.
    _stick = false;
    _manualFold = true;
    _chat.readingOlder = false;
    if (_scroll.hasClients) _scroll.position.correctPixels(0);
    setState(() {
      _expanded = false;
      _anchor = null;
      _foldFloor = null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _stick = _atBottom;
    });
  }

  // ---- Swipe between sessions ---------------------------------------------

  void _pointerDown(PointerDownEvent e) {
    _swipeFrom = e.position;
    _swipeCancelled = _edits.editing != null;
  }

  void _pointerUp(PointerUpEvent e) {
    final Offset? from = _swipeFrom;
    _swipeFrom = null;
    if (from == null || _swipeCancelled) return;
    final Offset d = e.position - from;
    final int step = swipeStep(d.dx, d.dy);
    if (step > 0) w.onNext?.call();
    if (step < 0) w.onPrev?.call();
  }

  bool _onInnerScroll(ScrollNotification n) {
    // Scrolling code/table sideways or actively scrolling vertically is not a session swipe.
    if (n.metrics.axis == Axis.horizontal && n is ScrollStartNotification) _swipeCancelled = true;
    if (n.metrics.axis == Axis.vertical && n is ScrollUpdateNotification && (n.scrollDelta?.abs() ?? 0) > 4) {
      _swipeCancelled = true;
    }
    if (n.metrics.axis == Axis.vertical && n is OverscrollNotification && n.overscroll < -2) {
      _maybeAutoExpandOnScrollUp();
    }
    return false;
  }

  void _onPointerSignal(PointerSignalEvent e) {
    if (e is PointerScrollEvent && e.scrollDelta.dy < -4 && !_expanded) {
      if (!_scroll.hasClients) return;
      final ScrollPosition p = _scroll.position;
      if (!p.hasContentDimensions || (p.pixels - p.minScrollExtent) <= 220) {
        _maybeAutoExpandOnScrollUp();
      }
    }
  }

  // ---- Build ---------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final double keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final DesktopPalette? pal = w.desktopPalette;
    final bool isDesktop = pal != null;
    // The ink of a recognised «/command» in the box: the theme's brand.
    _text.accent = pal?.brand ?? Orbita.brand;
    // DesktopShell already renders Zone D ContextGuardBanner above SessionView;
    // avoid double-stacking mobile PaneGuardOverlay on top of it.
    final PaneGuardInfo? guardInfo = (w.terminal || isDesktop)
        ? null
        : PaneGuardInfo.resolve(
            session: session,
            pane: _pane,
            project: w.title,
            guardHealth: _guardHealth,
            alerts: w.contextAlerts,
            warnings: w.contextWarnings,
          );
    final Color baseSurfaceBg = isDesktop ? desktopChatSurface(pal) : Orbita.bg;
    Color surfaceBgFor(ChatMarkdownStyle activeStyle) => switch (activeStyle) {
          // Terminal: slightly deeper obsidian console canvas in dark, crisp paper in light.
          ChatMarkdownStyle.terminal when isDesktop => pal.isLight
              ? Color.lerp(baseSurfaceBg, pal.panel2, 0.35)!
              : Color.lerp(Colors.black, baseSurfaceBg, 0.70)!,
          // Documento: subtle recessed desk backdrop behind the continuous paper page.
          ChatMarkdownStyle.documento when isDesktop => pal.isLight
              ? Color.lerp(baseSurfaceBg, pal.panel2, 0.55)!
              : Color.lerp(Colors.black, baseSurfaceBg, 0.80)!,
          _ => baseSurfaceBg,
        };
    return Focus(
      skipTraversal: true,
      onKeyEvent: _handleSessionShortcut,
      child: ListenableBuilder(
        listenable: Listenable.merge(<Listenable>[StylePrefs.instance.chatStyle, StylePrefs.instance.paneChatOverrides]),
        builder: (BuildContext _, Widget? child) => ColoredBox(
          color: surfaceBgFor(_activeChatStyle),
          child: child,
        ),
        child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // Desktop: the pane header above carries the title and the style pill.
          if (!w.terminal && !isDesktop)
            Builder(builder: (BuildContext _) {
              final PaneRow? activeRow = _panes.rows.where((PaneRow r) => r.pane == (_pane ?? '')).firstOrNull;
              final String headEffort = effectivePaneEffort(
                _agent,
                activeRow?.model ?? (w.subtitle ?? ''),
                activeRow?.effort ?? '',
              );
              return _Head(
                title: w.title,
                subtitle: w.subtitle,
                effort: headEffort,
                agent: _agent,
                account: w.account,
                styleChip: _headStyleChip(),
                rightChip: _headRightChip(),
                onAutoCall: () => unawaited(
                  CallScreen.open(
                    context,
                    session: session,
                    sessionTitle: w.title,
                    pane: _pane,
                  ),
                ),
                onPrev: w.onPrev,
                onNext: w.onNext,
              );
            }),
          Expanded(
            child: w.terminal
                // A phone's terminal draws no guard: this pane's handoff job
                // is painted over its top edge, without resizing it. (The
                // desktop's native terminal carries its own banner.)
                ? (isDesktop
                    ? (w.terminalBuilder?.call(context, session, _pane, w.title) ??
                        TerminalPane(session: session, pane: _pane, label: w.title))
                    : HandoffStripOver(
                        session: session,
                        pane: _pane ?? '',
                        child: w.terminalBuilder?.call(context, session, _pane, w.title) ??
                            TerminalPane(session: session, pane: _pane, label: w.title),
                      ))
                // The feed, and under it (over the composer, out of the
                // scroll) what waits for the person. Always the same two
                // children: a question coming or going never remounts the feed.
                : LayoutBuilder(
                    builder: (BuildContext context, BoxConstraints box) => Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        Expanded(
                          child: PaneGuardOverlay(
                            info: guardInfo,
                            // With no alert it still shows this pane's
                            // handoff job. The desktop draws its own banner.
                            session: isDesktop ? null : session,
                            pane: isDesktop ? null : _pane,
                            promptEpoch: _promptEpoch,
                            // The veil covers the chat: a caret left in the
                            // box would keep the command list over it.
                            onExpanded: () {
                              if (_focus.hasFocus) _focus.unfocus();
                            },
                            onActionDone: () {
                              unawaited(_panes.refresh());
                              w.onGuardActionDone?.call();
                            },
                            child: Stack(
                              fit: StackFit.expand,
                              children: <Widget>[
                                ChatAutoReader(chat: _chat, session: session),
                                Listener(
                                  behavior: HitTestBehavior.translucent,
                                  onPointerSignal: _onPointerSignal,
                                  child: ChatMediaScope(
                                    server: _connection.server,
                                    child: MarkdownLinkScope(
                                      handler: _links,
                                      onRunCommand: _prefillCommand,
                                      child: ListenableBuilder(
                                        listenable: Listenable.merge(<Listenable>[
                                          StylePrefs.instance.chatFontStep,
                                          StylePrefs.instance.chatStyle,
                                          StylePrefs.instance.paneChatOverrides,
                                        ]),
                                        builder: (BuildContext ctx, Widget? child) {
                                          final int step = StylePrefs.instance.chatFontStep.value;
                                          final double factor = StylePrefs.chatScaleFactors[step.clamp(0, StylePrefs.maxZoomSteps)];
                                          final MediaQueryData mq = MediaQuery.of(ctx);
                                          final double curScale = mq.textScaler.scale(1.0);
                                          final double clamped = (curScale * factor).clamp(0.8, 2.0);
                                          final _SearchHit? activeHit = (_searchOpen &&
                                                  _searchMatches.isNotEmpty &&
                                                  _searchCursor < _searchMatches.length)
                                              ? _searchMatches[_searchCursor]
                                              : null;
                                          final Widget body = ChatStyleScope(
                                            style: _activeChatStyle,
                                            child: MarkdownSearchScope(
                                              query: _searchOpen ? _searchQuery : '',
                                              activeMessageId: activeHit?.msgId,
                                              activeOccurrence: activeHit?.occurrenceInMsg ?? 0,
                                              activeMatchKey: activeHit != null ? _activeMatchKey : null,
                                              generation: _searchGen,
                                              child: child!,
                                            ),
                                          );
                                          if ((clamped - curScale).abs() < 0.01) return body;
                                          return MediaQuery(
                                            data: mq.copyWith(textScaler: TextScaler.linear(clamped)),
                                            child: body,
                                          );
                                        },
                                        child: _feed(),
                                      ),
                                    ),
                                  ),
                                ),
                                if (_searchOpen)
                                  Positioned(
                                    top: 8,
                                    left: 12,
                                    right: 12,
                                    child: Center(
                                      child: ConstrainedBox(
                                        constraints: const BoxConstraints(maxWidth: 520),
                                        child: _ChatSearchBar(
                                          controller: _searchCtrl,
                                          focusNode: _searchFocus,
                                          query: _searchQuery,
                                          matchCount: _searchMatches.length,
                                          currentMatch: _searchMatches.isEmpty ? 0 : _searchCursor + 1,
                                          palette: pal,
                                          onChanged: _updateSearchQuery,
                                          onPrev: () => _stepSearchMatch(-1),
                                          onNext: () => _stepSearchMatch(1),
                                          onClose: _closeSearch,
                                        ),
                                      ),
                                    ),
                                  ),
                                ListenableBuilder(
                                  listenable: Listenable.merge(<Listenable>[
                                    StylePrefs.instance.chatStyle,
                                    StylePrefs.instance.paneChatOverrides,
                                  ]),
                                  builder: (BuildContext ctx, Widget? _) {
                                    final ChatMarkdownStyle st = _activeChatStyle;
                                    final double railW = isDesktop ? 36.0 : 44.0;
                                    final double contentW = st.wideMaxWidth;
                                    final double gutter = (box.maxWidth - contentW) / 2.0;
                                    final double rightOffset = isDesktop
                                        ? (gutter >= railW + 24.0 ? gutter - railW - 10.0 : 8.0)
                                        : 10.0 + MediaQuery.paddingOf(ctx).right;
                                    final int totalMsgs = _chat.messages.length;
                                    final List<double> matchTicks = (_searchOpen && totalMsgs > 1 && _searchMatches.isNotEmpty)
                                        ? <double>[
                                            for (final int idx in <int>{
                                              for (final _SearchHit h in _searchMatches) h.msgIndex,
                                            })
                                              idx / (totalMsgs - 1),
                                          ]
                                        : const <double>[];
                                    return Positioned(
                                      right: rightOffset,
                                      bottom: isDesktop ? 14.0 : 12.0,
                                      child: RepaintBoundary(
                                        child: ValueListenableBuilder<
                                            ({bool showUp, bool showDown, bool hasLiveBelow, int unreadCount, bool quiet})>(
                                          valueListenable: _jumpNav,
                                          builder: (
                                            BuildContext c,
                                            ({bool showUp, bool showDown, bool hasLiveBelow, int unreadCount, bool quiet}) nav,
                                            Widget? _,
                                          ) =>
                                              _ScrollRail(
                                            showUp: nav.showUp,
                                            showDown: nav.showDown,
                                            hasLiveBelow: nav.hasLiveBelow,
                                            unreadCount: nav.unreadCount,
                                            quiet: nav.quiet,
                                            isDesktop: isDesktop,
                                            palette: pal,
                                            matchTicks: matchTicks,
                                            onSearch: totalMsgs > 0 ? _openSearch : null,
                                            onTop: _jumpToTop,
                                            onBottom: _jumpToBottomManual,
                                          ),
                                        ),
                                      ),
                                    );
                                  },
                                ),
                              ],
                            ),
                          ),
                        ),
                        // The guard's folded bar (a phone) is part of this
                        // height: the dock leaves it its room.
                        if (isDesktop)
                          _askDock(
                            box.maxHeight,
                            keyboard: keyboard,
                            isDesktop: isDesktop,
                            reserve: guardInfo == null ? 0 : PaneGuardOverlay.slimBarHeight,
                          )
                        else
                          // A phone also leaves room for this pane's handoff
                          // strip, which sits under the bar. Only the dock
                          // rebuilds when the job comes or goes.
                          ValueListenableBuilder<HandoffJob?>(
                            valueListenable: HandoffController.shared.listenableFor(session, _pane ?? ''),
                            builder: (BuildContext _, HandoffJob? job, Widget? _) => _askDock(
                              box.maxHeight,
                              keyboard: keyboard,
                              isDesktop: isDesktop,
                              reserve: (guardInfo == null ? 0 : PaneGuardOverlay.slimBarHeight) +
                                  (job == null ? 0 : HandoffProgressStrip.reserveHeight),
                            ),
                          ),
                      ],
                    ),
                  ),
          ),
          isDesktop && !w.terminal ? _desktopDock(pal) : _dock(keyboard),
        ],
      ),
      ),
    );
  }

  /// Other panes of this session currently waiting for the person (visible
  /// even while the active pane has a prompt so concurrent approvals aren't hidden).
  List<PaneRow> get _otherAskingPanes {
    if (!_split) return const <PaneRow>[];
    final String? here = _pane;
    return <PaneRow>[
      for (final PaneRow r in _panes.rows)
        if (r.pane != here && r.status == 'waiting') r,
    ];
  }

  /// The most the dock may take of [available] (the chat's height). Generous
  /// flex room so multi-option AI prompts display all choices without cramped
  /// internal scrolling; short cards still shrink tightly to their content
  /// (`MainAxisSize.min`). Never under 96 while there is room, and always
  /// keeps a visible strip of conversation (plus [reserve]) above it.
  static double askDockHeight(double available, {required bool desktop, required bool keyboard, double reserve = 0}) {
    if (!available.isFinite) return 480;
    final double share = desktop ? (available < 620 ? .72 : .65) : (keyboard ? .50 : .74);
    final double most = available - 56 - reserve;
    return math.max(0, math.min(math.max(96, available * share), most));
  }

  /// Upper ceiling when the user expands or drags the approval dock taller.
  static double askDockExpandedHeight(double available, {double reserve = 0}) {
    if (!available.isFinite) return 680;
    final double most = available - 56 - reserve;
    return math.max(0, math.min(available * .86, most));
  }

  /// What waits for the person, fixed over the composer ([AskDock]),
  /// scrolling inside only when taller than [askDockHeight] (or expanded).
  Widget _askDock(double available, {required double keyboard, required bool isDesktop, double reserve = 0}) {
    final double maxHeight =
        askDockHeight(available, desktop: isDesktop, keyboard: keyboard > 0, reserve: reserve);
    final double expandedMaxHeight = askDockExpandedHeight(available, reserve: reserve);
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[_chat, StylePrefs.instance.chatStyle, StylePrefs.instance.paneChatOverrides]),
      builder: (BuildContext context, Widget? _) {
        final List<PaneRow> others = _otherAskingPanes;
        final PaneRow? other = others.isEmpty ? null : others.first;
        final ChatMarkdownStyle st = _activeChatStyle;
        final double dockMaxW = st == ChatMarkdownStyle.lectura ? 860.0 : math.min(st.wideMaxWidth + 96.0, 1260.0);
        return AskDock(
          ask: _chat.ask,
          hubApproval: _chat.hubApproval,
          busy: _answering,
          maxHeight: maxHeight,
          expandedMaxHeight: expandedMaxHeight,
          maxWidth: dockMaxW,
          onActed: _refocusBox,
          desktop: isDesktop,
          keyboardOpen: keyboard > 0,
          armed: _armed,
          onAnswer: (AskPrompt a, AskOption o, String? text) => unawaited(_answer(a, o, text: text)),
          onFill: (AskPrompt a, AskOption o, String text) async {
            final String? err = await _chat.fillPrompt(a, o, text);
            if (err != null && mounted) _say(err);
          },
          onDecideHub: (HubApproval h, bool approve) => unawaited(_decideHub(h, approve: approve)),
          onKey: (String key) => unawaited(_askKey(key)),
          onTabStep: (int step) => unawaited(_stepAskTab(step)),
          onOpenTerminal: w.onOpenTerminal,
          onAltDigit: _answerDigit,
          otherPaneLabel: other == null ? null : paneLabel(other),
          otherPaneCount: others.length,
          onOtherPane: other == null ? null : () => _selectPane(other.pane),
        );
      },
    );
  }

  /// «/compact» when [text] starts with a command of this pane's agent, from
  /// the set already in memory (never a request): the outbox draws it as a
  /// pill. A path («/home/x») or an unknown word is plain text.
  String? _commandOf(String text) {
    final String? word = slashWordOf(text);
    if (word == null) return null;
    final SlashCommand? c = _slashCatalog.peek(session, _pane, _agent, _account)?.exact(word);
    // The text as typed keeps its own case: the pill shows what was sent.
    return c == null ? null : word;
  }

  Widget _feed() {
    return Listener(
      onPointerDown: _pointerDown,
      onPointerUp: _pointerUp,
      child: NotificationListener<ScrollNotification>(
        onNotification: _onInnerScroll,
        child: SelectionArea(
          onSelectionChanged: (SelectedContent? c) {
            // Selecting text with a long press is not a swipe.
            if (c != null && c.plainText.isNotEmpty) _swipeCancelled = true;
          },
          child: ListenableBuilder(
            // The catalogue's version: a command sent before its set arrived
            // gets its pill when it does.
            // `feedRev`, not the controller: the open question is drawn out
            // of this list, and its cursor moving is not a reason to rebuild it.
            listenable: Listenable.merge(<Listenable>[
              _chat.feedRev,
              _outbox,
              _slashCatalog.version,
              StylePrefs.instance.chatStyle,
              StylePrefs.instance.paneChatOverrides,
            ]),
            builder: (BuildContext context, Widget? _) => _buildScroll(),
          ),
        ),
      ),
    );
  }

  Widget _buildScroll() {
    final ApiException? error = _chat.error;
    final DesktopPalette? pal = w.desktopPalette;
    final ChatMarkdownStyle st = _activeChatStyle;
    final Widget scroll = _scrollView();
    final Widget? modeBar = st == ChatMarkdownStyle.documento
        ? _documentoTocBar(pal)
        : (st == ChatMarkdownStyle.terminal ? _terminalOpsBar(pal) : null);
    if (error == null && modeBar == null) return scroll;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (error != null)
          _Strip(
            text: error.userMessage,
            color: _chat.gone ? (pal?.err ?? Orbita.err) : (pal?.waiting ?? Orbita.waiting),
            onTap: _chat.gone ? null : _chat.poke,
          ),
        if (modeBar != null) modeBar,
        Expanded(child: scroll),
      ],
    );
  }

  Widget? _documentoTocBar(DesktopPalette? pal) {
    final List<ChatMessage> msgs = _chat.messages;
    if (msgs.isEmpty) return null;
    final List<(int msgIdx, int level, String title)> entries = <(int, int, String)>[];
    for (int i = 0; i < msgs.length; i++) {
      for (final (int lvl, String title) in messageHeadings(msgs[i])) {
        entries.add((i, lvl, title));
      }
    }
    if (entries.length < 2) return null;
    final Color line = pal?.line ?? Orbita.line;
    final Color dim = pal?.dim ?? Orbita.dim;
    final Color textCol = pal?.text ?? Orbita.text;
    final Color brand = pal?.brand ?? Orbita.brand;

    Future<void> copyThreadMd() async {
      final String fullMd = msgs
          .map((ChatMessage m) => switch (m.role) {
                ChatRole.user => '### Tú\n\n${m.text}',
                ChatRole.assistant => m.text,
                ChatRole.tool => '```text\n${m.text}\n```',
              })
          .join('\n\n---\n\n');
      await Clipboard.setData(ClipboardData(text: fullMd));
      if (!mounted) return;
      _say('Hilo copiado como Markdown');
    }

    return Container(
      key: const ValueKey<String>('documento-toc-bar'),
      color: Colors.transparent,
      child: LayoutBuilder(
        builder: (BuildContext _, BoxConstraints barBox) {
          final bool isDesk = pal != null;
          final double side = _feedSidePadding(barBox.maxWidth, isDesktop: isDesk, style: ChatMarkdownStyle.documento);
          final Widget row = Padding(
            padding: EdgeInsets.fromLTRB(side, 6, side, 2),
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 4,
              children: <Widget>[
                PopupMenuButton<int>(
                  key: const ValueKey<String>('documento-toc-menu'),
                  tooltip: 'Saltar a cualquier sección del documento',
                  color: pal?.panel2 ?? Orbita.panel2,
                  onSelected: _jumpToMessageIndex,
                  itemBuilder: (BuildContext _) => <PopupMenuEntry<int>>[
                    for (final (int idx, int lvl, String title) in entries.take(40))
                      PopupMenuItem<int>(
                        value: idx,
                        height: 34,
                        child: Padding(
                          padding: EdgeInsets.only(left: (lvl - 1).clamp(0, 4) * 10.0),
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontFamily: Orbita.sans,
                              fontSize: lvl <= 2 ? 12.5 : 11.5,
                              fontWeight: lvl <= 2 ? FontWeight.w600 : FontWeight.w400,
                              color: textCol,
                            ),
                          ),
                        ),
                      ),
                  ],
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(Icons.toc_rounded, size: 13.5, color: dim),
                        const SizedBox(width: 5),
                        Text(
                          'Índice (${entries.length})',
                          style: TextStyle(
                            fontFamily: Orbita.sans,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w500,
                            color: dim,
                            fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                          ),
                        ),
                        const SizedBox(width: 2),
                        Icon(Icons.expand_more_rounded, size: 13.5, color: dim),
                      ],
                    ),
                  ),
                ),
                Material(
                  color: Colors.transparent,
                  borderRadius: BorderRadius.circular(6),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    key: const ValueKey<String>('documento-copy-thread'),
                    onTap: () => unawaited(copyThreadMd()),
                    hoverColor: textCol.withValues(alpha: 0.06),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Icon(Icons.description_outlined, size: 12.5, color: dim),
                          const SizedBox(width: 4),
                          Text('Copiar MD', style: TextStyle(fontFamily: Orbita.sans, fontSize: 11.5, fontWeight: FontWeight.w500, color: dim)),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          );
          return isDesk
              ? Center(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: _dockMaxWidth(ChatMarkdownStyle.documento, side)),
                    child: SizedBox(width: double.infinity, child: row),
                  ),
                )
              : row;
        },
      ),
    );
  }

  Widget? _terminalOpsBar(DesktopPalette? pal) {
    final List<ChatMessage> msgs = _chat.messages;
    if (msgs.isEmpty) return null;
    int cmdCount = 0;
    int errCount = 0;
    int firstErrIdx = -1;
    for (int i = 0; i < msgs.length; i++) {
      if (messageHasCommand(msgs[i])) cmdCount++;
      if (messageHasError(msgs[i])) {
        errCount++;
        firstErrIdx = i;
      }
    }
    if (cmdCount == 0 && errCount == 0 && _opsFilter == _TerminalOpsFilter.all) return null;
    final Color textCol = pal?.text ?? Orbita.text;
    final Color dim = pal?.dim ?? Orbita.dim;
    final Color brand = pal?.brand ?? Orbita.brand;
    final Color errCol = pal?.err ?? Orbita.err;

    Widget chip(String label, _TerminalOpsFilter f, {Color? accent, Key? key}) {
      final bool active = _opsFilter == f;
      return Material(
        color: active
            ? (pal?.isLight == true ? (accent ?? brand).withValues(alpha: 0.12) : textCol.withValues(alpha: 0.10))
            : Colors.transparent,
        borderRadius: BorderRadius.circular(7),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: key,
          onTap: () => setState(() => _opsFilter = f),
          hoverColor: textCol.withValues(alpha: 0.06),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 24),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              child: Center(
                widthFactor: 1,
                heightFactor: 1,
                child: Text(
                  label,
                  style: TextStyle(
                    fontFamily: Orbita.sans,
                    fontSize: 11.5,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                    color: active ? textCol : (accent != null && errCount > 0 ? accent : dim),
                    fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      key: const ValueKey<String>('terminal-ops-bar'),
      color: Colors.transparent,
      child: LayoutBuilder(
        builder: (BuildContext _, BoxConstraints barBox) {
          final bool isDesk = pal != null;
          final double side = _feedSidePadding(barBox.maxWidth, isDesktop: isDesk, style: ChatMarkdownStyle.terminal);
          final Widget row = Padding(
            padding: EdgeInsets.fromLTRB(side, 6, side, 2),
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 4,
              children: <Widget>[
                Wrap(
                  spacing: 4,
                  runSpacing: 4,
                  children: <Widget>[
                    chip('Todo (${msgs.length})', _TerminalOpsFilter.all, key: const ValueKey<String>('ops-filter-all')),
                    chip('Comandos ($cmdCount)', _TerminalOpsFilter.commands, key: const ValueKey<String>('ops-filter-cmds')),
                    if (errCount > 0 || _opsFilter == _TerminalOpsFilter.errors)
                      chip('Errores ($errCount)', _TerminalOpsFilter.errors, accent: errCol, key: const ValueKey<String>('ops-filter-errs')),
                  ],
                ),
                if (firstErrIdx >= 0)
                  Material(
                    color: errCol.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(7),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      key: const ValueKey<String>('ops-jump-err'),
                      onTap: () => _jumpToMessageIndex(firstErrIdx),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        child: Text(
                          'Último error ↓',
                          style: TextStyle(fontFamily: Orbita.sans, fontSize: 11.5, fontWeight: FontWeight.w600, color: pal?.isLight == true ? textCol : errCol),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          );
          return isDesk
              ? Center(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: _dockMaxWidth(ChatMarkdownStyle.terminal, side)),
                    child: SizedBox(width: double.infinity, child: row),
                  ),
                )
              : row;
        },
      ),
    );
  }

  Widget _scrollView() {
    if (!_chat.loaded && _chat.error == null) {
      return ListView(padding: const EdgeInsets.fromLTRB(12, 14, 12, 20), children: const <Widget>[ChatSkeleton()]);
    }
    final ChatMarkdownStyle chatStyle = _activeChatStyle;
    final List<ChatMessage> rawMsgs = _chat.messages;
    final List<ChatMessage> msgs = (chatStyle == ChatMarkdownStyle.terminal && _opsFilter != _TerminalOpsFilter.all)
        ? rawMsgs
            .where((ChatMessage m) =>
                _opsFilter == _TerminalOpsFilter.errors ? messageHasError(m) : messageHasCommand(m))
            .toList()
        : rawMsgs;
    final List<OutboxItem> all = _outbox.itemsFor(session);
    // The item being edited lives in the composer now. In a split session a
    // message shows only in the pane it went to.
    final Set<String> live = <String>{for (final PaneRow r in _panes.rows) r.pane};
    final List<OutboxItem> mine =
        all.where((OutboxItem i) => !i.editing && Outbox.showsInPane(i, _pane, live)).toList();
    final AskPrompt? ask = _chat.ask;
    final HubApproval? hubApproval = _chat.hubApproval;
    final bool working = _chat.working && ask == null && hubApproval == null;
    final bool isDesktop = w.desktopPalette != null;
    final int folded = styleFoldIndex(msgs, chatStyle);
    final int from = _expanded ? 0 : (isDesktop ? _stableFold(msgs, folded, chatStyle) : folded);
    final bool hasOlder = _chat.hasOlder;
    final bool more = (_expanded ? folded : from) > 0 || hasOlder;
    String? empty;
    if (_chat.noAgent) {
      empty = _split
          ? 'Este pane es una terminal sin agente con historial. Elige otro pane arriba del teclado o usa la terminal.'
          : 'Esta sesión no tiene un agente con conversación (Claude Code, Codex, OpenCode, Oh My Pi o Antigravity). Usa la terminal.';
    } else if (msgs.isEmpty && mine.isEmpty && _chat.loaded) {
      // Only once an answer has arrived: with a failed first load the error
      // strip stands alone instead of beside «Sin conversación todavía».
      empty = 'Sin conversación todavía. Escribe abajo o vuelve a la terminal.';
    }
    // `.cv-feed`: one column, top to bottom, 12 px between its pieces: the
    // «Ver N anteriores» pill (or, unfolded, the row that loads older
    // messages), the messages kept from the last answer on (all of them when
    // unfolded), what this phone is still sending, the open prompt, the
    // typing dots.
    //
    // Messages are built by index, only near the screen: the list may hold
    // hundreds. Two slivers meet at the viewport's centre: `_anchor` and
    // what follows grow down, what is before it grows up, so older messages
    // come in above without moving what is on screen. Folded, everything is
    // in the lower sliver, as one plain list.
    final double turnGap = isDesktop ? chatStyle.turnGap : math.min(chatStyle.turnGap, 12.0);
    final int n = msgs.length;
    final int? gapAt = _expanded ? _chat.gapIndex : null;
    int anchor = from;
    if (_expanded && n > 0) {
      final ChatMessage? a = _anchor;
      final int at = a == null ? -1 : _indexIn(msgs, a);
      if (at >= from && at < n && (gapAt == null || at < gapAt)) anchor = at;
    }
    _anchor = n == 0 ? null : msgs[anchor];
    final ChatMessage? centre = _expanded ? _anchor : null;
    final ChatMessage? was = _centred;
    final bool sameCentre =
        identical(centre, was) || (centre != null && was != null && centre.id.isNotEmpty && centre.id == was.id);
    if (!sameCentre && centre != null && was != null) _upperKey = GlobalKey(debugLabel: 'cv-older');
    _centred = centre;
    if (n > 0) _indexIn(msgs, msgs[anchor]);
    final Map<ChatMessage, int> index = identical(_indexed, msgs) ? _index : Map<ChatMessage, int>.identity();
    final Map<String, int> idIndex = <String, int>{
      for (int i = 0; i < n; i++)
        if (msgs[i].id.isNotEmpty) msgs[i].id: i,
    };
    final bool topRow = _expanded && n > 0;
    final int lead = !_expanded && more ? 1 : 0;
    final int below = n - anchor;
    final int gapSlot = gapAt != null && gapAt > anchor && gapAt < n ? gapAt - anchor : -1;
    final int rows = lead + below + (gapSlot >= 0 ? 1 : 0);
    final bool isLectura = chatStyle == ChatMarkdownStyle.lectura;
    final double padTop = isLectura ? (isDesktop ? 24 : 14) : (isDesktop ? 10 : 8);
    final double padBottom = isLectura ? (isDesktop ? 28 : 20) : (isDesktop ? 10 : 8);

    Key msgKey(ChatMessage m) => m.id.isNotEmpty ? ValueKey<String>('m:${m.id}') : ObjectKey(m);
    int? msgIndexForKey(Key key) {
      if (key is ValueKey<String> && key.value.startsWith('m:')) {
        return idIndex[key.value.substring(2)];
      }
      if (key is ObjectKey) {
        final Object? m = key.value;
        return m is ChatMessage ? index[m] : null;
      }
      return null;
    }

    final double contentMaxW = chatStyle.wideMaxWidth;
    Widget item(Widget child, {required Key key, required double gap, bool bounded = false}) {
      final Widget padded = Padding(
        padding: EdgeInsets.only(top: gap),
        child: bounded ? child : RepaintBoundary(child: child),
      );
      return isDesktop
          ? Center(
              key: key,
              child: ConstrainedBox(constraints: BoxConstraints(maxWidth: contentMaxW), child: padded),
            )
          : KeyedSubtree(key: key, child: padded);
    }

    Widget message(int i) {
      final ChatMessage msg = msgs[i];
      final bool dockedTool = i > from && msg.role == ChatRole.tool && msgs[i - 1].role == ChatRole.assistant;
      final bool first = i == from && !topRow && lead == 0;
      final double msgGap = first
          ? 0
          : (i == from && lead == 1)
              ? math.max(turnGap, 8.0)
              : (dockedTool ? math.min(turnGap, 8.0) : turnGap);
      final _SearchHit? activeHit = (_searchOpen &&
              _searchMatches.isNotEmpty &&
              _searchCursor < _searchMatches.length)
          ? _searchMatches[_searchCursor]
          : null;
      final String effectiveId = msg.id.isNotEmpty ? msg.id : '#$i';
      final bool isActiveSearchMsg = activeHit != null && effectiveId == activeHit.msgId;
      final Widget body = _searchOpen && _searchQuery.isNotEmpty
          ? SearchMessageScope(
              messageId: effectiveId,
              tracker: isActiveSearchMsg ? SearchMatchTracker() : null,
              child: _view(msg),
            )
          : _view(msg);
      return item(body, key: msgKey(msg), gap: msgGap, bounded: true);
    }

    // What follows the messages: a handful of pieces, built whole.
    final List<Widget> tail = <Widget>[];
    final Map<Key, int> tailIndex = <Key, int>{};
    void add(Widget child, {required Key key}) {
      tailIndex[key] = tail.length;
      tail.add(item(child, key: key, gap: rows == 0 && tail.isEmpty && !topRow ? 0 : turnGap));
    }

    if (empty != null) {
      add(_EmptyNote(empty), key: const ValueKey<String>('cv-empty'));
    }
    for (final OutboxItem item in mine) {
      final int at = all.indexOf(item);
      final bool blocked = at > 0 && all.sublist(0, at).any((OutboxItem e) => !e.isTerminalOk);
      add(
        OutboxBubble(
          item: item,
          blocked: blocked,
          palette: w.desktopPalette,
          agentWorking: working,
          onRetry: () => _outbox.retry(item.id, pane: _pane),
          onEdit: () => _editOutbox(item),
          onDiscard: () => unawaited(_discardOutbox(item)),
          onArrived: () => _outbox.confirmArrived(item.id),
          commandName: _commandOf(item.text),
        ),
        key: ValueKey<String>('o:${item.id}'),
      );
    }
    // The open question and a pending approval are not here: they are fixed
    // over the composer ([_askDock]), on screen wherever the reader is.
    final bool hasUnsettledOutbox = mine.any((OutboxItem i) => i.isPending || i.needsHuman);
    final bool showThinking = working || (_chat.awaitingFirstReply && !hasUnsettledOutbox);
    if (showThinking) {
      add(
        TypingBubble(desktop: isDesktop, label: working ? 'Trabajando…' : 'Pensando…'),
        key: const ValueKey<String>('cv-typing'),
      );
    }
    // Nothing but the note: centred in the feed (`.cv-empty{margin:auto}`).
    if (empty != null && rows == 0 && tail.length == 1 && !topRow) {
      _shape = null;
      return Center(child: Padding(padding: const EdgeInsets.all(24), child: _EmptyNote(empty)));
    }
    _shape = _FeedShape(msgs: msgs, index: index, from: from, anchor: anchor, lead: lead, gapSlot: gapSlot, padTop: _expanded ? 0 : padTop, padBottom: padBottom);

    const Key moreKey = ValueKey<String>('cv-more');
    const Key gapKey = ValueKey<String>('cv-gap');
    Widget lower(BuildContext _, int slot) {
      int j = slot - lead;
      if (j < 0) {
        return item(
          _MorePill(label: moreLabel(from, expanded: false, more: hasOlder), onTap: _toggleMore),
          key: moreKey,
          gap: 0,
        );
      }
      if (gapSlot >= 0) {
        if (j == gapSlot) return item(_GapRow(onLatest: _backToLatest), key: gapKey, gap: turnGap);
        if (j > gapSlot) j--;
      }
      return j < below ? message(anchor + j) : tail[j - below];
    }

    int? lowerIndexOf(Key key) {
      final int? i = msgIndexForKey(key);
      if (i != null) {
        if (i < anchor) return null;
        return lead + (i - anchor) + (gapSlot >= 0 && i - anchor >= gapSlot ? 1 : 0);
      }
      if (key == moreKey) return lead == 1 ? 0 : null;
      if (key == gapKey) return gapSlot >= 0 ? lead + gapSlot : null;
      final int? t = tailIndex[key];
      return t == null ? null : rows + t;
    }

    final int lowerCount = rows + tail.length;
    // In non-Lectura views, anchor short feeds to the bottom right above the
    // composer so there is NEVER a 200-500 px black void between content and input.
    // Taller feeds naturally exceed viewport height and scroll normally.
    final bool bottomAnchorShortFeed = !isLectura && anchor == from && lowerCount <= 24;

    return LayoutBuilder(
      builder: (BuildContext _, BoxConstraints viewBox) {
        final double padSide = _feedSidePadding(viewBox.maxWidth, isDesktop: isDesktop, style: chatStyle);
        final EdgeInsets sides = EdgeInsets.symmetric(horizontal: padSide);
        final Widget lowerSliver = bottomAnchorShortFeed
            ? SliverToBoxAdapter(
                key: _centerKey,
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: viewBox.maxHeight.isFinite ? viewBox.maxHeight : 0),
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(padSide, _expanded ? 0 : padTop, padSide, padBottom),
                    child: Align(
                      alignment: Alignment.bottomCenter,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: <Widget>[
                          for (int slot = 0; slot < lowerCount; slot++) lower(context, slot),
                        ],
                      ),
                    ),
                  ),
                ),
              )
            : SliverPadding(
                key: _centerKey,
                padding: EdgeInsets.fromLTRB(padSide, _expanded ? 0 : padTop, padSide, padBottom),
                sliver: SliverList(
                  key: _lowerKey,
                  delegate: SliverChildBuilderDelegate(
                    lower,
                    childCount: lowerCount,
                    addRepaintBoundaries: false,
                    findChildIndexCallback: lowerIndexOf,
                  ),
                ),
              );
        final Widget feedView = CustomScrollView(
          key: const ValueKey<String>('cv-feed'),
          controller: _scroll,
          cacheExtent: 1200,
          center: _centerKey,
          slivers: <Widget>[
            SliverPadding(
              padding: EdgeInsets.fromLTRB(padSide, topRow ? padTop : 0, padSide, 0),
              sliver: SliverToBoxAdapter(
                child: topRow
                    ? item(
                        _OlderRow(
                          hasOlder: hasOlder,
                          loading: _chat.loadingOlder,
                          failed: _chat.olderError != null,
                          onLoad: _loadOlder,
                          onHide: _toggleMore,
                        ),
                        key: const ValueKey<String>('cv-top'),
                        gap: 0,
                      )
                    : const SizedBox.shrink(),
              ),
            ),
            SliverPadding(
              padding: sides,
              sliver: SliverList(
                key: _upperKey,
                delegate: SliverChildBuilderDelegate(
                  (BuildContext _, int slot) => message(anchor - 1 - slot),
                  childCount: anchor - from,
                  addRepaintBoundaries: false,
                  findChildIndexCallback: (Key key) {
                    final int? i = msgIndexForKey(key);
                    return i == null || i < from || i >= anchor ? null : anchor - 1 - i;
                  },
                ),
              ),
            ),
            lowerSliver,
          ],
        );
        // Documento on wide desktop: wrap the feed in a continuous elevated
        // editorial paper sheet (Craft / Notion Page feel) centered on the desk.
        final bool docPaper = isDesktop && chatStyle == ChatMarkdownStyle.documento && viewBox.maxWidth >= 860;
        final Widget decoratedFeed = docPaper
            ? Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  Center(
                    child: Container(
                      width: contentMaxW + 56,
                      decoration: BoxDecoration(
                        color: w.desktopPalette!.isLight
                            ? Colors.white
                            : Color.lerp(desktopChatSurface(w.desktopPalette!), w.desktopPalette!.panel, 0.45),
                        border: Border.symmetric(
                          vertical: BorderSide(color: w.desktopPalette!.line.withValues(alpha: 0.45)),
                        ),
                      ),
                    ),
                  ),
                  feedView,
                ],
              )
            : feedView;
        return isDesktop
            ? Scrollbar(
                controller: _scroll,
                thickness: 6,
                radius: const Radius.circular(999),
                child: decoratedFeed,
              )
            : decoratedFeed;
      },
    );
  }

  /// Enter or the arrow of the desktop box. One at a time: a second Enter
  /// before the first is in the outbox would queue the same text twice.
  Future<void> _sendDesktopBox() async {
    if (_sendingBox) return;
    _sendingBox = true;
    try {
      await _sendDesktopBoxOnce();
    } finally {
      _sendingBox = false;
    }
  }

  Future<void> _sendDesktopBoxOnce() async {
    final String text = _text.text;
    final AskPrompt? a = _chat.ask;
    // «2» and Enter: the row 2 of the open question, not the text «2».
    final AskOption? picked = _armedOption(text);
    if (picked != null && a != null) {
      _freeFill?.cancel();
      final bool ok = await _answer(a, picked);
      if (ok && mounted) {
        if (_text.text == text) _text.clear();
        await _drafts.setNow(session, _text.text);
      }
      return;
    }
    final AskOption? o = _freeRow;
    // A slash command is never the answer to «Type something»: it waits.
    if (o != null && a != null && _commandOf(text) != null) {
      _say(kAnswerPromptFirst);
      return;
    }
    if (o != null && a != null && text.trim().isNotEmpty) {
      _freeFill?.cancel();
      final bool ok = await _answer(a, o, text: text.trim());
      if (ok && mounted) {
        if (_text.text == text) _text.clear();
        await _drafts.setNow(session, _text.text);
      }
      return;
    }
    // Anything open in the pane without a row for text (a menu, the raw
    // screen, a question that is answered in the terminal): text pasted now
    // would land in that menu and its Enter would accept a row.
    if (!w.terminal && a != null && o == null) {
      _say(_blockedWhy);
      return;
    }
    if (text.trim().isEmpty) {
      await _sendEnter();
      return;
    }
    if (text.length > Outbox.maxChars) {
      _say('El mensaje tiene ${text.length} caracteres; el máximo es ${Outbox.maxChars}.');
      return;
    }
    try {
      final OutboxItem? editing = _outbox.editingFor(session);
      await _outbox.enqueue(
        session: session,
        pane: _pane,
        text: text,
        transcriptBaseline: _chat.baselineFor(text),
        replaces: editing?.id,
      );
      if (!mounted) return;
      // The new bubble, the emptied box and the pin to the bottom land in the
      // same frame; the draft goes to disk after, not between them.
      final String now = _text.text;
      final String rest = now.startsWith(text) ? now.substring(text.length).trimLeft() : now;
      _text.text = rest;
      setState(() {
        _stick = true;
        _promptEpoch++;
      });
      _jumpToBottomSoon();
      _chat.poke();
      if (_inView) w.onDone?.call();
      try {
        await _drafts.setNow(session, rest);
      } catch (_) {
        // The message is already queued; the draft is written again on the next change.
      }
    } on OutboxRejection catch (e) {
      _say(e.message);
    } catch (_) {
      _say('No pude guardar el mensaje. Sigue en el cuadro; inténtalo de nuevo.');
    }
  }

  /// Desktop centered `#dock` (`maxWidth: 794`, `padding: 6 32 16`):
  /// Optional `#queue` directly above `#box` (`radius: 20`, `bg: panel`, `border: line2`)
  /// + centered hint caption below.
  Widget _desktopDock(DesktopPalette pal) {
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[StylePrefs.instance.chatStyle, StylePrefs.instance.paneChatOverrides]),
      builder: (BuildContext _, Widget? _) {
        final ChatMarkdownStyle st = _activeChatStyle;
        final bool isLectura = st == ChatMarkdownStyle.lectura;
        final Color baseSurf = desktopChatSurface(pal);
        final Color dockBg = switch (st) {
          ChatMarkdownStyle.terminal => pal.isLight
              ? Color.lerp(baseSurf, pal.panel2, 0.35)!
              : Color.lerp(Colors.black, baseSurf, 0.70)!,
          ChatMarkdownStyle.documento => pal.isLight
              ? Color.lerp(baseSurf, pal.panel2, 0.55)!
              : Color.lerp(Colors.black, baseSurf, 0.80)!,
          _ => baseSurf,
        };
        return ColoredBox(
          color: dockBg,
          child: LayoutBuilder(
            builder: (BuildContext _, BoxConstraints dockBox) {
              final double side = _feedSidePadding(dockBox.maxWidth, isDesktop: true, style: st);
              final double dockMaxW = _dockMaxWidth(st, side);
              return Center(
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: dockMaxW),
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(side, isLectura ? 6 : 4, side, isLectura ? 14 : 8),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                if (w.queue case final QueueBar bar) ...<Widget>[
                  QueueBarView(
                    bar: bar,
                    palette: pal,
                    margin: EdgeInsets.zero,
                    onPrev: () => w.onPrev?.call(),
                    onNext: () => w.onNext?.call(),
                  ),
                  const SizedBox(height: 8),
                ],
                ListenableBuilder(
                  listenable: _outbox,
                  builder: (BuildContext context, Widget? _) {
                    final OutboxItem? editing = _outbox.editingFor(session);
                    if (editing == null) return const SizedBox.shrink();
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: EditHoldNote(
                        held: _outbox.heldBehindEdit(session),
                        palette: pal,
                        onDiscard: () => _outbox.discard(editing.id),
                      ),
                    );
                  },
                ),
                ListenableBuilder(
                  listenable: _chat,
                  builder: (BuildContext context, Widget? _) {
                    final AskPrompt? a = _chat.ask;
                    if (a == null || _freeRow != null) return const SizedBox.shrink();
                    return Semantics(
                      liveRegion: true,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                        child: Text(
                          _blockedWhy,
                          key: const ValueKey<String>('desktop-chat-blocked'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: Orbita.sans,
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: pal.waiting,
                          ),
                        ),
                      ),
                    );
                  },
                ),
                ListenableBuilder(
                  listenable: Listenable.merge(<Listenable>[
                    _chat,
                    _text,
                    DesktopAudio.instance.recording,
                  ]),
                  builder: (BuildContext _, Widget? _) {
                    final bool working = _chat.working;
                    final bool rec = DesktopAudio.instance.recording.value;
                    final bool hasText = _text.text.trim().isNotEmpty;
                    return Container(
                      key: const ValueKey<String>('desktop-chat-box'),
                      padding: isLectura
                          ? const EdgeInsets.fromLTRB(16, 10, 10, 10)
                          : const EdgeInsets.fromLTRB(16, 9, 10, 9),
                      decoration: BoxDecoration(
                        color: pal.panel,
                        borderRadius: BorderRadius.circular(
                          isLectura ? 20 : (st == ChatMarkdownStyle.terminal ? 6 : 18),
                        ),
                        border: Border.all(color: pal.line2),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: <Widget>[
                          SlashStrip(
                            key: _stripKey,
                            controller: _slash,
                            agent: () => _agent,
                            padding: const EdgeInsets.only(right: 6, bottom: 4),
                          ),
                          Focus(
                            onKeyEvent: (FocusNode _, KeyEvent ev) {
                              final KeyEventResult taken = _composerKey(ev);
                              if (taken != KeyEventResult.ignored) return taken;
                              if (ev is KeyDownEvent && ev.logicalKey == LogicalKeyboardKey.escape) {
                                if (_chat.hubApproval != null && !_answering) {
                                  unawaited(_decideHub(_chat.hubApproval!, approve: false));
                                  return KeyEventResult.handled;
                                }
                                if (_chat.ask != null && !_answering) {
                                  unawaited(_askKey('Escape'));
                                  return KeyEventResult.handled;
                                }
                                if (_chat.working) {
                                  unawaited(_onKey(DockKey.escape));
                                  return KeyEventResult.handled;
                                }
                              }
                              if (ev is KeyDownEvent &&
                                  (ev.logicalKey == LogicalKeyboardKey.enter ||
                                      ev.logicalKey == LogicalKeyboardKey.numpadEnter) &&
                                  !HardwareKeyboard.instance.isShiftPressed) {
                                unawaited(_sendDesktopBox());
                                return KeyEventResult.handled;
                              }
                              if (ev is KeyDownEvent &&
                                  ev.logicalKey == LogicalKeyboardKey.keyF &&
                                  (defaultTargetPlatform == TargetPlatform.macOS
                                      ? (HardwareKeyboard.instance.isMetaPressed &&
                                          !HardwareKeyboard.instance.isControlPressed)
                                      : HardwareKeyboard.instance.isControlPressed) &&
                                  !HardwareKeyboard.instance.isShiftPressed &&
                                  !HardwareKeyboard.instance.isAltPressed) {
                                _openSearch();
                                return KeyEventResult.handled;
                              }
                              if (ev is KeyDownEvent &&
                                  ev.logicalKey == LogicalKeyboardKey.keyV &&
                                  (defaultTargetPlatform == TargetPlatform.macOS
                                      ? (HardwareKeyboard.instance.isMetaPressed &&
                                          !HardwareKeyboard.instance.isControlPressed)
                                      : HardwareKeyboard.instance.isControlPressed) &&
                                  !HardwareKeyboard.instance.isShiftPressed &&
                                  !HardwareKeyboard.instance.isAltPressed) {
                                unawaited(_pasteDesktopClipboard());
                                return KeyEventResult.handled;
                              }
                              return KeyEventResult.ignored;
                            },
                            child: SlashAnchor(
                              controller: _slash,
                              agent: () => _agent,
                              stripKey: _stripKey,
                              child: TextField(
                              controller: _text,
                              focusNode: _focus,
                              minLines: 1,
                              maxLines: 6,
                              keyboardType: TextInputType.multiline,
                              cursorColor: pal.brand,
                              cursorHeight: 18,
                              textAlignVertical: TextAlignVertical.center,
                              strutStyle: const StrutStyle(
                                fontFamily: Orbita.sans,
                                fontSize: 14.5,
                                height: 1.4,
                                forceStrutHeight: true,
                                leadingDistribution: TextLeadingDistribution.even,
                              ),
                              style: TextStyle(
                                fontFamily: Orbita.sans,
                                fontSize: 14.5,
                                height: 1.4,
                                leadingDistribution: TextLeadingDistribution.even,
                                color: pal.text,
                              ),
                              decoration: InputDecoration(
                                hintText: 'Escribe un mensaje…',
                                hintStyle: TextStyle(
                                  fontFamily: Orbita.sans,
                                  fontSize: 14.5,
                                  height: 1.4,
                                  leadingDistribution: TextLeadingDistribution.even,
                                  color: pal.faint,
                                ),
                                filled: false,
                                isDense: true,
                                contentPadding: const EdgeInsets.symmetric(vertical: 4),
                                border: InputBorder.none,
                                enabledBorder: InputBorder.none,
                                focusedBorder: InputBorder.none,
                              ),
                            ),
                            ),
                          ),
                          SizedBox(height: isLectura ? 8 : 6),
                          Row(
                            children: <Widget>[
                              Tooltip(
                                message: 'Adjuntar archivo o imagen',
                                child: Material(
                                  color: pal.panel2,
                                  shape: CircleBorder(side: BorderSide(color: pal.line2)),
                                  clipBehavior: Clip.antiAlias,
                                  child: InkWell(
                                    key: const ValueKey<String>('desktop-chat-attach'),
                                    onTap: () => unawaited(_attachDesktopFile()),
                                    child: SizedBox(
                                      width: 36,
                                      height: 36,
                                      child: Icon(Icons.add_rounded, size: 18, color: pal.dim),
                                    ),
                                  ),
                                ),
                              ),
                              const Spacer(),
                              if (working) ...<Widget>[
                                Tooltip(
                                  message: 'Detener respuesta (Esc)',
                                  child: Material(
                                    color: pal.panel2,
                                    shape: StadiumBorder(side: BorderSide(color: pal.line2)),
                                    clipBehavior: Clip.antiAlias,
                                    child: InkWell(
                                      key: const ValueKey<String>('desktop-chat-stop'),
                                      onTap: () => unawaited(_onKey(DockKey.escape)),
                                      child: ConstrainedBox(
                                        constraints: const BoxConstraints(minHeight: 36),
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(horizontal: 14),
                                          child: Center(
                                            widthFactor: 1,
                                            heightFactor: 1,
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: <Widget>[
                                                Container(
                                                  width: 9,
                                                  height: 9,
                                                  decoration: BoxDecoration(
                                                    color: pal.text,
                                                    borderRadius: BorderRadius.circular(2),
                                                  ),
                                                ),
                                                const SizedBox(width: 7),
                                                Text(
                                                  'Detener',
                                                  style: TextStyle(
                                                    fontFamily: Orbita.sans,
                                                    fontSize: 12.5,
                                                    fontWeight: FontWeight.w600,
                                                    color: pal.text,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                              ],
                              Tooltip(
                                message: rec ? 'Detener dictado' : 'Dictar por micrófono',
                                child: Material(
                                  color: rec ? pal.err.withValues(alpha: 0.18) : pal.panel2,
                                  shape: CircleBorder(side: BorderSide(color: rec ? pal.err : pal.line2)),
                                  clipBehavior: Clip.antiAlias,
                                  child: InkWell(
                                    key: const ValueKey<String>('desktop-chat-stt'),
                                    onTap: () => unawaited(_toggleDesktopDictation()),
                                    child: SizedBox(
                                      width: 36,
                                      height: 36,
                                      child: Icon(
                                        rec ? Icons.stop_rounded : Icons.mic_none_rounded,
                                        size: 18,
                                        color: rec ? pal.err : pal.dim,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Tooltip(
                                message: 'Enviar (Enter)',
                                child: Material(
                                  color: hasText ? pal.brand : pal.brand.withValues(alpha: 0.28),
                                  shape: const CircleBorder(),
                                  clipBehavior: Clip.antiAlias,
                                  child: InkWell(
                                    key: const ValueKey<String>('desktop-chat-send'),
                                    onTap: () => unawaited(_sendDesktopBox()),
                                    child: SizedBox(
                                      width: 36,
                                      height: 36,
                                      child: Icon(
                                        Icons.arrow_upward_rounded,
                                        size: 18,
                                        color: hasText ? pal.onBrand : pal.text.withValues(alpha: 0.75),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    );
                  },
                ),
                SizedBox(height: isLectura ? 8 : 5),
                Text(
                  'Enter envía · Shift+Enter nueva línea · Esc cancela/detiene · pega o arrastra archivos',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontFamily: Orbita.sans,
                    fontSize: isLectura ? 11.5 : 11,
                    color: pal.faint,
                  ),
                ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        );
      },
    );
  }

  Widget _dock(double keyboard) {
    final double safe = keyboard > 0 ? 0 : MediaQuery.paddingOf(context).bottom;
    final List<PaneRow> rows = _panes.rows;
    final String pane = _pane ?? '';
    final DesktopPalette? pal = w.desktopPalette;
    final Color dockBg = (pal != null && !pal.isLight) ? pal.panel : Orbita.panel;
    final Color dockLine = (pal != null && !pal.isLight) ? pal.line : Orbita.line;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: dockBg,
        border: Border(top: BorderSide(color: dockLine)),
      ),
      child: Padding(
        padding: EdgeInsets.only(bottom: keyboard + safe),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            if (w.queue case final QueueBar bar)
              QueueBarView(bar: bar, onPrev: () => w.onPrev?.call(), onNext: () => w.onNext?.call()),
            // The desktop shell has its own pane sub-tabs (each with its ×):
            // a second set of chips here would duplicate them.
            if (pal == null)
              PaneChips(
                rows: rows,
                pane: pane,
                onSelect: _selectPane,
                summaryOf: (String p) => _ext.summary(session, p),
                onAccount: _openAccount,
                onClosePane: (PaneRow r) => unawaited(_confirmClosePane(r)),
              ),
            if (w.terminal || _direct || _dockKeysOpen)
              DockKeys(
                onKey: (DockKey k) => unawaited(_onKey(k)),
                ctrlArmed: _ctrlArmed,
                direct: _direct,
                extra: <Widget>[
                  if (w.desktopPalette != null) ...<Widget>[
                    DockKeyButton(
                      label: 'Espacio',
                      tooltip: 'Enviar espacio (marcar checkbox)',
                      onTap: () => unawaited(_keys.typeRaw(' ', session: session, pane: _pane, split: _split)),
                    ),
                    DockKeyButton(
                      label: '↵',
                      tooltip: 'Enviar Enter',
                      onTap: () => unawaited(_sendEnter()),
                    ),
                  ],
                  AutoReadKey(
                    session: session,
                    builder: (String label, bool on, VoidCallback onTap) => DockKeyButton(label: label, on: on, onTap: onTap),
                  ),
                ],
              ),
            ListenableBuilder(
              listenable: _outbox,
              builder: (BuildContext context, Widget? _) {
                final OutboxItem? editing = _outbox.editingFor(session);
                if (editing == null) return const SizedBox.shrink();
                return EditHoldNote(held: _outbox.heldBehindEdit(session), onDiscard: () => _outbox.discard(editing.id));
              },
            ),
            if (_direct)
              _DirectKeyboard(
                ctrlArmed: _ctrlArmed,
                onCtrlUsed: () => setState(() => _ctrlArmed = false),
                send: (String bytes) => _keys.typeRaw(bytes, session: session, pane: _pane, split: _split),
                onSay: _say,
              )
            else
              ListenableBuilder(
                listenable: _chat,
                builder: (BuildContext context, Widget? _) => Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    if (w.desktopPalette != null && !w.terminal)
                      _DesktopChatToolsRow(
                        working: _chat.working,
                        onAttach: () => unawaited(_attachDesktopFile()),
                        onToggleDictation: () => unawaited(_toggleDesktopDictation()),
                        onToggleSpeak: () => unawaited(_toggleDesktopSpeak()),
                        onStop: () => unawaited(_onKey(DockKey.escape)),
                      ),
                    Composer(
                      session: session,
                      pane: () => _pane,
                      baselineFor: _chat.baselineFor,
                      controller: _text,
                      focusNode: _focus,
                      hint: composerHint(rows, pane),
                      dockKeysOpen: _dockKeysOpen,
                      onToggleDockKeys: w.terminal ? null : () => setState(() => _dockKeysOpen = !_dockKeysOpen),
                      onAttach: pal == null && !w.terminal ? () => unawaited(_attachMobileFile()) : null,
                      attaching: _uploadingFile,
                      onSay: _say,
                      // A message typed into a pane showing a permission prompt
                      // could answer it: sending waits until the prompt is gone.
                      // A question with «Type something» takes the text there.
                      sendBlockedReason:
                          !w.terminal && _chat.ask != null && _freeRow == null ? _blockedWhy : null,
                      // With a question open the text may be its answer: a
                      // lone digit picks that row, any text goes to «Type
                      // something». True: taken (the box clears). False: it
                      // was for the question and did not go (the text stays;
                      // it is never sent as a message instead). Null: not for
                      // the question.
                      onIntercept: w.terminal || _chat.ask == null
                          ? null
                          : (String text) async {
                              final AskPrompt? a = _chat.ask;
                              if (a == null) return null;
                              final AskOption? picked = _armedOption(text);
                              if (picked != null) {
                                _freeFill?.cancel();
                                return _answer(a, picked);
                              }
                              final AskOption? o = _freeRow;
                              if (o == null) return null;
                              // A slash command is not an answer: it waits.
                              if (_commandOf(text) != null) {
                                _say(kAnswerPromptFirst);
                                return false;
                              }
                              _freeFill?.cancel();
                              return _answer(a, o, text: text.trim());
                            },
                      slash: w.terminal ? null : _slash,
                      slashAgent: () => _agent,
                      onKey: w.terminal ? null : _composerKey,
                      onEmptySend: () => unawaited(_sendEnter()),
                      onVoiceAway: w.queue == null ? null : w.onNext,
                      onSent: () {
                        final List<OutboxItem> cur = _outbox.itemsFor(session);
                        final bool isSlash = cur.isNotEmpty && Outbox.isSlashCommandText(cur.last.text);
                        if (!isSlash) _chat.notePromptSent();
                        setState(() {
                          _stick = true;
                          _promptEpoch++;
                        });
                        _jumpToBottomSoon();
                        _chat.poke();
                        if (_inView) w.onDone?.call();
                      },
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Compact 1-line chat header: `‹`, unified `2B` guard+MCP+skills chip,
/// model/account, 5-style Markdown switcher chip, and `›`.
/// Split panes live as thumb-reachable pills in the bottom dock (Chat & Tmux parity).
class _Head extends StatelessWidget {
  const _Head({
    required this.title,
    this.subtitle,
    this.effort = '',
    this.agent = '',
    this.account = '',
    required this.styleChip,
    required this.rightChip,
    this.onAutoCall,
    this.onPrev,
    this.onNext,
  });

  final String title;

  /// Compact 5-style Markdown reading switcher chip.
  final Widget styleChip;

  /// Unified 2B right chip (guard status merged into account/MCP/skills chip).
  final Widget rightChip;
  final String? subtitle;
  final String effort;

  /// «signara»: after the model line, with a person mark.
  final String account;

  /// Its discreet mark leads the model line (or stands alone without one).
  final String agent;
  final VoidCallback? onAutoCall;
  final VoidCallback? onPrev, onNext;

  @override
  Widget build(BuildContext context) {
    Widget arrow(String glyph, String label, VoidCallback? onTap) => WebButton(
          onTap: onTap,
          tooltip: label,
          size: 32,
          radius: 9,
          lip: 1,
          face: Colors.transparent,
          ink: Orbita.text,
          child: Text(glyph, style: const TextStyle(fontFamily: Orbita.sans, fontSize: 19, height: 1, color: Orbita.text)),
        );
    final Widget? logo = agentMark(agent);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
      decoration: const BoxDecoration(
        color: Orbita.panel,
        border: Border(bottom: BorderSide(color: Orbita.line)),
      ),
      child: Row(
        children: <Widget>[
          arrow('‹', 'Sesión anterior', onPrev),
          const SizedBox(width: 4),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  rightChip,
                  if ((subtitle != null && subtitle!.isNotEmpty) || logo != null || account.isNotEmpty) ...<Widget>[
                    const SizedBox(width: 6),
                    if (logo != null) ...<Widget>[
                      logo,
                      if (subtitle != null && subtitle!.isNotEmpty) const SizedBox(width: 4),
                    ],
                    if (subtitle != null && subtitle!.isNotEmpty)
                      Text(
                        subtitle!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontFamily: Orbita.mono, fontSize: 10.5, fontWeight: FontWeight.w600, color: Orbita.dim),
                      ),
                    if (effort.isNotEmpty) ...<Widget>[
                      const SizedBox(width: 5),
                      Container(
                        key: const ValueKey<String>('head-effort'),
                        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                        decoration: BoxDecoration(
                          color: Orbita.brand.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(color: Orbita.brand.withValues(alpha: 0.4)),
                        ),
                        child: Text(
                          effort,
                          maxLines: 1,
                          style: const TextStyle(
                            fontFamily: Orbita.mono,
                            fontSize: 9.5,
                            fontWeight: FontWeight.w700,
                            color: Orbita.text,
                            height: 1.05,
                          ),
                        ),
                      ),
                    ],
                    if (account.isNotEmpty) ...<Widget>[
                      const SizedBox(width: 6),
                      WebIcon(WebIcons.user, size: 10.5, color: Orbita.dim),
                      const SizedBox(width: 2),
                      Text(
                        account,
                        key: const ValueKey<String>('head-account'),
                        maxLines: 1,
                        style: const TextStyle(
                            fontFamily: Orbita.mono, fontSize: 10.5, fontWeight: FontWeight.w600, color: Orbita.dim),
                      ),
                    ],
                  ],
                ],
              ),
            ),
          ),
          if (onAutoCall != null) ...<Widget>[
            const SizedBox(width: 4),
            Tooltip(
              message: 'Modo auto (llamada con esta sesión)',
              child: Material(
                color: const Color(0xFF10B981).withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(9),
                child: InkWell(
                  key: const ValueKey<String>('session-auto-call'),
                  borderRadius: BorderRadius.circular(9),
                  onTap: onAutoCall,
                  child: Container(
                    height: 30,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(9),
                      border: Border.all(color: const Color(0xFF10B981).withValues(alpha: 0.5)),
                    ),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(Icons.call_rounded, size: 14, color: Color(0xFF34D399)),
                        SizedBox(width: 4),
                        Text(
                          'Auto',
                          style: TextStyle(
                            fontFamily: Orbita.sans,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: Color(0xFF34D399),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
          const SizedBox(width: 4),
          styleChip,
          const SizedBox(width: 4),
          arrow('›', 'Sesión siguiente', onNext),
        ],
      ),
    );
  }
}

/// `.cv-empty`: why the feed has no conversation.
class _EmptyNote extends StatelessWidget {
  const _EmptyNote(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? pal = Theme.of(context).extension<DesktopPalette>();
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 32 * 8.0),
        child: Text(text,
            textAlign: TextAlign.center,
            style: TextStyle(fontFamily: Orbita.sans, fontSize: 14, height: 1.4, color: pal?.dim ?? Orbita.dim)),
      ),
    );
  }
}

/// The top of the unfolded feed, one row for the older messages: while more
/// can be loaded, «Cargar anteriores» (it also loads by itself near the top:
/// then it says so, or why it could not and retries) next to «Ocultar»; once
/// the conversation is whole, only «Ocultar mensajes anteriores».
class _OlderRow extends StatelessWidget {
  const _OlderRow({
    required this.hasOlder,
    required this.loading,
    required this.failed,
    required this.onLoad,
    required this.onHide,
  });
  final bool hasOlder;
  final bool loading;
  final bool failed;
  final VoidCallback onLoad;
  final VoidCallback onHide;

  @override
  Widget build(BuildContext context) {
    if (!hasOlder) return _MorePill(label: moreLabel(0, expanded: true), onTap: onHide);
    final DesktopPalette? pal = Theme.of(context).extension<DesktopPalette>();
    final Color ink = failed ? (pal?.waiting ?? Orbita.waiting) : (pal?.dim ?? Orbita.dim);
    const TextStyle style = TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, fontWeight: FontWeight.w600);
    return Center(
      child: SelectionContainer.disabled(
        child: Wrap(
          alignment: WrapAlignment.center,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 6,
          children: <Widget>[
            WebButton(
              key: const ValueKey<String>('cv-older'),
              onTap: loading ? null : onLoad,
              face: pal?.panel ?? Orbita.panel,
              ink: ink,
              radius: 999,
              lip: 2,
              minHeight: 36,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  if (loading) ...<Widget>[
                    SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 1.6, color: ink)),
                    const SizedBox(width: 8),
                  ],
                  // Flexible: on a narrow pane the label wraps, whole, instead of overflowing.
                  Flexible(
                    child: Text(
                      loading
                          ? 'Cargando anteriores…'
                          : (failed ? 'No se pudieron cargar · Reintentar' : 'Cargar anteriores'),
                      style: style,
                      textAlign: TextAlign.center,
                    ),
                  ),
                ],
              ),
            ),
            WebButton(
              key: const ValueKey<String>('cv-hide'),
              onTap: onHide,
              face: pal?.panel ?? Orbita.panel,
              ink: pal?.dim ?? Orbita.dim,
              radius: 999,
              lip: 2,
              minHeight: 36,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: const Text('Ocultar', style: style),
            ),
          ],
        ),
      ),
    );
  }
}

/// Between the older messages still kept and the latest ones, when the ones
/// in between were let go to bound memory: says so, and goes back to the end
/// (from there they load again going up).
class _GapRow extends StatelessWidget {
  const _GapRow({required this.onLatest});
  final VoidCallback onLatest;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? pal = Theme.of(context).extension<DesktopPalette>();
    return Center(
      child: SelectionContainer.disabled(
        child: Wrap(
          alignment: WrapAlignment.center,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 10,
          runSpacing: 6,
          children: <Widget>[
            Text(
              'Aquí hay mensajes sin cargar',
              style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, color: pal?.dim ?? Orbita.dim),
            ),
            WebButton(
              key: const ValueKey<String>('cv-latest'),
              onTap: onLatest,
              face: pal?.panel ?? Orbita.panel,
              ink: pal?.dim ?? Orbita.dim,
              radius: 999,
              lip: 2,
              minHeight: 36,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: const Text(
                'Ir a lo más reciente',
                style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// `.cv-more`: the pill that unfolds the older messages.
class _MorePill extends StatelessWidget {
  const _MorePill({required this.label, required this.onTap});
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? pal = Theme.of(context).extension<DesktopPalette>();
    return Center(
      child: SelectionContainer.disabled(
        child: WebButton(
          onTap: onTap,
          face: pal?.panel ?? Orbita.panel,
          ink: pal?.dim ?? Orbita.dim,
          radius: 999,
          lip: 2,
          minHeight: 36,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Text(label, style: const TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, fontWeight: FontWeight.w600)),
        ),
      ),
    );
  }
}

/// A one-line notice at the top of the feed (connection trouble, session gone).
class _Strip extends StatelessWidget {
  const _Strip({required this.text, required this.color, this.onTap});
  final String text;
  final Color color;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? pal = Theme.of(context).extension<DesktopPalette>();
    final Color textColor = pal?.isLight == true ? pal!.text : color;
    return Semantics(
      liveRegion: true,
      button: onTap != null,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(10),
          child: Container(
            margin: const EdgeInsets.fromLTRB(12, 10, 12, 0),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              color: color.withValues(alpha: pal?.isLight == true ? .14 : .08),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: color.withValues(alpha: 0.45)),
            ),
            child: Text(text, style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, fontWeight: FontWeight.w600, color: textColor)),
          ),
        ),
      ),
    );
  }
}

/// «Teclado directo»: every key typed here goes straight to the pane over the
/// terminal WebSocket (letters, ⌫ as Backspace, ↵ as Enter), like typing into
/// the terminal itself. Nothing is kept as a draft; a key that cannot go is
/// dropped and reported, never queued.
class _DirectKeyboard extends StatefulWidget {
  const _DirectKeyboard({required this.send, required this.ctrlArmed, required this.onCtrlUsed, required this.onSay});

  final Future<String?> Function(String bytes) send;
  final bool ctrlArmed;
  final VoidCallback onCtrlUsed;
  final void Function(String message) onSay;

  @override
  State<_DirectKeyboard> createState() => _DirectKeyboardState();
}

class _DirectKeyboardState extends State<_DirectKeyboard> {
  /// A fixed base the field returns to after every key, so a Backspace on an
  /// "empty" field is still seen.
  static const String _base = '​​';
  final TextEditingController _c = TextEditingController(text: _base);

  @override
  void initState() {
    super.initState();
    _c.selection = const TextSelection.collapsed(offset: _base.length);
    _c.addListener(_onChange);
  }

  @override
  void dispose() {
    _c.removeListener(_onChange);
    _c.dispose();
    super.dispose();
  }

  void _onChange() {
    final String t = _c.text;
    if (t == _base) return;
    int p = 0;
    while (p < t.length && p < _base.length && t.codeUnitAt(p) == _base.codeUnitAt(p)) {
      p++;
    }
    final int deleted = _base.length - p;
    String typed = t.substring(p).replaceAll('​', '');
    _c.value = const TextEditingValue(text: _base, selection: TextSelection.collapsed(offset: _base.length));
    String bytes = '\x7f' * deleted;
    if (widget.ctrlArmed && typed.isNotEmpty) {
      final int? b = controlByte(typed[0]);
      widget.onCtrlUsed();
      if (b != null) {
        bytes += String.fromCharCode(b);
        typed = typed.substring(1);
      }
    }
    bytes += typed.replaceAll('\n', '\r');
    if (bytes.isEmpty) return;
    unawaited(widget.send(bytes).then((String? e) {
      if (e != null) widget.onSay(e);
    }));
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 2, 8, 8),
      child: Row(
        children: <Widget>[
          Expanded(
            child: TextField(
              controller: _c,
              autofocus: true,
              autocorrect: false,
              enableSuggestions: false,
              keyboardType: TextInputType.visiblePassword,
              textInputAction: TextInputAction.newline,
              maxLines: 1,
              onSubmitted: (_) => unawaited(widget.send('\r').then((String? e) {
                if (e != null) widget.onSay(e);
              })),
              cursorColor: Orbita.brand,
              style: const TextStyle(fontFamily: Orbita.mono, fontSize: 16, color: Colors.transparent),
              decoration: InputDecoration(
                // The field always holds two invisible characters, so the hint
                // is a prefix (shown while it has content).
                prefixText: 'Teclado directo: cada tecla va a la terminal',
                prefixStyle: TextStyle(fontFamily: Orbita.sans, fontSize: 15, color: Orbita.text.withValues(alpha: .5)),
                filled: true,
                fillColor: Orbita.bg,
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                border: _b(Orbita.brand),
                enabledBorder: _b(Orbita.brand),
                focusedBorder: _b(Orbita.brand),
              ),
            ),
          ),
          const SizedBox(width: 8),
          WebButton(
            tooltip: 'Enter',
            onTap: () => unawaited(widget.send('\r').then((String? e) {
              if (e != null) widget.onSay(e);
            })),
            brand: true,
            size: 44,
            radius: 22,
            lip: 2,
            child: const Text('↵', style: TextStyle(fontSize: 20, color: Colors.white)),
          ),
        ],
      ),
    );
  }

  static OutlineInputBorder _b(Color c) => OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: BorderSide(color: c));
}

/// Top `#stylebar` (`padding: 5px 24px`, `border-bottom: 1px line`), centered `maxWidth: 730`:
/// Left `ESTILO`, Right 5 pills (`Lectura | Documento | Terminal | Tarjetas | Denso`).
class _DesktopChatToolsRow extends StatelessWidget {
  const _DesktopChatToolsRow({
    required this.working,
    required this.onAttach,
    required this.onToggleDictation,
    required this.onToggleSpeak,
    required this.onStop,
  });

  final bool working;
  final VoidCallback onAttach;
  final VoidCallback onToggleDictation;
  final VoidCallback onToggleSpeak;
  final VoidCallback onStop;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    Widget chip({
      required Key key,
      required IconData icon,
      required String label,
      required VoidCallback onTap,
      Color? accent,
    }) =>
        InkWell(
          key: key,
          onTap: onTap,
          borderRadius: BorderRadius.circular(6),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: accent != null ? accent.withValues(alpha: 0.14) : pal.panel2,
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: accent != null ? accent.withValues(alpha: 0.55) : pal.line),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(icon, size: 13, color: accent ?? pal.dim),
                const SizedBox(width: 4),
                Text(
                  label,
                  style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: accent ?? pal.dim),
                ),
              ],
            ),
          ),
        );

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        DesktopAudio.instance.recording,
        DesktopAudio.instance.speaking,
      ]),
      builder: (BuildContext _, Widget? _) {
        final bool rec = DesktopAudio.instance.recording.value;
        final bool spk = DesktopAudio.instance.speaking.value;
        return Padding(
          padding: const EdgeInsets.fromLTRB(10, 4, 10, 0),
          child: Wrap(
            spacing: 6,
            runSpacing: 4,
            children: <Widget>[
              chip(
                key: const ValueKey<String>('desktop-chat-attach'),
                icon: Icons.attach_file_rounded,
                label: 'Adjuntar',
                onTap: onAttach,
              ),
              chip(
                key: const ValueKey<String>('desktop-chat-stt'),
                icon: rec ? Icons.stop_circle_rounded : Icons.mic_none_rounded,
                label: rec ? 'Detener dictado' : 'Dictar',
                accent: rec ? pal.err : null,
                onTap: onToggleDictation,
              ),
              chip(
                key: const ValueKey<String>('desktop-chat-tts'),
                icon: spk ? Icons.stop_rounded : Icons.volume_up_outlined,
                label: spk ? 'Detener voz' : 'Leer',
                accent: spk ? pal.brand : null,
                onTap: onToggleSpeak,
              ),
              if (working)
                chip(
                  key: const ValueKey<String>('desktop-chat-stop'),
                  icon: Icons.stop_rounded,
                  label: 'Stop (Esc)',
                  accent: pal.waiting,
                  onTap: onStop,
                ),
            ],
          ),
        );
      },
    );
  }
}

/// Monolithic segmented scroll rail aligned to ComandOS's reading column.
/// Hidden at the bottom of the chat; smoothly enters when scrolled up, dims
/// quietly when idle, and lights up `brand` only when new activity waits below.
class _ScrollRail extends StatefulWidget {
  const _ScrollRail({
    required this.showUp,
    required this.showDown,
    required this.hasLiveBelow,
    required this.quiet,
    required this.isDesktop,
    required this.palette,
    required this.onTop,
    required this.onBottom,
    this.unreadCount = 0,
    this.matchTicks = const <double>[],
    this.onSearch,
  });

  final bool showUp;
  final bool showDown;
  final bool hasLiveBelow;
  final int unreadCount;
  final bool quiet;
  final bool isDesktop;
  final DesktopPalette? palette;
  final List<double> matchTicks;
  final VoidCallback? onSearch;
  final VoidCallback onTop;
  final VoidCallback onBottom;

  @override
  State<_ScrollRail> createState() => _ScrollRailState();
}

class _ScrollRailState extends State<_ScrollRail> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final bool hasMatches = widget.matchTicks.isNotEmpty;
    final bool visible = widget.showUp || widget.showDown || hasMatches;
    final bool reduceMotion = MediaQuery.disableAnimationsOf(context);
    final Duration dur = reduceMotion ? Duration.zero : const Duration(milliseconds: 160);
    final DesktopPalette? pal = widget.palette;
    final bool isLight = pal?.brightness == Brightness.light;

    final Color bg = (pal?.panel ?? Orbita.panel).withValues(alpha: pal?.isGlass == true ? 0.88 : 0.96);
    final Color line = pal?.line ?? Orbita.line;
    final Color line2 = pal?.line2 ?? Orbita.line;
    final Color dim = pal?.dim ?? Orbita.dim;
    final Color text = pal?.text ?? Orbita.text;
    final Color brand = pal?.brand ?? Orbita.brand;
    final Color waiting = pal?.waiting ?? Orbita.waiting;
    final Color border = Color.lerp(line2, dim, 0.28) ?? line2;

    final double width = widget.isDesktop ? 36.0 : 44.0;
    final double segHeight = widget.isDesktop ? 32.0 : 44.0;
    final double targetOpacity = !visible ? 0.0 : (_hovered || !widget.quiet || widget.hasLiveBelow || hasMatches ? 1.0 : 0.56);

    return IgnorePointer(
      ignoring: !visible,
      child: MouseRegion(
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: AnimatedOpacity(
          opacity: targetOpacity,
          duration: dur,
          curve: Curves.easeOutCubic,
          child: AnimatedSlide(
            offset: visible ? Offset.zero : const Offset(0, 0.22),
            duration: dur,
            curve: Curves.easeOutCubic,
            child: AnimatedSize(
              duration: dur,
              alignment: Alignment.bottomCenter,
              curve: Curves.easeOutCubic,
              child: visible
                  ? Container(
                      width: width,
                      decoration: BoxDecoration(
                        color: bg,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: widget.hasLiveBelow ? brand.withValues(alpha: 0.65) : border,
                          width: 1,
                        ),
                        boxShadow: isLight
                            ? <BoxShadow>[
                                BoxShadow(
                                  color: Colors.black.withValues(alpha: 0.10),
                                  blurRadius: 10,
                                  offset: const Offset(0, 3),
                                ),
                              ]
                            : const <BoxShadow>[],
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          if (hasMatches)
                            Padding(
                              padding: const EdgeInsets.fromLTRB(6, 6, 6, 4),
                              child: SizedBox(
                                width: width - 12,
                                height: 34,
                                child: CustomPaint(
                                  painter: _SearchTicksPainter(
                                    fractions: widget.matchTicks,
                                    color: waiting,
                                    track: line,
                                  ),
                                ),
                              ),
                            ),
                          if (widget.onSearch != null && (widget.showUp || widget.showDown)) ...<Widget>[
                            _ScrollRailSegment(
                              width: width,
                              height: segHeight,
                              icon: Icons.search_rounded,
                              iconOffset: Offset.zero,
                              tooltip: 'Buscar en la conversación (Ctrl+F)',
                              fg: dim,
                              hoverFg: text,
                              hoverBg: pal?.panel2 ?? Orbita.panel2,
                              focusColor: brand,
                              onTap: widget.onSearch!,
                            ),
                            Container(height: 1, margin: const EdgeInsets.symmetric(horizontal: 6), color: line),
                          ],
                          if (widget.showUp)
                            _ScrollRailSegment(
                              width: width,
                              height: segHeight,
                              icon: Icons.arrow_upward_rounded,
                              iconOffset: const Offset(0, -0.5),
                              tooltip: 'Ir al inicio',
                              fg: dim,
                              hoverFg: text,
                              hoverBg: pal?.panel2 ?? Orbita.panel2,
                              focusColor: brand,
                              onTap: widget.onTop,
                            ),
                          if (widget.showUp && widget.showDown)
                            Container(
                              height: 1,
                              margin: const EdgeInsets.symmetric(horizontal: 6),
                              color: line,
                            ),
                          if (widget.showDown)
                            _ScrollRailSegment(
                              width: width,
                              height: segHeight,
                              icon: Icons.arrow_downward_rounded,
                              iconOffset: const Offset(0, 0.5),
                              tooltip: widget.unreadCount > 0
                                  ? 'Ir al final · ${widget.unreadCount} nuevos'
                                  : (widget.hasLiveBelow ? 'Ir al final · nuevos mensajes' : 'Ir al final'),
                              fg: widget.hasLiveBelow ? brand : text,
                              hoverFg: widget.hasLiveBelow ? brand : text,
                              restBg: widget.hasLiveBelow ? brand.withValues(alpha: 0.14) : Colors.transparent,
                              hoverBg: widget.hasLiveBelow
                                  ? brand.withValues(alpha: 0.22)
                                  : (pal?.panel2 ?? Orbita.panel2),
                              focusColor: brand,
                              showLiveDot: widget.hasLiveBelow && widget.unreadCount <= 0,
                              badgeCount: widget.unreadCount,
                              onTap: widget.onBottom,
                            ),
                        ],
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
          ),
        ),
      ),
    );
  }
}

class _SearchTicksPainter extends CustomPainter {
  const _SearchTicksPainter({required this.fractions, required this.color, required this.track});
  final List<double> fractions;
  final Color color;
  final Color track;

  @override
  void paint(Canvas canvas, Size size) {
    final Paint trackPaint = Paint()..color = track.withValues(alpha: 0.5);
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTWH(size.width / 2 - 1, 0, 2, size.height), const Radius.circular(1)),
      trackPaint,
    );
    final Paint tickPaint = Paint()..color = color;
    for (final double f in fractions) {
      final double y = (f.clamp(0.0, 1.0) * (size.height - 2.5));
      canvas.drawRRect(
        RRect.fromRectAndRadius(Rect.fromLTWH(1, y, size.width - 2, 2.5), const Radius.circular(1)),
        tickPaint,
      );
    }
  }

  @override
  bool shouldRepaint(_SearchTicksPainter old) => old.fractions != fractions || old.color != color;
}

@immutable
class _SearchHit {
  const _SearchHit({
    required this.msgIndex,
    required this.msgId,
    required this.occurrenceInMsg,
  });

  final int msgIndex;
  final String msgId;
  final int occurrenceInMsg;
}

class _ChatSearchBar extends StatelessWidget {
  const _ChatSearchBar({
    required this.controller,
    required this.focusNode,
    required this.query,
    required this.matchCount,
    required this.currentMatch,
    required this.palette,
    required this.onChanged,
    required this.onPrev,
    required this.onNext,
    required this.onClose,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final String query;
  final int matchCount;
  final int currentMatch;
  final DesktopPalette? palette;
  final ValueChanged<String> onChanged;
  final VoidCallback onPrev;
  final VoidCallback onNext;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette? pal = palette;
    final Color bg = pal?.panel ?? Orbita.panel;
    final Color textCol = pal?.text ?? Orbita.text;
    final Color dim = pal?.dim ?? Orbita.dim;
    final Color brand = pal?.brand ?? Orbita.brand;
    final String status = query.isEmpty ? '' : (matchCount == 0 ? '0/0' : '$currentMatch/$matchCount');

    return Material(
      key: const ValueKey<String>('cv-search-bar'),
      color: bg,
      elevation: pal?.isLight == true ? 4 : 6,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: brand.withValues(alpha: 0.55)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Row(
          children: <Widget>[
            Icon(Icons.search_rounded, size: 16, color: dim),
            const SizedBox(width: 6),
            Expanded(
              child: Focus(
                onKeyEvent: (FocusNode _, KeyEvent ev) {
                  if (ev is KeyDownEvent && ev.logicalKey == LogicalKeyboardKey.escape) {
                    onClose();
                    return KeyEventResult.handled;
                  }
                  if (ev is KeyDownEvent &&
                      (ev.logicalKey == LogicalKeyboardKey.enter || ev.logicalKey == LogicalKeyboardKey.numpadEnter)) {
                    if (HardwareKeyboard.instance.isShiftPressed) {
                      onPrev();
                    } else {
                      onNext();
                    }
                    return KeyEventResult.handled;
                  }
                  return KeyEventResult.ignored;
                },
                child: TextField(
                  key: const ValueKey<String>('cv-search-input'),
                  controller: controller,
                  focusNode: focusNode,
                  autocorrect: false,
                  textInputAction: TextInputAction.search,
                  onChanged: onChanged,
                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, color: textCol),
                  decoration: InputDecoration(
                    isDense: true,
                    border: InputBorder.none,
                    hintText: 'Buscar en esta conversación…',
                    hintStyle: TextStyle(fontFamily: Orbita.sans, fontSize: 13, color: dim),
                  ),
                ),
              ),
            ),
            if (status.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Text(
                  status,
                  key: const ValueKey<String>('cv-search-count'),
                  style: TextStyle(
                    fontFamily: Orbita.mono,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: matchCount == 0 ? (pal?.err ?? Orbita.err) : dim,
                    fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                  ),
                ),
              ),
            IconButton(
              key: const ValueKey<String>('cv-search-prev'),
              tooltip: 'Coincidencia anterior (Shift+Enter)',
              icon: Icon(Icons.keyboard_arrow_up_rounded, size: 18, color: matchCount > 0 ? textCol : dim),
              visualDensity: VisualDensity.compact,
              onPressed: matchCount > 0 ? onPrev : null,
            ),
            IconButton(
              key: const ValueKey<String>('cv-search-next'),
              tooltip: 'Siguiente coincidencia (Enter)',
              icon: Icon(Icons.keyboard_arrow_down_rounded, size: 18, color: matchCount > 0 ? textCol : dim),
              visualDensity: VisualDensity.compact,
              onPressed: matchCount > 0 ? onNext : null,
            ),
            IconButton(
              key: const ValueKey<String>('cv-search-close'),
              tooltip: 'Cerrar búsqueda (Esc)',
              icon: Icon(Icons.close_rounded, size: 16, color: dim),
              visualDensity: VisualDensity.compact,
              onPressed: onClose,
            ),
          ],
        ),
      ),
    );
  }
}

class _ScrollRailSegment extends StatefulWidget {
  const _ScrollRailSegment({
    required this.width,
    required this.height,
    required this.icon,
    required this.iconOffset,
    required this.tooltip,
    required this.fg,
    required this.hoverFg,
    required this.hoverBg,
    required this.focusColor,
    required this.onTap,
    this.restBg = Colors.transparent,
    this.showLiveDot = false,
    this.badgeCount = 0,
  });

  final double width;
  final double height;
  final IconData icon;
  final Offset iconOffset;
  final String tooltip;
  final Color fg;
  final Color hoverFg;
  final Color restBg;
  final Color hoverBg;
  final Color focusColor;
  final bool showLiveDot;
  final int badgeCount;
  final VoidCallback onTap;

  @override
  State<_ScrollRailSegment> createState() => _ScrollRailSegmentState();
}

class _ScrollRailSegmentState extends State<_ScrollRailSegment> {
  bool _hover = false;
  bool _pressed = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final bool reduced = MediaQuery.disableAnimationsOf(context);
    return Semantics(
      button: true,
      label: widget.tooltip,
      child: Tooltip(
        message: widget.tooltip,
        waitDuration: const Duration(milliseconds: 350),
        child: FocusableActionDetector(
          mouseCursor: SystemMouseCursors.click,
          onShowHoverHighlight: (bool h) {
            if (_hover != h && mounted) setState(() => _hover = h);
          },
          onShowFocusHighlight: (bool f) {
            if (_focused != f && mounted) setState(() => _focused = f);
          },
          actions: <Type, Action<Intent>>{
            ActivateIntent: CallbackAction<ActivateIntent>(
              onInvoke: (ActivateIntent _) {
                widget.onTap();
                return null;
              },
            ),
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (_) => setState(() => _pressed = true),
            onTapUp: (_) => setState(() => _pressed = false),
            onTapCancel: () => setState(() => _pressed = false),
            onTap: widget.onTap,
            child: AnimatedContainer(
              duration: reduced ? Duration.zero : const Duration(milliseconds: 100),
              width: widget.width,
              height: widget.height,
              decoration: BoxDecoration(
                color: _hover ? widget.hoverBg : widget.restBg,
                border: _focused ? Border.all(color: widget.focusColor, width: 1.5) : null,
              ),
              child: AnimatedScale(
                scale: (!reduced && _pressed) ? 0.90 : 1.0,
                duration: reduced ? Duration.zero : const Duration(milliseconds: 90),
                child: Stack(
                  alignment: Alignment.center,
                  children: <Widget>[
                    Transform.translate(
                      offset: widget.iconOffset,
                      child: Icon(
                        widget.icon,
                        size: 16,
                        color: _hover ? widget.hoverFg : widget.fg,
                      ),
                    ),
                    if (widget.badgeCount > 0)
                      Positioned(
                        top: 2,
                        right: 2,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 3.5, vertical: 0.5),
                          decoration: BoxDecoration(
                            color: widget.focusColor,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Text(
                            widget.badgeCount > 99 ? '99+' : '${widget.badgeCount}',
                            style: const TextStyle(
                              fontFamily: Orbita.mono,
                              fontSize: 8.5,
                              fontWeight: FontWeight.w700,
                              color: Orbita.onBrand,
                              height: 1.1,
                              fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                      )
                    else if (widget.showLiveDot)
                      Positioned(
                        top: 5,
                        right: 5,
                        child: Container(
                          width: 5,
                          height: 5,
                          decoration: BoxDecoration(
                            color: widget.focusColor,
                            shape: BoxShape.circle,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
