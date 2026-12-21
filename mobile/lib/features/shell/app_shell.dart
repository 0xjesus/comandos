import 'dart:async';

import 'package:flutter/material.dart';

import '../../app_navigator.dart';
import '../../core/api/api_errors.dart';
import '../../core/connection.dart';
import '../../core/locator.dart';
import '../../core/models/session_feed.dart';
import '../../core/outbox/outbox.dart';
import '../../core/polling/app_visibility.dart';
import '../../core/polling/connectivity_watch.dart';
import '../../ui/theme.dart';
import '../../ui/web_kit.dart';
import '../../ui/widgets/banner_strip.dart';
import '../../ui/widgets/outbox_indicator.dart';
import '../car/car_mode.dart';
import '../chat/pane_rows.dart';
import '../chat/session_view.dart';
import '../new_session/new_session.dart';
import '../notifications/context_limit_dialog.dart';
import '../projects/project_icons.dart';
import '../sessions/sections.dart';
import '../sessions/sessions_controller.dart';
import '../usage/usage_summary.dart';
import '../webpanel/web_panel.dart';
import 'catch_up.dart';
import 'nav_bar.dart';
import 'peek_card.dart';
import 'session_switcher.dart';
import 'shell_controller.dart';
import 'side_panel.dart';
import 'tabs_controller.dart';

/// The whole app once paired: a native copy of the ComandOS mobile web page.
///
/// ```
/// #app-navigation   [panel] [+]            [chat/terminal] [layers]
/// #tabbar           ( ⌂ local ) ( pagos ) ( tienda ) …
/// status strip      (token rejected / feed error / outbox; only when needed)
/// body              side panel (topbar, Sesiones | Consumos | servers, feed)
///                   or SessionView(session) in chat or terminal mode
/// ```
class AppShell extends StatefulWidget {
  const AppShell({super.key, this.store});

  /// Where the last session and mode survive a cold start (default:
  /// `<app support>/shell.json`).
  final ShellStore? store;

  static const String routeName = '/shell';

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> with RouteAware {
  late final ShellController _shell = ShellController(store: widget.store ?? FileShellStore());
  late final SessionsController _feed = SessionsController(sl.get<Connection>());
  late final TabsController _tabs = TabsController(sl.get<Connection>());
  final AppVisibility _appVisible = sl.get<AppVisibility>();
  final ProjectIcons? _icons = ProjectIcons.current;
  final GlobalKey _navKey = GlobalKey();
  final CatchUp _catchUp = CatchUp();
  Timer? _advance;
  bool _covered = false;
  String? _seenFor;
  final Set<String> _handledContextAlerts = <String>{};
  bool _contextDialogOpen = false;

  bool get _visible => _appVisible.value && !_covered;

  @override
  void initState() {
    super.initState();
    ShellController.current = _shell;
    _appVisible.addListener(_syncVisible);
    sl.maybe<ConnectivityWatch>()?.online.addListener(_onOnline);
    _shell.addListener(_onShell);
    _feed.addListener(_onFeed);
    _syncVisible();
    unawaited(_shell.restore());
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
    sl.maybe<ConnectivityWatch>()?.online.removeListener(_onOnline);
    _shell.removeListener(_onShell);
    _feed.removeListener(_onFeed);
    if (AppNavigator.visibleChat.value == _shell.active) AppNavigator.visibleChat.value = null;
    _feed.dispose();
    _tabs.dispose();
    // App-wide (bootstrap owns it): only stop asking.
    _icons?.setVisible(false);
    _shell.dispose();
    _advance?.cancel();
    _catchUp.dispose();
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
    _checkContextLimitAlerts();
  }

  void _syncVisible() {
    _feed.setVisible(_visible);
    _tabs.setVisible(_visible);
    _icons?.setVisible(_visible);
    _syncSeen(force: false);
  }

  void _onOnline() {
    if (sl.get<ConnectivityWatch>().online.value) {
      _feed.poke();
      _tabs.poke();
      _icons?.poke();
    }
  }

  void _onShell() {
    _syncSeen(force: true);
  }

  void _onFeed() {
    _syncSeen(force: false);
    _checkContextLimitAlerts();
  }

  void _checkContextLimitAlerts() {
    if (!mounted || !_visible || _contextDialogOpen) return;
    final List<ContextLimitAlert> alerts = _feed.feed?.contextAlerts ?? const <ContextLimitAlert>[];
    ContextLimitAlert? next;
    for (final ContextLimitAlert a in alerts) {
      if (!_handledContextAlerts.contains(a.key)) {
        next = a;
        break;
      }
    }
    if (next == null) return;
    _handledContextAlerts.add(next.key);
    _contextDialogOpen = true;
    unawaited(_presentContextLimitAlert(next));
  }

  Future<void> _presentContextLimitAlert(ContextLimitAlert alert) async {
    try {
      final ContextLimitChoice? choice = await showContextLimitDialog(context, alert: alert);
      if (choice == null || !mounted) return;
      final api = sl.get<Connection>().api;
      if (api == null) return;
      switch (choice) {
        case ContextLimitChoice.restartCleanWithHandoff:
          await api.handoffTerminate(session: alert.session, pane: alert.pane, reopen: true);
          if (mounted) showWebToast(context, 'Handoff guardado y sesión reiniciada limpia');
        case ContextLimitChoice.terminateWithHandoff:
          await api.handoffTerminate(session: alert.session, pane: alert.pane, reopen: false);
          if (mounted) showWebToast(context, 'Handoff guardado y agente terminado');
        case ContextLimitChoice.exitAndCloseTerminal:
          await api.exitPane(session: alert.session, pane: alert.pane, closeTerminal: true);
          if (mounted) showWebToast(context, 'Sesión terminada y terminal cerrada');
          _tabs.poke();
        case ContextLimitChoice.ignoreThisPrompt:
          await api.contextSnooze(session: alert.session, pane: alert.pane, mode: 'this_prompt');
          if (mounted) showWebToast(context, 'Ignorado solo este prompt · volverá en el siguiente');
      }
      _feed.poke();
    } catch (_) {
      if (mounted) showWebToast(context, 'No se pudo completar la acción de handoff', error: true);
    } finally {
      _contextDialogOpen = false;
      if (mounted) {
        scheduleMicrotask(_checkContextLimitAlerts);
      }
    }
  }

  /// The session on screen is «seen» (`POST /session-seen`, like the web's
  /// `viewed()` / `seen_visible()`), and notifications skip it.
  void _syncSeen({required bool force}) {
    final String? on = (!_shell.panelOpen && _visible) ? _shell.active : null;
    if (AppNavigator.visibleChat.value != on) AppNavigator.visibleChat.value = on;
    if (on == null) {
      _seenFor = null;
      return;
    }
    final bool fresh = _seenFor != on;
    _seenFor = on;
    _feed.markSeen(on, onlyIfNew: !(force && fresh));
  }

  // ---- actions ------------------------------------------------------------

  void _open(String session, {String? pane}) => _shell.open(session, pane: pane);

  Future<void> _newSession() async {
    final String? s = await showNewSession(context);
    if (s == null || !mounted) return;
    _tabs.poke();
    _feed.poke();
    _open(s);
  }

  // ---- «Ponerse al día» ------------------------------------------------------

  void _toggleCatchUp() {
    _advance?.cancel();
    if (_catchUp.on) {
      _catchUp.stop();
      showWebToast(context, 'Saliste de Ponerse al día');
      return;
    }
    if (!_catchUp.start(buildCatchUpDeck(_feed.feed))) {
      showWebToast(context, 'Nada pendiente: ningún split te espera');
      return;
    }
    if (!_shell.chatMode) _shell.toggleChat();
    _goCard(_catchUp.current!);
    showWebToast(context, '${_catchUp.deck.length} splits · «Siguiente», deslizar o enviar pasa al siguiente');
  }

  void _goCard(CatchUpCard c) {
    if (c.pane case final String pane) savePane(c.session, pane);
    _shell.open(c.session, pane: c.pane);
  }

  void _catchStep(int delta) {
    _advance?.cancel();
    final CatchUpCard? c = _catchUp.step(delta);
    if (c != null) {
      _goCard(c);
    } else if (mounted) {
      showWebToast(context, 'Listo: ya te pusiste al día');
    }
  }

  /// Sent or answered in «Ponerse al día»: on to the next split once the
  /// bubble had a moment on screen.
  void _onDone() {
    if (!_catchUp.on) return;
    _advance?.cancel();
    _advance = Timer(const Duration(milliseconds: 700), () {
      if (mounted) _catchStep(1);
    });
  }

  void _toggleChat() {
    if (!_shell.toggleChat()) showWebToast(context, 'Abre una sesión primero');
  }

  Future<void> _switcher() async {
    final String? s = await showSessionSwitcher(context);
    if (s == null || !mounted) return;
    _tabs.poke();
    _open(s);
  }

  /// ‹ › of cv-head: previous / next tab chip, wrapping around (chat_view.rs `step`).
  void _step(int delta) {
    final List<TabEntry> tabs = _tabs.tabs;
    if (tabs.isEmpty) return;
    final int at = tabs.indexWhere((TabEntry t) => t.session == _shell.active);
    final int next = ((at < 0 ? 0 : at) + delta) % tabs.length;
    _open(tabs[next < 0 ? next + tabs.length : next].session);
  }

  Future<void> _askClose(TabEntry tab) async {
    final bool? yes = await showDialog<bool>(
      context: context,
      barrierColor: const Color(0x8C000000),
      builder: (BuildContext ctx) => _CloseTabDialog(label: tab.label),
    );
    if (yes != true || !mounted) return;
    final bool ok = await _tabs.close(tab.session);
    if (!mounted) return;
    if (ok) {
      _shell.forget(tab.session);
    } else {
      showWebToast(context, 'No se pudo cerrar la pestaña', error: true);
    }
  }

  void _peek(String session) {
    final SessionSummary? e = _feed.entry(session);
    final double now = _feed.feed?.now ?? 0;
    if (e == null) return;
    final RenderBox? nav = _navKey.currentContext?.findRenderObject() as RenderBox?;
    final double top = nav == null ? 120 : nav.localToGlobal(Offset(0, nav.size.height)).dy + 6;
    unawaited(showPeekCard(context, entry: e, now: now, top: top, onOpen: () => _open(session, pane: e.pane)));
  }

  /// The split and model of the open session the phone talks to.
  String? _activeDetail() {
    final String? a = _shell.panelOpen ? null : _shell.active;
    if (a == null) return null;
    final SessionSummary? e = _feed.entry(a);
    return e == null ? null : splitLabel(e, savedPanes[a] ?? _shell.pane);
  }

  /// The account of that split (after the active chip's detail).
  String? _activeAccount() {
    final String? a = _shell.panelOpen ? null : _shell.active;
    if (a == null) return null;
    final SessionSummary? e = _feed.entry(a);
    return e == null ? null : splitAccount(e, savedPanes[a] ?? _shell.pane);
  }

  /// The tool of that split (the logo of the active chip).
  String? _activeAgent() {
    final String? a = _shell.panelOpen ? null : _shell.active;
    if (a == null) return null;
    final SessionSummary? e = _feed.entry(a);
    return e == null ? null : splitAgent(e, savedPanes[a] ?? _shell.pane);
  }

  // ---- build ----------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Orbita.bg,
      resizeToAvoidBottomInset: true,
      body: SafeArea(
        bottom: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Container(
              key: _navKey,
              color: Orbita.bg,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  ListenableBuilder(
                    listenable: Listenable.merge(<Listenable>[_shell, _catchUp]),
                    builder: (BuildContext context, Widget? _) => NavKeys(
                      panelOpen: _shell.panelOpen,
                      chatMode: _shell.chatMode,
                      onPanel: _shell.togglePanel,
                      onNew: _newSession,
                      onChat: _toggleChat,
                      onOpen: _switcher,
                      onCatchUp: _toggleCatchUp,
                      catchUpOn: _catchUp.on,
                      onCar: sl.maybe<CarMode>() == null
                          ? null
                          : () => unawaited(CarMode.open(context, session: _shell.active, pane: _shell.pane)),
                      onNews: () => openWebPanel(context, WebPanel.news),
                      onSettings: () => openWebPanel(context, WebPanel.settings),
                    ),
                  ),
                  ListenableBuilder(
                    listenable: Listenable.merge(<Listenable>[_tabs, _feed, _shell, panePicks]),
                    builder: (BuildContext context, Widget? _) => TabChips(
                      tabs: _tabs.tabs,
                      feed: _feed.feed,
                      active: _shell.panelOpen ? null : _shell.active,
                      activeDetail: _activeDetail(),
                      activeAccount: _activeAccount(),
                      activeAgent: _activeAgent(),
                      activePane: _shell.pane,
                      onTap: (String s) {
                        // Picking a tab by hand leaves the queue.
                        _advance?.cancel();
                        _catchUp.stop();
                        _open(s);
                      },
                      onClose: _askClose,
                      onLongPress: _peek,
                    ),
                  ),
                ],
              ),
            ),
            _StatusStrip(feed: _feed, onOpen: _open),
            Expanded(
              child: ListenableBuilder(
                listenable: _shell,
                builder: (BuildContext context, Widget? _) =>
                    _shell.panelOpen ? _panel() : _session(_shell.active!),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _panel() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Expanded(
          child: SidePanelBody(
            feed: _feed,
            chip: _shell.chip,
            usageTab: _shell.usageTab,
            active: _shell.active,
            onOpen: (SessionSummary e) => _open(e.session, pane: e.pane),
            onServers: () => openWebPanel(context, WebPanel.servers),
            usage: const UsageSummary(),
          ),
        ),
      ],
    );
  }

  Widget _session(String session) {
    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[_tabs, _feed, _catchUp, panePicks]),
      builder: (BuildContext context, Widget? _) {
        final SessionSummary? e = _feed.entry(session);
        final String title = _tabs.find(session)?.label ?? e?.label ?? session;
        final String model = modelLine(e);
        final bool queue = _catchUp.on;
        final String? split = queue && e != null ? splitLabel(e, savedPanes[session]) : null;
        return SessionView(
          key: ValueKey<String>('sv:$session'),
          session: session,
          title: title,
          agent: e == null ? '' : splitAgent(e, savedPanes[session] ?? _shell.pane),
          account: e == null ? '' : splitAccount(e, savedPanes[session] ?? _shell.pane),
          guardHealth: e == null ? const GuardHealth() : splitGuardHealth(e, savedPanes[session] ?? _shell.pane),
          subtitle: queue
              ? <String>['Al día ${_catchUp.position}', ?split].join(' · ')
              : (model.isEmpty ? null : model),
          terminal: !_shell.chatMode,
          onPrev: () => queue ? _catchStep(-1) : _step(-1),
          onNext: () => queue ? _catchStep(1) : _step(1),
          onDone: _onDone,
          queue: queue ? _catchUp.bar(title, split) : null,
        );
      },
    );
  }
}

/// Token rejected, feed unreachable (after it loaded once) and the outbox, each a
/// thin `.alert`-like strip under the tabs; nothing when all is well.
class _StatusStrip extends StatelessWidget {
  const _StatusStrip({required this.feed, required this.onOpen});

  final SessionsController feed;
  final void Function(String session) onOpen;

  @override
  Widget build(BuildContext context) {
    final Connection connection = sl.get<Connection>();
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        ValueListenableBuilder<bool>(
          valueListenable: connection.tokenRejected,
          builder: (BuildContext context, bool rejected, Widget? _) => rejected
              ? const BannerStrip(
                  text: 'Tu equipo rechazó el token. Vuelve a vincular en Ajustes.',
                  onTap: AppNavigator.openSettings,
                )
              : const SizedBox.shrink(),
        ),
        ListenableBuilder(
          listenable: feed,
          builder: (BuildContext context, Widget? _) {
            final ApiException? e = feed.error;
            if (e == null || !feed.loadedOnce || e is UnauthorizedException) return const SizedBox.shrink();
            return BannerStrip(text: e.userMessage, color: Orbita.waiting, onTap: feed.refresh);
          },
        ),
        _ContextWarningBanner(feed: feed),
        OutboxIndicator(outbox: sl.get<Outbox>(), onOpen: onOpen),
      ],
    );
  }
}

/// Persistent preventive banner shown at the top of the shell whenever any
/// session has `>= 120k` tokens (amber) or `>= 200k` tokens (red, including
/// after ignoring 1 prompt), with a 1-tap «Handoff ya» action.
class _ContextWarningBanner extends StatefulWidget {
  const _ContextWarningBanner({required this.feed});

  final SessionsController feed;

  @override
  State<_ContextWarningBanner> createState() => _ContextWarningBannerState();
}

class _ContextWarningBannerState extends State<_ContextWarningBanner> {
  bool _busy = false;
  String? _confirmCloseKey;
  Timer? _confirmResetTimer;

  @override
  void dispose() {
    _confirmResetTimer?.cancel();
    super.dispose();
  }

  void _disarmConfirm() {
    _confirmResetTimer?.cancel();
    _confirmResetTimer = null;
    if (_confirmCloseKey != null) {
      setState(() => _confirmCloseKey = null);
    }
  }

  Future<void> _runHandoff(ContextLimitAlert warning) async {
    if (_busy) return;
    _disarmConfirm();
    final api = sl.get<Connection>().api;
    if (api == null) return;
    setState(() => _busy = true);
    try {
      await api.handoffTerminate(session: warning.session, pane: warning.pane, reopen: true);
      if (mounted) {
        showWebToast(context, 'Handoff guardado y sesión reiniciada limpia');
        widget.feed.poke();
      }
    } catch (_) {
      if (mounted) showWebToast(context, 'No se pudo completar el handoff', error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _runExitPane(ContextLimitAlert warning, {required bool closeTerminal}) async {
    if (_busy) return;
    _disarmConfirm();
    final api = sl.get<Connection>().api;
    if (api == null) return;
    setState(() => _busy = true);
    try {
      await api.exitPane(session: warning.session, pane: warning.pane, closeTerminal: closeTerminal);
      if (mounted) {
        showWebToast(
          context,
          closeTerminal ? 'Sesión terminada y terminal cerrada' : 'Sesión terminada · terminal libre',
        );
        widget.feed.poke();
      }
    } catch (_) {
      if (mounted) {
        showWebToast(
          context,
          closeTerminal ? 'No se pudo cerrar la terminal' : 'No se pudo terminar la sesión',
          error: true,
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _onTapCloseTerminal(ContextLimitAlert warning) {
    final String key = '${warning.session}|${warning.pane}';
    if (_confirmCloseKey == key) {
      unawaited(_runExitPane(warning, closeTerminal: true));
      return;
    }
    setState(() => _confirmCloseKey = key);
    _confirmResetTimer?.cancel();
    _confirmResetTimer = Timer(const Duration(seconds: 5), () {
      if (mounted) setState(() => _confirmCloseKey = null);
    });
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.feed,
      builder: (BuildContext context, Widget? _) {
        final List<ContextLimitAlert> warnings =
            widget.feed.feed?.contextWarnings ?? const <ContextLimitAlert>[];
        if (warnings.isEmpty) return const SizedBox.shrink();
        final ContextLimitAlert top = warnings.first;
        final bool urgent = top.isHighOrCritical;
        final Color accent = urgent ? Orbita.err : Orbita.waiting;
        final int tokK = top.tokens ~/ 1000;
        final double mult = top.effectiveMultiplier;
        final String extra = warnings.length > 1 ? ' (+${warnings.length - 1})' : '';
        final String msg = urgent
            ? '${top.project} · ${tokK}k tok (~${mult.toStringAsFixed(1)}×)$extra · volverá en tu próximo prompt'
            : '${top.project} · ${tokK}k tok (~${mult.toStringAsFixed(1)}×)$extra · haz Handoff antes de 200k';
        final bool armed = _confirmCloseKey == '${top.session}|${top.pane}';
        return Container(
          key: const ValueKey<String>('ctx-warning-banner'),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(
            color: accent.withValues(alpha: 0.14),
            border: Border(bottom: BorderSide(color: accent, width: 1.5)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(
                msg,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: Orbita.mono,
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: accent,
                ),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: <Widget>[
                  WebButton(
                    key: const ValueKey<String>('ctx-warning-handoff'),
                    radius: 7,
                    lip: 1,
                    minHeight: 30,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    face: accent,
                    ink: Orbita.bg,
                    onTap: _busy ? null : () => unawaited(_runHandoff(top)),
                    child: Text(
                      _busy ? '…' : 'Handoff ya',
                      style: const TextStyle(
                        fontFamily: Orbita.mono,
                        fontSize: 10.5,
                        fontWeight: FontWeight.w800,
                        color: Orbita.bg,
                      ),
                    ),
                  ),
                  WebButton(
                    key: const ValueKey<String>('ctx-warning-exit'),
                    radius: 7,
                    lip: 1,
                    minHeight: 30,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    face: Orbita.panel,
                    ink: Orbita.text,
                    onTap: _busy ? null : () => unawaited(_runExitPane(top, closeTerminal: false)),
                    child: const Text(
                      'Terminar sesión',
                      style: TextStyle(
                        fontFamily: Orbita.mono,
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                        color: Orbita.text,
                      ),
                    ),
                  ),
                  WebButton(
                    key: const ValueKey<String>('ctx-warning-exit-close'),
                    radius: 7,
                    lip: 1,
                    minHeight: 30,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    face: armed ? Orbita.err : Orbita.panel,
                    ink: armed ? Orbita.bg : Orbita.err,
                    onTap: _busy ? null : () => _onTapCloseTerminal(top),
                    child: Text(
                      armed ? '¿Cerrar terminal? Confirmar' : 'Terminar sesión y cerrar terminal',
                      style: TextStyle(
                        fontFamily: Orbita.mono,
                        fontSize: 10.5,
                        fontWeight: armed ? FontWeight.w800 : FontWeight.w700,
                        color: armed ? Orbita.bg : Orbita.err,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

/// The web's `#tabclose` modal: «¿Cerrar la pestaña «X»?», Cancelar / Cerrar pestaña.
class _CloseTabDialog extends StatelessWidget {
  const _CloseTabDialog({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: const Alignment(0, -.7),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Material(
          type: MaterialType.transparency,
          child: Container(
            constraints: const BoxConstraints(maxWidth: 430),
            padding: const EdgeInsets.fromLTRB(24, 24, 24, 22),
            decoration: BoxDecoration(
              color: Orbita.panel2,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: Orbita.line),
              boxShadow: const <BoxShadow>[BoxShadow(color: Color(0x66000000), blurRadius: 60, offset: Offset(0, 20))],
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Container(
                  padding: const EdgeInsets.only(bottom: 10),
                  margin: const EdgeInsets.only(bottom: 6),
                  decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: Orbita.line))),
                  child: Text(
                    '¿Cerrar la pestaña «$label»?'.toUpperCase(),
                    style: const TextStyle(
                      fontFamily: Orbita.mono,
                      fontSize: 10,
                      letterSpacing: 2.4,
                      fontWeight: FontWeight.w600,
                      color: Orbita.faint,
                    ),
                  ),
                ),
                const Text(
                  'La sesión tmux sigue viva; puedes recuperarla en Recientes. Se cierra aquí y en el escritorio.',
                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, height: 1.55, color: Orbita.faint),
                ),
                const SizedBox(height: 14),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: <Widget>[
                    WebButton(
                      radius: 6,
                      lip: 2,
                      face: Orbita.panel,
                      onTap: () => Navigator.of(context).pop(false),
                      child: const Text('Cancelar', style: TextStyle(fontFamily: Orbita.mono, fontSize: 11)),
                    ),
                    const SizedBox(width: 8),
                    WebButton(
                      key: const ValueKey<String>('tabclose-yes'),
                      radius: 6,
                      lip: 2,
                      face: Orbita.panel,
                      ink: Orbita.waiting,
                      onTap: () => Navigator.of(context).pop(true),
                      child: const Text('Cerrar pestaña', style: TextStyle(fontFamily: Orbita.mono, fontSize: 11)),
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
}
