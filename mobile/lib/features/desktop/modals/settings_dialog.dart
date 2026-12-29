import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/api/api_client.dart';
import '../../../core/connection.dart';
import '../../../core/locator.dart';
import '../../../core/models/json_read.dart';
import '../../../core/models/session_feed.dart';
import '../../../ui/palettes.dart';
import '../../../ui/theme.dart';
import '../../../ui/widgets/async_view.dart';
import '../../../ui/widgets/busy_button.dart';
import '../../../ui/widgets/skeletons.dart';
import '../desktop_api.dart';
import '../../settings/settings_screen.dart';
import 'remote_qr_dialog.dart';
import 'settings_health_tab.dart';
import 'settings_skills_tab.dart';
import 'settings_themes_tab.dart';
import 'settings_usage_tab.dart';

/// Opens the full 6-tab native Desktop Settings modal (`⚙` / `Ctrl+,`).
Future<void> showSettingsDialog(
  BuildContext context, {
  int initialTab = 0,
  List<SessionSummary> sessions = const <SessionSummary>[],
  String? activeSession,
}) {
  return showDialog<void>(
    context: context,
    builder: (BuildContext ctx) {
      final Size sz = MediaQuery.sizeOf(ctx);
      final double maxW = (sz.width - 40).clamp(320.0, 1240.0);
      final double maxH = (sz.height - 40).clamp(320.0, 820.0);
      final double w = (sz.width * 0.84).clamp(320.0, maxW);
      final double h = (sz.height * 0.84).clamp(320.0, maxH);
      return Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.all(20),
        child: SizedBox(
          width: w,
          height: h,
          child: SettingsDialog(
            initialTab: initialTab,
            sessions: sessions,
            activeSession: activeSession,
          ),
        ),
      );
    },
  );
}

class SettingsDialog extends StatefulWidget {
  const SettingsDialog({
    super.key,
    this.initialTab = 0,
    this.initialTabId,
    this.sessions = const <SessionSummary>[],
    this.activeSession,
    this.fullscreen = false,
    this.includeMobileTabs = false,
  });

  final int initialTab;
  final String? initialTabId;
  final List<SessionSummary> sessions;
  final String? activeSession;
  final bool fullscreen;
  final bool includeMobileTabs;

  @override
  State<SettingsDialog> createState() => _SettingsDialogState();
}

/// Cada lectura de la que dependen Terminal / Avisos / General. Se cargan en
/// paralelo y cada pestaña solo muestra controles vivos cuando sus fuentes ya
/// respondieron: un valor por defecto nunca se enseña como si fuera el real.
enum _Src { prefs, conf, notices, tmux }

enum _Tone { ok, err }

class _SettingsDialogState extends State<SettingsDialog> {
  static const List<(String, String, IconData)> _desktopTabs = <(String, String, IconData)>[
    ('usage', 'Consumos', Icons.analytics_outlined),
    ('themes', 'Temas', Icons.palette_outlined),
    ('terminal', 'Terminal', Icons.terminal_rounded),
    ('notices', 'Avisos', Icons.notifications_outlined),
    ('health', 'Salud · Auditores', Icons.health_and_safety_outlined),
    ('general', 'General', Icons.tune_rounded),
    ('skills', 'Skills · Forja', Icons.auto_awesome_outlined),
  ];

  static const List<(String, String, IconData)> _mobileExtraTabs = <(String, String, IconData)>[
    ('remote', 'Remoto', Icons.qr_code_2_rounded),
    ('phone', 'Este teléfono', Icons.smartphone_rounded),
  ];

  List<(String, String, IconData)> get _tabs => widget.includeMobileTabs
      ? <(String, String, IconData)>[..._desktopTabs, ..._mobileExtraTabs]
      : _desktopTabs;

  late int _tabIndex = _resolveInitialTab();

  int _resolveInitialTab() {
    final List<(String, String, IconData)> tabs = _tabs;
    final String? wantId = widget.initialTabId;
    if (wantId != null && wantId.isNotEmpty) {
      final int idx = tabs.indexWhere(((String, String, IconData) t) => t.$1 == wantId);
      if (idx >= 0) return idx;
    }
    return widget.initialTab.clamp(0, tabs.length - 1);
  }

  // Estado leído del servidor para Terminal / Avisos / General. Los valores
  // iniciales son solo relleno: no se pintan hasta que su fuente está en
  // [_loaded] (ver [_gated]).
  bool _tmuxMouse = true;
  bool _noticesMuted = false;
  int _volume = 80;
  bool _notifyDone = true;
  bool _notifyAttention = true;
  bool _soundEnabled = true;
  bool _desktopNotify = true;
  bool _speakDone = false;
  bool _speakAttention = false;
  String _noticePos = 'tr';
  String _lang = 'auto';
  bool _autoWorktree = true;
  int _pollSeconds = 3;
  List<String> _serverFonts = const <String>[];

  /// Fuentes que ya respondieron bien.
  final Set<_Src> _loaded = <_Src>{};

  /// Motivo completo del fallo de cada fuente que no se pudo leer.
  final Map<_Src, String> _loadErrors = <_Src, String>{};

  /// Generación por fuente: una respuesta de una petición anterior se descarta.
  final Map<_Src, int> _loadGen = <_Src, int>{};
  Map<String, Object?>? _prefs;
  Map<String, Object?>? _conf;

  /// Controles con un guardado en vuelo (un segundo toque se ignora).
  final Set<String> _pending = <String>{};

  /// Último resultado de guardar, en el pie del diálogo (texto completo).
  ({String text, _Tone tone})? _status;

  /// Valor de un deslizador al empezar a arrastrarlo (para deshacer si falla).
  double? _dragFrom;

  DesktopApi? get _api {
    final ComandosApi? raw = sl.maybe<Connection>()?.api;
    return raw == null ? null : DesktopApi(raw);
  }

  @override
  void initState() {
    super.initState();
    _startLoad(_Src.values, notify: false);
  }

  @override
  void didUpdateWidget(covariant SettingsDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialTab != widget.initialTab) {
      _tabIndex = widget.initialTab.clamp(0, _tabs.length - 1);
    }
  }

  String? get _tmuxSession =>
      (widget.activeSession != null && widget.activeSession!.isNotEmpty)
          ? widget.activeSession
          : (widget.sessions.isNotEmpty ? widget.sessions.first.session : 'local');

  static String _srcLabel(_Src s) => switch (s) {
        _Src.prefs => 'Preferencias',
        _Src.conf => 'Configuración',
        _Src.notices => 'Estado de avisos',
        _Src.tmux => 'Mouse en tmux',
      };

  /// Lanza (o reintenta) la lectura de [sources]. Cada una actualiza su parte
  /// al llegar; un fallo queda en [_loadErrors] con su motivo, sin taparse con
  /// valores por defecto.
  void _startLoad(Iterable<_Src> sources, {required bool notify}) {
    final DesktopApi? api = _api;
    final List<_Src> list = sources.toList();
    for (final _Src s in list) {
      _loadGen[s] = (_loadGen[s] ?? 0) + 1;
      _loaded.remove(s);
      _loadErrors.remove(s);
    }
    if (notify && mounted) setState(() {});
    for (final _Src s in list) {
      final int gen = _loadGen[s]!;
      if (api == null) {
        // Sin conexión no hay nada que leer: se informa en el siguiente frame.
        scheduleMicrotask(() => _finishLoad(s, gen, error: 'Sin conexión con tu equipo.'));
        continue;
      }
      final Future<Object?> request = switch (s) {
        _Src.prefs => api.getPrefs(),
        _Src.conf => api.getConf(),
        _Src.notices => api.getNoticesPrefs(),
        _Src.tmux => api.getTmuxMouse(session: _tmuxSession),
      };
      request.then<void>(
        (Object? value) => _finishLoad(s, gen, value: value),
        onError: (Object e, StackTrace _) => _finishLoad(s, gen, error: asyncErrorText(e)),
      );
    }
  }

  void _finishLoad(_Src s, int gen, {Object? value, String? error}) {
    if (!mounted || _loadGen[s] != gen) return;
    setState(() {
      if (error != null) {
        _loadErrors[s] = error;
        return;
      }
      _loaded.add(s);
      switch (s) {
        case _Src.prefs:
          final Map<String, Object?> prefs = (value as Map<String, Object?>?) ?? const <String, Object?>{};
          _prefs = prefs;
          DesktopPaletteController.instance.applyServerPrefs(prefs);
          _applyPrefs(prefs);
          // Los valores de /conf usan /prefs como respaldo: se recalculan.
          final Map<String, Object?>? conf = _conf;
          if (conf != null) _applyConf(conf);
        case _Src.conf:
          final Map<String, Object?> conf = (value as Map<String, Object?>?) ?? const <String, Object?>{};
          _conf = conf;
          _applyConf(conf);
        case _Src.notices:
          final Map<String, Object?> notices = (value as Map<String, Object?>?) ?? const <String, Object?>{};
          _noticesMuted = notices['muted'] == true;
        case _Src.tmux:
          _tmuxMouse = value == true;
      }
    });
  }

  static bool _flag(Map<String, Object?> m, String k, bool def) {
    final Object? v = m[k];
    if (v is bool) return v;
    if (v is num) return v != 0;
    if (v is String) return v != '0' && v.toLowerCase() != 'false' && v.isNotEmpty;
    return def;
  }

  static int _intFrom(Map<String, Object?> m, String k, int fallback) {
    final Object? v = m[k];
    if (v is num) return v.round();
    if (v is String) return int.tryParse(v.trim()) ?? fallback;
    return fallback;
  }

  void _applyPrefs(Map<String, Object?> prefs) {
    final List<String> parsedFonts = <String>[
      if (prefs['fonts'] is List)
        for (final Object? item in prefs['fonts']! as List<Object?>)
          if (item is Map && item['family'] is String && (item['family']! as String).trim().isNotEmpty)
            (item['family']! as String).trim()
          else if (item is String && item.trim().isNotEmpty)
            item.trim(),
    ];
    _noticePos = readString(prefs, 'notif_pos', readString(prefs, 'noticePos', readString(prefs, 'notice_pos', 'tr')));
    if (parsedFonts.isNotEmpty) _serverFonts = parsedFonts;
  }

  void _applyConf(Map<String, Object?> conf) {
    final Map<String, Object?> prefs = _prefs ?? const <String, Object?>{};
    _volume = _intFrom(
      conf,
      'VOLUME',
      _intFrom(conf, 'SOUND_VOLUME', readInt(prefs, 'volume', 80)),
    ).clamp(0, 100);
    _notifyDone = _flag(conf, 'NOTIFY_ON_DONE', true);
    _notifyAttention = _flag(conf, 'NOTIFY_ON_ATTENTION', true);
    _soundEnabled = _flag(conf, 'SOUND_ENABLED', true);
    _desktopNotify = _flag(conf, 'DESKTOP_NOTIFY', true);
    _speakDone = _flag(conf, 'SPEAK_DONE', false);
    _speakAttention = _flag(conf, 'SPEAK_ATTENTION', false);
    _lang = readString(conf, 'CC_LANG', readString(conf, 'UI_LANG', readString(prefs, 'lang', 'auto')));
    _autoWorktree = _flag(conf, 'AUTO_WORKTREE', true);
    _pollSeconds = _intFrom(conf, 'POLL_SECONDS', readInt(prefs, 'pollInterval', 3)).clamp(1, 10);
  }

  /// Envía un guardado y cuenta la verdad: «[ok]» solo si el servidor respondió
  /// bien; si falla, deshace el cambio optimista ([revert]) y deja el motivo
  /// completo en el pie del diálogo.
  Future<void> _commit(
    Future<void> Function(DesktopApi api) send, {
    required String what,
    String? ok,
    String? id,
    VoidCallback? revert,
  }) async {
    final DesktopApi? api = _api;
    if (id != null) _pending.add(id);
    String? failure;
    try {
      if (api == null) {
        failure = 'sin conexión con tu equipo.';
      } else {
        await send(api);
      }
    } catch (e) {
      failure = asyncErrorText(e);
    }
    if (id != null) _pending.remove(id);
    if (!mounted) return;
    final String? reason = failure;
    setState(() {
      if (reason != null) {
        revert?.call();
        _status = (text: 'No se guardó $what: $reason', tone: _Tone.err);
      } else if (ok != null) {
        _status = (text: ok, tone: _Tone.ok);
      } else if (_status?.tone == _Tone.err) {
        // Un guardado correcto posterior retira el error anterior.
        _status = null;
      }
    });
  }

  /// Cambio optimista de un control (chip o interruptor): aplica [apply] ya,
  /// guarda con [send] y, si falla, vuelve atrás con [revert]. Mientras el
  /// guardado de ese control ([id]) sigue en vuelo, otro toque se ignora.
  void _change({
    required String id,
    required VoidCallback apply,
    required VoidCallback revert,
    required Future<void> Function(DesktopApi api) send,
    required String what,
    String? ok,
  }) {
    if (_pending.contains(id)) return;
    setState(apply);
    unawaited(_commit(send, what: what, ok: ok, id: id, revert: revert));
  }

  Future<void> _sendPrefs(DesktopApi api, Map<String, Object?> patch) async {
    await api.setPrefs(patch);
  }

  Future<void> _sendConf(DesktopApi api, Map<String, Object?> patch) async {
    await api.setConf(patch);
  }

  /// Interruptor de `/conf` (`'1'`/`'0'`).
  void _toggleConf(
    String confKey,
    bool next, {
    required bool Function() read,
    required void Function(bool v) write,
    required String label,
  }) {
    final bool prev = read();
    _change(
      id: confKey,
      apply: () => write(next),
      revert: () => write(prev),
      send: (DesktopApi api) => _sendConf(api, <String, Object?>{confKey: next ? '1' : '0'}),
      what: label,
      ok: '$label: ${next ? 'activado' : 'desactivado'}.',
    );
  }

  void _setTmuxMouse(bool on) {
    final bool prev = _tmuxMouse;
    _change(
      id: 'tmux-mouse',
      apply: () => _tmuxMouse = on,
      revert: () => _tmuxMouse = prev,
      send: (DesktopApi api) async {
        await api.setTmuxMouse(on, session: _tmuxSession);
      },
      what: 'el mouse en tmux',
      ok: on ? 'Mouse en tmux activado.' : 'Mouse en tmux desactivado.',
    );
  }

  void _setNoticesMuted(bool muted) {
    final bool prev = _noticesMuted;
    _change(
      id: 'notices-muted',
      apply: () => _noticesMuted = muted,
      revert: () => _noticesMuted = prev,
      send: (DesktopApi api) async {
        await api.setNoticesPrefs(<String, Object?>{'muted': muted});
      },
      what: 'el silencio de avisos',
      ok: muted ? 'Avisos silenciados.' : 'Avisos activos.',
    );
  }

  Future<void> _testNotice(String kind, String label) async {
    final DesktopApi? api = _api;
    String? failure;
    try {
      if (api == null) {
        failure = 'sin conexión con tu equipo.';
      } else {
        await api.testNotice(kind);
      }
    } catch (e) {
      failure = asyncErrorText(e);
    }
    if (!mounted) return;
    setState(() {
      _status = failure == null
          ? (text: 'Prueba enviada: $label.', tone: _Tone.ok)
          : (text: 'No se pudo probar «$label»: $failure', tone: _Tone.err);
    });
  }

  /// Aplica preferencias de terminal en vivo. Con [save] en `false` (arrastre
  /// de un deslizador) solo actualiza la vista previa: el guardado va una vez,
  /// al soltar, en vez de un POST por cada paso.
  void _updateTerminalPrefs(DesktopTerminalPrefs next, {String? note, bool save = true}) {
    DesktopPaletteController.instance.setTerminalPrefs(next);
    if (!save) return;
    unawaited(_commit(
      (DesktopApi api) => _sendPrefs(api, next.toJson()),
      what: 'las preferencias de terminal (el cambio sigue aplicado en esta ventana)',
      ok: note,
    ));
  }

  void _saveTerminalPrefsNow() => _updateTerminalPrefs(DesktopPaletteController.instance.terminalPrefs.value);

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);

    final List<(String, String, IconData)> tabs = _tabs;
    final String activeId = tabs[_tabIndex.clamp(0, tabs.length - 1)].$1;
    final bool compactWidth = MediaQuery.sizeOf(context).width < 480;

    // Material (no Container opaco) para que el hover/foco de pestañas, chips e
    // interruptores se pinte encima del fondo y sea visible.
    return Material(
      key: const ValueKey<String>('desktop-settings-dialog'),
      color: pal.panel,
      clipBehavior: widget.fullscreen ? Clip.none : Clip.antiAlias,
      shape: widget.fullscreen
          ? null
          : RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
              side: BorderSide(color: pal.line2),
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // Top horizontal tabs bar (height: 44px, 2px brand bottom underline, 34x34 × top-right)
          Material(
            color: pal.bar,
            child: Container(
              constraints: const BoxConstraints(minHeight: 44),
              padding: const EdgeInsets.only(left: 8, right: 6),
              decoration: BoxDecoration(border: Border(bottom: BorderSide(color: pal.line))),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: <Widget>[
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: <Widget>[
                          for (int i = 0; i < tabs.length; i++)
                            Semantics(
                              button: true,
                              selected: _tabIndex == i,
                              child: InkWell(
                                key: ValueKey<String>('settings-nav-${tabs[i].$1}'),
                                onTap: () => setState(() => _tabIndex = i),
                                hoverColor: pal.text.withValues(alpha: 0.06),
                                focusColor: pal.brand.withValues(alpha: 0.18),
                                child: Container(
                                  constraints: const BoxConstraints(minHeight: 44),
                                  padding: const EdgeInsets.symmetric(horizontal: 12),
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(
                                    border: Border(
                                      bottom: BorderSide(
                                        color: _tabIndex == i ? pal.brand : Colors.transparent,
                                        width: 2,
                                      ),
                                    ),
                                  ),
                                  child: Text(
                                    tabs[i].$2,
                                    style: TextStyle(
                                      fontFamily: Orbita.sans,
                                      fontSize: 12,
                                      fontWeight: _tabIndex == i ? FontWeight.w700 : FontWeight.w500,
                                      color: _tabIndex == i ? pal.text : pal.dim,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  Center(
                    child: SizedBox(
                      width: 32,
                      height: 32,
                      child: IconButton(
                        key: const ValueKey<String>('settings-close-btn'),
                        tooltip: 'Cerrar (Esc)',
                        padding: EdgeInsets.zero,
                        onPressed: () => Navigator.of(context).maybePop(),
                        icon: Icon(Icons.close_rounded, size: 18, color: pal.dim),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          // Active tab body
          Expanded(
            child: Padding(
              padding: activeId == 'phone' || activeId == 'remote'
                  ? EdgeInsets.zero
                  : EdgeInsets.all(compactWidth ? 12 : 16),
              child: switch (activeId) {
                'usage' => SettingsUsageTab(api: _api, lang: _lang == 'en' ? 'en' : 'es'),
                'themes' => SettingsThemesTab(api: _api, sessions: widget.sessions, initialSession: widget.activeSession),
                'terminal' => _buildTerminalTab(pal),
                'notices' => _gated(
                    pal,
                    id: 'notices',
                    needs: const <_Src>{_Src.conf, _Src.notices, _Src.prefs},
                    what: 'los ajustes de avisos',
                    ready: () => _buildNoticesTab(pal),
                  ),
                'health' => SettingsHealthTab(api: _api),
                'general' => _gated(
                    pal,
                    id: 'general',
                    needs: const <_Src>{_Src.conf, _Src.prefs},
                    what: 'los ajustes generales',
                    ready: () => _buildGeneralTab(pal),
                  ),
                'remote' => const RemoteQrDialog(embedded: true),
                'phone' => const PhoneSettingsBody(),
                _ => SettingsSkillsTab(api: _api),
              },
            ),
          ),
          if (activeId != 'phone' && activeId != 'remote') _buildStatusFooter(pal),
        ],
      ),
    );
  }

  /// Pie con el resultado del último guardado. Alto reservado (32 px) para que
  /// no haya salto al aparecer; un error largo se muestra completo en varias
  /// líneas en vez de recortarse.
  Widget _buildStatusFooter(DesktopPalette pal) {
    final ({String text, _Tone tone})? status = _status;
    final Color color = switch (status?.tone) {
      _Tone.ok => pal.done,
      _Tone.err => pal.err,
      null => pal.faint,
    };
    final IconData icon = switch (status?.tone) {
      _Tone.ok => Icons.check_circle_outline_rounded,
      _Tone.err => Icons.error_outline_rounded,
      null => Icons.bolt_rounded,
    };
    return Container(
      key: const ValueKey<String>('settings-status-footer'),
      constraints: const BoxConstraints(minHeight: 32),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      decoration: BoxDecoration(
        color: pal.bar,
        border: Border(top: BorderSide(color: pal.line)),
      ),
      child: Semantics(
        liveRegion: true,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(icon, size: 14, color: color),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                status?.text ?? 'Los cambios se guardan al momento.',
                style: TextStyle(
                  fontFamily: Orbita.sans,
                  fontSize: 12,
                  height: 1.3,
                  color: status?.tone == _Tone.err ? pal.text : (status == null ? pal.faint : pal.dim),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Muestra [ready] solo cuando todas las fuentes de [needs] respondieron.
  /// Mientras tanto, skeleton con contexto; si alguna falló, el motivo completo
  /// y «Reintentar» (nunca controles con valores por defecto).
  Widget _gated(
    DesktopPalette pal, {
    required String id,
    required Set<_Src> needs,
    required String what,
    required Widget Function() ready,
  }) {
    final List<_Src> failed = <_Src>[
      for (final _Src s in needs)
        if (_loadErrors.containsKey(s)) s,
    ];
    if (failed.isNotEmpty) {
      return AsyncErrorView(
        key: ValueKey<String>('settings-$id-error'),
        title: 'No se pudieron leer $what',
        message: <String>[
          for (final _Src s in failed) '${_srcLabel(s)}: ${_loadErrors[s]}',
        ].join('\n'),
        onRetry: () => _startLoad(failed, notify: true),
        padding: EdgeInsets.zero,
      );
    }
    if (!needs.every(_loaded.contains)) {
      return AsyncLoadingView(
        key: ValueKey<String>('settings-$id-loading'),
        label: 'Leyendo $what de tu equipo…',
        skeleton: const SkeletonList(rows: 7, leading: false, trailing: true),
        padding: EdgeInsets.zero,
      );
    }
    return ready();
  }

  // --------------------------------------------------------------------------
  // Tab 3 — Terminal
  // --------------------------------------------------------------------------

  Widget _buildTerminalTab(DesktopPalette pal) {
    const List<String> defaultFonts = <String>[
      'Ubuntu Sans Mono',
      Orbita.mono,
      'JetBrains Mono',
      'Fira Code',
      'Cascadia Code',
      'Ubuntu Mono',
      'Monospace',
      'monospace',
    ];

    return ValueListenableBuilder<DesktopTerminalPrefs>(
      valueListenable: DesktopPaletteController.instance.terminalPrefs,
      builder: (BuildContext _, DesktopTerminalPrefs prefs, Widget? _) {
        final Set<String> merged = <String>{
          ..._serverFonts,
          ...defaultFonts,
          if (prefs.fontFamily.trim().isNotEmpty) prefs.fontFamily.trim(),
        };
        final List<String> fonts = merged.toList();
        final String curFont = fonts.contains(prefs.fontFamily) ? prefs.fontFamily : fonts.first;

        final bool prefsReady = _loaded.contains(_Src.prefs);
        final String? prefsError = _loadErrors[_Src.prefs];

        // Fuente, tamaño, cursor… dependen de /prefs: hasta que responde, se ven
        // atenuados y no se pueden tocar (lo que hay es la última copia local).
        final Widget prefControls = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            DropdownButtonFormField<String>(
              key: const ValueKey<String>('term-font-select'),
              initialValue: curFont,
              isExpanded: true,
              decoration: const InputDecoration(labelText: 'Fuente monoespaciada', isDense: true),
              items: <DropdownMenuItem<String>>[
                for (final String f in fonts)
                  DropdownMenuItem<String>(value: f, child: Text(f, overflow: TextOverflow.ellipsis)),
              ],
              onChanged: (String? f) {
                if (f != null) _updateTerminalPrefs(prefs.copyWith(fontFamily: f), note: 'Fuente: $f');
              },
            ),
            const SizedBox(height: 12),
            _sliderRow(
              pal,
              key: const ValueKey<String>('term-size-slider'),
              label: 'Tamaño de fuente',
              valueLabel: '${prefs.fontSize.toStringAsFixed(1)} px',
              value: prefs.fontSize,
              min: 8,
              max: 28,
              divisions: 40,
              onChanged: (double v) => _updateTerminalPrefs(prefs.copyWith(fontSize: v), save: false),
              onChangeEnd: (double _) => _saveTerminalPrefsNow(),
            ),
            const SizedBox(height: 8),
            Text('Cursor', style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.dim)),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                for (final DesktopCursorStyle c in DesktopCursorStyle.values)
                  ChoiceChip(
                    key: ValueKey<String>('term-cursor-${c.id}'),
                    label: Text(c.label),
                    selected: prefs.cursorStyle == c,
                    onSelected: (bool sel) {
                      if (sel) _updateTerminalPrefs(prefs.copyWith(cursorStyle: c), note: 'Cursor: ${c.label}');
                    },
                  ),
              ],
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              key: const ValueKey<String>('term-blink-switch'),
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: Text('Parpadeo del cursor', style: TextStyle(fontSize: 12, color: pal.text)),
              value: prefs.cursorBlink,
              onChanged: (bool v) => _updateTerminalPrefs(prefs.copyWith(cursorBlink: v)),
            ),
            SwitchListTile(
              key: const ValueKey<String>('term-ligatures-switch'),
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: Text('Ligaduras tipográficas (=>, !=, ===)', style: TextStyle(fontSize: 12, color: pal.text)),
              value: prefs.ligatures,
              onChanged: (bool v) => _updateTerminalPrefs(prefs.copyWith(ligatures: v)),
            ),
            _sliderRow(
              pal,
              key: const ValueKey<String>('term-padding-slider'),
              label: 'Padding interno',
              valueLabel: '${prefs.padding.round()} px',
              value: prefs.padding,
              min: 0,
              max: 40,
              divisions: 40,
              onChanged: (double v) => _updateTerminalPrefs(prefs.copyWith(padding: v), save: false),
              onChangeEnd: (double _) => _saveTerminalPrefsNow(),
            ),
            _sliderRow(
              pal,
              key: const ValueKey<String>('term-opacity-slider'),
              label: 'Opacidad de fondo',
              valueLabel: '${(prefs.opacity * 100).round()}%',
              value: (prefs.opacity * 100).clamp(30.0, 100.0),
              min: 30,
              max: 100,
              divisions: 70,
              onChanged: (double v) => _updateTerminalPrefs(prefs.copyWith(opacity: v / 100.0), save: false),
              onChangeEnd: (double _) => _saveTerminalPrefsNow(),
            ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                key: const ValueKey<String>('term-reset-btn'),
                onPressed: () => _updateTerminalPrefs(
                  const DesktopTerminalPrefs(),
                  note: 'Preferencias de terminal restauradas.',
                ),
                icon: const Icon(Icons.restart_alt_rounded, size: 15),
                label: const Text('Restaurar valores por defecto'),
              ),
            ),
          ],
        );

        final Widget controls = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            // Hueco fijo de 2 px: la línea de «leyendo» no desplaza nada.
            SizedBox(
              height: 2,
              child: prefsReady || prefsError != null ? null : const SkeletonProgressLine(),
            ),
            if (prefsError != null)
              AsyncErrorStrip(
                key: const ValueKey<String>('settings-terminal-error'),
                message: 'No se pudieron leer las preferencias de terminal: $prefsError',
                onRetry: () => _startLoad(const <_Src>[_Src.prefs], notify: true),
                margin: const EdgeInsets.only(top: 6, bottom: 4),
              ),
            const SizedBox(height: 6),
            ExcludeFocus(
              excluding: !prefsReady,
              child: IgnorePointer(
                ignoring: !prefsReady,
                child: Opacity(opacity: prefsReady ? 1 : 0.5, child: prefControls),
              ),
            ),
            const SizedBox(height: 8),
            _buildTmuxMouseTile(pal),
          ],
        );

        final Widget preview = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text('Vista previa en vivo', style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.dim)),
                ),
                Text(
                  '${prefs.cursorStyle.label} · ${prefs.cursorBlink ? 'parpadeo ON' : 'fijo'} · ${(prefs.opacity * 100).round()}%',
                  style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Container(
              key: const ValueKey<String>('term-live-preview'),
              padding: EdgeInsets.all(prefs.padding),
              decoration: BoxDecoration(
                color: (pal.isLight ? pal.panel : pal.bg).withValues(alpha: prefs.opacity),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: pal.line2),
              ),
              child: DefaultTextStyle(
                style: TextStyle(
                  fontFamily: prefs.fontFamily,
                  fontSize: prefs.fontSize,
                  height: 1.45,
                  color: pal.termFg ?? pal.text,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text.rich(
                      TextSpan(
                        children: <InlineSpan>[
                          TextSpan(text: 'jesus@comandos', style: TextStyle(color: pal.done, fontWeight: FontWeight.w700)),
                          const TextSpan(text: ':'),
                          TextSpan(text: '~/ComandOS', style: TextStyle(color: pal.working, fontWeight: FontWeight.w700)),
                          const TextSpan(text: '\$ git status -sb'),
                        ],
                      ),
                    ),
                    Text('## main...origin/main', style: TextStyle(color: pal.code)),
                    Text(' M lib/features/desktop/desktop_shell.dart', style: TextStyle(color: pal.waiting)),
                    Text('?? lib/features/desktop/modals/settings_dialog.dart', style: TextStyle(color: pal.err)),
                    const SizedBox(height: 6),
                    Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        Text(prefs.ligatures ? 'fn main() => x !== 0 ' : 'fn main() -> x != 0 '),
                        _cursorGlyph(pal, prefs.cursorStyle),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        );

        return LayoutBuilder(
          builder: (BuildContext _, BoxConstraints constraints) {
            final bool wide = constraints.maxWidth >= 680;
            return ListView(
              key: const ValueKey<String>('settings-tab-terminal'),
              children: <Widget>[
                if (wide)
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Expanded(flex: 115, child: controls),
                      const SizedBox(width: 16),
                      Expanded(flex: 100, child: preview),
                    ],
                  )
                else ...<Widget>[
                  controls,
                  const SizedBox(height: 16),
                  preview,
                ],
              ],
            );
          },
        );
      },
    );
  }

  Widget _cursorGlyph(DesktopPalette pal, DesktopCursorStyle style) {
    final Color c = pal.termCursor ?? pal.brand;
    return switch (style) {
      DesktopCursorStyle.block => Container(width: 9, height: 15, color: c),
      DesktopCursorStyle.ibeam => Container(width: 2.5, height: 15, color: c),
      DesktopCursorStyle.underline => Container(
          width: 9,
          height: 15,
          alignment: Alignment.bottomCenter,
          child: Container(width: 9, height: 2.5, color: c),
        ),
    };
  }

  /// «Mouse en tmux»: interruptor solo cuando se conoce el estado real. Un
  /// estado sin leer no se pinta como «apagado».
  Widget _buildTmuxMouseTile(DesktopPalette pal) {
    final Text title = Text('Mouse en tmux (scroll y selección)', style: TextStyle(fontSize: 12, color: pal.text));
    final String? error = _loadErrors[_Src.tmux];
    if (error != null) {
      return ListTile(
        key: const ValueKey<String>('term-tmux-mouse-error'),
        contentPadding: EdgeInsets.zero,
        dense: true,
        title: title,
        subtitle: Text('No se pudo leer el estado: $error', style: TextStyle(fontSize: 11, color: pal.err)),
        trailing: AsyncRetryButton(onPressed: () => _startLoad(const <_Src>[_Src.tmux], notify: true)),
      );
    }
    if (!_loaded.contains(_Src.tmux)) {
      return ListTile(
        key: const ValueKey<String>('term-tmux-mouse-loading'),
        contentPadding: EdgeInsets.zero,
        dense: true,
        title: title,
        subtitle: Text('Leyendo el estado actual…', style: TextStyle(fontSize: 11, color: pal.faint)),
        trailing: const Padding(
          padding: EdgeInsets.only(right: 16),
          child: SteppedSpinner(size: 14),
        ),
      );
    }
    return SwitchListTile(
      key: const ValueKey<String>('term-tmux-mouse-switch'),
      contentPadding: EdgeInsets.zero,
      dense: true,
      title: title,
      subtitle: Text(
        'Se aplica a la sesión «${_tmuxSession ?? 'local'}».',
        style: TextStyle(fontSize: 11, color: pal.faint),
      ),
      value: _tmuxMouse,
      onChanged: _setTmuxMouse,
    );
  }

  // --------------------------------------------------------------------------
  // Tab 4 — Avisos
  // --------------------------------------------------------------------------

  Widget _buildNoticesTab(DesktopPalette pal) {
    const List<(String, String)> positions = <(String, String)>[
      ('tl', 'Arriba izq.'),
      ('tc', 'Arriba centro'),
      ('tr', 'Arriba der.'),
      ('bl', 'Abajo izq.'),
      ('br', 'Abajo der.'),
      ('free', 'Libre'),
    ];

    return ListView(
      key: const ValueKey<String>('settings-tab-notices'),
      children: <Widget>[
        Material(
          color: pal.panel2,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(8),
            side: BorderSide(color: _noticesMuted ? pal.waiting : pal.line),
          ),
          child: SwitchListTile(
            key: const ValueKey<String>('notices-mute-switch'),
            contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            title: Text(
              'Silenciar todos los avisos',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: pal.text),
            ),
            subtitle: Text('Pausa sonido, voz y popups sin cambiar tus preferencias.', style: TextStyle(fontSize: 11, color: pal.dim)),
            value: _noticesMuted,
            onChanged: _setNoticesMuted,
          ),
        ),
        const SizedBox(height: 12),
        _sliderRow(
          pal,
          key: const ValueKey<String>('notices-volume-slider'),
          label: 'Volumen de alertas',
          valueLabel: '$_volume%',
          value: _volume.toDouble(),
          min: 0,
          max: 100,
          divisions: 20,
          onChangeStart: (double v) => _dragFrom = v,
          onChanged: (double v) => setState(() => _volume = v.round()),
          // Un solo guardado al soltar, no un POST por cada paso del arrastre.
          onChangeEnd: (double v) {
            final int next = v.round();
            final int prev = (_dragFrom ?? v).round();
            unawaited(_commit(
              (DesktopApi api) => _sendConf(api, <String, Object?>{'VOLUME': '$next'}),
              what: 'el volumen',
              ok: 'Volumen: $next%.',
              revert: () => _volume = prev,
            ));
          },
        ),
        const SizedBox(height: 8),
        SwitchListTile(
          key: const ValueKey<String>('notices-done-switch'),
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: Text('Avisar cuando un agente termina (NOTIFY_ON_DONE)', style: TextStyle(fontSize: 12, color: pal.text)),
          value: _notifyDone,
          onChanged: (bool v) => _toggleConf(
            'NOTIFY_ON_DONE',
            v,
            read: () => _notifyDone,
            write: (bool x) => _notifyDone = x,
            label: 'Aviso al terminar',
          ),
        ),
        SwitchListTile(
          key: const ValueKey<String>('notices-attention-switch'),
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: Text('Avisar cuando pide permiso o atención (NOTIFY_ON_ATTENTION)', style: TextStyle(fontSize: 12, color: pal.text)),
          value: _notifyAttention,
          onChanged: (bool v) => _toggleConf(
            'NOTIFY_ON_ATTENTION',
            v,
            read: () => _notifyAttention,
            write: (bool x) => _notifyAttention = x,
            label: 'Aviso de atención',
          ),
        ),
        SwitchListTile(
          key: const ValueKey<String>('notices-sound-switch'),
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: Text('Sonido activado (SOUND_ENABLED)', style: TextStyle(fontSize: 12, color: pal.text)),
          value: _soundEnabled,
          onChanged: (bool v) => _toggleConf(
            'SOUND_ENABLED',
            v,
            read: () => _soundEnabled,
            write: (bool x) => _soundEnabled = x,
            label: 'Sonido',
          ),
        ),
        SwitchListTile(
          key: const ValueKey<String>('notices-desktop-switch'),
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: Text('Notificación de escritorio (DESKTOP_NOTIFY)', style: TextStyle(fontSize: 12, color: pal.text)),
          value: _desktopNotify,
          onChanged: (bool v) => _toggleConf(
            'DESKTOP_NOTIFY',
            v,
            read: () => _desktopNotify,
            write: (bool x) => _desktopNotify = x,
            label: 'Notificación de escritorio',
          ),
        ),
        SwitchListTile(
          key: const ValueKey<String>('notices-speak-done-switch'),
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: Text('Leer en voz alta al terminar (SPEAK_DONE)', style: TextStyle(fontSize: 12, color: pal.text)),
          value: _speakDone,
          onChanged: (bool v) => _toggleConf(
            'SPEAK_DONE',
            v,
            read: () => _speakDone,
            write: (bool x) => _speakDone = x,
            label: 'Voz al terminar',
          ),
        ),
        SwitchListTile(
          key: const ValueKey<String>('notices-speak-attn-switch'),
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: Text('Leer en voz alta si espera permiso (SPEAK_ATTENTION)', style: TextStyle(fontSize: 12, color: pal.text)),
          value: _speakAttention,
          onChanged: (bool v) => _toggleConf(
            'SPEAK_ATTENTION',
            v,
            read: () => _speakAttention,
            write: (bool x) => _speakAttention = x,
            label: 'Voz de atención',
          ),
        ),
        const SizedBox(height: 12),
        Text('Probar avisos', style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.dim)),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            BusyButton(
              key: const ValueKey<String>('notices-test-chime'),
              variant: BusyButtonVariant.neutral,
              onPressed: () => _testNotice('chime', 'sonido'),
              icon: Icons.notifications_active_outlined,
              label: 'Probar sonido',
            ),
            BusyButton(
              key: const ValueKey<String>('notices-test-done'),
              variant: BusyButtonVariant.neutral,
              onPressed: () => _testNotice('done', 'aviso de terminado'),
              icon: Icons.check_circle_outline_rounded,
              label: 'Probar aviso de terminado',
            ),
            BusyButton(
              key: const ValueKey<String>('notices-test-voice'),
              variant: BusyButtonVariant.neutral,
              onPressed: () => _testNotice('voice', 'voz'),
              icon: Icons.record_voice_over_outlined,
              label: 'Probar voz',
            ),
          ],
        ),
        const SizedBox(height: 14),
        Text('Posición de notificaciones', style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.dim)),
        const SizedBox(height: 6),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: <Widget>[
            for (final (String id, String lbl) in positions)
              ChoiceChip(
                key: ValueKey<String>('notices-pos-$id'),
                label: Text(lbl),
                selected: _noticePos == id,
                onSelected: (bool sel) {
                  if (!sel || _noticePos == id) return;
                  final String prev = _noticePos;
                  _change(
                    id: 'notif_pos',
                    apply: () => _noticePos = id,
                    revert: () => _noticePos = prev,
                    send: (DesktopApi api) => _sendPrefs(api, <String, Object?>{'notif_pos': id}),
                    what: 'la posición de notificaciones',
                    ok: 'Posición de notificaciones: $lbl.',
                  );
                },
              ),
          ],
        ),
      ],
    );
  }

  // --------------------------------------------------------------------------
  // Tab 6 — General
  // --------------------------------------------------------------------------

  Widget _buildGeneralTab(DesktopPalette pal) {
    return ListView(
      key: const ValueKey<String>('settings-tab-general'),
      children: <Widget>[
        Text('Idioma de la interfaz', style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.dim)),
        const SizedBox(height: 6),
        Wrap(
          spacing: 6,
          children: <Widget>[
            for (final (String id, String lbl) in const <(String, String)>[
              ('auto', 'Automático'),
              ('es', 'Español'),
              ('en', 'English'),
            ])
              ChoiceChip(
                key: ValueKey<String>('general-lang-$id'),
                label: Text(lbl),
                selected: _lang == id,
                onSelected: (bool sel) {
                  if (!sel || _lang == id) return;
                  final String prev = _lang;
                  _change(
                    id: 'CC_LANG',
                    apply: () => _lang = id,
                    revert: () => _lang = prev,
                    send: (DesktopApi api) => _sendConf(api, <String, Object?>{'CC_LANG': id}),
                    what: 'el idioma',
                    ok: 'Idioma: $lbl.',
                  );
                },
              ),
          ],
        ),
        const SizedBox(height: 14),
        SwitchListTile(
          key: const ValueKey<String>('general-worktree-switch'),
          contentPadding: EdgeInsets.zero,
          title: Text('Auto-Worktree al abrir sesión duplicada (AUTO_WORKTREE)', style: TextStyle(color: pal.text)),
          subtitle: Text(
            'Crea automáticamente un git worktree aislado si ya hay un agente en esa carpeta.',
            style: TextStyle(fontSize: 11, color: pal.dim),
          ),
          value: _autoWorktree,
          onChanged: (bool v) => _toggleConf(
            'AUTO_WORKTREE',
            v,
            read: () => _autoWorktree,
            write: (bool x) => _autoWorktree = x,
            label: 'Auto-Worktree',
          ),
        ),
        const SizedBox(height: 10),
        _sliderRow(
          pal,
          key: const ValueKey<String>('general-poll-slider'),
          label: 'Intervalo de sondeo',
          valueLabel: '${_pollSeconds}s',
          value: _pollSeconds.toDouble(),
          min: 1,
          max: 10,
          divisions: 9,
          onChangeStart: (double v) => _dragFrom = v,
          onChanged: (double v) => setState(() => _pollSeconds = v.round()),
          onChangeEnd: (double v) {
            final int next = v.round();
            final int prev = (_dragFrom ?? v).round();
            unawaited(_commit(
              (DesktopApi api) async {
                await api.setConf(<String, Object?>{'POLL_SECONDS': '$next'});
                await api.setPrefs(<String, Object?>{'pollInterval': next});
              },
              what: 'el intervalo de sondeo',
              ok: 'Sondeo cada $next s.',
              revert: () => _pollSeconds = prev,
            ));
          },
        ),
      ],
    );
  }

  Widget _sliderRow(
    DesktopPalette pal, {
    required Key key,
    required String label,
    required String valueLabel,
    required double value,
    required double min,
    required double max,
    required int divisions,
    required ValueChanged<double> onChanged,
    ValueChanged<double>? onChangeStart,
    ValueChanged<double>? onChangeEnd,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(child: Text(label, style: TextStyle(fontSize: 12, color: pal.text))),
            const SizedBox(width: 8),
            Text(valueLabel, style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w700, color: pal.brand)),
          ],
        ),
        Slider(
          key: key,
          value: value.clamp(min, max),
          min: min,
          max: max,
          divisions: divisions,
          onChanged: onChanged,
          onChangeStart: onChangeStart,
          onChangeEnd: onChangeEnd,
        ),
      ],
    );
  }
}
