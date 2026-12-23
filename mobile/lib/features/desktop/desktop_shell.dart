import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_navigator.dart';
import '../../core/api/api_client.dart';
import '../../core/api/api_errors.dart';
import '../../core/connection.dart';
import '../../core/locator.dart';
import '../../core/models/session_feed.dart';
import '../../core/outbox/outbox.dart';
import '../../core/polling/app_visibility.dart';
import '../../ui/palettes.dart';
import '../../ui/theme.dart';
import '../../ui/widgets/banner_strip.dart';
import '../../ui/widgets/guard_health_pill.dart';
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
import '../usage/usage_logos.dart';
import 'ai_control_badge.dart';
import 'context_guard_banner.dart';
import 'desktop_api.dart';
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
  bool _mosaicMode = false;
  bool _focusShelfOpen = false;
  double _focusShelfWidth = 320;
  bool _extensionsShelfOpen = false;
  double _extensionsShelfHeight = 320;
  bool _tabsRowsMode = true; // default multi-row grid (`rows`), synced with `/prefs`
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

  bool get _isNewsOpen => widget.newsOpen || _newsOpenLocal;

  /// The workspace is mounted but hidden under the mosaic or a full-width
  /// Resúmenes (see `_buildRightBody`).
  bool get _workspaceCovered =>
      _mosaicMode || (widget.newsOpen && widget.newsBuilder != null) || (_isNewsOpen && !_newsShowTerminal);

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
    _shell.addListener(_onShell);
    _feed.addListener(_onFeed);
    _tabs.addListener(_onTabs);
    panePicks.addListener(_onPanePicks);
    _syncVisible();
    unawaited(_restoreAndApplyStartMode());
    unawaited(_syncServerPrefs());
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

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final ModalRoute<void>? route = ModalRoute.of(context);
    if (route != null) AppNavigator.routes.subscribe(this, route);
  }

  @override
  void dispose() {
    AppNavigator.routes.unsubscribe(this);
    _appVisible.removeListener(_syncVisible);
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

  void _onShell() {
    _syncSeen(force: true);
  }

  void _onFeed() {
    _autoSelectInitialSession();
    _syncSeen(force: false);
  }

  void _onTabs() {
    _autoSelectInitialSession();
  }

  void _onPanePicks() {
    if (mounted) setState(() {});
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
    if (_mosaicMode) setState(() => _mosaicMode = false);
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

  void _toggleTabsLayout() {
    final bool next = !_tabsRowsMode;
    setState(() => _tabsRowsMode = next);
    final DesktopApi? api = _api;
    if (api != null) {
      unawaited(api.setPrefs(<String, Object?>{'tabs_layout': next ? 'rows' : 'row'}).catchError((Object _) => const <String, Object?>{}));
    }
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
    _tabs.poke();
    _feed.poke();
    _openSession(s);
  }

  void _startAiHere() {
    final String? s = _shell.active;
    if (s == null || s.isEmpty) {
      unawaited(_newSession());
      return;
    }
    final String? p = savedPanes[s] ?? _shell.pane ?? _feed.entry(s)?.pane;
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

  Future<void> _splitActivePane({required bool horizontal}) async {
    final DesktopApi? api = _api;
    final String? s = _shell.active;
    if (api == null || s == null || s.isEmpty) return;
    final String? p = savedPanes[s] ?? _shell.pane ?? _feed.entry(s)?.pane;
    // One split at a time: a second click while tmux answers would split twice.
    if (_splitInFlight) return;
    _splitInFlight = true;
    try {
      await api.splitPane(session: s, pane: p, horizontal: horizontal);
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
      _toast('No se pudo cerrar el split. ${_why(e)}');
    }
  }

  Future<void> _renameActiveTab() async {
    final DesktopApi? api = _api;
    final String? s = _shell.active;
    if (api == null || s == null || s.isEmpty) return;
    final DesktopPalette pal = DesktopPalette.of(context);
    final String curLabel = _tabs.find(s)?.label ?? _feed.entry(s)?.label ?? s;
    final TextEditingController ctrl = TextEditingController(text: curLabel);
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
    ctrl.dispose();
    if (next == null || next.isEmpty || next == curLabel || !mounted) return;
    try {
      await api.renameTab(session: s, label: next);
      _tabs.poke();
      _feed.poke();
    } catch (e) {
      _toast('No se pudo renombrar: $e');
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
    final bool ok = await _tabs.close(tab.session);
    if (!mounted) return;
    if (ok) {
      // Its terminal and chat stop being kept alive (the tmux session may
      // live on, so nothing else would unmount them).
      _live.forget(tab.session).forEach(_surfaceCache.remove);
      _shell.forget(tab.session);
      _autoSelectInitialSession();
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
    final String acc = splitAccount(e, p);
    if (agent.isEmpty || acc.isEmpty) return '';
    return '$agent:$acc';
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final Map<ShortcutActivator, VoidCallback> shortcuts = <ShortcutActivator, VoidCallback>{
      const SingleActivator(LogicalKeyboardKey.keyB, control: true): () =>
          setState(() => _sidebarOpen = !_sidebarOpen),
      const SingleActivator(LogicalKeyboardKey.keyK, control: true): _openQuickSwitcher,
      const SingleActivator(LogicalKeyboardKey.keyK, control: true, shift: true): _openSnippets,
      const SingleActivator(LogicalKeyboardKey.keyG, control: true): () =>
          setState(() => _mosaicMode = !_mosaicMode),
      const SingleActivator(LogicalKeyboardKey.keyT, control: true): () => unawaited(_newSession()),
      // Ctrl+letter belongs to tmux/readline while the terminal has focus, so
      // each of those has a Ctrl+Shift twin that works everywhere.
      const SingleActivator(LogicalKeyboardKey.keyB, control: true, shift: true): () =>
          setState(() => _sidebarOpen = !_sidebarOpen),
      const SingleActivator(LogicalKeyboardKey.keyP, control: true, shift: true): _openQuickSwitcher,
      const SingleActivator(LogicalKeyboardKey.keyG, control: true, shift: true): () =>
          setState(() => _mosaicMode = !_mosaicMode),
      const SingleActivator(LogicalKeyboardKey.keyN, control: true, shift: true): () => unawaited(_newSession()),
      const SingleActivator(LogicalKeyboardKey.keyA, control: true, shift: true): _startAiHere,
      const SingleActivator(LogicalKeyboardKey.keyW, control: true, shift: true): () {
        final String? s = _shell.active;
        final TabEntry? t = s == null ? null : _tabs.find(s);
        if (t != null && t.closable) unawaited(_closeTab(t));
      },
      const SingleActivator(LogicalKeyboardKey.tab, control: true): () => _stepTab(1),
      const SingleActivator(LogicalKeyboardKey.tab, control: true, shift: true): () => _stepTab(-1),
      const SingleActivator(LogicalKeyboardKey.keyT, control: true, shift: true): () =>
          _setMode(chat: !_shell.chatMode),
      const SingleActivator(LogicalKeyboardKey.keyM, control: true, shift: true): () =>
          setState(() => _focusShelfOpen = !_focusShelfOpen),
      const SingleActivator(LogicalKeyboardKey.equal, control: true): () => _adjustTerminalZoom(1.0),
      const SingleActivator(LogicalKeyboardKey.equal, control: true, shift: true): () => _adjustTerminalZoom(1.0),
      const SingleActivator(LogicalKeyboardKey.add, control: true): () => _adjustTerminalZoom(1.0),
      const SingleActivator(LogicalKeyboardKey.numpadAdd, control: true): () => _adjustTerminalZoom(1.0),
      const SingleActivator(LogicalKeyboardKey.minus, control: true): () => _adjustTerminalZoom(-1.0),
      const SingleActivator(LogicalKeyboardKey.numpadSubtract, control: true): () => _adjustTerminalZoom(-1.0),
      const SingleActivator(LogicalKeyboardKey.digit0, control: true): () => _adjustTerminalZoom(0.0),
      const SingleActivator(LogicalKeyboardKey.numpad0, control: true): () => _adjustTerminalZoom(0.0),
      const SingleActivator(LogicalKeyboardKey.comma, control: true): _openSettings,
      for (int i = 0; i < 9; i++)
        SingleActivator(
          LogicalKeyboardKey(LogicalKeyboardKey.digit1.keyId + i),
          control: true,
        ): () {
          if (i < _tabs.tabs.length) {
            _openSession(_tabs.tabs[i].session);
          }
        },
    };

    // Exact 2-column root split below OS titlebar:
    // Left = full-height resizable Sidebar (hidden in Mosaic mode);
    // Right = Main Workspace column (Tab Strip on top -> Pane Sub-Tabs -> Header -> Surface).
    return CallbackShortcuts(
      bindings: shortcuts,
      child: Focus(
        autofocus: true,
        child: Scaffold(
          backgroundColor: pal.bg,
        body: _PaletteCanvas(
          palette: pal,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (_sidebarOpen && !_mosaicMode) ...<Widget>[
                SizedBox(
                  width: _sidebarWidth,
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
                _SidebarDragHandle(
                  onDelta: (double dx) {
                    setState(() {
                      _sidebarWidth = (_sidebarWidth + dx).clamp(300.0, 432.0);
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
                          rowsMode: _tabsRowsMode,
                          chatMode: _shell.chatMode,
                          catchUpOn: _catchUp.on,
                          focusShelfOpen: _focusShelfOpen,
                          onSelectTab: (String s) => _openSession(s),
                          onCloseTab: _closeTab,
                          onStepTab: _stepTab,
                          onToggleCatchUp: _toggleCatchUp,
                          onToggleMode: () => _setMode(chat: !_shell.chatMode),
                          onNewSession: _newSession,
                          onToggleRowsMode: _toggleTabsLayout,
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
          ),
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
    if (_mosaicMode) {
      mainArea = over(
        RepaintBoundary(
          child: ListenableBuilder(
            listenable: Listenable.merge(<Listenable>[_shell, _tabs, _feed]),
            builder: (BuildContext context, Widget? _) => _buildMosaicView(pal),
          ),
        ),
      );
    } else if (widget.newsOpen && widget.newsBuilder != null) {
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
          final double readerW = (totalW * _newsRightFraction).clamp(totalW * 0.40, totalW * 0.70);
          return Row(
            key: const ValueKey<String>('desktop-news-split-row'),
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Expanded(child: workspace(hidden: false)),
              MouseRegion(
                cursor: SystemMouseCursors.resizeColumn,
                child: GestureDetector(
                  key: const ValueKey<String>('desktop-news-split-divider'),
                  behavior: HitTestBehavior.opaque,
                  onHorizontalDragUpdate: (DragUpdateDetails d) {
                    if (totalW <= 0) return;
                    setState(() {
                      _newsRightFraction = ((readerW - d.delta.dx) / totalW).clamp(0.40, 0.70);
                    });
                  },
                  child: Container(
                    width: 6,
                    color: pal.line,
                    alignment: Alignment.center,
                    child: Container(width: 2, height: 36, color: pal.brand.withValues(alpha: 0.7)),
                  ),
                ),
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
        final bool showFocus = _focusShelfOpen && !_isNewsOpen && !_mosaicMode && focusW >= 260;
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
                    MouseRegion(
                      cursor: SystemMouseCursors.resizeColumn,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onHorizontalDragUpdate: (DragUpdateDetails d) {
                          setState(() {
                            _focusShelfWidth = (focusW - d.delta.dx).clamp(300.0, 440.0);
                          });
                        },
                        child: Container(width: 4, color: Colors.transparent),
                      ),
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
            if (_extensionsShelfOpen && !_mosaicMode) ...<Widget>[
              // Bottom resizable Extensions Shelf drawer (min 180px, default 320px, 6px drag handle)
              MouseRegion(
                cursor: SystemMouseCursors.resizeRow,
                child: GestureDetector(
                  key: const ValueKey<String>('desktop-extensions-drag-handle'),
                  behavior: HitTestBehavior.opaque,
                  onVerticalDragUpdate: (DragUpdateDetails d) {
                    setState(() {
                      _extensionsShelfHeight =
                          (extH - d.delta.dy).clamp(math.min(180.0, extMax), math.min(560.0, extMax));
                    });
                  },
                  child: Container(
                    height: 6,
                    decoration: BoxDecoration(
                      color: pal.bar,
                      border: Border(top: BorderSide(color: pal.line)),
                    ),
                    alignment: Alignment.center,
                    child: Container(
                      width: 36,
                      height: 2,
                      decoration: BoxDecoration(color: pal.line2, borderRadius: BorderRadius.circular(2)),
                    ),
                  ),
                ),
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

  /// Mosaic view (`Ctrl+G`): replaces main workspace, collapses sidebar to 0, 2/3/4-col grid up to 12 cells.
  Widget _buildMosaicView(DesktopPalette pal) {
    final SessionFeed? data = _feed.feed;
    final List<SessionSummary> sessions = (data?.sessions ?? const <SessionSummary>[]).take(12).toList();
    final double now = data?.now ?? (DateTime.now().millisecondsSinceEpoch / 1000);

    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints c) {
        final int cols = c.maxWidth >= 1200 ? 4 : (c.maxWidth >= 820 ? 3 : 2);
        return Column(
          key: const ValueKey<String>('desktop-mosaic-view'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Container(
              height: 36,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              decoration: BoxDecoration(
                color: pal.panel,
                border: Border(bottom: BorderSide(color: pal.line)),
              ),
              child: Row(
                children: <Widget>[
                  Icon(Icons.grid_view_rounded, size: 15, color: pal.brand),
                  const SizedBox(width: 8),
                  Text(
                    'Vista Mosaico · ${sessions.length} sesiones (Ctrl+Shift+G)',
                    style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w700, color: pal.text),
                  ),
                  const Spacer(),
                  TextButton(
                    onPressed: () => setState(() => _mosaicMode = false),
                    child: const Text('Volver a foco'),
                  ),
                ],
              ),
            ),
            Expanded(
              child: sessions.isEmpty
                  ? Center(child: Text('No hay sesiones activas.', style: TextStyle(color: pal.faint)))
                  : GridView.builder(
                      padding: const EdgeInsets.all(14),
                      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: cols,
                        mainAxisSpacing: 12,
                        crossAxisSpacing: 12,
                        childAspectRatio: 1.45,
                      ),
                      itemCount: sessions.length,
                      itemBuilder: (BuildContext _, int i) {
                        final SessionSummary s = sessions[i];
                        final FeedMark mark = feedMark(s);
                        final bool active = s.session == _shell.active;
                        final String quote = feedQuote(s);
                        return InkWell(
                          key: ValueKey<String>('mosaic-card-${s.session}'),
                          onTap: () => _openSession(s.session, pane: s.pane),
                          borderRadius: BorderRadius.circular(12),
                          child: Container(
                            padding: const EdgeInsets.all(12),
                            decoration: projectRowDecoration(
                              pal: pal,
                              active: active,
                              hovered: false,
                              mark: mark,
                              ptint: resolveProjectTint(s.session),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: <Widget>[
                                Row(
                                  children: <Widget>[
                                    ProjectAvatar(
                                      session: s.session,
                                      label: s.label,
                                      size: 26,
                                      active: active,
                                      working: mark == FeedMark.working,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        s.label,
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
                                    if (s.guardHealth.isWarn || s.guardHealth.isDanger || s.guardHealth.sleepActive)
                                      GuardHealthPill(health: s.guardHealth, compact: true, shieldSvg: true),
                                  ],
                                ),
                                const SizedBox(height: 6),
                                Row(
                                  children: <Widget>[
                                    Text(
                                      feedVerb(s),
                                      style: TextStyle(
                                        fontFamily: Orbita.mono,
                                        fontSize: 10,
                                        fontWeight: mark == FeedMark.waiting ? FontWeight.w700 : FontWeight.w500,
                                        color: mark == FeedMark.waiting ? pal.waiting : pal.dim,
                                      ),
                                    ),
                                    const Spacer(),
                                    if (mark == FeedMark.working)
                                      WorkClock(
                                        color: resolveProjectColor(s.session, pal),
                                        ringSize: 8,
                                        time: splitWorkFor(s, s.pane, now),
                                        stepped: true,
                                      )
                                    else
                                      Text(feedAgo(now, s.ts), style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint)),
                                  ],
                                ),
                                const SizedBox(height: 8),
                                Expanded(
                                  child: Text(
                                    quote.isNotEmpty ? quote : (s.prompt.isNotEmpty ? 'Tú: ${s.prompt}' : 'Sin actividad reciente.'),
                                    maxLines: 4,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, height: 1.38, color: pal.dim),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
            ),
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

    return Container(
      key: const ValueKey<String>('desktop-focus-shelf'),
      decoration: BoxDecoration(
        color: pal.panel,
        border: Border(left: BorderSide(color: pal.line, width: pal.isContrast ? 1.5 : 1)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Container(
            height: 36,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              color: pal.bar,
              border: Border(bottom: BorderSide(color: pal.line)),
            ),
            child: Row(
              children: <Widget>[
                Text(
                  'FOCO + REPISA',
                  style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, color: pal.dim),
                ),
                const Spacer(),
                IconButton(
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
                  Text(
                    'PANES EN ESTA SESIÓN',
                    style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, color: pal.faint),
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
                        child: Container(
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
                Text(
                  'TE ESPERA (${waiting.length})',
                  style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, color: pal.brand),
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
                        child: Container(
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
    );
  }

  /// Zone B — Pane / Split Sub-Tabs (`.cv-tabs`, shown ONLY when `panes.length > 1`):
  /// Top-rounded `28px` tabs (`radius: 8,8,0,0`, active merges seamlessly into `panel`)
  /// with status dot + colored motor badge + pane title + `20×20` `×`.
  Widget _buildPaneSubTabs(DesktopPalette pal, String session, List<PaneSummary> panes, String? activePane) {
    if (panes.length < 2) return const SizedBox.shrink();
    return Container(
      key: const ValueKey<String>('desktop-pane-subtabs'),
      padding: const EdgeInsets.fromLTRB(10, 5, 10, 0),
      decoration: BoxDecoration(
        color: pal.bar,
        border: Border(bottom: BorderSide(color: pal.line, width: pal.isContrast ? 1.5 : 1)),
      ),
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
                final String badgeText = motorLetters(p.agent);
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
                final String label =
                    '${i + 1} · $agentDisplay${p.accountLabel.isNotEmpty ? ' · ${p.accountLabel}' : ''}';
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
                return InkWell(
                  key: ValueKey<String>('desktop-subtab-${p.pane}'),
                  onTap: () => _openSession(session, pane: p.pane),
                  borderRadius: const BorderRadius.vertical(top: Radius.circular(8)),
                  child: Container(
                    constraints: const BoxConstraints(minHeight: 28, maxWidth: 320),
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: on ? pal.panel : (guardTone != null ? guardTone.withValues(alpha: 0.08) : Colors.transparent),
                      borderRadius: const BorderRadius.vertical(top: Radius.circular(8)),
                      border: on
                          // One color on the three sides: a rounded border
                          // with two visible colors asserts in debug and
                          // paints square corners in release.
                          ? Border(
                              top: BorderSide(color: guardTone ?? pal.line2),
                              left: BorderSide(color: guardTone ?? pal.line2),
                              right: BorderSide(color: guardTone ?? pal.line2),
                            )
                          : (guardTone != null
                              ? Border(top: BorderSide(color: guardTone.withValues(alpha: 0.65)))
                              : null),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Container(width: 6.5, height: 6.5, decoration: BoxDecoration(color: dot, shape: BoxShape.circle)),
                        const SizedBox(width: 6),
                        if (p.agent.isNotEmpty) ...<Widget>[
                          Container(
                            width: 15,
                            height: 15,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: mc.withValues(alpha: 0.22),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text(
                              badgeText,
                              style: TextStyle(
                                fontFamily: Orbita.mono,
                                fontSize: pal.isLight ? 10 : 8.5,
                                fontWeight: FontWeight.w800,
                                color: motorInk(pal, mc),
                                height: 1,
                              ),
                            ),
                          ),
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
                              fontWeight: on ? FontWeight.w600 : FontWeight.w500,
                              color: on ? pal.text : pal.dim,
                            ),
                          ),
                        ),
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
                        InkWell(
                          onTap: () => unawaited(_closeSplitPane(session, p.pane)),
                          borderRadius: BorderRadius.circular(4),
                          child: SizedBox(
                            width: 20,
                            height: 20,
                            child: Center(
                              child: Icon(Icons.close_rounded, size: 12, color: on ? pal.dim : pal.faint),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              }),
            ],
          ],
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
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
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

  Widget _buildSurface(DesktopPalette pal, String session, {required bool chat}) {
    final SessionSummary? e = _feed.entry(session);
    final String title = _tabs.find(session)?.label ?? e?.label ?? session;
    final String? activePane = savedPanes[session] ?? _shell.pane ?? e?.pane;
    final List<PaneSummary> panes = e?.paneList ?? const <PaneSummary>[];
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
      agent: activePaneSummary?.agent ?? (e == null ? '' : splitAgent(e, activePane)),
      model: (activePaneSummary != null && activePaneSummary.model.isNotEmpty) ? activePaneSummary.model : (e?.model ?? ''),
      account: activePaneSummary?.accountLabel ?? (e == null ? '' : splitAccount(e, activePane)),
      guardHealth: activeGuard,
    );

    if (!chat) {
      // One terminal attached to the tmux window: its native splits are the
      // split view. (A column per pane attached the whole window N times.)
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _buildPaneSubTabs(pal, session, panes, activePane),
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
    );

    // Always wrapped and keyed by session only: an alert coming, folding or
    // going away must not remount the chat (reload, lost scroll and focus).
    final Widget guardedChat = ContextGuardBanner(
      key: ValueKey<String>('desktop-guard:$session'),
      info: guardInfo,
      onActionDone: () {
        _feed.poke();
        _tabs.poke();
      },
      child: chatView,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _buildPaneSubTabs(pal, session, panes, activePane),
        PaneHeaderBar(
          session: session,
          sessionTitle: title,
          row: activePaneRow,
          guardHealth: activeGuard,
          // No × here: in chat the pane is closed from its sub-tab, the one
          // control for it (the header and the pane chips repeated it).
          onSplitHorizontal: () => unawaited(_splitActivePane(horizontal: true)),
          onSplitVertical: () => unawaited(_splitActivePane(horizontal: false)),
          onStartAiHere: _startAiHere,
          onOpenExtensions: _openExtensions,
          onActionDone: () {
            _feed.poke();
            _tabs.poke();
          },
        ),
        Expanded(child: guardedChat),
      ],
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
      return DecoratedBox(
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
        child: child,
      );
    }
    if (palette.isNeon) {
      return Stack(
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
// ZONE A — WORKSPACE TAB STRIP (ABOVE WORKSPACE ONLY, `rows` & `row` modes)
// ============================================================================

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
    required this.onStepTab,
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
  final ValueChanged<int> onStepTab;
  final VoidCallback onToggleCatchUp;
  final VoidCallback onToggleMode;
  final VoidCallback onNewSession;
  final VoidCallback onToggleRowsMode;
  final VoidCallback onCloseEmptyShells;
  final VoidCallback onToggleFocusShelf;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final double now = feed?.now ?? (DateTime.now().millisecondsSinceEpoch / 1000);
    final Map<String, SessionSummary> bySession = <String, SessionSummary>{
      for (final SessionSummary s in feed?.sessions ?? const <SessionSummary>[]) s.session: s,
    };

    Widget buildTabChip(TabEntry tab) {
      final SessionSummary? sum = bySession[tab.session];
      final FeedMark mark = sum == null ? FeedMark.none : feedMark(sum);
      final bool active = tab.session == activeSession;
      final String? activePane = sum == null ? null : (savedPanes[tab.session] ?? sum.pane);
      final String? workFor =
          sum != null && mark == FeedMark.working ? splitWorkFor(sum, activePane, now) : null;
      final String agent = sum == null ? '' : splitAgent(sum, activePane);
      final String model = modelLine(sum);
      final String account = sum == null ? '' : splitAccount(sum, activePane);
      return _SessionTabChip(
        tab: tab,
        mark: mark,
        active: active,
        rowsMode: rowsMode,
        agent: agent,
        model: model,
        account: account,
        workFor: workFor,
        aiControl: sum?.aiControl,
        onTap: () => onSelectTab(tab.session),
        onClose: tab.closable ? () => onCloseTab(tab) : null,
      );
    }

    // 6 exact 32×32 icon-only buttons in L→R order matching original `cc-app`:
    // 1. Ponerse al día  2. Terminal/Chat  3. + Nueva  4. ⊞ Varias filas  5. Cerrar shells vacíos  6. Foco + Repisa
    final Widget actionIcons = Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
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
          tooltip: chatMode ? 'Cambiar a Terminal (Ctrl+Shift+T)' : 'Cambiar a Chat (Ctrl+Shift+T)',
          active: !chatMode,
          onTap: onToggleMode,
        ),
        _StripIconBtn(
          key: const ValueKey<String>('desktop-top-new-tab'),
          icon: Icons.add_rounded,
          tooltip: 'Nueva sesión (Ctrl+Shift+N)',
          onTap: onNewSession,
        ),
        _StripIconBtn(
          key: const ValueKey<String>('desktop-tabs-layout-toggle'),
          icon: Icons.view_agenda_outlined,
          tooltip: rowsMode ? 'Una sola fila' : 'Varias filas',
          active: rowsMode,
          onTap: onToggleRowsMode,
        ),
        _StripIconBtn(
          key: const ValueKey<String>('desktop-close-empty-shells'),
          icon: Icons.cancel_presentation_outlined,
          tooltip: 'Cerrar terminales sin IA',
          onTap: onCloseEmptyShells,
        ),
        _StripIconBtn(
          key: const ValueKey<String>('desktop-top-focus'),
          icon: Icons.view_column_outlined,
          tooltip: 'Foco + Repisa (Ctrl+Shift+M)',
          active: focusShelfOpen,
          onTap: onToggleFocusShelf,
          last: true,
        ),
      ],
    );

    return Container(
      key: const ValueKey<String>('desktop-workspace-tabstrip'),
      decoration: BoxDecoration(
        color: pal.bar,
        border: Border(bottom: BorderSide(color: pal.line, width: pal.isContrast ? 1.5 : 1)),
      ),
      child: LayoutBuilder(
        builder: (BuildContext _, BoxConstraints outer) {
          // Estimate center tab area width (minus left toggle ~44px and right
          // actions ~232px, plus the ‹ › pair that shares their row in rows mode)
          final double centerW = (outer.maxWidth - (rowsMode ? 336 : 276)).clamp(160.0, 2400.0);
          final int cols = centerW >= 720 ? 4 : (centerW >= 480 ? 3 : 2);
          final int rowCount = tabs.isEmpty ? 1 : (tabs.length / cols).ceil();
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              // Left: [◫] sidebar toggle (36×40, plus ‹ in single-row mode)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                alignment: Alignment.topCenter,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Tooltip(
                      message: sidebarOpen ? 'Ocultar barra lateral (Ctrl+Shift+B)' : 'Mostrar barra lateral (Ctrl+Shift+B)',
                      child: InkWell(
                        key: const ValueKey<String>('desktop-toggle-sidebar'),
                        onTap: onToggleSidebar,
                        borderRadius: BorderRadius.circular(7),
                        child: SizedBox(
                          width: 36,
                          height: 36,
                          child: Icon(
                            Icons.view_sidebar_outlined,
                            size: 17,
                            color: sidebarOpen ? pal.dim : pal.brand,
                          ),
                        ),
                      ),
                    ),
                    if (!rowsMode)
                      Tooltip(
                        message: 'Pestaña anterior (Ctrl+Shift+Tab)',
                        child: InkWell(
                          key: const ValueKey<String>('desktop-tab-prev'),
                          onTap: () => onStepTab(-1),
                          borderRadius: BorderRadius.circular(6),
                          child: SizedBox(
                            width: 24,
                            height: 36,
                            child: Icon(Icons.chevron_left_rounded, size: 18, color: pal.dim),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              // Center: Open tabs in either `rows` (4-col homogeneous grid) or `row` (single-row scroll)
              Expanded(
                child: rowsMode
                    // Four rows at most (4×28 + gaps + padding = 136); more
                    // tabs scroll here instead of eating the terminal.
                    ? ConstrainedBox(
                        key: const ValueKey<String>('desktop-tab-rows'),
                        constraints: const BoxConstraints(maxHeight: 136),
                        child: SingleChildScrollView(
                        padding: const EdgeInsets.all(6),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            for (int r = 0; r < rowCount; r++) ...<Widget>[
                              if (r > 0) const SizedBox(height: 4),
                              Row(
                                children: <Widget>[
                                  for (int col = 0; col < cols; col++) ...<Widget>[
                                    if (col > 0) const SizedBox(width: 4),
                                    Expanded(
                                      child: (r * cols + col) < tabs.length
                                          ? buildTabChip(tabs[r * cols + col])
                                          : const SizedBox.shrink(),
                                    ),
                                  ],
                                ],
                              ),
                            ],
                          ],
                        ),
                        ),
                      )
                    : SizedBox(
                        height: 44,
                        child: ListView.builder(
                          scrollDirection: Axis.horizontal,
                          itemCount: tabs.length,
                          itemBuilder: (BuildContext _, int i) => buildTabChip(tabs[i]),
                        ),
                      ),
              ),
              if (!rowsMode)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
                  child: Tooltip(
                    message: 'Pestaña siguiente (Ctrl+Tab)',
                    child: InkWell(
                      key: const ValueKey<String>('desktop-tab-next'),
                      onTap: () => onStepTab(1),
                      borderRadius: BorderRadius.circular(6),
                      child: SizedBox(
                        width: 24,
                        height: 36,
                        child: Icon(Icons.chevron_right_rounded, size: 18, color: pal.dim),
                      ),
                    ),
                  ),
                ),
              // Right: `.actions` (border-left: 1px line, 6 icons + `< >` cycle buttons underneath in `rows` mode)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                decoration: BoxDecoration(
                  border: Border(left: BorderSide(color: pal.line, width: pal.isContrast ? 1.5 : 1)),
                ),
                // ‹ › sit on the icons' row: stacked under them they forced a
                // 74 px strip even with a single row of tabs.
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    actionIcons,
                    if (rowsMode) ...<Widget>[
                      const SizedBox(width: 4),
                      Tooltip(
                        message: 'Pestaña anterior (Ctrl+Shift+Tab)',
                        child: InkWell(
                          key: const ValueKey<String>('desktop-tab-prev'),
                          onTap: () => onStepTab(-1),
                          borderRadius: BorderRadius.circular(6),
                          child: SizedBox(
                            width: 28,
                            height: 28,
                            child: Icon(Icons.chevron_left_rounded, size: 17, color: pal.dim),
                          ),
                        ),
                      ),
                      Tooltip(
                        message: 'Pestaña siguiente (Ctrl+Tab)',
                        child: InkWell(
                          key: const ValueKey<String>('desktop-tab-next'),
                          onTap: () => onStepTab(1),
                          borderRadius: BorderRadius.circular(6),
                          child: SizedBox(
                            width: 28,
                            height: 28,
                            child: Icon(Icons.chevron_right_rounded, size: 17, color: pal.dim),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          );
        },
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
  final bool last;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(7),
        child: Container(
          width: 32,
          height: 32,
          margin: EdgeInsets.only(right: last ? 0 : 4),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active ? pal.brand.withValues(alpha: 0.14) : pal.panel,
            borderRadius: BorderRadius.circular(7),
            border: Border.all(
              color: active ? pal.brand.withValues(alpha: 0.55) : pal.line,
              width: pal.isContrast ? 1.4 : 1,
            ),
          ),
          child: Icon(icon, size: 15.5, color: active ? pal.brand : pal.dim),
        ),
      ),
    );
  }
}

class _SessionTabChip extends StatefulWidget {
  const _SessionTabChip({
    required this.tab,
    required this.mark,
    required this.active,
    required this.rowsMode,
    required this.agent,
    required this.model,
    required this.account,
    required this.onTap,
    this.workFor,
    this.aiControl,
    this.onClose,
  });

  final TabEntry tab;
  final FeedMark mark;
  final bool active;
  final bool rowsMode;
  final String agent;
  final String model;
  final String account;
  final String? workFor;
  final AiControlInfo? aiControl;
  final VoidCallback onTap;
  final VoidCallback? onClose;

  @override
  State<_SessionTabChip> createState() => _SessionTabChipState();
}

class _SessionTabChipState extends State<_SessionTabChip> {
  bool _hovered = false;

  @override
  void didUpdateWidget(_SessionTabChip old) {
    super.didUpdateWidget(old);
    // The multi-row grid scrolls past four rows: keep the tab that just
    // became active in view.
    if (widget.rowsMode && widget.active && !old.active) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) Scrollable.ensureVisible(context, alignment: 0.5);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final bool waiting = widget.mark == FeedMark.waiting;
    final bool unread = widget.mark == FeedMark.unread;
    final Color ink = waiting
        ? pal.onBrand
        : widget.active || unread
            ? pal.text
            : pal.dim;
    final Color metaInk = waiting ? pal.onBrand : pal.faint;
    final Widget? agMark = agentMark(widget.agent, size: 10);

    return ProjectIconsBuilder(
      builder: (BuildContext _, ProjectIcons? icons) {
        final Color? ptint = resolveProjectTint(widget.tab.session, icons: icons);
        final Color pc = resolveProjectColor(widget.tab.session, pal, icons: icons);

        return MouseRegion(
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() => _hovered = false),
          child: InkWell(
            key: ValueKey<String>('desktop-tab-${widget.tab.session}'),
            onTap: widget.onTap,
            borderRadius: widget.rowsMode ? BorderRadius.circular(8) : BorderRadius.zero,
            child: Container(
              height: widget.rowsMode ? 28 : 44,
              constraints: widget.rowsMode ? null : const BoxConstraints(minWidth: 140, maxWidth: 230),
              decoration: projectTabDecoration(
                pal: pal,
                active: widget.active,
                mark: widget.mark,
                ptint: ptint,
                rowsMode: widget.rowsMode,
                hovered: _hovered,
              ),
              child: Stack(
                alignment: Alignment.center,
                children: <Widget>[
                  Padding(
                    padding: EdgeInsets.symmetric(horizontal: widget.rowsMode ? 8 : 12),
                    child: LayoutBuilder(
                      builder: (BuildContext context, BoxConstraints box) {
                        // Narrow chips (multi-row grid, many tabs) drop the
                        // account, then the model, then the "IA" letters, so
                        // the fixed icons of the metadata block never get
                        // squeezed below their own width.
                        final bool hasAi = widget.aiControl != null;
                        final bool hasModel = widget.model.isNotEmpty;
                        final bool hasAccount = widget.account.isNotEmpty;
                        final double inner = box.maxWidth.isFinite ? box.maxWidth : 206;
                        final double fixedW = (widget.rowsMode ? 18 : 20) +
                            7 +
                            (hasAi ? 47 : 0) +
                            (widget.mark == FeedMark.working ? 52 : (unread ? 12 : 0)) +
                            (widget.onClose != null && _hovered ? 20 : 0);
                        // The metadata block is the flex-2 of a 3:2 split.
                        final double metaW = (inner - fixedW - 5) * 2 / 5;
                        final bool showModel = hasModel && metaW >= 30;
                        final bool showAccount = hasAccount && metaW >= (hasModel ? 56 : 30);
                        final bool aiIconOnly = hasAi && inner - fixedW < 64;
                        return Row(
                              children: <Widget>[
                                ProjectAvatar(
                                  session: widget.tab.session,
                                  label: widget.tab.label,
                                  size: widget.rowsMode ? 18 : 20,
                                  active: widget.active || waiting,
                                  working: widget.mark == FeedMark.working,
                                  hovered: _hovered,
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  flex: 3,
                                  child: Text(
                                    widget.tab.label,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontFamily: Orbita.sans,
                                      fontSize: 12,
                                      fontWeight: (widget.active || waiting || unread) ? FontWeight.w600 : FontWeight.w500,
                                      color: ink,
                                    ),
                                  ),
                                ),
                                if (widget.aiControl != null) ...<Widget>[
                                  const SizedBox(width: 4),
                                  AiControlBadge(
                                    key: ValueKey<String>('desktop-tab-ai-control-${widget.tab.session}'),
                                    tooltip: widget.aiControl!.tooltip,
                                    onBrandSurface: waiting,
                                    iconOnly: aiIconOnly,
                                  ),
                                ],
                                if (showModel || showAccount) ...<Widget>[
                                  const SizedBox(width: 4),
                                  Flexible(
                                    flex: 2,
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: <Widget>[
                                        if (showModel) ...<Widget>[
                                          if (agMark != null) ...<Widget>[
                                            agMark,
                                            const SizedBox(width: 4),
                                          ],
                                          Flexible(
                                            child: Text(
                                              widget.model,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: metaInk),
                                            ),
                                          ),
                                        ],
                                        if (showAccount) ...<Widget>[
                                          if (showModel) const SizedBox(width: 4),
                                          Icon(Icons.person_outline_rounded, size: 10, color: metaInk),
                                          const SizedBox(width: 2),
                                          Flexible(
                                            child: Text(
                                              widget.account,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: metaInk),
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                ],
                                if (widget.mark == FeedMark.working) ...<Widget>[
                                  const SizedBox(width: 6),
                                  WorkClock(
                                    color: waiting ? pal.onBrand : (widget.active ? pal.brand : pc),
                                    ringSize: 8.5,
                                    time: widget.workFor,
                                    stepped: true,
                                  ),
                                ] else if (unread) ...<Widget>[
                                  const SizedBox(width: 6),
                                  Container(
                                    width: 6,
                                    height: 6,
                                    decoration: BoxDecoration(color: pal.brand, shape: BoxShape.circle),
                                  ),
                                ],
                                if (widget.onClose != null && _hovered) ...<Widget>[
                                  const SizedBox(width: 4),
                                  InkWell(
                                    onTap: widget.onClose,
                                    borderRadius: BorderRadius.circular(4),
                                    child: Padding(
                                      padding: const EdgeInsets.all(2),
                                      child: Icon(Icons.close_rounded, size: 12, color: waiting ? pal.onBrand : pal.dim),
                                    ),
                                  ),
                                ],
                              ],
                            );
                      },
                    ),
                  ),
                  if (!widget.rowsMode && widget.active && !waiting)
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: Container(
                        height: 2,
                        color: ptint ?? pal.brand,
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _SidebarDragHandle extends StatefulWidget {
  const _SidebarDragHandle({required this.onDelta});

  final ValueChanged<double> onDelta;

  @override
  State<_SidebarDragHandle> createState() => _SidebarDragHandleState();
}

class _SidebarDragHandleState extends State<_SidebarDragHandle> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    return MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        key: const ValueKey<String>('desktop-sidebar-resizer'),
        behavior: HitTestBehavior.opaque,
        onHorizontalDragUpdate: (DragUpdateDetails d) => widget.onDelta(d.delta.dx),
        child: Container(
          width: 4,
          color: _hover ? pal.brand.withValues(alpha: 0.35) : Colors.transparent,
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
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        ValueListenableBuilder<bool>(
          valueListenable: connection.tokenRejected,
          builder: (BuildContext context, bool rejected, Widget? _) => rejected
              ? BannerStrip(
                  text: 'El servidor local rechazó ~/.claude/hooks/dash-token. Revisa que cc-dash esté activo.',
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
        OutboxIndicator(outbox: sl.get<Outbox>(), onOpen: onOpen),
      ],
    );
  }
}
