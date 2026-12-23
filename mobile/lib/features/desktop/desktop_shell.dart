import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_navigator.dart';
import '../../core/api/api_errors.dart';
import '../../core/connection.dart';
import '../../core/locator.dart';
import '../../core/models/session_feed.dart';
import '../../core/outbox/outbox.dart';
import '../../core/polling/app_visibility.dart';
import '../../ui/palettes.dart';
import '../../ui/theme.dart';
import '../../ui/widgets/banner_strip.dart';
import '../../ui/widgets/outbox_indicator.dart';
import '../chat/pane_rows.dart';
import '../chat/session_view.dart';
import '../new_session/new_session.dart';
import '../projects/project_icons.dart';
import '../sessions/feed_row.dart';
import '../sessions/sections.dart';
import '../sessions/sessions_controller.dart';
import '../shell/shell_controller.dart';
import '../shell/tabs_controller.dart';
import 'desktop_sidebar.dart';
import 'native_terminal_pane.dart';

/// Desktop-grade responsive shell for Linux, macOS, and Windows.
/// 100% pure Flutter/GPU — zero WebView/WebKit anywhere.
class DesktopShell extends StatefulWidget {
  const DesktopShell({
    super.key,
    this.store,
    this.ptyStarter,
  });

  static const String routeName = '/desktop-shell';

  final ShellStore? store;

  /// Optional test hook passed through to [NativeTerminalPane].
  final DesktopPtyStarter? ptyStarter;

  @override
  State<DesktopShell> createState() => _DesktopShellState();
}

class _DesktopShellState extends State<DesktopShell> with RouteAware {
  late final ShellController _shell = ShellController(store: widget.store ?? FileShellStore());
  late final SessionsController _feed = SessionsController(sl.get<Connection>());
  late final TabsController _tabs = TabsController(sl.get<Connection>());
  final AppVisibility _appVisible = sl.get<AppVisibility>();
  final ProjectIcons? _icons = ProjectIcons.current;

  DesktopSidebarTab _sidebarTab = DesktopSidebarTab.sesiones;
  bool _sidebarOpen = true;
  double _sidebarWidth = 320;
  bool _covered = false;
  String? _seenFor;

  bool get _visible => _appVisible.value && !_covered;

  @override
  void initState() {
    super.initState();
    ShellController.current = _shell;
    _appVisible.addListener(_syncVisible);
    _shell.addListener(_onShell);
    _feed.addListener(_onFeed);
    _tabs.addListener(_onTabs);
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
    _shell.removeListener(_onShell);
    _feed.removeListener(_onFeed);
    _tabs.removeListener(_onTabs);
    if (AppNavigator.visibleChat.value == _shell.active) AppNavigator.visibleChat.value = null;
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

  /// On first desktop launch with no stored session yet, focus the first live
  /// tab (e.g. `local`) automatically so the main pane is immediately useful.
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
    final String? on = _visible ? _shell.active : null;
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

  Future<void> _newSession() async {
    final String? s = await showNewSession(context);
    if (s == null || !mounted) return;
    _tabs.poke();
    _feed.poke();
    _openSession(s);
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
          style: TextStyle(fontFamily: Orbita.sans, fontSize: 15, fontWeight: FontWeight.w700, color: pal.text),
        ),
        content: Text(
          'La sesión tmux sigue viva en segundo plano; solo se cierra la pestaña.',
          style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, color: pal.dim),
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
      _shell.forget(tab.session);
      _autoSelectInitialSession();
    } else {
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('No se pudo cerrar la pestaña')));
    }
  }

  void _stepTab(int delta) {
    final List<TabEntry> tabs = _tabs.tabs;
    if (tabs.isEmpty) return;
    final int at = tabs.indexWhere((TabEntry t) => t.session == _shell.active);
    final int next = ((at < 0 ? 0 : at) + delta) % tabs.length;
    _openSession(tabs[next < 0 ? next + tabs.length : next].session);
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final Map<ShortcutActivator, VoidCallback> shortcuts = <ShortcutActivator, VoidCallback>{
      const SingleActivator(LogicalKeyboardKey.keyB, control: true): () =>
          setState(() => _sidebarOpen = !_sidebarOpen),
      const SingleActivator(LogicalKeyboardKey.keyT, control: true, shift: true): () =>
          _setMode(chat: !_shell.chatMode),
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

    return CallbackShortcuts(
      bindings: shortcuts,
      child: Scaffold(
        backgroundColor: pal.bg,
        body: _PaletteCanvas(
          palette: pal,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              ListenableBuilder(
                listenable: Listenable.merge(<Listenable>[_tabs, _feed, _shell]),
                builder: (BuildContext context, Widget? _) => _DesktopTopBar(
                  sidebarOpen: _sidebarOpen,
                  onToggleSidebar: () => setState(() => _sidebarOpen = !_sidebarOpen),
                  tabs: _tabs.tabs,
                  feed: _feed.feed,
                  connected: _feed.loadedOnce && _feed.error == null,
                  activeSession: _shell.active,
                  chatMode: _shell.chatMode,
                  onSelectTab: (String s) => _openSession(s),
                  onCloseTab: _closeTab,
                  onNewSession: _newSession,
                  onSetMode: (bool chat) => _setMode(chat: chat),
                ),
              ),
              _DesktopStatusStrip(feed: _feed, onOpen: _openSession),
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    if (_sidebarOpen) ...<Widget>[
                      SizedBox(
                        width: _sidebarWidth,
                        child: ListenableBuilder(
                          listenable: _shell,
                          builder: (BuildContext context, Widget? _) => DesktopSidebar(
                            feed: _feed,
                            activeSession: _shell.active,
                            activePane: _shell.pane ?? savedPanes[_shell.active ?? ''],
                            tab: _sidebarTab,
                            onTabChanged: (DesktopSidebarTab t) => setState(() => _sidebarTab = t),
                            onSelectSession: (SessionSummary e) => _openSession(e.session, pane: e.pane),
                            onOpenSshSession: (String session, {String? note}) {
                              _tabs.poke();
                              _feed.poke();
                              _openSession(session, forceTerminal: true);
                              if (note != null && note.isNotEmpty && mounted) {
                                ScaffoldMessenger.maybeOf(context)
                                  ?..hideCurrentSnackBar()
                                  ..showSnackBar(SnackBar(content: Text(note)));
                              }
                            },
                            onNewSession: _newSession,
                          ),
                        ),
                      ),
                      _SidebarDragHandle(
                        onDelta: (double dx) {
                          setState(() {
                            _sidebarWidth = (_sidebarWidth + dx).clamp(240.0, 520.0);
                          });
                        },
                      ),
                    ],
                    Expanded(
                      child: ListenableBuilder(
                        listenable: Listenable.merge(<Listenable>[_shell, _tabs, _feed, panePicks]),
                        builder: (BuildContext context, Widget? _) => _buildWorkspace(pal),
                      ),
                    ),
                  ],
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
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(Icons.terminal_rounded, size: 42, color: pal.faint),
            const SizedBox(height: 12),
            Text(
              'Selecciona una sesión en la barra lateral o crea una nueva.',
              style: TextStyle(fontFamily: Orbita.sans, fontSize: 13.5, color: pal.dim),
            ),
            const SizedBox(height: 14),
            OutlinedButton.icon(
              onPressed: _newSession,
              icon: Icon(Icons.add_rounded, size: 16, color: pal.brand),
              label: Text('Nueva sesión', style: TextStyle(color: pal.text)),
            ),
          ],
        ),
      );
    }

    final SessionSummary? e = _feed.entry(session);
    final String title = _tabs.find(session)?.label ?? e?.label ?? session;
    final String? activePane = savedPanes[session] ?? _shell.pane ?? e?.pane;

    if (!_shell.chatMode) {
      return NativeTerminalPane(
        key: ValueKey<String>('desktop-term:$session'),
        session: session,
        pane: activePane,
        label: title,
        ptyStarter: widget.ptyStarter,
      );
    }

    final String model = modelLine(e);
    final Widget chat = SessionView(
      key: ValueKey<String>('desktop-sv:$session'),
      session: session,
      title: title,
      agent: e == null ? '' : splitAgent(e, activePane),
      account: e == null ? '' : splitAccount(e, activePane),
      guardHealth: e == null ? const GuardHealth() : splitGuardHealth(e, activePane),
      contextAlerts: _feed.feed?.contextAlerts ?? const <ContextLimitAlert>[],
      contextWarnings: _feed.feed?.contextWarnings ?? const <ContextLimitAlert>[],
      onGuardActionDone: () {
        _feed.poke();
        _tabs.poke();
      },
      subtitle: model.isEmpty ? null : model,
      terminal: false,
      desktopPalette: pal,
      terminalBuilder: (BuildContext _, String s, String? p, String t) => NativeTerminalPane(
        session: s,
        pane: p,
        label: t,
        ptyStarter: widget.ptyStarter,
      ),
      onPrev: () => _stepTab(-1),
      onNext: () => _stepTab(1),
    );

    if (pal.isLight) {
      // Frame the dark-ink chat canvas cleanly inside Día Mineral's slate chrome
      // so every Markdown code block, AskCard and badge remains high-contrast.
      return Container(
        color: pal.bg,
        padding: const EdgeInsets.all(8),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: DecoratedBox(
            decoration: BoxDecoration(
              border: Border.all(color: pal.line),
              borderRadius: BorderRadius.circular(10),
            ),
            child: chat,
          ),
        ),
      );
    }

    return chat;
  }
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
// TOP BAR (Brand, Session Tabs, Chat/Terminal Toggle, "Paletitas" Switcher)
// ============================================================================

class _DesktopTopBar extends StatelessWidget {
  const _DesktopTopBar({
    required this.sidebarOpen,
    required this.onToggleSidebar,
    required this.tabs,
    required this.feed,
    required this.connected,
    required this.activeSession,
    required this.chatMode,
    required this.onSelectTab,
    required this.onCloseTab,
    required this.onNewSession,
    required this.onSetMode,
  });

  final bool sidebarOpen;
  final VoidCallback onToggleSidebar;
  final List<TabEntry> tabs;
  final SessionFeed? feed;
  final bool connected;
  final String? activeSession;
  final bool chatMode;
  final ValueChanged<String> onSelectTab;
  final ValueChanged<TabEntry> onCloseTab;
  final VoidCallback onNewSession;
  final ValueChanged<bool> onSetMode;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final Map<String, SessionSummary> bySession = <String, SessionSummary>{
      for (final SessionSummary s in feed?.sessions ?? const <SessionSummary>[]) s.session: s,
    };

    return Container(
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: pal.bar,
        border: Border(bottom: BorderSide(color: pal.line, width: pal.isContrast ? 1.5 : 1)),
      ),
      child: Row(
        children: <Widget>[
          Tooltip(
            message: sidebarOpen ? 'Ocultar barra lateral (Ctrl+B)' : 'Mostrar barra lateral (Ctrl+B)',
            child: InkWell(
              key: const ValueKey<String>('desktop-toggle-sidebar'),
              onTap: onToggleSidebar,
              borderRadius: BorderRadius.circular(7),
              child: Container(
                width: 30,
                height: 30,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: sidebarOpen ? pal.brand.withValues(alpha: 0.14) : Colors.transparent,
                  borderRadius: BorderRadius.circular(7),
                  border: Border.all(color: sidebarOpen ? pal.brand.withValues(alpha: 0.45) : pal.line),
                ),
                child: Icon(
                  Icons.view_sidebar_outlined,
                  size: 16,
                  color: sidebarOpen ? pal.brand : pal.dim,
                ),
              ),
            ),
          ),
          const SizedBox(width: 10),
          // Brand wordmark + connection dot
          Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text.rich(
                TextSpan(
                  children: <InlineSpan>[
                    TextSpan(text: 'COMAND', style: TextStyle(color: pal.text)),
                    TextSpan(text: 'OS', style: TextStyle(color: pal.brand)),
                  ],
                ),
                style: const TextStyle(
                  fontFamily: Orbita.mono,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 1.8,
                ),
              ),
              const SizedBox(width: 7),
              Tooltip(
                message: connected ? 'Conectado a 127.0.0.1:4777' : 'Conectando a 127.0.0.1:4777…',
                child: Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    color: connected ? pal.done : pal.waiting,
                    shape: BoxShape.circle,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(width: 12),
          Container(width: 1, height: 20, color: pal.line),
          const SizedBox(width: 8),
          // Top session tabs
          Expanded(
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: tabs.length + 1,
              separatorBuilder: (_, _) => const SizedBox(width: 4),
              itemBuilder: (BuildContext context, int i) {
                if (i == tabs.length) {
                  return Center(
                    child: Tooltip(
                      message: 'Nueva sesión',
                      child: InkWell(
                        key: const ValueKey<String>('desktop-top-new-tab'),
                        onTap: onNewSession,
                        borderRadius: BorderRadius.circular(7),
                        child: Container(
                          width: 28,
                          height: 28,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(7),
                            border: Border.all(color: pal.line),
                          ),
                          child: Icon(Icons.add_rounded, size: 15, color: pal.dim),
                        ),
                      ),
                    ),
                  );
                }
                final TabEntry tab = tabs[i];
                final SessionSummary? sum = bySession[tab.session];
                final FeedMark mark = sum == null ? FeedMark.none : feedMark(sum);
                final bool active = tab.session == activeSession;
                return Center(
                  child: _SessionTabChip(
                    tab: tab,
                    mark: mark,
                    active: active,
                    onTap: () => onSelectTab(tab.session),
                    onClose: tab.closable ? () => onCloseTab(tab) : null,
                  ),
                );
              },
            ),
          ),
          const SizedBox(width: 10),
          // Chat / Terminal segmented mode switcher
          Container(
            padding: const EdgeInsets.all(2),
            decoration: BoxDecoration(
              color: pal.panel,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: pal.line, width: pal.isContrast ? 1.5 : 1),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                _ModeSegment(
                  key: const ValueKey<String>('desktop-mode-chat'),
                  icon: Icons.chat_bubble_outline_rounded,
                  label: 'Chat',
                  active: chatMode,
                  onTap: () => onSetMode(true),
                ),
                _ModeSegment(
                  key: const ValueKey<String>('desktop-mode-terminal'),
                  icon: Icons.terminal_rounded,
                  label: 'Terminal',
                  active: !chatMode,
                  onTap: () => onSetMode(false),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          // Theme / Palette switcher ("Paletitas")
          const _PaletteSwitcherButton(),
        ],
      ),
    );
  }
}

class _SessionTabChip extends StatelessWidget {
  const _SessionTabChip({
    required this.tab,
    required this.mark,
    required this.active,
    required this.onTap,
    this.onClose,
  });

  final TabEntry tab;
  final FeedMark mark;
  final bool active;
  final VoidCallback onTap;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    return InkWell(
      key: ValueKey<String>('desktop-tab-${tab.session}'),
      onTap: onTap,
      borderRadius: BorderRadius.circular(7),
      child: Container(
        height: 30,
        constraints: const BoxConstraints(maxWidth: 190),
        decoration: BoxDecoration(
          color: active ? pal.panel2 : Colors.transparent,
          borderRadius: BorderRadius.circular(7),
          border: Border.all(
            color: active ? (pal.isContrast ? pal.brand : pal.line) : Colors.transparent,
            width: pal.isContrast && active ? 1.5 : 1,
          ),
        ),
        child: Stack(
          alignment: Alignment.center,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 9),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  if (mark == FeedMark.working)
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: WorkRing(size: 8, color: pal.working),
                    )
                  else if (mark == FeedMark.waiting || mark == FeedMark.unread)
                    Container(
                      width: 6,
                      height: 6,
                      margin: const EdgeInsets.only(right: 6),
                      decoration: BoxDecoration(
                        color: mark == FeedMark.waiting ? pal.waiting : pal.brand,
                        shape: BoxShape.circle,
                      ),
                    ),
                  Flexible(
                    child: Text(
                      tab.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: Orbita.sans,
                        fontSize: 12,
                        fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                        color: active ? pal.text : pal.dim,
                      ),
                    ),
                  ),
                  if (onClose != null) ...<Widget>[
                    const SizedBox(width: 5),
                    InkWell(
                      onTap: onClose,
                      borderRadius: BorderRadius.circular(4),
                      child: Padding(
                        padding: const EdgeInsets.all(2),
                        child: Icon(Icons.close_rounded, size: 12, color: pal.faint),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (active)
              Positioned(
                left: 6,
                right: 6,
                bottom: 0,
                child: Container(
                  height: 2,
                  decoration: BoxDecoration(
                    color: pal.brand,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _ModeSegment extends StatelessWidget {
  const _ModeSegment({
    super.key,
    required this.icon,
    required this.label,
    required this.active,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(6),
      child: Container(
        height: 26,
        padding: const EdgeInsets.symmetric(horizontal: 9),
        decoration: BoxDecoration(
          color: active ? pal.brand : Colors.transparent,
          borderRadius: BorderRadius.circular(6),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(icon, size: 13.5, color: active ? pal.onBrand : pal.dim),
            const SizedBox(width: 5),
            Text(
              label,
              style: TextStyle(
                fontFamily: Orbita.mono,
                fontSize: 11,
                fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                color: active ? pal.onBrand : pal.dim,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Top-bar "Paletitas" theme switcher covering all 8 ComandOS palettes:
/// Noche, Día Mineral, Cálido, Termius, Bruno, Superglass, Neon, Contraste.
class _PaletteSwitcherButton extends StatelessWidget {
  const _PaletteSwitcherButton();

  @override
  Widget build(BuildContext context) {
    final DesktopPalette current = DesktopPalette.of(context);
    return PopupMenuButton<DesktopPalette>(
      key: const ValueKey<String>('desktop-palette-switcher'),
      tooltip: 'Paletas de color (${current.label})',
      color: current.panel2,
      elevation: current.isContrast ? 0 : 8,
      offset: const Offset(0, 38),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(11),
        side: BorderSide(color: current.line2, width: current.isContrast ? 1.5 : 1),
      ),
      onSelected: DesktopPaletteController.instance.select,
      itemBuilder: (BuildContext ctx) => <PopupMenuEntry<DesktopPalette>>[
        for (final DesktopPalette p in DesktopPalette.all)
          PopupMenuItem<DesktopPalette>(
            key: ValueKey<String>('desktop-palette-opt-${p.id}'),
            value: p,
            height: 44,
            child: Row(
              children: <Widget>[
                _SwatchDots(colors: p.swatches, border: current.line2),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        p.label,
                        style: TextStyle(
                          fontFamily: Orbita.sans,
                          fontSize: 12.5,
                          fontWeight: p.id == current.id ? FontWeight.w700 : FontWeight.w500,
                          color: p.id == current.id ? current.brand : current.text,
                        ),
                      ),
                      Text(
                        p.desc,
                        style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: current.faint),
                      ),
                    ],
                  ),
                ),
                if (p.id == current.id)
                  Icon(Icons.check_rounded, size: 15, color: current.brand),
              ],
            ),
          ),
      ],
      child: Container(
        height: 30,
        padding: const EdgeInsets.symmetric(horizontal: 9),
        decoration: BoxDecoration(
          color: current.panel,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: current.line, width: current.isContrast ? 1.5 : 1),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            _SwatchDots(colors: current.swatches, border: current.line2),
            const SizedBox(width: 7),
            Text(
              current.label,
              style: TextStyle(
                fontFamily: Orbita.mono,
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: current.text,
              ),
            ),
            const SizedBox(width: 3),
            Icon(Icons.keyboard_arrow_down_rounded, size: 15, color: current.dim),
          ],
        ),
      ),
    );
  }
}

class _SwatchDots extends StatelessWidget {
  const _SwatchDots({required this.colors, required this.border});

  final List<Color> colors;
  final Color border;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (int i = 0; i < colors.length; i++)
          Container(
            width: 9,
            height: 9,
            margin: EdgeInsets.only(left: i == 0 ? 0 : 2),
            decoration: BoxDecoration(
              color: colors[i],
              shape: BoxShape.circle,
              border: Border.all(color: border.withValues(alpha: 0.7), width: 0.8),
            ),
          ),
      ],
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
          width: 5,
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
