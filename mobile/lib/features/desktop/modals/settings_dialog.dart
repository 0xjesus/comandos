import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/api/api_client.dart';
import '../../../core/connection.dart';
import '../../../core/locator.dart';
import '../../../core/models/json_read.dart';
import '../../../core/models/session_feed.dart';
import '../../../ui/palettes.dart';
import '../../../ui/theme.dart';
import '../desktop_api.dart';
import 'settings_health_tab.dart';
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
      final double w = (sz.width * 0.84).clamp(640.0, 1240.0);
      final double h = (sz.height * 0.84).clamp(420.0, 820.0);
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
    this.sessions = const <SessionSummary>[],
    this.activeSession,
  });

  final int initialTab;
  final List<SessionSummary> sessions;
  final String? activeSession;

  @override
  State<SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<SettingsDialog> {
  static const List<(String, String, IconData)> _tabs = <(String, String, IconData)>[
    ('usage', 'Consumos', Icons.analytics_outlined),
    ('themes', 'Temas', Icons.palette_outlined),
    ('terminal', 'Terminal', Icons.terminal_rounded),
    ('notices', 'Avisos', Icons.notifications_outlined),
    ('health', 'Salud · Auditores', Icons.health_and_safety_outlined),
    ('general', 'General', Icons.tune_rounded),
  ];

  late int _tabIndex = widget.initialTab.clamp(0, _tabs.length - 1);

  // Loaded server state for Terminal / Avisos / General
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
  String _tabsLayout = 'row';
  List<String> _serverFonts = const <String>[];
  String? _statusMsg;

  DesktopApi? get _api {
    final ComandosApi? raw = sl.maybe<Connection>()?.api;
    return raw == null ? null : DesktopApi(raw);
  }

  @override
  void initState() {
    super.initState();
    unawaited(_loadAllPrefs());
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

  Future<void> _loadAllPrefs() async {
    final DesktopApi? api = _api;
    if (api == null) return;
    try {
      final List<Object?> results = await Future.wait<Object?>(<Future<Object?>>[
        api.getPrefs().catchError((Object _) => const <String, Object?>{}),
        api.getConf().catchError((Object _) => const <String, Object?>{}),
        api.getNoticesPrefs().catchError((Object _) => const <String, Object?>{}),
        api.getTmuxMouse(session: _tmuxSession).catchError((Object _) => true),
      ]);
      if (!mounted) return;
      final Map<String, Object?> prefs = (results[0] as Map<String, Object?>?) ?? const <String, Object?>{};
      final Map<String, Object?> conf = (results[1] as Map<String, Object?>?) ?? const <String, Object?>{};
      final Map<String, Object?> notices = (results[2] as Map<String, Object?>?) ?? const <String, Object?>{};
      final bool tmuxMouse = results[3] == true;

      DesktopPaletteController.instance.applyServerPrefs(prefs);

      bool flag(Map<String, Object?> m, String k, bool def) {
        final Object? v = m[k];
        if (v is bool) return v;
        if (v is num) return v != 0;
        if (v is String) return v != '0' && v.toLowerCase() != 'false' && v.isNotEmpty;
        return def;
      }

      int intFrom(Map<String, Object?> m, String k, int fallback) {
        final Object? v = m[k];
        if (v is num) return v.round();
        if (v is String) return int.tryParse(v.trim()) ?? fallback;
        return fallback;
      }

      final List<String> parsedFonts = <String>[
        if (prefs['fonts'] is List)
          for (final Object? item in prefs['fonts']! as List<Object?>)
            if (item is Map && item['family'] is String && (item['family']! as String).trim().isNotEmpty)
              (item['family']! as String).trim()
            else if (item is String && item.trim().isNotEmpty)
              item.trim(),
      ];

      setState(() {
        _tmuxMouse = tmuxMouse;
        _noticesMuted = notices['muted'] == true;
        _volume = intFrom(
          conf,
          'VOLUME',
          intFrom(conf, 'SOUND_VOLUME', readInt(prefs, 'volume', 80)),
        ).clamp(0, 100);
        _notifyDone = flag(conf, 'NOTIFY_ON_DONE', true);
        _notifyAttention = flag(conf, 'NOTIFY_ON_ATTENTION', true);
        _soundEnabled = flag(conf, 'SOUND_ENABLED', true);
        _desktopNotify = flag(conf, 'DESKTOP_NOTIFY', true);
        _speakDone = flag(conf, 'SPEAK_DONE', false);
        _speakAttention = flag(conf, 'SPEAK_ATTENTION', false);
        _noticePos = readString(prefs, 'notif_pos', readString(prefs, 'noticePos', readString(prefs, 'notice_pos', 'tr')));
        _lang = readString(conf, 'CC_LANG', readString(conf, 'UI_LANG', readString(prefs, 'lang', 'auto')));
        _autoWorktree = flag(conf, 'AUTO_WORKTREE', true);
        _pollSeconds = intFrom(conf, 'POLL_SECONDS', readInt(prefs, 'pollInterval', 3)).clamp(1, 10);
        _tabsLayout = readString(prefs, 'tabs_layout', readString(prefs, 'tabsLayout', 'row'));
        if (parsedFonts.isNotEmpty) _serverFonts = parsedFonts;
      });
    } catch (_) {
      // Best-effort initial sync.
    }
  }

  Future<void> _savePref(Map<String, Object?> patch, {String? note}) async {
    final DesktopApi? api = _api;
    if (api == null) return;
    try {
      await api.setPrefs(patch);
      if (mounted && note != null) setState(() => _statusMsg = note);
    } catch (e) {
      if (mounted) setState(() => _statusMsg = 'Error guardando: $e');
    }
  }

  Future<void> _saveConf(Map<String, Object?> patch, {String? note}) async {
    final DesktopApi? api = _api;
    if (api == null) return;
    try {
      await api.setConf(patch);
      if (mounted && note != null) setState(() => _statusMsg = note);
    } catch (e) {
      if (mounted) setState(() => _statusMsg = 'Error guardando configuración: $e');
    }
  }

  Future<void> _setTmuxMouse(bool on) async {
    setState(() => _tmuxMouse = on);
    final DesktopApi? api = _api;
    if (api == null) return;
    try {
      await api.setTmuxMouse(on, session: _tmuxSession);
      if (mounted) setState(() => _statusMsg = on ? 'Mouse en tmux activado.' : 'Mouse en tmux desactivado.');
    } catch (e) {
      if (mounted) setState(() => _statusMsg = 'No se pudo actualizar tmux-mouse: $e');
    }
  }

  Future<void> _setNoticesMuted(bool muted) async {
    setState(() => _noticesMuted = muted);
    final DesktopApi? api = _api;
    if (api == null) return;
    try {
      await api.setNoticesPrefs(<String, Object?>{'muted': muted});
      if (mounted) setState(() => _statusMsg = muted ? 'Avisos silenciados.' : 'Avisos activos.');
    } catch (e) {
      if (mounted) setState(() => _statusMsg = 'No se pudo guardar silencio global: $e');
    }
  }

  Future<void> _testNotice(String kind) async {
    final DesktopApi? api = _api;
    if (api == null) return;
    try {
      await api.testNotice(kind);
      if (mounted) setState(() => _statusMsg = 'Prueba enviada: $kind');
    } catch (e) {
      if (mounted) setState(() => _statusMsg = 'Error probando $kind: $e');
    }
  }

  void _updateTerminalPrefs(DesktopTerminalPrefs next, {String? note}) {
    DesktopPaletteController.instance.setTerminalPrefs(next);
    unawaited(_savePref(next.toJson(), note: note));
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);

    return Container(
      key: const ValueKey<String>('desktop-settings-dialog'),
      decoration: BoxDecoration(
        color: pal.panel,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: pal.line2),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // Top horizontal tabs bar (height: 44px, 2px brand bottom underline, 34x34 × top-right)
          Container(
            height: 44,
            padding: const EdgeInsets.only(left: 14, right: 6),
            decoration: BoxDecoration(
              color: pal.bar,
              borderRadius: const BorderRadius.vertical(top: Radius.circular(13)),
              border: Border(bottom: BorderSide(color: pal.line)),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        for (int i = 0; i < _tabs.length; i++)
                          InkWell(
                            key: ValueKey<String>('settings-nav-${_tabs[i].$1}'),
                            onTap: () => setState(() => _tabIndex = i),
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 14),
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
                                _tabs[i].$2,
                                style: TextStyle(
                                  fontFamily: Orbita.sans,
                                  fontSize: 12.5,
                                  fontWeight: _tabIndex == i ? FontWeight.w700 : FontWeight.w500,
                                  color: _tabIndex == i ? pal.text : pal.dim,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                if (_statusMsg != null)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    child: Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 220),
                        child: Text(
                          _statusMsg!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.brand),
                        ),
                      ),
                    ),
                  ),
                Center(
                  child: SizedBox(
                    width: 34,
                    height: 34,
                    child: IconButton(
                      key: const ValueKey<String>('settings-close-btn'),
                      padding: EdgeInsets.zero,
                      onPressed: () => Navigator.of(context).pop(),
                      icon: Icon(Icons.close_rounded, size: 18, color: pal.dim),
                    ),
                  ),
                ),
              ],
            ),
          ),
          // Active tab body
          Expanded(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: switch (_tabIndex) {
                0 => SettingsUsageTab(api: _api, lang: _lang == 'en' ? 'en' : 'es'),
                1 => SettingsThemesTab(api: _api, sessions: widget.sessions, initialSession: widget.activeSession),
                2 => _buildTerminalTab(pal),
                3 => _buildNoticesTab(pal),
                4 => SettingsHealthTab(api: _api),
                _ => _buildGeneralTab(pal),
              },
            ),
          ),
        ],
      ),
    );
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

        final Widget controls = Column(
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
              onChanged: (double v) => _updateTerminalPrefs(prefs.copyWith(fontSize: v)),
            ),
            const SizedBox(height: 10),
            Text('Cursor', style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.dim)),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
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
              title: Text('Parpadeo del cursor', style: TextStyle(fontSize: 12.5, color: pal.text)),
              value: prefs.cursorBlink,
              onChanged: (bool v) => _updateTerminalPrefs(prefs.copyWith(cursorBlink: v)),
            ),
            SwitchListTile(
              key: const ValueKey<String>('term-ligatures-switch'),
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: Text('Ligaduras tipográficas (=>, !=, ===)', style: TextStyle(fontSize: 12.5, color: pal.text)),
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
              onChanged: (double v) => _updateTerminalPrefs(prefs.copyWith(padding: v)),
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
              onChanged: (double v) => _updateTerminalPrefs(prefs.copyWith(opacity: v / 100.0)),
            ),
            const SizedBox(height: 6),
            SwitchListTile(
              key: const ValueKey<String>('term-tmux-mouse-switch'),
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: Text('Mouse en tmux (scroll y selección)', style: TextStyle(fontSize: 12.5, color: pal.text)),
              subtitle: Text('Sincronizado con GET/POST /tmux-mouse', style: TextStyle(fontSize: 11, color: pal.faint)),
              value: _tmuxMouse,
              onChanged: (bool v) => unawaited(_setTmuxMouse(v)),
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
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: pal.panel2,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: _noticesMuted ? pal.waiting : pal.line),
          ),
          child: SwitchListTile(
            key: const ValueKey<String>('notices-mute-switch'),
            contentPadding: EdgeInsets.zero,
            title: Text('Silenciar todos los avisos', style: TextStyle(fontWeight: FontWeight.w700, color: pal.text)),
            subtitle: Text('Pausa sonido, voz y popups sin cambiar tus preferencias.', style: TextStyle(fontSize: 11.5, color: pal.dim)),
            value: _noticesMuted,
            onChanged: (bool v) => unawaited(_setNoticesMuted(v)),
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
          onChanged: (double v) {
            final int next = v.round();
            setState(() => _volume = next);
            unawaited(_saveConf(<String, Object?>{'VOLUME': '$next'}, note: 'Volumen: $next%'));
          },
        ),
        const SizedBox(height: 8),
        SwitchListTile(
          key: const ValueKey<String>('notices-done-switch'),
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: Text('Avisar cuando un agente termina (NOTIFY_ON_DONE)', style: TextStyle(fontSize: 12.5, color: pal.text)),
          value: _notifyDone,
          onChanged: (bool v) {
            setState(() => _notifyDone = v);
            unawaited(_saveConf(<String, Object?>{'NOTIFY_ON_DONE': v ? '1' : '0'}, note: 'Aviso al terminar: ${v ? 'ON' : 'OFF'}'));
          },
        ),
        SwitchListTile(
          key: const ValueKey<String>('notices-attention-switch'),
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: Text('Avisar cuando pide permiso o atención (NOTIFY_ON_ATTENTION)', style: TextStyle(fontSize: 12.5, color: pal.text)),
          value: _notifyAttention,
          onChanged: (bool v) {
            setState(() => _notifyAttention = v);
            unawaited(_saveConf(<String, Object?>{'NOTIFY_ON_ATTENTION': v ? '1' : '0'}, note: 'Aviso atención: ${v ? 'ON' : 'OFF'}'));
          },
        ),
        SwitchListTile(
          key: const ValueKey<String>('notices-sound-switch'),
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: Text('Sonido activado (SOUND_ENABLED)', style: TextStyle(fontSize: 12.5, color: pal.text)),
          value: _soundEnabled,
          onChanged: (bool v) {
            setState(() => _soundEnabled = v);
            unawaited(_saveConf(<String, Object?>{'SOUND_ENABLED': v ? '1' : '0'}, note: 'Sonido: ${v ? 'ON' : 'OFF'}'));
          },
        ),
        SwitchListTile(
          key: const ValueKey<String>('notices-desktop-switch'),
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: Text('Notificación de escritorio (DESKTOP_NOTIFY)', style: TextStyle(fontSize: 12.5, color: pal.text)),
          value: _desktopNotify,
          onChanged: (bool v) {
            setState(() => _desktopNotify = v);
            unawaited(_saveConf(<String, Object?>{'DESKTOP_NOTIFY': v ? '1' : '0'}, note: 'Escritorio: ${v ? 'ON' : 'OFF'}'));
          },
        ),
        SwitchListTile(
          key: const ValueKey<String>('notices-speak-done-switch'),
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: Text('Leer en voz alta al terminar (SPEAK_DONE)', style: TextStyle(fontSize: 12.5, color: pal.text)),
          value: _speakDone,
          onChanged: (bool v) {
            setState(() => _speakDone = v);
            unawaited(_saveConf(<String, Object?>{'SPEAK_DONE': v ? '1' : '0'}, note: 'Voz al terminar: ${v ? 'ON' : 'OFF'}'));
          },
        ),
        SwitchListTile(
          key: const ValueKey<String>('notices-speak-attn-switch'),
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: Text('Leer en voz alta si espera permiso (SPEAK_ATTENTION)', style: TextStyle(fontSize: 12.5, color: pal.text)),
          value: _speakAttention,
          onChanged: (bool v) {
            setState(() => _speakAttention = v);
            unawaited(_saveConf(<String, Object?>{'SPEAK_ATTENTION': v ? '1' : '0'}, note: 'Voz atención: ${v ? 'ON' : 'OFF'}'));
          },
        ),
        const SizedBox(height: 12),
        Text('Probar avisos', style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.dim)),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            OutlinedButton.icon(
              key: const ValueKey<String>('notices-test-chime'),
              onPressed: () => unawaited(_testNotice('chime')),
              icon: const Icon(Icons.notifications_active_outlined, size: 15),
              label: const Text('Probar chime'),
            ),
            OutlinedButton.icon(
              key: const ValueKey<String>('notices-test-done'),
              onPressed: () => unawaited(_testNotice('done')),
              icon: const Icon(Icons.check_circle_outline_rounded, size: 15),
              label: const Text('Probar done'),
            ),
            OutlinedButton.icon(
              key: const ValueKey<String>('notices-test-voice'),
              onPressed: () => unawaited(_testNotice('voice')),
              icon: const Icon(Icons.record_voice_over_outlined, size: 15),
              label: const Text('Probar voz'),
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
                  if (!sel) return;
                  setState(() => _noticePos = id);
                  unawaited(_savePref(<String, Object?>{'notif_pos': id}, note: 'Posición: $lbl'));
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
                  if (!sel) return;
                  setState(() => _lang = id);
                  unawaited(_saveConf(<String, Object?>{'CC_LANG': id}, note: 'Idioma: $lbl'));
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
            style: TextStyle(fontSize: 11.5, color: pal.dim),
          ),
          value: _autoWorktree,
          onChanged: (bool v) {
            setState(() => _autoWorktree = v);
            unawaited(_saveConf(<String, Object?>{'AUTO_WORKTREE': v ? '1' : '0'}, note: 'AUTO_WORKTREE actualizado.'));
          },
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
          onChanged: (double v) {
            final int next = v.round();
            setState(() => _pollSeconds = next);
            unawaited(_saveConf(<String, Object?>{'POLL_SECONDS': '$next'}, note: 'Sondeo: ${next}s'));
            unawaited(_savePref(<String, Object?>{'pollInterval': next}));
          },
        ),
        const SizedBox(height: 14),
        Text('Diseño de pestañas superiores', style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.dim)),
        const SizedBox(height: 6),
        Wrap(
          spacing: 6,
          children: <Widget>[
            for (final (String id, String lbl) in const <(String, String)>[
              ('row', 'Una sola fila (scroll)'),
              ('rows', 'Múltiples filas (wrap)'),
            ])
              ChoiceChip(
                key: ValueKey<String>('general-tabs-$id'),
                label: Text(lbl),
                selected: _tabsLayout == id,
                onSelected: (bool sel) {
                  if (!sel) return;
                  setState(() => _tabsLayout = id);
                  unawaited(_savePref(<String, Object?>{'tabs_layout': id}, note: 'Pestañas: $lbl'));
                },
              ),
          ],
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
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            Text(label, style: TextStyle(fontSize: 12.5, color: pal.text)),
            const Spacer(),
            Text(valueLabel, style: TextStyle(fontFamily: Orbita.mono, fontSize: 11.5, fontWeight: FontWeight.w700, color: pal.brand)),
          ],
        ),
        Slider(
          key: key,
          value: value.clamp(min, max),
          min: min,
          max: max,
          divisions: divisions,
          onChanged: onChanged,
        ),
      ],
    );
  }
}
