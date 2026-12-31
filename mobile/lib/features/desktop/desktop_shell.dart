import 'dart:async';
import 'dart:convert';
import 'dart:io' show File, FileStat, FileSystemEntityType, Platform;
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../../app_navigator.dart';
import '../../core/api/api_client.dart';
import '../../core/api/api_errors.dart';
import '../notifications/handoff_controller.dart';
import '../notifications/handoff_job.dart';
import 'split_close_key.dart';
import '../../core/connection.dart';
import '../../core/locator.dart';
import '../../core/models/session_feed.dart';
import '../../core/outbox/outbox.dart';
import '../../core/platform/desktop_env.dart';
import '../../core/platform/native_channel.dart';
import '../../core/polling/app_visibility.dart';
import '../../ui/palettes.dart';
import '../../ui/theme.dart';
import '../../ui/widgets/banner_strip.dart';
import '../../ui/widgets/outbox_indicator.dart';
import '../chat/pane_rows.dart';
import '../chat/queue_bar.dart';
import '../chat/session_view.dart';
import '../notifications/pane_guard.dart';
import '../projects/project_icons.dart';
import '../sessions/feed_row.dart';
import '../sessions/sections.dart';
import '../sessions/sessions_controller.dart';
import '../shell/catch_up.dart';
import '../shell/shell_controller.dart';
import '../shell/tabs_controller.dart';
import 'ai_control_badge.dart';
import 'context_guard_banner.dart';
import 'desktop_api.dart';
import 'desktop_audio.dart';
import 'desktop_sidebar.dart';
import 'desktop_toast_host.dart';
import 'live_surfaces.dart';
import 'modals/extensions_shelf.dart';
import 'modals/new_session_wizard.dart';
import 'modals/news_reader_pane.dart';
import 'modals/remote_qr_dialog.dart';
import 'modals/servers_manager_dialog.dart';
import 'modals/settings_dialog.dart';
import 'native_terminal_pane.dart';
import 'pane_header_bar.dart';
import 'project_avatar.dart';
import 'quick_switcher_dialog.dart';
import 'snippets_dialog.dart';

/// Desktop-grade responsive shell for Linux, macOS, and Windows.
/// 100% pure Flutter/GPU — zero WebView/WebKit anywhere.
///
/// Exact pixel-perfect 2-column split matching original `cc-app`:
/// - Left: full-height resizable Sidebar (`300–432px`, default `360px`)
/// - Right: Workspace Tab Strip (above workspace ONLY) -> Pane Sub-Tabs ->
///   Workspace Context Header -> Context Guard 3E (warn/danger only) ->
///   Chat/Terminal surface + optional Bottom Extensions Shelf / Right Focus Shelf
///   / Right Resúmenes Reader split.
class DesktopShell extends StatefulWidget {
  const DesktopShell({
    super.key,
    this.store,
    this.ptyStarter,
    this.onOpenSettings,
    this.onToggleNews,
    this.onOpenNewSession,
    this.onStartAiHere,
    this.onOpenExtensions,
    this.onOpenRemote,
    this.onOpenServers,
    this.newsOpen = false,
    this.newsBuilder,
    this.liveSurfaceCap = LiveSurfaces.defaultCap,
  });

  static const String routeName = '/desktop-shell';

  final ShellStore? store;

  /// Optional test hook passed through to [NativeTerminalPane].
  final DesktopPtyStarter? ptyStarter;

  /// Wave 2 callback hooks (M2/M3/M4):
  final VoidCallback? onOpenSettings;
  final VoidCallback? onToggleNews;
  final VoidCallback? onOpenNewSession;
  final void Function(String session, String? pane)? onStartAiHere;
  final VoidCallback? onOpenExtensions;
  final VoidCallback? onOpenRemote;
  final VoidCallback? onOpenServers;

  /// Optional inline News / Resúmenes split surface for Wave 2 M3.
  final bool newsOpen;
  final WidgetBuilder? newsBuilder;

  /// How many terminals / chats stay mounted at once (see [LiveSurfaces]).
  final int liveSurfaceCap;

  @override
  State<DesktopShell> createState() => _DesktopShellState();
}

class _DesktopShellState extends State<DesktopShell> with RouteAware {
  late final ShellController _shell = ShellController(store: widget.store ?? FileShellStore());
  late final SessionsController _feed = SessionsController(sl.get<Connection>());
  late final TabsController _tabs = TabsController(sl.get<Connection>());
  final CatchUp _catchUp = CatchUp();
  final AppVisibility _appVisible = sl.get<AppVisibility>();
  final ProjectIcons? _icons = ProjectIcons.current;

  DesktopSidebarTab _sidebarTab = DesktopSidebarTab.sesiones;
  bool _sidebarOpen = true;
  double _sidebarWidth = 380;
  bool _covered = false;
  bool _tabsRowsMode = false;
  /// Sessions explicitly toggled into «Ver todos» multi-pane view (works in
  /// BOTH Terminal and Markdown modes). Default off = focus on 1 pane at a time.
  final Set<String> _showAllPanesSessions = <String>{};
  bool _focusShelfOpen = false;
  double _focusShelfWidth = 320;
  bool _extensionsShelfOpen = false;
  double _extensionsShelfHeight = 320;
  bool _newsOpenLocal = false;
  bool _newsShowTerminal = false;
  double _newsRightFraction = 0.58; // RIGHT docked Resúmenes split (40%..70%)
  final GlobalKey _newsReaderKey = GlobalKey();
  // One element for the workspace wherever it sits (alone, beside Resúmenes or
  // hidden under the mosaic), so moving it never remounts a terminal or chat.
  final GlobalKey _workspaceKey = GlobalKey(debugLabel: 'desktop-workspace');
  // Surfaces kept mounted (a session's terminal with its PTY, or its chat with
  // its controller), capped: the one that falls out is unmounted, which
  // disposes it.
  late final LiveSurfaces _live = LiveSurfaces(cap: widget.liveSurfaceCap);
  // The widget each hidden surface was last built with: handing Flutter the
  // same instance means a hidden surface costs no rebuild on feed ticks.
  final Map<String, Widget> _surfaceCache = <String, Widget>{};
  String? _seenFor;
  // Last tab order while the active session was present, so closing or
  // terminating it jumps to its neighbor instead of always back to tab #0.
  List<String> _lastTabOrder = const <String>[];
  // Short grace window after opening a newly created session before `/tabs`
  // and `/session-feed` have had a chance to observe it.
  String? _graceSession;
  DateTime? _graceUntil;
  Timer? _focusFileTimer;
  DateTime? _lastFocusMtime;
  double _lastFocusTs = 0;

  bool get _isNewsOpen => widget.newsOpen || _newsOpenLocal;

  /// The workspace is mounted but hidden under a full-width Resúmenes pane
  /// (see `_buildRightBody`).
  bool get _workspaceCovered =>
      (widget.newsOpen && widget.newsBuilder != null) || (_isNewsOpen && !_newsShowTerminal);

  bool get _visible => _appVisible.value && !_covered;

  DesktopApi? get _api {
    final ComandosApi? raw = sl.maybe<Connection>()?.api;
    return raw == null ? null : DesktopApi(raw);
  }

  @override
  void initState() {
    super.initState();
    ShellController.current = _shell;
    _appVisible.addListener(_syncVisible);
    _appVisible.focused.addListener(_onFocusChanged);
    _shell.addListener(_onShell);
    _feed.addListener(_onFeed);
    _tabs.addListener(_onTabs);
    panePicks.addListener(_onPanePicks);
    HardwareKeyboard.instance.addHandler(_onGlobalKey);
    _syncVisible();
    unawaited(_restoreAndApplyStartMode());
    unawaited(_syncServerPrefs());
    _startFocusFileWatcher();
  }

  bool _focusPollBusy = false;

  /// Watches `~/.claude/hooks/app-focus.json` written by `POST /focus` (e.g.
  /// clicking «Abrir» on a desktop notification) so ComandOS Desktop jumps
  /// straight to the requested session and split pane instead of spawning an
  /// external terminal window. Uses async I/O and pauses while hidden.
  void _startFocusFileWatcher() {
    if (Platform.environment['FLUTTER_TEST'] == 'true') return;
    if (!(Platform.isLinux || Platform.isMacOS || Platform.isWindows)) return;
    final String home = Platform.environment['HOME'] ?? '';
    if (home.isEmpty) return;
    final File focusFile = File('$home/.claude/hooks/app-focus.json');
    unawaited(_seedFocusFileState(focusFile));
    _focusFileTimer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (!mounted || !_appVisible.value || _focusPollBusy) return;
      unawaited(_pollFocusFile(focusFile));
    });
  }

  Future<void> _seedFocusFileState(File focusFile) async {
    try {
      final FileStat stat = await focusFile.stat();
      if (stat.type == FileSystemEntityType.notFound) return;
      _lastFocusMtime = stat.modified;
      final Object? raw = jsonDecode(await focusFile.readAsString());
      if (raw is Map && raw['ts'] is num) {
        _lastFocusTs = (raw['ts'] as num).toDouble();
      }
    } catch (_) {
      // Ignore unreadable focus file at startup.
    }
  }

  Future<void> _pollFocusFile(File focusFile) async {
    _focusPollBusy = true;
    try {
      final FileStat stat = await focusFile.stat();
      if (!mounted || stat.type == FileSystemEntityType.notFound) return;
      if (_lastFocusMtime != null && stat.modified == _lastFocusMtime) return;
      _lastFocusMtime = stat.modified;
      final Object? raw = jsonDecode(await focusFile.readAsString());
      if (!mounted || raw is! Map) return;
      final double ts = raw['ts'] is num ? (raw['ts'] as num).toDouble() : 0;
      if (ts > 0 && ts <= _lastFocusTs) return;
      if (ts > 0) _lastFocusTs = ts;
      final String sess = raw['session'] is String ? (raw['session'] as String).trim() : '';
      if (sess.isEmpty) return;
      final String? pane = raw['pane'] is String && (raw['pane'] as String).startsWith('%')
          ? raw['pane'] as String
          : null;
      _openSession(sess, pane: pane);
      _feed.poke();
      _tabs.poke();
      if (Platform.isMacOS) {
        unawaited(NativeChannel.instance.activateWindow());
      }
    } catch (_) {
      // Best-effort stat/read while file may be mid-write.
    } finally {
      _focusPollBusy = false;
    }
  }

  Future<void> _restoreAndApplyStartMode() async {
    await _shell.restore();
    final String envMode = (Platform.environment['COMANDOS_START_MODE'] ?? '').trim().toLowerCase();
    if (envMode == 'terminal') {
      _setMode(chat: false);
    } else if (envMode == 'chat') {
      _setMode(chat: true);
    }
  }

  Future<void> _syncServerPrefs() async {
    final DesktopApi? api = _api;
    if (api == null) return;
    try {
      final Map<String, Object?> prefs = await api.getPrefs();
      DesktopPaletteController.instance.applyServerPrefs(prefs);
      final Object? rawLayout = prefs['tabs_layout'] ?? prefs['tabsLayout'];
      if (rawLayout is String && mounted) {
        final bool isRows = rawLayout == 'rows';
        if (isRows != _tabsRowsMode) {
          setState(() => _tabsRowsMode = isRows);
        }
      }
    } catch (_) {
      // Best effort.
    }
  }

  void _toggleTabsRowsMode() {
    final bool next = !_tabsRowsMode;
    setState(() => _tabsRowsMode = next);
    final DesktopApi? api = _api;
    if (api != null) {
      unawaited(api
          .setPrefs(<String, Object?>{'tabs_layout': next ? 'rows' : 'scroll'})
          .catchError((Object _) => const <String, Object?>{}));
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final ModalRoute<void>? route = ModalRoute.of(context);
    if (route != null) AppNavigator.routes.subscribe(this, route);
  }

  /// Sessions whose chat shows something to answer right now.
  final Set<String> _chatAsking = <String>{};
  final ValueNotifier<int> _chatAskingRev = ValueNotifier<int>(0);

  @override
  void dispose() {
    _focusFileTimer?.cancel();
    HardwareKeyboard.instance.removeHandler(_onGlobalKey);
    _chatAskingRev.dispose();
    AppNavigator.routes.unsubscribe(this);
    _appVisible.removeListener(_syncVisible);
    _appVisible.focused.removeListener(_onFocusChanged);
    _shell.removeListener(_onShell);
    _feed.removeListener(_onFeed);
    _tabs.removeListener(_onTabs);
    panePicks.removeListener(_onPanePicks);
    if (AppNavigator.visibleChat.value == _shell.active) AppNavigator.visibleChat.value = null;
    _catchUp.dispose();
    _feed.dispose();
    _tabs.dispose();
    _icons?.setVisible(false);
    _shell.dispose();
    super.dispose();
  }

  @override
  void didPushNext() {
    _covered = true;
    _syncVisible();
  }

  @override
  void didPopNext() {
    _covered = false;
    _syncVisible();
  }

  void _syncVisible() {
    _feed.setVisible(_visible);
    _tabs.setVisible(_visible);
    _icons?.setVisible(_visible);
    _syncSeen(force: false);
  }

  void _onFocusChanged() {
    if (_appVisible.focused.value && _visible) {
      _feed.poke();
      _tabs.poke();
    }
  }

  void _onShell() {
    _syncSeen(force: true);
  }

  void _onFeed() {
    _reconcileActiveSession();
    _syncSeen(force: false);
  }

  void _onTabs() {
    _reconcileActiveSession();
  }

  void _onPanePicks() {
    if (mounted) setState(() {});
  }

  void _updateLastTabOrder() {
    final List<TabEntry> tabs = _tabs.tabs;
    if (tabs.isEmpty) return;
    final String? active = _shell.active;
    if (active == null || _tabs.find(active) != null) {
      _lastTabOrder = <String>[for (final TabEntry t in tabs) t.session];
    }
  }

  /// Drops an active session that has disappeared from both `/tabs` and
  /// `/session-feed` (e.g., terminal closed via `exit`, `Ctrl+D`, or
  /// «Terminar y cerrar terminal») so the workspace never stays stuck on
  /// `[exited] / Sesión desacoplada (exit 0)`.
  void _reconcileActiveSession() {
    final String? active = _shell.active;
    if (active != null && active.isNotEmpty) {
      final bool inTabs = _tabs.find(active) != null;
      final bool inFeed = _feed.entry(active) != null;
      if (inTabs || inFeed) {
        if (_graceSession == active) {
          _graceSession = null;
          _graceUntil = null;
        }
      } else if (_tabs.loaded && _feed.loadedOnce && _feed.error == null) {
        final bool inGrace =
            _graceSession == active && _graceUntil != null && DateTime.now().isBefore(_graceUntil!);
        final bool hasActiveHandoff = (_feed.feed?.handoffJobs ?? const <Map<String, Object?>>[])
            .any((Map<String, Object?> raw) {
          final HandoffJob? j = HandoffJob.tryParse(raw);
          return j != null && j.session == active && j.isActive && j.kind != 'exit';
        });
        if (!inGrace && !hasActiveHandoff) {
          final int prevIdx = _lastTabOrder.indexOf(active);
          _live.forget(active).forEach(_surfaceCache.remove);
          _shell.forget(active);
          _selectNeighborOrInitial(prevIdx);
          _updateLastTabOrder();
          return;
        }
      }
    }
    _updateLastTabOrder();
    _autoSelectInitialSession();
  }

  void _selectNeighborOrInitial(int prevIdx) {
    if (_shell.active != null) return;
    final List<TabEntry> tabs = _tabs.tabs;
    if (tabs.isNotEmpty) {
      final int idx = prevIdx >= 0 ? prevIdx.clamp(0, tabs.length - 1) : 0;
      _shell.open(tabs[idx].session);
      return;
    }
    _autoSelectInitialSession();
  }

  void _autoSelectInitialSession() {
    if (_shell.active != null) return;
    if (_tabs.tabs.isNotEmpty) {
      _shell.open(_tabs.tabs.first.session);
      return;
    }
    final List<SessionSummary> sessions = _feed.feed?.sessions ?? const <SessionSummary>[];
    if (sessions.isNotEmpty) {
      _shell.open(sessions.first.session, pane: sessions.first.pane);
    }
  }

  void _syncSeen({required bool force}) {
    // Under the mosaic or Resúmenes at full width nobody is looking at the
    // active session: it is not «on screen» for read marks nor for notices.
    final String? on = _visible && !_workspaceCovered ? _shell.active : null;
    if (AppNavigator.visibleChat.value != on) AppNavigator.visibleChat.value = on;
    if (on == null) {
      _seenFor = null;
      return;
    }
    final bool fresh = _seenFor != on;
    _seenFor = on;
    _feed.markSeen(on, onlyIfNew: !(force && fresh));
  }

  void _openSession(String session, {String? pane, bool forceTerminal = false}) {
    if (pane != null && pane.startsWith('%')) {
      savePane(session, pane);
    }
    _shell.open(session, pane: pane);
    if (forceTerminal && _shell.chatMode) {
      _shell.toggleChat();
    }
  }

  void _setMode({required bool chat}) {
    if (_shell.chatMode == chat) return;
    if (_shell.active == null && !chat) return;
    _shell.toggleChat();
  }

  Future<void> _showCloseEmptyShellsDialog() async {
    final DesktopPalette pal = DesktopPalette.of(context);
    final Map<String, SessionSummary> bySession = <String, SessionSummary>{
      for (final SessionSummary s in _feed.feed?.sessions ?? const <SessionSummary>[]) s.session: s,
    };
    final List<TabEntry> shellTabs = <TabEntry>[
      for (final TabEntry t in _tabs.tabs)
        if (t.closable)
          if (bySession[t.session] == null ||
              (bySession[t.session]!.agent.isEmpty &&
                  bySession[t.session]!.paneList.every((PaneSummary p) => p.agent.isEmpty)))
            t,
    ];

    final bool? confirm = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        backgroundColor: pal.panel2,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: pal.line2),
        ),
        title: Text(
          'CERRAR TERMINALES SIN IA',
          style: TextStyle(fontFamily: Orbita.mono, fontSize: 12, fontWeight: FontWeight.w700, color: pal.text),
        ),
        content: SizedBox(
          width: 340,
          child: shellTabs.isEmpty
              ? Text(
                  'No hay pestañas solo de terminal sin agente IA corriendo.',
                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, color: pal.dim),
                )
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Text(
                      'Se cerrarán ${shellTabs.length} pestañas sin sesión de IA:',
                      style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.dim),
                    ),
                    const SizedBox(height: 8),
                    for (final TabEntry t in shellTabs.take(10))
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: Text('• ${t.label}', style: TextStyle(fontFamily: Orbita.mono, fontSize: 12, color: pal.text)),
                      ),
                  ],
                ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text('Cerrar', style: TextStyle(color: pal.dim)),
          ),
          if (shellTabs.isNotEmpty)
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              style: FilledButton.styleFrom(backgroundColor: pal.brand, foregroundColor: pal.onBrand),
              child: Text('Cerrar ${shellTabs.length}'),
            ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;
    int closed = 0;
    for (final TabEntry t in shellTabs) {
      if (await _tabs.close(t.session)) {
        _live.forget(t.session).forEach(_surfaceCache.remove);
        _shell.forget(t.session);
        closed++;
      }
    }
    if (mounted) {
      _autoSelectInitialSession();
      _toast('Se cerraron $closed terminales sin IA.');
    }
  }

  Future<void> _newSession() async {
    if (widget.onOpenNewSession != null) {
      widget.onOpenNewSession!();
      return;
    }
    final String? s = await showDesktopNewSessionWizard(context);
    if (s == null || !mounted) return;
    _graceSession = s;
    _graceUntil = DateTime.now().add(const Duration(seconds: 5));
    _tabs.poke();
    _feed.poke();
    _openSession(s);
  }

  void _startAiHere({String? paneOverride}) {
    final String? s = _shell.active;
    if (s == null || s.isEmpty) {
      unawaited(_newSession());
      return;
    }
    final String? p = paneOverride ?? savedPanes[s] ?? _shell.pane ?? _feed.entry(s)?.pane;
    if (widget.onStartAiHere != null) {
      widget.onStartAiHere!(s, p);
      return;
    }
    unawaited(() async {
      final String? res = await showDesktopNewSessionWizard(
        context,
        configureSession: s,
        configurePane: p,
      );
      if (res != null && mounted) {
        _feed.poke();
        _tabs.poke();
      }
    }());
  }

  void _openSettings() {
    if (widget.onOpenSettings != null) {
      widget.onOpenSettings!();
      return;
    }
    unawaited(showSettingsDialog(
      context,
      sessions: _feed.feed?.sessions ?? const <SessionSummary>[],
      activeSession: _shell.active,
    ).whenComplete(() {
      if (!mounted) return;
      _icons?.poke();
      _feed.poke();
      _tabs.poke();
      unawaited(_syncServerPrefs());
    }));
  }

  void _toggleNews() {
    if (widget.onToggleNews != null) {
      widget.onToggleNews!();
      return;
    }
    setState(() => _newsOpenLocal = !_newsOpenLocal);
  }

  void _openExtensions() {
    if (widget.onOpenExtensions != null) {
      widget.onOpenExtensions!();
      return;
    }
    setState(() => _extensionsShelfOpen = !_extensionsShelfOpen);
  }

  void _openRemote() {
    if (widget.onOpenRemote != null) {
      widget.onOpenRemote!();
      return;
    }
    unawaited(showRemoteQrDialog(context));
  }

  void _openServers() {
    if (widget.onOpenServers != null) {
      widget.onOpenServers!();
      return;
    }
    unawaited(showServersManagerDialog(
      context,
      onOpenSession: (String session, {String? note}) {
        _tabs.poke();
        _feed.poke();
        _openSession(session, forceTerminal: true);
        if (note != null && note.isNotEmpty) _toast(note);
      },
    ));
  }

  void _openQuickSwitcher() {
    final List<SessionSummary> list = _feed.feed?.sessions ?? const <SessionSummary>[];
    // Opened before the first feed answer, the switcher shows it is loading
    // (not «Sin coincidencias») and fills in by itself when the feed arrives.
    ValueNotifier<List<SessionSummary>?>? pending;
    void fill() {
      if (_feed.loadedOnce) pending?.value = _feed.feed?.sessions ?? const <SessionSummary>[];
    }

    if (!_feed.loadedOnce) {
      pending = ValueNotifier<List<SessionSummary>?>(null);
      _feed.addListener(fill);
    }
    final ValueNotifier<List<SessionSummary>?>? live = pending;
    unawaited(showQuickSwitcher(
      context,
      sessions: list,
      liveSessions: live,
      activeSession: _shell.active,
      onSelect: (SessionSummary s) => _openSession(s.session, pane: s.pane),
      onCloseSession: (String session) {
        final TabEntry? t = _tabs.find(session);
        if (t != null) unawaited(_closeTab(t));
      },
    ).whenComplete(() {
      if (live == null) return;
      _feed.removeListener(fill);
      live.dispose();
    }));
  }

  void _openSnippets() {
    final String? s = _shell.active;
    final String? p = s == null ? null : (savedPanes[s] ?? _shell.pane ?? _feed.entry(s)?.pane);
    unawaited(showSnippetsDialog(context, activeSession: s, activePane: p));
  }

  void _toggleCatchUp() {
    if (_catchUp.on) {
      _catchUp.stop();
      return;
    }
    final List<CatchUpCard> deck = buildCatchUpDeck(_feed.feed);
    if (!_catchUp.start(deck)) {
      _toast('Todo está al día: no hay sesiones esperando.');
      return;
    }
    final CatchUpCard? cur = _catchUp.current;
    if (cur != null) _openSession(cur.session, pane: cur.pane);
  }

  void _stepCatchUp(int delta) {
    final CatchUpCard? next = _catchUp.step(delta);
    if (next != null) {
      _openSession(next.session, pane: next.pane);
    } else if (!_catchUp.on) {
      _toast('Terminaste de ponerte al día.');
    }
  }

  Future<void> _splitActivePane({required bool horizontal, String? paneOverride}) async {
    final DesktopApi? api = _api;
    final String? s = _shell.active;
    if (api == null || s == null || s.isEmpty) return;
    final String? p = paneOverride ?? savedPanes[s] ?? _shell.pane ?? _feed.entry(s)?.pane;
    // One split at a time: a second click while tmux answers would split twice.
    if (_splitInFlight) return;
    _splitInFlight = true;
    try {
      final Map<String, Object?> res = await api.splitPane(session: s, pane: p, horizontal: horizontal);
      final Object? opened = res['opened'];
      final String newPane = opened is Map && opened['id'] is String ? opened['id'] as String : '';
      if (mounted && newPane.startsWith('%')) {
        savePane(s, newPane);
        _shell.open(s, pane: newPane);
      }
      _feed.poke();
    } catch (e) {
      _toast('No se pudo dividir el pane. ${_why(e)}');
    } finally {
      _splitInFlight = false;
    }
  }

  // Not widget state: nothing is drawn from these, they only stop a second
  // click from repeating an action that is still on its way.
  bool _splitInFlight = false;
  final Set<String> _closingSplits = <String>{};

  static String _why(Object e) => e is ApiException ? e.userMessage : '$e';

  Future<void> _closeSplitPane(String session, String pane) async {
    final DesktopApi? api = _api;
    if (api == null || session.isEmpty || pane.isEmpty) return;
    // Every way to close a split (the ×, the header, a shortcut) stops here
    // while the pane is in the middle of a handoff or an exit.
    if (HandoffController.shared.jobFor(session, pane)?.isActive ?? false) {
      _toast(SplitCloseKey.busyTip);
      return;
    }
    final String closing = '$session\x00$pane';
    if (!_closingSplits.add(closing)) return;
    try {
      await _confirmAndCloseSplit(api, session, pane);
    } finally {
      _closingSplits.remove(closing);
    }
  }

  Future<void> _confirmAndCloseSplit(DesktopApi api, String session, String pane) async {
    // Closing a split kills its process (often a working agent) and the × is a
    // 20 px target: ask first, as the mobile chat already does.
    final List<PaneSummary> list = _feed.entry(session)?.paneList ?? const <PaneSummary>[];
    final int at = list.indexWhere((PaneSummary p) => p.pane == pane);
    final String label =
        at < 0 ? pane : '${at + 1} · ${list[at].agent.isEmpty ? 'Terminal' : list[at].agent}';
    final DesktopPalette pal = DesktopPalette.of(context);
    final bool? yes = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        key: const ValueKey<String>('desktop-close-split-confirm'),
        backgroundColor: pal.panel2,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: pal.line2),
        ),
        title: Text(
          '¿Cerrar split «$label»?',
          style: TextStyle(fontFamily: Orbita.sans, fontSize: 14.5, fontWeight: FontWeight.w700, color: pal.text),
        ),
        content: Text(
          'Termina el proceso de este panel. Los demás splits siguen abiertos.',
          style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, color: pal.dim),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text('Cancelar', style: TextStyle(color: pal.dim)),
          ),
          TextButton(
            key: const ValueKey<String>('desktop-close-split-confirm-yes'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('Cerrar split', style: TextStyle(color: pal.err, fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    try {
      await api.closeSplitPane(session: session, pane: pane);
      if (savedPanes[session] == pane) {
        savedPanes.remove(session);
        panePicks.value++;
      }
      _feed.poke();
      _tabs.poke();
    } catch (e) {
      // A 409 (`handoff_in_progress`…) says why in the server's own words.
      _toast('No se pudo cerrar el split. ${e is BusyException ? e.literalMessage : _why(e)}');
    }
  }

  Future<void> _renameActiveTab() async {
    final String? s = _shell.active;
    if (s == null || s.isEmpty) return;
    await _renameTab(s);
  }

  Future<void> _renameTab(String s) async {
    final DesktopApi? api = _api;
    if (api == null || s.isEmpty) return;
    final DesktopPalette pal = DesktopPalette.of(context);
    final String curLabel = _tabs.find(s)?.label ?? _feed.entry(s)?.label ?? s;
    final TextEditingController ctrl = TextEditingController(text: curLabel);
    ctrl.selection = TextSelection(baseOffset: 0, extentOffset: curLabel.length);
    final String? next = await showDialog<String>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        backgroundColor: pal.panel2,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: pal.line2),
        ),
        title: Text(
          'Renombrar pestaña',
          style: TextStyle(fontFamily: Orbita.sans, fontSize: 14.5, fontWeight: FontWeight.w700, color: pal.text),
        ),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          onSubmitted: (String v) => Navigator.of(ctx).pop(v.trim()),
          style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, color: pal.text),
          decoration: const InputDecoration(hintText: 'Nombre de la pestaña'),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text('Cancelar', style: TextStyle(color: pal.dim)),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
            style: FilledButton.styleFrom(backgroundColor: pal.brand, foregroundColor: pal.onBrand),
            child: const Text('Guardar'),
          ),
        ],
      ),
    );
    Future<void>.delayed(const Duration(milliseconds: 300), ctrl.dispose);
    if (next == null || next.isEmpty || next == curLabel || !mounted) return;
    try {
      await api.renameTab(session: s, label: next);
      _tabs.poke();
      _feed.poke();
      _toast('Pestaña renombrada a «$next»');
    } catch (e) {
      _toast('No se pudo renombrar: $e');
    }
  }

  Future<void> _renamePane(String session, String pane, {String currentLabel = ''}) async {
    final DesktopApi? api = _api;
    if (api == null || session.isEmpty || pane.isEmpty) return;
    final DesktopPalette pal = DesktopPalette.of(context);
    final TextEditingController ctrl = TextEditingController(text: currentLabel);
    ctrl.selection = TextSelection(baseOffset: 0, extentOffset: currentLabel.length);
    final String? next = await showDialog<String>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        backgroundColor: pal.panel2,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: pal.line2),
        ),
        title: Text(
          'Renombrar panel',
          style: TextStyle(fontFamily: Orbita.sans, fontSize: 14.5, fontWeight: FontWeight.w700, color: pal.text),
        ),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          onSubmitted: (String v) => Navigator.of(ctx).pop(v.trim()),
          style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, color: pal.text),
          decoration: const InputDecoration(
            hintText: 'Nombre del panel (vacío = predeterminado)',
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text('Cancelar', style: TextStyle(color: pal.dim)),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
            style: FilledButton.styleFrom(backgroundColor: pal.brand, foregroundColor: pal.onBrand),
            child: const Text('Guardar'),
          ),
        ],
      ),
    );
    Future<void>.delayed(const Duration(milliseconds: 300), ctrl.dispose);
    if (next == null || next == currentLabel || !mounted) return;
    try {
      await api.renameTab(session: session, pane: pane, label: next);
      _feed.poke();
      _tabs.poke();
      _toast(next.isEmpty ? 'Nombre de panel restablecido' : 'Panel renombrado a «$next»');
    } catch (e) {
      _toast('No se pudo renombrar el panel: $e');
    }
  }

  Future<void> _closeTab(TabEntry tab) async {
    final DesktopPalette pal = DesktopPalette.of(context);
    final bool? yes = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        backgroundColor: pal.panel2,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: pal.line),
        ),
        title: Text(
          '¿Cerrar pestaña «${tab.label}»?',
          style: TextStyle(fontFamily: Orbita.sans, fontSize: 14.5, fontWeight: FontWeight.w700, color: pal.text),
        ),
        content: Text(
          'La sesión tmux sigue viva en segundo plano; solo se cierra la pestaña.',
          style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.dim),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text('Cancelar', style: TextStyle(color: pal.dim)),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('Cerrar pestaña', style: TextStyle(color: pal.waiting, fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    final int prevIdx = _tabs.tabs.indexWhere((TabEntry t) => t.session == tab.session);
    final bool ok = await _tabs.close(tab.session);
    if (!mounted) return;
    if (ok) {
      // Its terminal and chat stop being kept alive (the tmux session may
      // live on, so nothing else would unmount them).
      _live.forget(tab.session).forEach(_surfaceCache.remove);
      _shell.forget(tab.session);
      _selectNeighborOrInitial(prevIdx);
    } else {
      _toast('No se pudo cerrar la pestaña');
    }
  }

  void _stepTab(int delta) {
    final List<TabEntry> tabs = _tabs.tabs;
    if (tabs.isEmpty) return;
    final int at = tabs.indexWhere((TabEntry t) => t.session == _shell.active);
    final int next = ((at < 0 ? 0 : at) + delta) % tabs.length;
    _openSession(tabs[next < 0 ? next + tabs.length : next].session);
  }

  void _adjustTerminalZoom(double delta) {
    final DesktopTerminalPrefs cur = DesktopPaletteController.instance.terminalPrefs.value;
    DesktopPaletteController.instance.setTerminalPrefs(
      cur.copyWith(fontSize: delta == 0 ? 13 : (cur.fontSize + delta).clamp(8.0, 28.0)),
    );
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  String _activeAccountId() {
    final String? s = _shell.active;
    if (s == null) return '';
    final SessionSummary? e = _feed.entry(s);
    if (e == null) return '';
    final String? p = savedPanes[s] ?? _shell.pane ?? e.pane;
    final String agent = splitAgent(e, p);
    final String acc = splitAccountRaw(e, p);
    if (agent.isEmpty || acc.isEmpty) return '';
    return '$agent:$acc';
  }

  /// True while the user is holding `Ctrl` after pressing `Ctrl+Tab`, allowing
  /// `←` / `→` arrow keys to step tabs left/right without interfering with
  /// normal `Ctrl+←` / `Ctrl+→` word navigation in terminals and text fields.
  bool _ctrlTabCycling = false;

  /// Window-wide desktop shortcuts via [HardwareKeyboard] so chords like
  /// `Ctrl+Tab` / `Ctrl+Shift+Tab` / `Ctrl+1..9` / `Ctrl+Shift+*` never break
  /// when a terminal has focus, when `ExcludeFocus` unfocuses a hidden tab and
  /// drops `primaryFocus` to `rootScope`, or during `KeyRepeatEvent`.
  bool _onGlobalKey(KeyEvent event) {
    final HardwareKeyboard kb = HardwareKeyboard.instance;
    if (!kb.isControlPressed) {
      _ctrlTabCycling = false;
    }
    if (!mounted || _covered) {
      _ctrlTabCycling = false;
      return false;
    }
    final ModalRoute<Object?>? route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) {
      _ctrlTabCycling = false;
      return false;
    }
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return false;

    final bool ctrl = kb.isControlPressed;
    final bool shift = kb.isShiftPressed;
    final bool alt = kb.isAltPressed;
    final bool meta = kb.isMetaPressed;
    final bool isMacCmd = Platform.isMacOS && meta && !ctrl && !alt;
    final bool isCtrlChord = ctrl && !alt && !meta;
    if (!isCtrlChord && !isMacCmd) {
      _ctrlTabCycling = false;
      return false;
    }

    final LogicalKeyboardKey k = event.logicalKey;
    final bool isTab =
        k == LogicalKeyboardKey.tab || event.physicalKey == PhysicalKeyboardKey.tab;

    // Ctrl+Tab / Ctrl+Shift+Tab: always step tabs (including key repeats) and
    // arm arrow-key cycling while Ctrl stays held.
    if (isCtrlChord && isTab) {
      _ctrlTabCycling = true;
      _stepTab(shift ? -1 : 1);
      return true;
    }

    // While Ctrl stays held after Ctrl+Tab, Left/Right arrows step tabs directly.
    if (isCtrlChord &&
        _ctrlTabCycling &&
        (k == LogicalKeyboardKey.arrowLeft || k == LogicalKeyboardKey.arrowRight)) {
      _stepTab(k == LogicalKeyboardKey.arrowLeft ? -1 : 1);
      return true;
    }

    // Zoom keys allow repeat; other chrome shortcuts only fire on KeyDown.
    if (k == LogicalKeyboardKey.equal ||
        k == LogicalKeyboardKey.add ||
        k == LogicalKeyboardKey.numpadAdd) {
      _adjustTerminalZoom(1.0);
      return true;
    }
    if (!shift &&
        (k == LogicalKeyboardKey.minus || k == LogicalKeyboardKey.numpadSubtract)) {
      _adjustTerminalZoom(-1.0);
      return true;
    }
    if (event is KeyRepeatEvent) return false;

    if (!shift &&
        (k == LogicalKeyboardKey.digit0 || k == LogicalKeyboardKey.numpad0)) {
      _adjustTerminalZoom(0.0);
      return true;
    }

    // Ctrl+1..9 (or Cmd+1..9 on macOS): jump straight to tab 1..9.
    if (!shift &&
        k.keyId >= LogicalKeyboardKey.digit1.keyId &&
        k.keyId <= LogicalKeyboardKey.digit9.keyId) {
      final int idx = k.keyId - LogicalKeyboardKey.digit1.keyId;
      if (idx < _tabs.tabs.length) {
        _openSession(_tabs.tabs[idx].session);
      }
      return true;
    }

    // Ctrl+, (or Cmd+, on macOS): open Settings.
    if (!shift && k == LogicalKeyboardKey.comma) {
      _openSettings();
      return true;
    }

    // Ctrl+Shift+<letter> (or Cmd+Shift+<letter> on macOS) twins work everywhere.
    if (shift) {
      if (k == LogicalKeyboardKey.keyB) {
        setState(() => _sidebarOpen = !_sidebarOpen);
        return true;
      }
      if (k == LogicalKeyboardKey.keyP) {
        _openQuickSwitcher();
        return true;
      }
      if (k == LogicalKeyboardKey.keyK) {
        _openSnippets();
        return true;
      }
      if (k == LogicalKeyboardKey.keyN) {
        unawaited(_newSession());
        return true;
      }
      if (k == LogicalKeyboardKey.keyA) {
        _startAiHere();
        return true;
      }
      if (k == LogicalKeyboardKey.keyW) {
        final String? s = _shell.active;
        final TabEntry? t = s == null ? null : _tabs.find(s);
        if (t != null && t.closable) unawaited(_closeTab(t));
        return true;
      }
      if (k == LogicalKeyboardKey.keyT) {
        _setMode(chat: !_shell.chatMode);
        return true;
      }
      if (k == LogicalKeyboardKey.keyM) {
        setState(() => _focusShelfOpen = !_focusShelfOpen);
        return true;
      }
      return false;
    }

    // On macOS, Cmd+B / Cmd+K / Cmd+T / Cmd+W / Cmd+N don't collide with tmux
    // Ctrl bindings, so allow them even while a terminal holds focus.
    final bool terminalFocused =
        FocusManager.instance.primaryFocus?.debugLabel == 'desktop-native-term';
    if (terminalFocused && !isMacCmd) return false;

    if (k == LogicalKeyboardKey.keyB) {
      setState(() => _sidebarOpen = !_sidebarOpen);
      return true;
    }
    if (k == LogicalKeyboardKey.keyK) {
      _openQuickSwitcher();
      return true;
    }
    if (k == LogicalKeyboardKey.keyT) {
      unawaited(_newSession());
      return true;
    }
    if (isMacCmd && k == LogicalKeyboardKey.keyN) {
      unawaited(_newSession());
      return true;
    }
    if (isMacCmd && k == LogicalKeyboardKey.keyW) {
      final String? s = _shell.active;
      final TabEntry? t = s == null ? null : _tabs.find(s);
      if (t != null && t.closable) unawaited(_closeTab(t));
      return true;
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);

    // Exact 2-column root split below OS titlebar:
    // Left = full-height resizable Sidebar;
    // Right = Main Workspace column (Tab Strip on top -> Pane Sub-Tabs -> Header -> Surface).
    return Focus(
      autofocus: true,
      child: Scaffold(
          backgroundColor: pal.bg,
        body: _PaletteCanvas(
          palette: pal,
          child: LayoutBuilder(
            builder: (BuildContext context, BoxConstraints rootBox) {
              final double maxSb = rootBox.maxWidth.isFinite
                  ? math.max(260.0, rootBox.maxWidth * 0.34)
                  : 432.0;
              final double effectiveSbW = math.min(_sidebarWidth, maxSb);
              return Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  if (_sidebarOpen) ...<Widget>[
                    SizedBox(
                      width: effectiveSbW,
                      child: ListenableBuilder(
                        listenable: Listenable.merge(<Listenable>[_shell, _feed, panePicks]),
                        builder: (BuildContext context, Widget? _) => DesktopSidebar(
                          feed: _feed,
                          activeSession: _shell.active,
                          activePane: _shell.pane ?? savedPanes[_shell.active ?? ''],
                          activeAccountId: _activeAccountId(),
                          tab: _sidebarTab,
                          onTabChanged: (DesktopSidebarTab t) => setState(() => _sidebarTab = t),
                          onSelectSession: (SessionSummary e) => _openSession(e.session, pane: e.pane),
                          onOpenSshSession: (String session, {String? note}) {
                            _tabs.poke();
                            _feed.poke();
                            _openSession(session, forceTerminal: true);
                            if (note != null && note.isNotEmpty) _toast(note);
                          },
                          onNewSession: _newSession,
                          onOpenRemote: _openRemote,
                          onToggleNews: _toggleNews,
                          onOpenSettings: _openSettings,
                          newsOpen: _isNewsOpen,
                          onManageServers: _openServers,
                        ),
                      ),
                    ),
                    _AccessibleSplitter(
                      key: const ValueKey<String>('desktop-sidebar-resizer'),
                      axis: Axis.horizontal,
                      label: 'Redimensionar barra lateral',
                      thickness: 4,
                      onDelta: (double dx) {
                        setState(() {
                          _sidebarWidth = (effectiveSbW + dx).clamp(260.0, math.min(432.0, maxSb));
                        });
                      },
                    ),
                  ],
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        _DesktopStatusStrip(feed: _feed, onOpen: _openSession),
                        // Zone A — Tab Strip (ABOVE WORKSPACE ONLY!)
                        RepaintBoundary(
                          child: ListenableBuilder(
                            listenable: Listenable.merge(<Listenable>[
                              _tabs,
                              _feed,
                              _shell,
                              _catchUp,
                              DesktopPaletteController.instance.projectTint,
                            ]),
                            builder: (BuildContext context, Widget? _) => _WorkspaceTabStrip(
                              sidebarOpen: _sidebarOpen,
                              onToggleSidebar: () => setState(() => _sidebarOpen = !_sidebarOpen),
                              tabs: _tabs.tabs,
                              feed: _feed.feed,
                              activeSession: _shell.active,
                              rowsMode: _tabsRowsMode && !(_isNewsOpen && !_newsShowTerminal),
                              chatMode: _shell.chatMode,
                              catchUpOn: _catchUp.on,
                              focusShelfOpen: _focusShelfOpen,
                              onSelectTab: (String s) => _openSession(s),
                              onCloseTab: _closeTab,
                              onRenameTab: (TabEntry t) => unawaited(_renameTab(t.session)),
                              onStepTab: _stepTab,
                              onToggleCatchUp: _toggleCatchUp,
                              onToggleMode: () => _setMode(chat: !_shell.chatMode),
                              onNewSession: _newSession,
                              onToggleRowsMode: _toggleTabsRowsMode,
                              onOpenSwitcher: _openQuickSwitcher,
                              onCloseEmptyShells: () => unawaited(_showCloseEmptyShellsDialog()),
                              onToggleFocusShelf: () => setState(() => _focusShelfOpen = !_focusShelfOpen),
                            ),
                          ),
                        ),
                        // Below Tab Strip: Workspace (+ optional Right Focus Shelf / Right Resúmenes / Bottom Extensions Drawer)
                        Expanded(
                          // In-app notices while the window has focus (outside it, notifyd).
                          child: DesktopToastHost(
                            visibleSession: AppNavigator.visibleChat,
                            onOpen: (String s, String? p) {
                              // The notice may outlive its session.
                              if (_feed.entry(s) == null && _tabs.find(s) == null) {
                                _toast('Esa sesión ya no está abierta.');
                                return;
                              }
                              _openSession(s, pane: p);
                            },
                            child: _buildRightBody(pal),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildRightBody(DesktopPalette pal) {
    // Hidden (mosaic, Resúmenes full width) the workspace stays mounted but
    // offstage with tickers off: coming back is instant and its terminals keep
    // their size, so tmux sees no resize.
    Widget workspace({required bool hidden}) => KeyedSubtree(
          key: _workspaceKey,
          child: Offstage(
            offstage: hidden,
            child: TickerMode(
              enabled: !hidden,
              child: ExcludeFocus(
                excluding: hidden,
                child: RepaintBoundary(
                  child: ListenableBuilder(
                    listenable: Listenable.merge(<Listenable>[_shell, _tabs, _feed, _catchUp, panePicks]),
                    builder: (BuildContext context, Widget? _) => _buildWorkspace(pal),
                  ),
                ),
              ),
            ),
          ),
        );
    Widget over(Widget cover) => Stack(
          fit: StackFit.expand,
          children: <Widget>[workspace(hidden: true), cover],
        );

    final Widget mainArea;
    if (widget.newsOpen && widget.newsBuilder != null) {
      mainArea = over(widget.newsBuilder!(context));
    } else if (_isNewsOpen) {
      mainArea = LayoutBuilder(
        builder: (BuildContext context, BoxConstraints c) {
          final Widget reader = NewsReaderPane(
            key: _newsReaderKey,
            showTerminalSplit: _newsShowTerminal,
            onToggleTerminalSplit: () => setState(() => _newsShowTerminal = !_newsShowTerminal),
            onClose: () => setState(() => _newsOpenLocal = false),
          );
          if (!_newsShowTerminal) return over(reader);
          // RIGHT docked split: 42% Workspace left | draggable divider | 58% Resúmenes right (40–70%)
          final double totalW = c.maxWidth;
          if (totalW < 640) return over(reader);
          final double readerW = (totalW * _newsRightFraction).clamp(totalW * 0.40, totalW * 0.70);
          return Row(
            key: const ValueKey<String>('desktop-news-split-row'),
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Expanded(child: workspace(hidden: false)),
              _AccessibleSplitter(
                key: const ValueKey<String>('desktop-news-split-divider'),
                axis: Axis.horizontal,
                label: 'Redimensionar lector de Resúmenes',
                thickness: 6,
                background: pal.line,
                gripColor: pal.brand.withValues(alpha: 0.7),
                onDelta: (double dx) {
                  if (totalW <= 0) return;
                  setState(() {
                    _newsRightFraction = ((readerW - dx) / totalW).clamp(0.40, 0.70);
                  });
                },
              ),
              SizedBox(width: readerW, child: reader),
            ],
          );
        },
      );
    } else {
      mainArea = workspace(hidden: false);
    }

    final String activeSession =
        _shell.active ?? (_feed.feed?.sessions.isNotEmpty == true ? _feed.feed!.sessions.first.session : 'local');
    final SessionSummary? e = _feed.entry(activeSession);
    final String activePane = savedPanes[activeSession] ?? _shell.pane ?? e?.pane ?? '%1';
    final String agent = e == null ? 'claude' : splitAgent(e, activePane);
    final String account = e == null ? '' : splitAccount(e, activePane);

    // Both docks give way to the workspace: the Focus shelf leaves it at least
    // 480 px (and hides under 260 px of its own), the Extensions drawer leaves
    // it at least 240 px. The tree shape is the same with either dock open or
    // closed, so toggling them never remounts the terminal.
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints box) {
        final double focusW = box.maxWidth.isFinite
            ? math.min(_focusShelfWidth, box.maxWidth - 480)
            : _focusShelfWidth;
        final bool showFocus = _focusShelfOpen && !_isNewsOpen && focusW >= 260;
        final double extMax = box.maxHeight.isFinite
            ? math.max(0.0, math.min(math.max(180.0, box.maxHeight - 240), box.maxHeight - 6))
            : 560.0;
        final double extH = math.min(_extensionsShelfHeight, extMax);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Expanded(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Expanded(child: mainArea),
                  if (showFocus) ...<Widget>[
                    _AccessibleSplitter(
                      axis: Axis.horizontal,
                      label: 'Redimensionar repisa de foco',
                      thickness: 4,
                      onDelta: (double dx) {
                        setState(() {
                          _focusShelfWidth = (focusW - dx).clamp(300.0, 440.0);
                        });
                      },
                    ),
                    SizedBox(
                      width: focusW,
                      child: ListenableBuilder(
                        listenable: Listenable.merge(<Listenable>[_shell, _feed, panePicks]),
                        builder: (BuildContext context, Widget? _) => _buildFocusShelf(pal),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (_extensionsShelfOpen) ...<Widget>[
              // Bottom resizable Extensions Shelf drawer (min 180px, default 320px, 6px drag handle)
              _AccessibleSplitter(
                key: const ValueKey<String>('desktop-extensions-drag-handle'),
                axis: Axis.vertical,
                label: 'Redimensionar panel de extensiones',
                thickness: 6,
                background: pal.bar,
                borderTop: pal.line,
                gripColor: pal.line2,
                onDelta: (double dy) {
                  setState(() {
                    _extensionsShelfHeight =
                        (extH - dy).clamp(math.min(180.0, extMax), math.min(560.0, extMax));
                  });
                },
              ),
              SizedBox(
                height: extH,
                child: ExtensionsShelfDialog(
                  key: ValueKey<String>('docked-ext:$activeSession:$activePane'),
                  session: activeSession,
                  pane: activePane,
                  initialHarness: agent.isEmpty ? 'claude' : agent,
                  account: account,
                  docked: true,
                  onClose: () => setState(() => _extensionsShelfOpen = false),
                ),
              ),
            ],
          ],
        );
      },
    );
  }

  /// RIGHT docked Focus Shelf (`300–440px`, `border-left: 1px line`):
  /// other panes of the active session + tabs waiting for input.
  Widget _buildFocusShelf(DesktopPalette pal) {
    final String? session = _shell.active;
    final SessionSummary? cur = session == null ? null : _feed.entry(session);
    final List<PaneSummary> panes = cur?.paneList ?? const <PaneSummary>[];
    final List<SessionSummary> waiting = <SessionSummary>[
      for (final SessionSummary s in _feed.feed?.sessions ?? const <SessionSummary>[])
        if (s.state.waitsForHuman && s.session != session) s,
    ];
    final String? activePane = session == null ? null : (savedPanes[session] ?? _shell.pane ?? cur?.pane);

    return Material(
      key: const ValueKey<String>('desktop-focus-shelf'),
      color: pal.panel,
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(left: BorderSide(color: pal.line, width: pal.isContrast ? 1.5 : 1)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Container(
              constraints: BoxConstraints(minHeight: pal.isContrast ? 35.5 : 35),
              padding: const EdgeInsets.symmetric(horizontal: 12),
              decoration: BoxDecoration(
                color: pal.bar,
                border: Border(bottom: BorderSide(color: pal.line, width: pal.isContrast ? 1.5 : 1)),
              ),
              child: Row(
                children: <Widget>[
                  Semantics(
                    header: true,
                    child: Text(
                      'FOCO + REPISA',
                      style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, color: pal.dim),
                    ),
                  ),
                  const Spacer(),
                  IconButton(
                    tooltip: 'Cerrar repisa',
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
                    icon: Icon(Icons.close_rounded, size: 15, color: pal.dim),
                    onPressed: () => setState(() => _focusShelfOpen = false),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.all(10),
                children: <Widget>[
                  if (panes.isNotEmpty) ...<Widget>[
                    Semantics(
                      header: true,
                      child: Text(
                        'PANES EN ESTA SESIÓN',
                        style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, color: pal.faint),
                      ),
                    ),
                    const SizedBox(height: 6),
                    for (final PaneSummary p in panes)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: InkWell(
                          onTap: () {
                            if (session != null) _openSession(session, pane: p.pane);
                          },
                          borderRadius: BorderRadius.circular(8),
                          hoverColor: pal.text.withValues(alpha: 0.08),
                          focusColor: pal.brand.withValues(alpha: 0.18),
                          child: Ink(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                            decoration: BoxDecoration(
                              color: p.pane == activePane ? pal.brand.withValues(alpha: 0.14) : pal.panel2,
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(color: p.pane == activePane ? pal.brand : pal.line),
                            ),
                            child: Row(
                              children: <Widget>[
                                Expanded(
                                  child: Text(
                                    '${p.pane} · ${p.agent.isEmpty ? 'shell' : p.agent}${p.model.isNotEmpty ? ' · ${tabModelShort(p.model)}' : ''}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontFamily: Orbita.mono,
                                      fontSize: 11,
                                      color: p.pane == activePane ? pal.brand : pal.text,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    const SizedBox(height: 10),
                  ],
                  Semantics(
                    header: true,
                    child: Text(
                      'TE ESPERA (${waiting.length})',
                      style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, color: pal.brand),
                    ),
                  ),
                  const SizedBox(height: 6),
                  if (waiting.isEmpty)
                    Text(
                      'No hay otras sesiones esperando.',
                      style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.faint),
                    )
                  else
                    for (final SessionSummary w in waiting)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: InkWell(
                          onTap: () => _openSession(w.session, pane: w.pane),
                          borderRadius: BorderRadius.circular(8),
                          hoverColor: pal.text.withValues(alpha: 0.08),
                          focusColor: pal.brand.withValues(alpha: 0.22),
                          child: Ink(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                            decoration: BoxDecoration(
                              color: pal.brand.withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(color: pal.brand.withValues(alpha: 0.55)),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Text(
                                  w.label,
                                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, fontWeight: FontWeight.w700, color: pal.text),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  feedQuote(w).isNotEmpty ? feedQuote(w) : feedVerb(w),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, color: pal.dim),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  bool _isShowingAllPanes(String session) => _showAllPanesSessions.contains(session);

  void _toggleShowAllPanes(String session) {
    setState(() {
      if (!_showAllPanesSessions.remove(session)) {
        _showAllPanesSessions.add(session);
      }
    });
  }

  /// Zone B — Pane / Split Sub-Tabs (`.cv-tabs`, shown ONLY when `panes.length > 1`):
  /// Top-rounded `28px` tabs (`radius: 8,8,0,0`, active merges seamlessly into `panel`)
  /// with status dot + colored motor badge + pane title + `20×20` `×`, plus a pinned
  /// «Ver todos / Solo uno» toggle button that works identically in Markdown and Terminal.
  Widget _buildPaneSubTabs(
    DesktopPalette pal,
    String session,
    List<PaneSummary> panes,
    String? activePane, {
    required bool chat,
  }) {
    if (panes.length < 2) return const SizedBox.shrink();
    final bool showAll = _isShowingAllPanes(session);
    return Material(
      key: const ValueKey<String>('desktop-pane-subtabs'),
      color: pal.bar,
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: pal.line, width: pal.isContrast ? 1.5 : 1)),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 5, 10, 0),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: <Widget>[
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: <Widget>[
                      for (int i = 0; i < panes.length; i++) ...<Widget>[
                        if (i > 0) const SizedBox(width: 4),
                        Builder(builder: (BuildContext _) {
                          final PaneSummary p = panes[i];
                          final bool on = p.pane == activePane || (activePane == null && i == 0);
                          final Color dot = switch (p.state) {
                            SessionState.ask || SessionState.limit => pal.waiting,
                            SessionState.work => pal.brand,
                            SessionState.idle => pal.done,
                          };
                          final Color mc = motorColor(pal, p.agent);
                          final String eff = effectivePaneEffort(p.agent, p.model, p.effort);
                          final String agentDisplay = switch (p.agent) {
                            'claude' => 'Claude',
                            'codex' => 'Codex',
                            'agy' => 'Antigravity',
                            'grok' => 'Grok',
                            'opencode' => 'OpenCode',
                            'omp' => 'Oh My Pi',
                            'muse' => 'Muse',
                            _ => p.agent.isEmpty ? 'Terminal' : p.agent,
                          };
                          final String baseName = p.label.isNotEmpty ? p.label : '${i + 1} · $agentDisplay';
                          final String label =
                              '$baseName${p.accountLabel.isNotEmpty ? ' · ${p.accountLabel}' : ''}';
                          final PaneGuardInfo? paneGuard = PaneGuardInfo.resolve(
                            session: session,
                            pane: p.pane,
                            project: p.pane,
                            guardHealth: p.guardHealth,
                            alerts: _feed.feed?.contextAlerts ?? const <ContextLimitAlert>[],
                            warnings: _feed.feed?.contextWarnings ?? const <ContextLimitAlert>[],
                          );
                          final Color? guardTone = paneGuard == null
                              ? null
                              : ((paneGuard.urgent || paneGuard.sleepActive) ? pal.err : pal.waiting);
                          Future<void> showSubTabMenu(Offset globalPos) async {
                            final RenderBox? overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
                            final Size size = overlay?.size ?? const Size(1280, 800);
                            final String? picked = await showMenu<String>(
                              context: context,
                              color: pal.panel2,
                              position: RelativeRect.fromLTRB(
                                globalPos.dx,
                                globalPos.dy,
                                size.width - globalPos.dx,
                                size.height - globalPos.dy,
                              ),
                              items: <PopupMenuEntry<String>>[
                                PopupMenuItem<String>(
                                  value: 'rename',
                                  height: 34,
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: <Widget>[
                                      Icon(Icons.edit_outlined, size: 14, color: pal.dim),
                                      const SizedBox(width: 8),
                                      Text('Renombrar panel', style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, color: pal.text)),
                                    ],
                                  ),
                                ),
                              ],
                            );
                            if (!mounted || picked != 'rename') return;
                            unawaited(_renamePane(session, p.pane, currentLabel: p.label));
                          }
                          return Semantics(
                            button: true,
                            selected: on,
                            child: Tooltip(
                              message: '$label · doble clic o clic derecho para renombrar panel',
                              waitDuration: const Duration(milliseconds: 500),
                              child: GestureDetector(
                                behavior: HitTestBehavior.translucent,
                                onSecondaryTapDown: (TapDownDetails d) => unawaited(showSubTabMenu(d.globalPosition)),
                                child: InkWell(
                                  key: ValueKey<String>('desktop-subtab-${p.pane}'),
                                  onTap: () => _openSession(session, pane: p.pane),
                                  onDoubleTap: () => unawaited(_renamePane(session, p.pane, currentLabel: p.label)),
                              borderRadius: const BorderRadius.vertical(top: Radius.circular(8)),
                              hoverColor: pal.text.withValues(alpha: 0.08),
                              focusColor: pal.brand.withValues(alpha: 0.18),
                              child: Ink(
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                decoration: BoxDecoration(
                                  color: on
                                      ? Color.lerp(pal.panel, guardTone ?? pal.brand, pal.isLight ? 0.09 : 0.14)
                                      : (guardTone != null ? guardTone.withValues(alpha: 0.08) : Colors.transparent),
                                  borderRadius: const BorderRadius.vertical(top: Radius.circular(8)),
                                  border: on
                                      // One color on the three sides: a rounded border
                                      // with two visible colors asserts in debug and
                                      // paints square corners in release.
                                      ? Border(
                                          top: BorderSide(color: guardTone ?? pal.brand, width: 2.5),
                                          left: BorderSide(color: guardTone ?? pal.brand, width: 1.0),
                                          right: BorderSide(color: guardTone ?? pal.brand, width: 1.0),
                                        )
                                      : (guardTone != null
                                          ? Border(top: BorderSide(color: guardTone.withValues(alpha: 0.65)))
                                          : null),
                                ),
                                child: ConstrainedBox(
                                  constraints: const BoxConstraints(minHeight: 24, maxWidth: 340),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: <Widget>[
                                      Container(
                                        key: ValueKey<String>('desktop-subtab-index-${p.pane}'),
                                        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                        decoration: BoxDecoration(
                                          color: on ? pal.brand : pal.panel2,
                                          borderRadius: BorderRadius.circular(4),
                                          border: Border.all(color: on ? pal.brand : pal.line2),
                                        ),
                                        child: Text(
                                          '${i + 1}',
                                          style: TextStyle(
                                            fontFamily: Orbita.mono,
                                            fontSize: 10,
                                            height: 1.05,
                                            fontWeight: FontWeight.w800,
                                            color: on ? pal.onBrand : pal.faint,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Container(width: 6.5, height: 6.5, decoration: BoxDecoration(color: dot, shape: BoxShape.circle)),
                                      const SizedBox(width: 5),
                                      if (p.agent.isNotEmpty) ...<Widget>[
                                        MotorIconBadge(agent: p.agent, size: 18, iconSize: 12),
                                        const SizedBox(width: 6),
                                      ],
                                      Flexible(
                                        child: Text(
                                          label,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontFamily: Orbita.sans,
                                            fontSize: 12,
                                            fontWeight: on ? FontWeight.w700 : FontWeight.w500,
                                            color: on ? pal.text : pal.dim,
                                          ),
                                        ),
                                      ),
                                      if (eff.isNotEmpty) ...<Widget>[
                                        const SizedBox(width: 5),
                                        Container(
                                          key: ValueKey<String>('desktop-subtab-effort-${p.pane}'),
                                          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                                          decoration: BoxDecoration(
                                            color: mc.withValues(alpha: pal.isLight ? 0.12 : 0.16),
                                            borderRadius: BorderRadius.circular(4),
                                            border: Border.all(color: mc.withValues(alpha: 0.45)),
                                          ),
                                          child: Text(
                                            eff,
                                            maxLines: 1,
                                            style: TextStyle(
                                              fontFamily: Orbita.mono,
                                              fontSize: 9,
                                              fontWeight: FontWeight.w700,
                                              color: motorInk(pal, mc),
                                              height: 1.05,
                                            ),
                                          ),
                                        ),
                                      ],
                                      if (paneGuard != null && guardTone != null) ...<Widget>[
                                        const SizedBox(width: 6),
                                        Container(
                                          key: ValueKey<String>('desktop-subtab-guard-${p.pane}'),
                                          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                          decoration: BoxDecoration(
                                            color: guardTone.withValues(alpha: 0.16),
                                            borderRadius: BorderRadius.circular(999),
                                            border: Border.all(color: guardTone.withValues(alpha: 0.55)),
                                          ),
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: <Widget>[
                                              Icon(Icons.shield_outlined, size: 10, color: guardTone),
                                              const SizedBox(width: 4),
                                              Text(
                                                paneGuard.sleepActive ? 'sleep' : '${paneGuard.tokens ~/ 1000}k',
                                                style: TextStyle(
                                                  fontFamily: Orbita.mono,
                                                  fontSize: 10,
                                                  fontWeight: FontWeight.w700,
                                                  color: guardTone,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ],
                                      const SizedBox(width: 6),
                                      // Off while this pane has a handoff or exit running;
                                      // it listens to its own pane, the shell does not.
                                      SplitCloseKey(
                                        session: session,
                                        pane: p.pane,
                                        color: on ? pal.dim : pal.faint,
                                        onClose: () => unawaited(_closeSplitPane(session, p.pane)),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            ),
                            ),
                          );
                        }),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Tooltip(
                  message: showAll
                      ? 'Volver a vista enfocada (1 panel a la vez)'
                      : 'Ver los ${panes.length} paneles al mismo tiempo (${chat ? 'Markdown' : 'Terminal'})',
                  child: Semantics(
                    button: true,
                    toggled: showAll,
                    label: showAll ? 'Mostrar solo el panel activo' : 'Ver todos los paneles al mismo tiempo',
                    child: Material(
                      color: showAll ? pal.brand.withValues(alpha: pal.isLight ? 0.16 : 0.22) : pal.panel2,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(7),
                        side: BorderSide(color: showAll ? pal.brand : pal.line2),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        key: const ValueKey<String>('desktop-panes-all-toggle'),
                        onTap: () => _toggleShowAllPanes(session),
                        hoverColor: pal.text.withValues(alpha: 0.08),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Icon(
                                showAll ? Icons.crop_square_rounded : Icons.view_column_rounded,
                                size: 13,
                                color: showAll ? pal.brand : pal.dim,
                              ),
                              const SizedBox(width: 5),
                              Text(
                                showAll ? 'Solo uno' : 'Ver todos (${panes.length})',
                                style: TextStyle(
                                  fontFamily: Orbita.mono,
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w700,
                                  color: showAll ? pal.text : pal.dim,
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
            ],
          ),
        ),
      ),
    );
  }


  Widget _buildWorkspace(DesktopPalette pal) {
    final String? session = _shell.active;
    if (session == null || session.isEmpty) {
      _live.clear();
      _surfaceCache.clear();
      return _buildNoSession(pal);
    }
    final String activeId = LiveSurfaces.idOf(session, chat: _shell.chatMode);
    // Gone sessions are only told apart once the feed has answered.
    _live.touch(
      activeId,
      exists: _feed.loadedOnce ? (String s) => _feed.entry(s) != null || _tabs.find(s) != null : null,
    ).forEach(_surfaceCache.remove);
    _surfaceCache[activeId] = _buildSurface(pal, session, chat: _shell.chatMode);
    // Children in a fixed order (by id), so a switch only flips which one is
    // offstage; nothing is moved or rebuilt.
    final List<String> ids = _live.ids.toList()..sort();
    return Stack(
      fit: StackFit.expand,
      children: <Widget>[
        for (final String id in ids)
          _LiveSurface(
            key: ValueKey<String>('desktop-live:$id'),
            active: id == activeId,
            child: _surfaceCache[id]!,
          ),
      ],
    );
  }

  /// Nothing is open. Before the first feed answer this says so instead of
  /// inviting to pick a session from a list that has not arrived.
  Widget _buildNoSession(DesktopPalette pal) {
    final bool loading = !_feed.loadedOnce && _feed.error == null;
    final bool failed = !_feed.loadedOnce && _feed.error != null;
    final String note = loading
        ? 'Cargando tus sesiones…'
        : failed
            ? 'No se pudo cargar la lista de sesiones. ${_feed.error!.userMessage}'
            : 'Selecciona una sesión en la barra lateral o crea una nueva.';
    return Center(
      key: ValueKey<String>(loading ? 'desktop-workspace-loading' : failed ? 'desktop-workspace-error' : 'desktop-workspace-empty'),
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              failed ? Icons.cloud_off_rounded : Icons.terminal_rounded,
              size: 42,
              color: failed ? pal.err : pal.faint,
            ),
            const SizedBox(height: 12),
            Text(
              note,
              textAlign: TextAlign.center,
              style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, color: pal.dim),
            ),
            const SizedBox(height: 16),
            // Same height in the three states, so the text never jumps.
            SizedBox(
              height: 36,
              child: loading
                  ? null
                  : OutlinedButton.icon(
                      onPressed: failed ? _feed.poke : _newSession,
                      icon: Icon(failed ? Icons.refresh_rounded : Icons.add_rounded, size: 16, color: pal.brand),
                      label: Text(failed ? 'Reintentar' : 'Nueva sesión', style: TextStyle(color: pal.text)),
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildRemoteTerminalNotice(DesktopPalette pal, String title) {
    final String host = sl.maybe<Connection>()?.server?.displayHost ?? 'servidor remoto';
    return Center(
      key: const ValueKey<String>('desktop-remote-terminal-notice'),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              color: pal.panel,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: pal.line2),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Icon(Icons.lan_outlined, size: 20, color: pal.brand),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Sesión remota · $title',
                        style: TextStyle(
                          fontFamily: Orbita.sans,
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: pal.text,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Text(
                  'Esta ventana está conectada a ComandOS en $host. '
                  'El modo Chat funciona al 100% en vivo, pero la terminal embebida '
                  'solo engancha sesiones tmux locales de este equipo.',
                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, height: 1.45, color: pal.dim),
                ),
                const SizedBox(height: 16),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: <Widget>[
                    FilledButton.icon(
                      key: const ValueKey<String>('desktop-remote-back-to-chat'),
                      onPressed: () => _setMode(chat: true),
                      icon: const Icon(Icons.chat_bubble_outline_rounded, size: 16),
                      label: const Text('Volver a Chat'),
                    ),
                    OutlinedButton.icon(
                      key: const ValueKey<String>('desktop-remote-open-webterm'),
                      onPressed: () => unawaited(_openRemoteWebterm()),
                      icon: Icon(Icons.open_in_new_rounded, size: 16, color: pal.brand),
                      label: Text('Abrir terminal web', style: TextStyle(color: pal.text)),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _openRemoteWebterm() async {
    final DesktopApi? api = _api;
    if (api == null) return;
    try {
      final Map<String, Object?> st = await api.getRemoteState();
      final Object? urls = st['urls'];
      final String termUrl = urls is Map && urls['terminal'] is String ? (urls['terminal']! as String).trim() : '';
      if (termUrl.isNotEmpty) {
        await DesktopAudio.openExternal(termUrl);
        return;
      }
    } catch (_) {
      // Fall through to toast.
    }
    _toast('Activa «Terminal web» en Remoto para abrir la terminal desde el navegador.');
  }

  Widget _buildSurface(DesktopPalette pal, String session, {required bool chat}) {
    final SessionSummary? e = _feed.entry(session);
    final String title = _tabs.find(session)?.label ?? e?.label ?? session;
    final List<PaneSummary> panes = e?.paneList ?? const <PaneSummary>[];
    final String? rawPane = savedPanes[session] ?? _shell.pane ?? e?.pane;
    final String? activePane = panes.isEmpty || (rawPane != null && panes.any((PaneSummary p) => p.pane == rawPane))
        ? rawPane
        : panes.first.pane;
    final int effectivePaneCount = panes.length > (e?.panes ?? 1) ? panes.length : (e?.panes ?? 1);
    final List<ContextLimitAlert> feedAlerts = _feed.feed?.contextAlerts ?? const <ContextLimitAlert>[];
    final List<ContextLimitAlert> feedWarnings = _feed.feed?.contextWarnings ?? const <ContextLimitAlert>[];
    final GuardHealth activeGuard = e == null ? const GuardHealth() : splitGuardHealth(e, activePane);
    final PaneGuardInfo? guardInfo = PaneGuardInfo.resolve(
      session: session,
      pane: activePane,
      project: title,
      guardHealth: activeGuard,
      alerts: feedAlerts,
      warnings: feedWarnings,
    );
    final Map<String, PaneGuardInfo> splitGuards = <String, PaneGuardInfo>{};
    for (final PaneSummary p in panes) {
      final PaneGuardInfo? pg = PaneGuardInfo.resolve(
        session: session,
        pane: p.pane,
        project: title,
        guardHealth: p.guardHealth,
        alerts: feedAlerts,
        warnings: feedWarnings,
      );
      if (pg != null) splitGuards[p.pane] = pg;
    }
    for (final ContextLimitAlert a in <ContextLimitAlert>[...feedAlerts, ...feedWarnings]) {
      if (a.session == session && a.pane.isNotEmpty && !splitGuards.containsKey(a.pane)) {
        final PaneGuardInfo? pg = PaneGuardInfo.resolve(
          session: session,
          pane: a.pane,
          project: title,
          guardHealth: const GuardHealth(),
          alerts: feedAlerts,
          warnings: feedWarnings,
        );
        if (pg != null) splitGuards[a.pane] = pg;
      }
    }

    final PaneSummary? activePaneSummary = panes.where((PaneSummary p) => p.pane == activePane).firstOrNull;
    final PaneRow activePaneRow = PaneRow(
      pane: activePane ?? '%1',
      agent: activePaneSummary != null ? activePaneSummary.agent : (e == null ? '' : splitAgent(e, activePane)),
      model: activePaneSummary != null
          ? (activePaneSummary.agent.isEmpty ? '' : activePaneSummary.model)
          : (e?.model ?? ''),
      effort: activePaneSummary != null
          ? (activePaneSummary.agent.isEmpty ? '' : activePaneSummary.effort)
          : (e?.effort ?? ''),
      account: activePaneSummary != null
          ? (activePaneSummary.account.isNotEmpty ? activePaneSummary.account : activePaneSummary.accountLabel)
          : (e == null ? '' : splitAccountRaw(e, activePane)),
      guardHealth: activeGuard,
    );

    final bool showAllPanes = _isShowingAllPanes(session);

    if (!chat) {
      if (widget.ptyStarter == null && isRemoteDesktopServer(sl.maybe<Connection>()?.server)) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _buildPaneSubTabs(pal, session, panes, activePane, chat: false),
            Expanded(child: _buildRemoteTerminalNotice(pal, title)),
          ],
        );
      }
      // Focus mode (`!showAllPanes`): tmux zooms to ONLY the selected sub-tab pane.
      // «Ver todos» (`showAllPanes`): tmux unzooms so all native splits appear at once.
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _buildPaneSubTabs(pal, session, panes, activePane, chat: false),
          Expanded(
            child: NativeTerminalPane(
              key: ValueKey<String>('desktop-term:$session'),
              session: session,
              pane: activePane,
              label: title,
              ptyStarter: widget.ptyStarter,
              paneRow: activePaneRow,
              guardHealth: activeGuard,
              guardInfo: guardInfo,
              splitPaneCount: effectivePaneCount,
              showAllPanes: showAllPanes,
              splitGuards: splitGuards,
              canCloseSplit: effectivePaneCount > 1,
              onSplitHorizontal: () => unawaited(_splitActivePane(horizontal: true)),
              onSplitVertical: () => unawaited(_splitActivePane(horizontal: false)),
              onCloseSplit: activePane != null && panes.length > 1
                  ? () => unawaited(_closeSplitPane(session, activePane))
                  : null,
              onRenameTab: () => unawaited(_renameActiveTab()),
              onStartAiHere: _startAiHere,
              onOpenExtensions: _openExtensions,
              onActionDone: () {
                _feed.poke();
                _tabs.poke();
              },
              onTmuxActivePaneChanged: (String tmuxPane) {
                if (!mounted || !tmuxPane.startsWith('%') || savedPanes[session] == tmuxPane) return;
                savePane(session, tmuxPane);
              },
              onPtyExit: () {
                if (!mounted) return;
                if (_graceSession == session) {
                  _graceSession = null;
                  _graceUntil = null;
                }
                _tabs.poke();
                _feed.poke();
              },
            ),
          ),
        ],
      );
    }

    if (showAllPanes && panes.length > 1) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _buildPaneSubTabs(pal, session, panes, activePane, chat: true),
          Expanded(
            child: _buildMultiPaneMarkdown(
              pal,
              session: session,
              title: title,
              entry: e,
              panes: panes,
              activePane: activePane,
            ),
          ),
        ],
      );
    }

    // Chat Mode: Zone B (Pane Sub-Tabs) -> Zone C (Workspace Context Header) ->
    // Zone D (Context Guard 3E, warn/danger only) -> Chat Surface (`#stylebar`, centered feed & `#box`).
    final String model = modelLine(e);
    final QueueBar? catchUpBar = _catchUp.on ? _catchUp.bar(title, e == null ? null : splitLabel(e, activePane)) : null;

    final Widget chatView = SessionView(
      key: ValueKey<String>('desktop-sv:$session'),
      session: session,
      initialPane: activePane,
      title: title,
      agent: activePaneRow.agent,
      account: activePaneRow.account,
      guardHealth: activeGuard,
      contextAlerts: _feed.feed?.contextAlerts ?? const <ContextLimitAlert>[],
      contextWarnings: _feed.feed?.contextWarnings ?? const <ContextLimitAlert>[],
      onGuardActionDone: () {
        _feed.poke();
        _tabs.poke();
      },
      subtitle: model.isEmpty ? null : model,
      terminal: false,
      desktopPalette: pal,
      queue: catchUpBar,
      terminalBuilder: (BuildContext _, String s, String? p, String t) => NativeTerminalPane(
        session: s,
        pane: p,
        label: t,
        ptyStarter: widget.ptyStarter,
      ),
      onPrev: _catchUp.on ? () => _stepCatchUp(-1) : () => _stepTab(-1),
      onNext: _catchUp.on ? () => _stepCatchUp(1) : () => _stepTab(1),
      onDone: _catchUp.on ? () => _stepCatchUp(1) : null,
      onOpenTerminal: () => _setMode(chat: false),
      // A question read from the transcript or the raw screen, or a pending
      // approval, does not put the pane in the «ask» state: the chat says so.
      onAsking: (bool asking) {
        if (!mounted) return;
        if (asking ? _chatAsking.add(session) : _chatAsking.remove(session)) _chatAskingRev.value++;
      },
    );

    // Always wrapped and keyed by session only: an alert coming, folding or
    // going away must not remount the chat (reload, lost scroll and focus).
    final bool paneAsks = activePaneSummary?.state == SessionState.ask;
    // Its own listener: the chat reporting a question folds the veil without
    // rebuilding the shell (nor the chat, which is the builder's child).
    final Widget guardedChat = ValueListenableBuilder<int>(
      valueListenable: _chatAskingRev,
      child: chatView,
      builder: (BuildContext _, int _, Widget? chat) => ContextGuardBanner(
        // Keyed by session only: this banner is an ancestor of the chat, and
        // a key that changed with the pane would remount the chat on every
        // split switch. What belongs to one pane (job, «Forzar», progress
        // strip) is keyed `session|pane` in the handoff controller and in the
        // strip itself; the banner only listens to the pane it is given.
        key: ValueKey<String>('desktop-guard:$session'),
        info: guardInfo,
        session: session,
        pane: activePane,
        // The person is being asked something (the pane's state says so, or
        // the chat shows a question or an approval): the question is over the
        // composer, and an urgent veil must not open over it by itself.
        holdFolded: paneAsks || _chatAsking.contains(session),
        onActionDone: () {
          _feed.poke();
          _tabs.poke();
        },
        child: chat!,
      ),
    );

    final int activeSplitIdx = panes.indexWhere((PaneSummary p) => p.pane == activePane);
    final int resolvedSplitIdx = activeSplitIdx >= 0 ? activeSplitIdx : 0;
    final String activeAgentDisplay = switch (activePaneRow.agent) {
      'claude' => 'Claude',
      'codex' => 'Codex',
      'agy' => 'Antigravity',
      'grok' => 'Grok',
      'opencode' => 'OpenCode',
      'omp' => 'Oh My Pi',
      'muse' => 'Muse',
      _ => activePaneRow.agent.isEmpty ? 'Terminal' : activePaneRow.agent,
    };
    final String headerTitle = panes.length > 1
        ? ((activePaneSummary != null && activePaneSummary.label.isNotEmpty)
            ? activePaneSummary.label
            : '$title · $activeAgentDisplay')
        : title;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _buildPaneSubTabs(pal, session, panes, activePane, chat: true),
        PaneHeaderBar(
          session: session,
          sessionTitle: headerTitle,
          row: activePaneRow,
          guardHealth: activeGuard,
          // The reading style is picked here; it had a 31 px bar over the feed.
          showChatStyle: true,
          splitIndex: panes.length > 1 ? resolvedSplitIdx + 1 : null,
          splitTotal: panes.length,
          splitFocused: panes.length > 1,
          // No × here: in chat the pane is closed from its sub-tab, the one
          // control for it (the header and the pane chips repeated it).
          onSplitHorizontal: () => unawaited(_splitActivePane(horizontal: true)),
          onSplitVertical: () => unawaited(_splitActivePane(horizontal: false)),
          onStartAiHere: _startAiHere,
          onOpenExtensions: _openExtensions,
          onRenameTab: panes.length > 1
              ? () => unawaited(_renamePane(
                    session,
                    activePaneRow.pane,
                    currentLabel: activePaneSummary?.label ?? '',
                  ))
              : () => unawaited(_renameTab(session)),
          onActionDone: () {
            _feed.poke();
            _tabs.poke();
          },
        ),
        Expanded(child: guardedChat),
      ],
    );
  }

  /// Renders ALL panes of [session] simultaneously in Markdown mode when the
  /// user explicitly enables «Ver todos». Each split stays locked to its own
  /// pane (`lockToInitialPane: true`) and supports per-pane style overrides.
  Widget _buildMultiPaneMarkdown(
    DesktopPalette pal, {
    required String session,
    required String title,
    required SessionSummary? entry,
    required List<PaneSummary> panes,
    required String? activePane,
  }) {
    final List<PaneSummary> shown = panes.take(4).toList();
    if (panes.length > 4 && activePane != null && !shown.any((PaneSummary p) => p.pane == activePane)) {
      final PaneSummary? activeSummary = panes.where((PaneSummary p) => p.pane == activePane).firstOrNull;
      if (activeSummary != null) {
        shown[shown.length - 1] = activeSummary;
      }
    }
    Widget buildCell(PaneSummary p) {
      final bool focused = p.pane == activePane;
      final int paneIdx = panes.indexWhere((PaneSummary x) => x.pane == p.pane);
      final String cellAgent = switch (p.agent) {
        'claude' => 'Claude',
        'codex' => 'Codex',
        'agy' => 'Antigravity',
        'grok' => 'Grok',
        'opencode' => 'OpenCode',
        'omp' => 'Oh My Pi',
        'muse' => 'Muse',
        _ => p.agent.isEmpty ? 'Terminal' : p.agent,
      };
      final PaneRow row = PaneRow(
        pane: p.pane,
        agent: p.agent,
        model: p.agent.isEmpty ? '' : p.model,
        effort: p.effort,
        account: p.account.isNotEmpty ? p.account : p.accountLabel,
        title: title,
        status: p.state.name,
        active: focused,
        guardHealth: p.guardHealth,
      );
      return Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (_) {
          if (!focused) _openSession(session, pane: p.pane);
        },
        child: Container(
          key: ValueKey<String>('desktop-md-multi-cell-${p.pane}'),
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(
                color: focused ? pal.brand : Colors.transparent,
                width: focused ? 3 : 2,
              ),
              left: focused ? BorderSide(color: pal.brand.withValues(alpha: 0.42)) : BorderSide.none,
              right: focused ? BorderSide(color: pal.brand.withValues(alpha: 0.42)) : BorderSide.none,
              bottom: focused ? BorderSide(color: pal.brand.withValues(alpha: 0.42)) : BorderSide.none,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              PaneHeaderBar(
                session: session,
                sessionTitle: p.label.isNotEmpty ? p.label : '$title · $cellAgent',
                row: row,
                guardHealth: p.guardHealth,
                showChatStyle: true,
                splitIndex: paneIdx >= 0 ? paneIdx + 1 : null,
                splitTotal: panes.length,
                splitFocused: focused,
                onSplitHorizontal: () => unawaited(_splitActivePane(horizontal: true, paneOverride: p.pane)),
                onSplitVertical: () => unawaited(_splitActivePane(horizontal: false, paneOverride: p.pane)),
                onStartAiHere: () => _startAiHere(paneOverride: p.pane),
                onOpenExtensions: _openExtensions,
                onRenameTab: () => unawaited(_renamePane(session, p.pane, currentLabel: p.label)),
                onActionDone: () {
                  _feed.poke();
                  _tabs.poke();
                },
              ),
              Expanded(
                child: SessionView(
                  key: ValueKey<String>('desktop-sv-multi:$session:${p.pane}'),
                  session: session,
                  initialPane: p.pane,
                  lockToInitialPane: true,
                  title: title,
                  agent: p.agent,
                  account: p.accountLabel,
                  guardHealth: p.guardHealth,
                  contextAlerts: _feed.feed?.contextAlerts ?? const <ContextLimitAlert>[],
                  contextWarnings: _feed.feed?.contextWarnings ?? const <ContextLimitAlert>[],
                  onGuardActionDone: () {
                    _feed.poke();
                    _tabs.poke();
                  },
                  subtitle: p.model.isEmpty ? null : p.model,
                  terminal: false,
                  desktopPalette: pal,
                  terminalBuilder: (BuildContext _, String s, String? paneId, String t) => NativeTerminalPane(
                    session: s,
                    pane: paneId,
                    label: t,
                    ptyStarter: widget.ptyStarter,
                  ),
                  onOpenTerminal: () => _setMode(chat: false),
                ),
              ),
            ],
          ),
        ),
      );
    }

    return LayoutBuilder(
      key: const ValueKey<String>('desktop-md-multi-grid'),
      builder: (BuildContext _, BoxConstraints box) {
        final double w = box.maxWidth.isFinite ? box.maxWidth : 1200;
        final Widget vDiv = Container(width: 1, color: pal.line2);
        final Widget hDiv = Container(height: 1, color: pal.line2);

        if (w < 680) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              for (int i = 0; i < shown.length; i++) ...<Widget>[
                if (i > 0) hDiv,
                Expanded(child: buildCell(shown[i])),
              ],
            ],
          );
        }

        if (shown.length <= 3) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              for (int i = 0; i < shown.length; i++) ...<Widget>[
                if (i > 0) vDiv,
                Expanded(child: buildCell(shown[i])),
              ],
            ],
          );
        }

        // 4 panes -> balanced 2x2 grid
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Expanded(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Expanded(child: buildCell(shown[0])),
                  vDiv,
                  Expanded(child: buildCell(shown[1])),
                ],
              ),
            ),
            hDiv,
            Expanded(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Expanded(child: buildCell(shown[2])),
                  vDiv,
                  Expanded(child: buildCell(shown[3])),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

/// One kept-alive surface of the workspace. Hidden, it is laid out at the same
/// size (tmux sees no resize) but not painted nor hit-tested, takes no focus,
/// and its subtree reads `TickerMode` off: terminals and chats pause their
/// blink, tickers and polling on that signal.
class _LiveSurface extends StatelessWidget {
  const _LiveSurface({super.key, required this.active, required this.child});

  final bool active;
  final Widget child;

  @override
  Widget build(BuildContext context) => Offstage(
        offstage: !active,
        child: TickerMode(
          enabled: active,
          child: ExcludeFocus(excluding: !active, child: child),
        ),
      );
}

// ============================================================================
// PALETTE BACKGROUND TREATMENT (Solid / Superglass Aurora / Neon Grid / Contraste)
// ============================================================================

class _PaletteCanvas extends StatelessWidget {
  const _PaletteCanvas({required this.palette, required this.child});

  final DesktopPalette palette;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (palette.isGlass) {
      return Stack(
        fit: StackFit.expand,
        children: <Widget>[
          RepaintBoundary(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: palette.bg,
                gradient: RadialGradient(
                  center: const Alignment(-0.7, -1.0),
                  radius: 1.35,
                  colors: <Color>[
                    palette.brand.withValues(alpha: 0.16),
                    palette.glow.withValues(alpha: 0.22),
                    palette.bg,
                  ],
                  stops: const <double>[0.0, 0.35, 0.85],
                ),
              ),
            ),
          ),
          child,
        ],
      );
    }
    if (palette.isNeon) {
      return Stack(
        fit: StackFit.expand,
        children: <Widget>[
          RepaintBoundary(
            child: Stack(
              fit: StackFit.expand,
              children: <Widget>[
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: palette.bg,
                    gradient: RadialGradient(
                      center: const Alignment(0.6, -1.0),
                      radius: 1.2,
                      colors: <Color>[palette.glow.withValues(alpha: 0.5), palette.bg],
                    ),
                  ),
                ),
                IgnorePointer(
                  child: CustomPaint(painter: _NeonGridPainter(palette.brand.withValues(alpha: 0.045))),
                ),
              ],
            ),
          ),
          child,
        ],
      );
    }
    return ColoredBox(color: palette.bg, child: child);
  }
}

class _NeonGridPainter extends CustomPainter {
  _NeonGridPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final Paint p = Paint()
      ..color = color
      ..strokeWidth = 1;
    const double step = 28;
    for (double x = 0; x < size.width; x += step) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), p);
    }
    for (double y = 0; y < size.height; y += step) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), p);
    }
  }

  @override
  bool shouldRepaint(_NeonGridPainter old) => old.color != color;
}

// ============================================================================
// ZONE A — WORKSPACE TAB STRIP (one compact row above the workspace)
// ============================================================================

/// Height of the strip's row; its bottom border adds one more pixel.
const double _kStripHeight = 36;

/// Width of the gradient over each end of the tab row while tabs hide there.
/// A tab brought into view stops this far from the edge, clear of it.
const double _kStripFade = 20;

class _WorkspaceTabStrip extends StatelessWidget {
  const _WorkspaceTabStrip({
    required this.sidebarOpen,
    required this.onToggleSidebar,
    required this.tabs,
    required this.feed,
    required this.activeSession,
    required this.rowsMode,
    required this.chatMode,
    required this.catchUpOn,
    required this.focusShelfOpen,
    required this.onSelectTab,
    required this.onCloseTab,
    this.onRenameTab,
    required this.onStepTab,
    required this.onOpenSwitcher,
    required this.onToggleCatchUp,
    required this.onToggleMode,
    required this.onNewSession,
    required this.onToggleRowsMode,
    required this.onCloseEmptyShells,
    required this.onToggleFocusShelf,
  });

  final bool sidebarOpen;
  final VoidCallback onToggleSidebar;
  final List<TabEntry> tabs;
  final SessionFeed? feed;
  final String? activeSession;
  final bool rowsMode;
  final bool chatMode;
  final bool catchUpOn;
  final bool focusShelfOpen;
  final ValueChanged<String> onSelectTab;
  final ValueChanged<TabEntry> onCloseTab;
  final ValueChanged<TabEntry>? onRenameTab;
  final ValueChanged<int> onStepTab;
  final VoidCallback onOpenSwitcher;
  final VoidCallback onToggleCatchUp;
  final VoidCallback onToggleMode;
  final VoidCallback onNewSession;
  final VoidCallback onToggleRowsMode;
  final VoidCallback onCloseEmptyShells;
  final VoidCallback onToggleFocusShelf;

  /// What the chip no longer has room for: `nombre · agente · modelo · cuenta · estado`.
  static String _tooltipOf(
    TabEntry tab,
    FeedMark mark, {
    required String agent,
    required String model,
    required String account,
    required String? workFor,
  }) {
    final String state = switch (mark) {
      FeedMark.waiting => 'espera tu respuesta',
      FeedMark.working => workFor == null ? 'trabajando' : 'trabajando · $workFor',
      FeedMark.unread => 'sin leer',
      _ => '',
    };
    return <String>[
      tab.label,
      if (tab.launchedByAi) tab.aiOriginTooltip,
      if (agent.isNotEmpty && !model.toLowerCase().contains(agent.toLowerCase())) agent,
      if (model.isNotEmpty) model,
      if (account.isNotEmpty) account,
      if (state.isNotEmpty) state,
    ].join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final double now = feed?.now ?? (DateTime.now().millisecondsSinceEpoch / 1000);
    final Map<String, SessionSummary> bySession = <String, SessionSummary>{
      for (final SessionSummary s in feed?.sessions ?? const <SessionSummary>[]) s.session: s,
    };

    // Each tab's mark, read once: its chip shows it and «▾ N» counts them, so
    // a tab that waits out of view is still announced.
    int waiting = 0;
    int unread = 0;
    final List<FeedMark> marks = <FeedMark>[
      for (final TabEntry tab in tabs)
        switch (bySession[tab.session]) {
          null => FeedMark.none,
          final SessionSummary sum => feedMark(sum),
        },
    ];
    for (final FeedMark mark in marks) {
      if (mark == FeedMark.waiting) waiting++;
      if (mark == FeedMark.unread) unread++;
    }

    Widget buildTabChip(TabEntry tab, FeedMark mark) {
      final SessionSummary? sum = bySession[tab.session];
      final String? activePane = sum == null ? null : (savedPanes[tab.session] ?? sum.pane);
      final String? workFor =
          sum != null && mark == FeedMark.working ? splitWorkFor(sum, activePane, now) : null;
      final String tabAccount = sum == null ? '' : splitAccount(sum, activePane);
      return _SessionTabChip(
        // The chip's state (hover) follows its session when tabs reorder.
        key: ValueKey<String>('desktop-tabchip-${tab.session}'),
        tab: tab,
        mark: mark,
        active: tab.session == activeSession,
        accountLabel: tabAccount,
        tooltip: _tooltipOf(
          tab,
          mark,
          agent: sum == null ? '' : splitAgent(sum, activePane),
          model: modelLine(sum),
          account: tabAccount,
          workFor: workFor,
        ),
        aiControl: sum?.aiControl,
        onTap: () => onSelectTab(tab.session),
        onRename: onRenameTab == null ? null : () => onRenameTab!(tab),
        onClose: tab.closable ? () => onCloseTab(tab) : null,
      );
    }

    // One hairline between the groups: tabs · session · window.
    Widget rule() => Container(
          width: pal.isContrast ? 1.5 : 1,
          height: 20,
          margin: const EdgeInsets.symmetric(horizontal: 3),
          color: pal.line,
        );

    final List<Widget> tabChips = <Widget>[
      for (int i = 0; i < tabs.length; i++) buildTabChip(tabs[i], marks[i]),
    ];

    final Widget sidebarBtn = Padding(
      padding: const EdgeInsets.only(left: 4, right: 2, top: 4, bottom: 4),
      child: Tooltip(
        message: sidebarOpen
            ? 'Ocultar barra lateral (${desktopShortcut('B', shift: true)})'
            : 'Mostrar barra lateral (${desktopShortcut('B', shift: true)})',
        child: InkWell(
          key: const ValueKey<String>('desktop-toggle-sidebar'),
          onTap: onToggleSidebar,
          borderRadius: BorderRadius.circular(7),
          hoverColor: pal.text.withValues(alpha: 0.10),
          focusColor: pal.text.withValues(alpha: 0.16),
          child: SizedBox(
            width: 32,
            height: 28,
            child: Icon(
              Icons.view_sidebar_outlined,
              size: 17,
              color: sidebarOpen ? pal.dim : pal.brand,
            ),
          ),
        ),
      ),
    );

    final Widget rightControls = Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          rule(),
          // Tabs: step through them, or see them all.
          _StripArrowBtn(
            key: const ValueKey<String>('desktop-tab-prev'),
            icon: Icons.chevron_left_rounded,
            tooltip: 'Pestaña anterior (Ctrl+Shift+Tab)',
            onTap: () => onStepTab(-1),
          ),
          _StripArrowBtn(
            key: const ValueKey<String>('desktop-tab-next'),
            icon: Icons.chevron_right_rounded,
            tooltip: 'Pestaña siguiente (Ctrl+Tab)',
            onTap: () => onStepTab(1),
          ),
          const SizedBox(width: 2),
          _TabSwitcherBtn(
            key: const ValueKey<String>('desktop-tab-switcher'),
            count: tabs.length,
            waiting: waiting,
            unread: unread,
            onTap: onOpenSwitcher,
          ),
          rule(),
          // Session: catch up, terminal/chat, new, multi-row grid toggle.
          _StripIconBtn(
            key: const ValueKey<String>('desktop-top-catchup'),
            icon: Icons.layers_outlined,
            tooltip: 'Ponerse al día',
            active: catchUpOn,
            onTap: onToggleCatchUp,
          ),
          _StripIconBtn(
            key: const ValueKey<String>('desktop-mode-toggle'),
            icon: chatMode ? Icons.terminal_rounded : Icons.chat_bubble_outline_rounded,
            tooltip: chatMode
                ? 'Cambiar a Terminal (${desktopShortcut('T', shift: true)})'
                : 'Cambiar a Chat (${desktopShortcut('T', shift: true)})',
            active: !chatMode,
            onTap: onToggleMode,
          ),
          _StripIconBtn(
            key: const ValueKey<String>('desktop-top-new-tab'),
            icon: Icons.add_rounded,
            tooltip: 'Nueva sesión (${desktopShortcut('N', shift: true)})',
            onTap: onNewSession,
          ),
          _StripIconBtn(
            key: const ValueKey<String>('desktop-tabs-layout-toggle'),
            icon: rowsMode ? Icons.view_agenda_outlined : Icons.grid_view_outlined,
            tooltip: rowsMode ? 'Una sola fila' : 'Varias filas',
            active: rowsMode,
            onTap: onToggleRowsMode,
            last: true,
          ),
          rule(),
          // Window: tidy empty shells, focus + shelf.
          _StripIconBtn(
            key: const ValueKey<String>('desktop-close-empty-shells'),
            icon: Icons.cancel_presentation_outlined,
            tooltip: 'Cerrar terminales sin IA',
            onTap: onCloseEmptyShells,
          ),
          _StripIconBtn(
            key: const ValueKey<String>('desktop-top-focus'),
            icon: Icons.view_column_outlined,
            tooltip: 'Foco + Repisa (${desktopShortcut('M', shift: true)})',
            active: focusShelfOpen,
            onTap: onToggleFocusShelf,
            last: true,
          ),
          const SizedBox(width: 4),
        ],
      ),
    );

    final double maxRowsH = (MediaQuery.sizeOf(context).height * 0.25).clamp(72.0, 168.0);
    return Container(
      key: const ValueKey<String>('desktop-workspace-tabstrip'),
      decoration: BoxDecoration(
        color: pal.bar,
        border: Border(bottom: BorderSide(color: pal.line, width: pal.isContrast ? 1.5 : 1)),
      ),
      // The ink of every button in the strip (hover, keyboard focus, press)
      // paints here, over the strip's own fill.
      child: Material(
        type: MaterialType.transparency,
        child: rowsMode
            // Bounded multi-row board: caps height at <=25% of viewport (72..168 px)
            // with vertical scrolling so many open tabs never crush the workspace or Resúmenes.
            ? ConstrainedBox(
                constraints: BoxConstraints(maxHeight: maxRowsH),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    sidebarBtn,
                    Expanded(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: Padding(
                          key: const ValueKey<String>('desktop-tabs-grid'),
                          padding: EdgeInsets.zero,
                          child: Wrap(
                            spacing: 4,
                            runSpacing: 4,
                            children: tabChips,
                          ),
                        ),
                      ),
                    ),
                    rightControls,
                  ],
                ),
              )
            : ConstrainedBox(
                constraints: const BoxConstraints(minHeight: _kStripHeight),
                child: SizedBox(
                  height: _kStripHeight,
                  child: Row(
                    children: <Widget>[
                      sidebarBtn,
                      // Open tabs: one row that scrolls sideways, whatever their number.
                      Expanded(
                        child: _TabRowScroller(
                          fade: pal.bar,
                          children: tabChips,
                        ),
                      ),
                      rightControls,
                    ],
                  ),
                ),
              ),
      ),
    );
  }
}

/// The tabs in one row that scrolls sideways: the mouse wheel moves it, and a
/// gradient covers each end while tabs hide beyond it. Scrolling never rebuilds
/// the shell: the offset and both gradients live here.
class _TabRowScroller extends StatefulWidget {
  const _TabRowScroller({required this.fade, required this.children});

  /// The strip's own color: what the tabs fade into at each end.
  final Color fade;
  final List<Widget> children;

  @override
  State<_TabRowScroller> createState() => _TabRowScrollerState();
}

class _TabRowScrollerState extends State<_TabRowScroller> {
  final ScrollController _ctl = ScrollController();

  /// Bit 1: tabs hide to the left; bit 2: to the right. It changes when one of
  /// the two flips, not on every pixel scrolled.
  final ValueNotifier<int> _edges = ValueNotifier<int>(0);

  /// The active tab while it is mounted (it signs in and out by itself): the
  /// one this row keeps in view when its size or its tabs change.
  _SessionTabChipState? _active;

  @override
  void initState() {
    super.initState();
    _ctl.addListener(_syncEdges);
  }

  @override
  void dispose() {
    _ctl.removeListener(_syncEdges);
    _ctl.dispose();
    _edges.dispose();
    super.dispose();
  }

  void _syncEdges() {
    if (!_ctl.hasClients) return;
    final ScrollPosition p = _ctl.position;
    if (!p.hasContentDimensions) return;
    _edges.value =
        (p.pixels > p.minScrollExtent + 0.5 ? 1 : 0) | (p.pixels < p.maxScrollExtent - 0.5 ? 2 : 0);
  }

  /// Tabs opened or closed, or the window resized: no scroll happened, yet
  /// what hides at each end changed, and the active tab may have been cut.
  /// Sent once per change of metrics, after the frame: never per frame.
  bool _onMetrics(ScrollMetricsNotification _) {
    _syncEdges();
    if (_ctl.hasClients) _active?._rowChanged(_ctl.position);
    return false;
  }

  /// A scroll came to rest: the active tab notes whether it is still in view.
  bool _onScrollEnd(ScrollEndNotification _) {
    if (_ctl.hasClients) _active?._rowScrolled(_ctl.position);
    return false;
  }

  /// A plain mouse wheel is vertical; here it moves the row sideways. Sideways
  /// gestures (trackpad, Shift+wheel) are the scroll view's own.
  void _onSignal(PointerSignalEvent e) {
    if (e is! PointerScrollEvent || !_ctl.hasClients) return;
    final Offset d = e.scrollDelta;
    if (d.dy == 0 || d.dx.abs() >= d.dy.abs()) return;
    final ScrollPosition p = _ctl.position;
    if (!p.hasContentDimensions) return;
    final double to = (p.pixels + d.dy).clamp(p.minScrollExtent, p.maxScrollExtent);
    if (to == p.pixels) return;
    GestureBinding.instance.pointerSignalResolver.register(e, (PointerSignalEvent _) {
      if (_ctl.hasClients) _ctl.position.pointerScroll(d.dy);
    });
  }

  Widget _fade({required int bit, required Key key}) {
    final bool left = bit == 1;
    return Positioned(
      left: left ? 0 : null,
      right: left ? null : 0,
      top: 0,
      bottom: 0,
      width: _kStripFade,
      child: IgnorePointer(
        child: ValueListenableBuilder<int>(
          valueListenable: _edges,
          builder: (BuildContext _, int edges, Widget? _) => edges & bit == 0
              ? const SizedBox.shrink()
              : DecoratedBox(
                  key: key,
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: left ? Alignment.centerLeft : Alignment.centerRight,
                      end: left ? Alignment.centerRight : Alignment.centerLeft,
                      colors: <Color>[widget.fade, widget.fade.withValues(alpha: 0)],
                    ),
                  ),
                ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final List<Widget> chips = widget.children;
    return Stack(
      children: <Widget>[
        Positioned.fill(
          child: Listener(
            onPointerSignal: _onSignal,
            child: NotificationListener<ScrollMetricsNotification>(
              onNotification: _onMetrics,
              child: NotificationListener<ScrollEndNotification>(
                onNotification: _onScrollEnd,
                child: ScrollConfiguration(
                  behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
                  child: SingleChildScrollView(
                    key: const ValueKey<String>('desktop-tab-scroller'),
                    controller: _ctl,
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Row(
                      children: <Widget>[
                        for (int i = 0; i < chips.length; i++) ...<Widget>[
                          if (i > 0) const SizedBox(width: 4),
                          chips[i],
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        _fade(bit: 1, key: const ValueKey<String>('desktop-tab-fade-left')),
        _fade(bit: 2, key: const ValueKey<String>('desktop-tab-fade-right')),
      ],
    );
  }
}

/// ‹ and ›: the tab before and the tab after.
class _StripArrowBtn extends StatelessWidget {
  const _StripArrowBtn({super.key, required this.icon, required this.tooltip, required this.onTap});

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(6),
        hoverColor: pal.text.withValues(alpha: 0.10),
        focusColor: pal.text.withValues(alpha: 0.16),
        child: SizedBox(
          width: 24,
          height: 28,
          child: Icon(icon, size: 18, color: pal.dim),
        ),
      ),
    );
  }
}

/// «▾ 20»: how many tabs are open; opens the quick switcher over all of them.
/// The row shows a few tabs and this button answers for all: a dot in its
/// corner says that some wait for the person or, failing that, have something
/// unread. The dot takes no room, so nothing beside the button moves.
class _TabSwitcherBtn extends StatelessWidget {
  const _TabSwitcherBtn({
    super.key,
    required this.count,
    required this.waiting,
    required this.unread,
    required this.onTap,
  });

  final int count;

  /// Tabs that wait for the person (a permission, a usage limit).
  final int waiting;

  /// Tabs with an answer not read yet and nothing more urgent.
  final int unread;
  final VoidCallback onTap;

  /// The shell opens the switcher with Ctrl+K/Cmd+K and Ctrl+Shift+P/Cmd+Shift+P.
  static String get _keys => desktopShortcut('P', shift: true);

  String get _tooltip {
    if (waiting > 0) {
      return 'Todas las pestañas · ${waiting == 1 ? '1 te espera' : '$waiting te esperan'} ($_keys)';
    }
    if (unread > 0) return 'Todas las pestañas · $unread sin leer ($_keys)';
    return 'Todas las pestañas ($_keys)';
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    return Tooltip(
      message: _tooltip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(7),
        hoverColor: pal.text.withValues(alpha: 0.10),
        focusColor: pal.text.withValues(alpha: 0.16),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 40),
          // Ink, not a filled box: the button's own fill would cover its ink.
          child: Ink(
            height: 28,
            decoration: BoxDecoration(
              color: pal.panel,
              borderRadius: BorderRadius.circular(7),
              border: Border.all(color: pal.line, width: pal.isContrast ? 1.4 : 1),
            ),
            child: Stack(
              alignment: Alignment.center,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.only(left: 4, right: 7),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Icon(Icons.expand_more_rounded, size: 15, color: pal.dim),
                      const SizedBox(width: 1),
                      Text(
                        '$count',
                        style: TextStyle(
                          fontFamily: Orbita.mono,
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          height: 1.2,
                          color: count == 0 ? pal.faint : pal.text,
                          fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                ),
                if (waiting > 0 || unread > 0)
                  Positioned(
                    top: 2,
                    right: 2,
                    child: Container(
                      key: const ValueKey<String>('desktop-tab-switcher-alert'),
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: waiting > 0 ? pal.brand : pal.brand.withValues(alpha: 0.45),
                        shape: BoxShape.circle,
                      ),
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

class _StripIconBtn extends StatelessWidget {
  const _StripIconBtn({
    super.key,
    required this.icon,
    required this.tooltip,
    this.active = false,
    this.last = false,
    required this.onTap,
  });

  final IconData icon;
  final String tooltip;
  final bool active;

  /// The last of its group: no gap after it.
  final bool last;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    return Padding(
      padding: EdgeInsets.only(right: last ? 0 : 2),
      child: Tooltip(
        message: tooltip,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(7),
          hoverColor: pal.text.withValues(alpha: 0.10),
          focusColor: pal.text.withValues(alpha: 0.16),
          // Ink, not a filled box: the button's own fill would cover its ink.
          child: Ink(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              color: active ? pal.brand.withValues(alpha: 0.14) : pal.panel,
              borderRadius: BorderRadius.circular(7),
              border: Border.all(
                color: active ? pal.brand.withValues(alpha: 0.55) : pal.line,
                width: pal.isContrast ? 1.4 : 1,
              ),
            ),
            child: Center(child: Icon(icon, size: 15, color: active ? pal.brand : pal.dim)),
          ),
        ),
      ),
    );
  }
}

/// The room after a tab's name for its one signal, or for × under the pointer.
const double _kTabSlot = 24;

/// One open tab: its project, its name and a slot of fixed width that holds at
/// most one signal (working, waiting or unread), or × while the pointer is over
/// the tab. Its width follows its name alone (92–176), so a change of state
/// never moves the tabs after it. Model, account, state and the time working
/// are in the tooltip.
class _SessionTabChip extends StatefulWidget {
  const _SessionTabChip({
    super.key,
    required this.tab,
    required this.mark,
    required this.active,
    required this.tooltip,
    required this.onTap,
    this.accountLabel = '',
    this.aiControl,
    this.onRename,
    this.onClose,
  });

  final TabEntry tab;
  final FeedMark mark;
  final bool active;
  final String tooltip;
  final String accountLabel;
  final AiControlInfo? aiControl;
  final VoidCallback onTap;
  final VoidCallback? onRename;
  final VoidCallback? onClose;

  @override
  State<_SessionTabChip> createState() => _SessionTabChipState();
}

class _SessionTabChipState extends State<_SessionTabChip> {
  bool _hovered = false;
  bool _focused = false;

  /// The row this tab is the active one of; null for any other tab.
  _TabRowScrollerState? _row;

  /// Scrolled to less than `low` the row cuts this tab's end; to more than
  /// `high`, its start. As last measured while it is the active tab.
  ({double low, double high})? _span;

  /// The row was last left with this tab in it. Scrolled out of it by hand, a
  /// change of size does not bring it back.
  bool _held = false;

  /// The row's glide to this tab, while it runs.
  Object? _glide;

  @override
  void initState() {
    super.initState();
    if (widget.active) {
      _signIn();
      _revealSoon(animate: false);
    }
  }

  @override
  void didUpdateWidget(_SessionTabChip old) {
    super.didUpdateWidget(old);
    if (widget.active && !old.active) {
      _signIn();
      _revealSoon(animate: true);
    } else if (!widget.active && old.active) {
      _signOut();
    }
  }

  @override
  void dispose() {
    _signOut();
    super.dispose();
  }

  /// Only the active tab hears from the row: one reference, no listener a tab.
  void _signIn() {
    _row = context.findAncestorStateOfType<_TabRowScrollerState>();
    _row?._active = this;
  }

  void _signOut() {
    if (identical(_row?._active, this)) _row!._active = null;
    _row = null;
    _span = null;
    _held = false;
    _glide = null;
  }

  void _revealSoon({required bool animate}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.active) _reveal(animate: animate);
    });
  }

  /// This tab's box once it is laid out inside a row that knows its size.
  RenderBox? _box(ScrollPosition p) {
    if (!mounted || !p.hasContentDimensions || !p.hasViewportDimension) return null;
    final RenderObject? box = context.findRenderObject();
    return box is RenderBox && box.attached && box.hasSize ? box : null;
  }

  /// The offsets of the row between which this tab is whole in it, [margin]
  /// clear of each end.
  static ({double low, double high})? _measure(RenderBox box, double margin) {
    final RenderAbstractViewport? viewport = RenderAbstractViewport.maybeOf(box);
    if (viewport == null) return null;
    final Rect rect = (Offset.zero & box.size).inflate(margin);
    return (
      low: viewport.getOffsetToReveal(box, 1.0, rect: rect).offset,
      high: viewport.getOffsetToReveal(box, 0.0, rect: rect).offset,
    );
  }

  /// What a revealed tab keeps from each end: the gradient's width, or half of
  /// what the row has to spare when it is too narrow for that.
  static double _clearance(ScrollPosition p, RenderBox box) =>
      math.min(_kStripFade, math.max(0.0, (p.viewportDimension - box.size.width) / 2));

  /// Where the row rests with this tab in it, moving the least it can from
  /// where it is. A tab wider than the row shows its start.
  static double _rest(ScrollPosition p, ({double low, double high}) span) {
    double to = p.pixels;
    if (to < span.low) to = span.low;
    if (to > span.high) to = span.high;
    return to.clamp(p.minScrollExtent, p.maxScrollExtent);
  }

  /// Brings this tab whole into the row, clear of the edge gradients, moving
  /// the least it can: a tab already whole and clear stays where it is.
  void _reveal({required bool animate}) {
    final ScrollPosition? p = Scrollable.maybeOf(context)?.position;
    final RenderBox? box = p == null ? null : _box(p);
    if (p == null || box == null) return;
    final ({double low, double high})? clear = _measure(box, _clearance(p, box));
    if (clear == null) return;
    _span = _measure(box, 0);
    _held = true;
    final double to = _rest(p, clear);
    if ((to - p.pixels).abs() < 0.5) return;
    if (animate && !MediaQuery.disableAnimationsOf(context)) {
      final Object glide = _glide = Object();
      unawaited(
        p.animateTo(to, duration: const Duration(milliseconds: 160), curve: Curves.easeOutCubic).whenComplete(() {
          if (identical(_glide, glide)) _glide = null;
        }),
      );
    } else {
      p.jumpTo(to);
    }
  }

  /// A scroll of the row came to rest: is this tab still whole in it? Plain
  /// arithmetic over the last measure, whatever the frame is doing.
  void _rowScrolled(ScrollPosition p) {
    final ({double low, double high})? span = _span;
    if (span != null) _held = (_rest(p, span) - p.pixels).abs() < 0.5;
  }

  /// The row's size or its tabs changed with no scroll (a narrower window, the
  /// sidebar, a tab closed before this one). If that cut this tab out of a row
  /// that had it in view, the row follows it; whole in the row, or scrolled
  /// away by hand, nothing moves — so this ends at its first answer.
  void _rowChanged(ScrollPosition p) {
    final RenderBox? box = _box(p);
    final ({double low, double high})? span = box == null ? null : _measure(box, 0);
    if (box == null || span == null) return;
    _span = span;
    // A drag or a fling goes on to where the person sends it.
    if (!_held || (p.isScrollingNotifier.value && _glide == null)) return;
    if ((_rest(p, span) - p.pixels).abs() < 0.5) return;
    final ({double low, double high})? clear = _measure(box, _clearance(p, box));
    if (clear != null) p.jumpTo(_rest(p, clear));
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final bool waiting = widget.mark == FeedMark.waiting;
    final bool working = widget.mark == FeedMark.working;
    final bool unread = widget.mark == FeedMark.unread;
    final bool heavy = widget.active || waiting || unread;
    final Color ink = waiting
        ? pal.onBrand
        : heavy
            ? pal.text
            : pal.dim;
    final bool closing = widget.onClose != null && (_hovered || _focused);
    final TextStyle nameStyle = TextStyle(
      fontFamily: Orbita.sans,
      fontSize: 12,
      fontWeight: heavy ? FontWeight.w600 : FontWeight.w500,
      color: ink,
    );

    return ProjectIconsBuilder(
      builder: (BuildContext _, ProjectIcons? icons) {
        final Color? ptint = resolveProjectTint(widget.tab.session, icons: icons);
        final Color pc = resolveProjectColor(widget.tab.session, pal, icons: icons);
        final BoxDecoration face = projectTabDecoration(
          pal: pal,
          active: widget.active,
          mark: widget.mark,
          ptint: ptint,
          hovered: _hovered,
        );
        // One signal, never wider than its slot: how long it has worked is in
        // the tooltip.
        final Widget? signal = working
            ? WorkClock(color: widget.active ? pal.brand : pc, ringSize: 8.5, stepped: true)
            : waiting
                ? Icon(Icons.priority_high_rounded, size: 12, color: pal.onBrand)
                : unread
                    ? Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(color: pal.brand, shape: BoxShape.circle),
                      )
                    : null;

        Future<void> showTabContextMenu(Offset globalPos) async {
          if (widget.onRename == null && widget.onClose == null) return;
          final RenderBox? overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
          final Size size = overlay?.size ?? const Size(1280, 800);
          final String? picked = await showMenu<String>(
            context: context,
            color: pal.panel2,
            position: RelativeRect.fromLTRB(
              globalPos.dx,
              globalPos.dy,
              size.width - globalPos.dx,
              size.height - globalPos.dy,
            ),
            items: <PopupMenuEntry<String>>[
              if (widget.onRename != null)
                PopupMenuItem<String>(
                  value: 'rename',
                  height: 34,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Icon(Icons.edit_outlined, size: 14, color: pal.dim),
                      const SizedBox(width: 8),
                      Text('Renombrar pestaña', style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, color: pal.text)),
                    ],
                  ),
                ),
              if (widget.onClose != null)
                PopupMenuItem<String>(
                  value: 'close',
                  height: 34,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Icon(Icons.close_rounded, size: 14, color: pal.err),
                      const SizedBox(width: 8),
                      Text('Cerrar pestaña', style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, color: pal.err)),
                    ],
                  ),
                ),
            ],
          );
          if (!mounted || picked == null) return;
          if (picked == 'rename') widget.onRename?.call();
          if (picked == 'close') widget.onClose?.call();
        }

        final Widget chipBody = Tooltip(
            message: widget.onRename != null ? '${widget.tooltip} · doble clic para renombrar' : widget.tooltip,
            waitDuration: const Duration(milliseconds: 400),
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onSecondaryTapDown: (TapDownDetails d) => unawaited(showTabContextMenu(d.globalPosition)),
              child: MouseRegion(
                onEnter: (_) => setState(() => _hovered = true),
                onExit: (_) => setState(() => _hovered = false),
                child: ConstrainedBox(
                  constraints: BoxConstraints(minWidth: 92, maxWidth: widget.accountLabel.isNotEmpty ? 212 : 176),
                  // The tab's own Material: its ink paints here, inside the row's
                  // clip and over the face below (an Ink, not a filled box).
                  child: Material(
                    type: MaterialType.transparency,
                    child: InkWell(
                      key: ValueKey<String>('desktop-tab-${widget.tab.session}'),
                      onTap: widget.onTap,
                      onDoubleTap: widget.onRename,
                    onFocusChange: (bool f) {
                      if (_focused != f && mounted) setState(() => _focused = f);
                    },
                    borderRadius: BorderRadius.circular(8),
                    // An inactive tab already lifts its face under the pointer.
                    hoverColor: widget.active || waiting ? ink.withValues(alpha: 0.08) : Colors.transparent,
                    focusColor: ink.withValues(alpha: 0.16),
                    child: Ink(
                      height: 28,
                      decoration: face,
                      child: Stack(
                        alignment: AlignmentDirectional.centerStart,
                        children: <Widget>[
                          Padding(
                            padding: const EdgeInsets.only(left: 8, right: 4),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: <Widget>[
                                ProjectAvatar(
                                  session: widget.tab.session,
                                  label: widget.tab.label,
                                  size: 16,
                                  active: widget.active || waiting,
                                  working: working,
                                  hovered: _hovered,
                                ),
                                const SizedBox(width: 6),
                                Flexible(
                                  child: Stack(
                                    alignment: AlignmentDirectional.centerStart,
                                    children: <Widget>[
                                      // The name holds the room of its heavier
                                      // weight, unseen: a tab that turns active,
                                      // unread or waiting keeps its width.
                                      if (!heavy)
                                        ExcludeSemantics(
                                          child: Opacity(
                                            opacity: 0,
                                            child: Builder(
                                              builder: (BuildContext context) => RichText(
                                                text: TextSpan(
                                                  text: widget.tab.label,
                                                  style: DefaultTextStyle.of(context)
                                                      .style
                                                      .merge(nameStyle.copyWith(fontWeight: FontWeight.w600)),
                                                ),
                                                maxLines: 1,
                                                softWrap: false,
                                                overflow: TextOverflow.ellipsis,
                                                textScaler: MediaQuery.textScalerOf(context),
                                              ),
                                            ),
                                          ),
                                        ),
                                      Text(
                                        widget.tab.label,
                                        maxLines: 1,
                                        softWrap: false,
                                        overflow: TextOverflow.ellipsis,
                                        style: nameStyle,
                                      ),
                                    ],
                                  ),
                                ),
                                if (widget.accountLabel.isNotEmpty) ...<Widget>[
                                  const SizedBox(width: 5),
                                  Builder(builder: (BuildContext _) {
                                    final bool isNamed = widget.accountLabel.toLowerCase() != 'main';
                                    final Color bg = waiting
                                        ? pal.onBrand.withValues(alpha: 0.16)
                                        : isNamed
                                            ? pal.brand.withValues(alpha: pal.isLight ? 0.13 : 0.18)
                                            : pal.text.withValues(alpha: pal.isLight ? 0.06 : 0.08);
                                    final Color fg = waiting
                                        ? pal.onBrand
                                        : isNamed
                                            ? (pal.isLight ? Color.lerp(pal.text, pal.brand, 0.45)! : pal.text)
                                            : pal.dim;
                                    final Color bd = waiting
                                        ? pal.onBrand.withValues(alpha: 0.35)
                                        : isNamed
                                            ? pal.brand.withValues(alpha: 0.38)
                                            : pal.line2;
                                    return Container(
                                      key: ValueKey<String>('desktop-tab-account-${widget.tab.session}'),
                                      padding: const EdgeInsets.symmetric(horizontal: 4.5, vertical: 1),
                                      decoration: BoxDecoration(
                                        color: bg,
                                        borderRadius: BorderRadius.circular(4),
                                        border: Border.all(color: bd, width: 0.75),
                                      ),
                                      child: ConstrainedBox(
                                        constraints: const BoxConstraints(maxWidth: 54),
                                        child: Text(
                                          widget.accountLabel,
                                          maxLines: 1,
                                          softWrap: false,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontFamily: Orbita.mono,
                                            fontSize: 9.5,
                                            fontWeight: isNamed ? FontWeight.w700 : FontWeight.w500,
                                            height: 1.1,
                                            color: fg,
                                          ),
                                        ),
                                      ),
                                    );
                                  }),
                                ],
                                if (widget.aiControl != null) ...<Widget>[
                                  const SizedBox(width: 5),
                                  // Before the slot, never under it or under ×.
                                  AiControlBadge(
                                    key: ValueKey<String>('desktop-tab-ai-control-${widget.tab.session}'),
                                    tooltip: widget.tab.launchedByAi
                                        ? '${widget.tab.aiOriginTooltip} · ${widget.aiControl!.tooltip}'
                                        : widget.aiControl!.tooltip,
                                    onBrandSurface: waiting,
                                    iconOnly: false,
                                  ),
                                ] else if (widget.tab.launchedByAi) ...<Widget>[
                                  const SizedBox(width: 5),
                                  AiControlBadge(
                                    key: ValueKey<String>('desktop-tab-ai-origin-${widget.tab.session}'),
                                    tooltip: widget.tab.aiOriginTooltip,
                                    onBrandSurface: waiting,
                                    iconOnly: false,
                                  ),
                                ],
                                // The slot's room, whatever it holds.
                                const SizedBox(width: 4 + _kTabSlot),
                              ],
                            ),
                          ),
                          Positioned(
                            right: 4,
                            top: 0,
                            bottom: 0,
                            child: Center(
                              child: SizedBox(
                                key: ValueKey<String>('desktop-tab-slot-${widget.tab.session}'),
                                width: _kTabSlot,
                                height: _kTabSlot,
                                child: closing
                                    ? Tooltip(
                                        message: 'Cerrar pestaña',
                                        child: Material(
                                          type: MaterialType.transparency,
                                          child: InkWell(
                                            key: ValueKey<String>('desktop-tab-close-${widget.tab.session}'),
                                            onTap: widget.onClose,
                                            borderRadius: BorderRadius.circular(5),
                                            hoverColor: ink.withValues(alpha: 0.16),
                                            focusColor: ink.withValues(alpha: 0.24),
                                            child: Center(
                                              child: Icon(
                                                Icons.close_rounded,
                                                size: 12,
                                                color: waiting ? pal.onBrand : pal.text,
                                              ),
                                            ),
                                          ),
                                        ),
                                      )
                                    : signal == null
                                        ? null
                                        : Center(child: signal),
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
          ),
        );
        return working ? RepaintBoundary(child: chipBody) : chipBody;
      },
    );
  }
}

/// Keyboard-accessible + pointer-draggable pane splitter (WCAG 2.1.1 / 2.5.7).
class _AccessibleSplitter extends StatefulWidget {
  const _AccessibleSplitter({
    super.key,
    required this.axis,
    required this.label,
    required this.onDelta,
    this.thickness = 4,
    this.background,
    this.borderTop,
    this.gripColor,
  });

  final Axis axis;
  final String label;
  final ValueChanged<double> onDelta;
  final double thickness;
  final Color? background;
  final Color? borderTop;
  final Color? gripColor;

  @override
  State<_AccessibleSplitter> createState() => _AccessibleSplitterState();
}

class _AccessibleSplitterState extends State<_AccessibleSplitter> {
  bool _hover = false;
  bool _focused = false;

  static const double _kStep = 24;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final bool horiz = widget.axis == Axis.horizontal;
    final Color fill = _focused
        ? pal.brand.withValues(alpha: 0.55)
        : (_hover ? pal.brand.withValues(alpha: 0.35) : (widget.background ?? Colors.transparent));
    final Widget grip = widget.gripColor == null
        ? const SizedBox.shrink()
        : Container(
            width: horiz ? 2 : 36,
            height: horiz ? 36 : 2,
            decoration: BoxDecoration(
              color: _focused ? pal.brand : widget.gripColor,
              borderRadius: BorderRadius.circular(2),
            ),
          );

    return Semantics(
      label: widget.label,
      slider: true,
      onIncrease: () => widget.onDelta(_kStep),
      onDecrease: () => widget.onDelta(-_kStep),
      child: Focus(
        onFocusChange: (bool f) {
          if (_focused != f && mounted) setState(() => _focused = f);
        },
        onKeyEvent: (FocusNode _, KeyEvent ev) {
          if (ev is! KeyDownEvent && ev is! KeyRepeatEvent) return KeyEventResult.ignored;
          if (horiz && ev.logicalKey == LogicalKeyboardKey.arrowLeft) {
            widget.onDelta(-_kStep);
            return KeyEventResult.handled;
          }
          if (horiz && ev.logicalKey == LogicalKeyboardKey.arrowRight) {
            widget.onDelta(_kStep);
            return KeyEventResult.handled;
          }
          if (!horiz && ev.logicalKey == LogicalKeyboardKey.arrowUp) {
            widget.onDelta(-_kStep);
            return KeyEventResult.handled;
          }
          if (!horiz && ev.logicalKey == LogicalKeyboardKey.arrowDown) {
            widget.onDelta(_kStep);
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: MouseRegion(
          cursor: horiz ? SystemMouseCursors.resizeColumn : SystemMouseCursors.resizeRow,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onHorizontalDragUpdate: horiz ? (DragUpdateDetails d) => widget.onDelta(d.delta.dx) : null,
            onVerticalDragUpdate: !horiz ? (DragUpdateDetails d) => widget.onDelta(d.delta.dy) : null,
            child: Container(
              width: horiz ? widget.thickness : null,
              height: horiz ? null : widget.thickness,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: fill,
                border: widget.borderTop == null ? null : Border(top: BorderSide(color: widget.borderTop!)),
              ),
              child: grip,
            ),
          ),
        ),
      ),
    );
  }
}

class _DesktopStatusStrip extends StatelessWidget {
  const _DesktopStatusStrip({required this.feed, required this.onOpen});

  final SessionsController feed;
  final void Function(String session) onOpen;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final Connection connection = sl.get<Connection>();
    final bool remote = isRemoteDesktopServer(connection.server);
    final String host = connection.server?.displayHost ?? '127.0.0.1:4777';
    final String rejectedMsg = remote
        ? 'El servidor remoto ($host) rechazó el token. Revisa COMANDOS_DASH_TOKEN o el túnel.'
        : 'El servidor local ($host) rechazó ~/.claude/hooks/dash-token. Revisa que cc-dash esté activo.';
    return Semantics(
      liveRegion: true,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          ValueListenableBuilder<bool>(
            valueListenable: connection.tokenRejected,
            builder: (BuildContext context, bool rejected, Widget? _) => rejected
                ? BannerStrip(
                    text: rejectedMsg,
                    color: pal.err,
                    onTap: feed.refresh,
                  )
                : const SizedBox.shrink(),
          ),
          ListenableBuilder(
            listenable: feed,
            builder: (BuildContext context, Widget? _) {
              final ApiException? e = feed.error;
              if (e == null || !feed.loadedOnce || e is UnauthorizedException) return const SizedBox.shrink();
              return BannerStrip(text: e.userMessage, color: pal.waiting, onTap: feed.refresh);
            },
          ),
          OutboxIndicator(outbox: sl.get<Outbox>(), onOpen: onOpen, onlyAttention: true),
        ],
      ),
    );
  }
}
