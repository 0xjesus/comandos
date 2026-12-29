import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../../core/models/json_read.dart';
import '../../../core/models/session_feed.dart';
import '../../../ui/palettes.dart';
import '../../../ui/theme.dart';
import '../../../ui/widgets/async_view.dart';
import '../../../ui/widgets/busy_button.dart';
import '../../../ui/widgets/skeletons.dart';
import '../../projects/project_icons.dart';
import '../desktop_api.dart';
import '../desktop_audio.dart';
import '../project_avatar.dart';

/// Settings Tab 2 — Temas, Botones e Íconos:
/// - Gallery of all 9 built-in themes + up to 40 custom user themes (`u-*`)
/// - Custom Theme Editor: 10 UI tokens + `fg`/`cursor` + 16 ANSI `pal0..15`,
///   live WCAG contrast ratio badges (`wcagContrastRatio` / `wcagBadge`),
///   Finish (`solid|glass|neon|contrast`), Button Style (`sutil|arcade|tecla|pixel|consola`),
///   Save / Save As New / 2-click Delete + Undo / Redo stack
/// - Toggle `Tinte de proyecto` (`project_tint`) persisted via `POST /prefs-set`
/// - Per-session Project Icon Editor (`auto | letters + 8 swatches | emoji | file | image`)
class SettingsThemesTab extends StatefulWidget {
  const SettingsThemesTab({
    super.key,
    required this.api,
    required this.sessions,
    this.initialSession,
  });

  final DesktopApi? api;
  final List<SessionSummary> sessions;
  final String? initialSession;

  @override
  State<SettingsThemesTab> createState() => _SettingsThemesTabState();
}

enum _NoticeKind { ok, warn, err }

/// Aviso en línea junto a la acción que lo produjo (texto completo).
typedef _Notice = ({String text, _NoticeKind kind});

class _SettingsThemesTabState extends State<SettingsThemesTab> {
  static const List<Color> _letterSwatches = <Color>[
    Color(0xFF8B7CFF),
    Color(0xFF1D55C7),
    Color(0xFF1FA463),
    Color(0xFFE95420),
    Color(0xFFE0A458),
    Color(0xFF06989A),
    Color(0xFFE63963),
    Color(0xFF64748B),
  ];

  static const List<(String, String)> _uiTokens = <(String, String)>[
    ('bg', 'Fondo'),
    ('bar', 'Barra'),
    ('panel', 'Panel'),
    ('panel2', 'Panel 2'),
    ('line', 'Línea'),
    ('line2', 'Línea 2'),
    ('text', 'Texto'),
    ('dim', 'Secundario'),
    ('faint', 'Tenue'),
    ('brand', 'Marca'),
  ];

  static const List<String> _ansiNames = <String>[
    'Negro',
    'Rojo',
    'Verde',
    'Amarillo',
    'Azul',
    'Magenta',
    'Cian',
    'Blanco',
    'Gris',
    'Rojo+',
    'Verde+',
    'Amarillo+',
    'Azul+',
    'Magenta+',
    'Cian+',
    'Blanco+',
  ];

  // Theme editor state + Undo/Redo stack
  late DesktopPalette _draft;
  late DesktopPalette _savedBaseline;
  String _baseThemeId = 'noche';
  final List<DesktopPalette> _undo = <DesktopPalette>[];
  final List<DesktopPalette> _redo = <DesktopPalette>[];
  final TextEditingController _themeNameCtrl = TextEditingController();
  bool _editorOpen = false;
  bool _confirmDelete = false;
  bool _savingTheme = false;

  /// Fallos al guardar tema activo / acabado / botones / tinte (galería).
  _Notice? _prefsNotice;

  /// Resultado de Guardar / Guardar nuevo / Borrar (dentro del editor).
  _Notice? _editorNotice;

  /// Resultado de aplicar o validar el ícono (junto a «Aplicar ícono»).
  _Notice? _iconNotice;

  // Project Icon Editor state
  String? _selectedSession;
  String _iconKind = 'auto';
  final TextEditingController _iconTextCtrl = TextEditingController();
  Color _iconColor = _letterSwatches.first;
  List<Map<String, Object?>> _candidates = const <Map<String, Object?>>[];
  String? _selectedCandidatePath;
  String? _uploadedDataUrl;
  String? _uploadedFileName;
  bool _loadingCandidates = false;
  String? _candidatesError;

  /// Generación de la búsqueda de candidatos: al cambiar de sesión, la
  /// respuesta de la sesión anterior se descarta.
  int _candidatesGen = 0;
  bool _savingIcon = false;

  @override
  void initState() {
    super.initState();
    _draft = DesktopPaletteController.instance.value;
    _savedBaseline = _draft;
    _baseThemeId = _draft.isCustom ? (_draft.baseId ?? 'noche') : _draft.id;
    _themeNameCtrl.text = _draft.label;
    _iconTextCtrl.addListener(() {
      if (mounted) setState(() {});
    });
    final Set<String> availableSessions = <String>{for (final SessionSummary s in widget.sessions) s.session};
    if (widget.initialSession != null && availableSessions.contains(widget.initialSession)) {
      _selectedSession = widget.initialSession;
    } else if (widget.sessions.isNotEmpty) {
      _selectedSession = widget.sessions.first.session;
    }
    if (_selectedSession != null) {
      unawaited(_loadCandidates(_selectedSession!));
    }
  }

  @override
  void dispose() {
    _themeNameCtrl.dispose();
    _iconTextCtrl.dispose();
    super.dispose();
  }

  void _discardDraft() {
    if (_undo.isEmpty) return;
    final DesktopPalette restore = _savedBaseline;
    setState(() {
      _draft = restore;
      _themeNameCtrl.text = restore.label;
      _undo.clear();
      _redo.clear();
      _confirmDelete = false;
      _editorNotice = (text: 'Cambios descartados.', kind: _NoticeKind.warn);
    });
    DesktopPaletteController.instance.select(restore);
  }

  void _pushDraft(DesktopPalette next) {
    _undo.add(_draft);
    if (_undo.length > 40) _undo.removeAt(0);
    _redo.clear();
    setState(() {
      _draft = next;
      _confirmDelete = false;
    });
  }

  void _doUndo() {
    if (_undo.isEmpty) return;
    _redo.add(_draft);
    final DesktopPalette prev = _undo.removeLast();
    setState(() => _draft = prev);
    DesktopPaletteController.instance.select(prev);
  }

  void _doRedo() {
    if (_redo.isEmpty) return;
    _undo.add(_draft);
    final DesktopPalette next = _redo.removeLast();
    setState(() => _draft = next);
    DesktopPaletteController.instance.select(next);
  }

  Color _readToken(DesktopPalette p, String key) {
    return switch (key) {
      'bg' => p.bg,
      'bar' => p.bar,
      'panel' => p.panel,
      'panel2' => p.panel2,
      'line' => p.line,
      'line2' => p.line2,
      'text' => p.text,
      'dim' => p.dim,
      'faint' => p.faint,
      'brand' => p.brand,
      'err' => p.err,
      'fg' => p.termFg ?? p.text,
      'cursor' => p.termCursor ?? p.brand,
      _ => p.brand,
    };
  }

  DesktopPalette _withToken(DesktopPalette p, String key, Color c) {
    return switch (key) {
      'bg' => p.copyWith(bg: c, swatches: <Color>[c, p.panel2, p.brand]),
      'bar' => p.copyWith(bar: c),
      'panel' => p.copyWith(panel: c),
      'panel2' => p.copyWith(panel2: c, swatches: <Color>[p.bg, c, p.brand]),
      'line' => p.copyWith(line: c),
      'line2' => p.copyWith(line2: c),
      'text' => p.copyWith(text: c),
      'dim' => p.copyWith(dim: c),
      'faint' => p.copyWith(faint: c),
      'brand' => p.copyWith(
          brand: c,
          onBrand: wcagRelativeLuminance(c) > 0.4 ? const Color(0xFF080B11) : Colors.white,
          swatches: <Color>[p.bg, p.panel2, c],
        ),
      'err' => p.copyWith(err: c),
      'fg' => p.copyWith(termFg: c),
      'cursor' => p.copyWith(termCursor: c),
      _ => p,
    };
  }

  List<Color> _effectiveAnsi(DesktopPalette p) {
    if (p.ansiPalette != null && p.ansiPalette!.length == 16) return List<Color>.of(p.ansiPalette!);
    final t = p.toTerminalTheme();
    return <Color>[
      t.black,
      t.red,
      t.green,
      t.yellow,
      t.blue,
      t.magenta,
      t.cyan,
      t.white,
      t.brightBlack,
      t.brightRed,
      t.brightGreen,
      t.brightYellow,
      t.brightBlue,
      t.brightMagenta,
      t.brightCyan,
      t.brightWhite,
    ];
  }

  Future<void> _selectPalette(DesktopPalette p) async {
    DesktopPaletteController.instance.select(p);
    setState(() {
      _draft = p;
      _savedBaseline = p;
      _baseThemeId = p.isCustom ? (p.baseId ?? 'noche') : p.id;
      _themeNameCtrl.text = p.label;
      _undo.clear();
      _redo.clear();
      _confirmDelete = false;
    });
    await _persistLive(
      <String, Object?>{'theme': p.id, 'treatment': p.treatment.id},
      what: 'el tema «${p.label}»',
    );
  }

  /// Envía [patch] a `/prefs-set`. Devuelve `null` solo si el servidor confirmó;
  /// si no, el motivo completo (nunca lanza).
  Future<String?> _persistPrefs(Map<String, Object?> patch) async {
    final DesktopApi? api = widget.api;
    if (api == null) return 'sin conexión con tu equipo.';
    try {
      final Map<String, Object?> res = await api.setPrefs(patch);
      if (res['ok'] == false) {
        final String reason = readString(res, 'error', readString(res, 'message'));
        return reason.isEmpty ? 'tu equipo rechazó el cambio.' : reason;
      }
      return null;
    } catch (e) {
      return asyncErrorText(e);
    }
  }

  /// Guarda un cambio que ya se aplicó en vivo (tema, acabado, botones, tinte).
  /// Si falla, lo dice con el motivo completo: el cambio se ve en esta ventana
  /// pero no quedó guardado.
  Future<bool> _persistLive(Map<String, Object?> patch, {required String what}) async {
    final String? failure = await _persistPrefs(patch);
    if (!mounted) return failure == null;
    if (failure != null) {
      setState(() {
        _prefsNotice = (
          text: 'No se pudo guardar $what: $failure\nEl cambio se ve en esta ventana, pero se perderá al recargar.',
          kind: _NoticeKind.err,
        );
      });
    } else if (_prefsNotice != null) {
      setState(() => _prefsNotice = null);
    }
    return failure == null;
  }

  Future<void> _saveCustomTheme({required bool asNew}) async {
    if (_savingTheme) return;
    final DesktopPaletteController ctrl = DesktopPaletteController.instance;
    final bool creates = asNew || !_draft.isCustom;
    if (creates && ctrl.customThemes.length >= 40) {
      setState(() {
        _editorNotice = (text: 'Límite alcanzado: máximo 40 temas personalizados.', kind: _NoticeKind.warn);
      });
      return;
    }
    final String label = _themeNameCtrl.text.trim().isEmpty ? 'Tema personalizado' : _themeNameCtrl.text.trim();
    final String id = creates ? 'u-${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}' : _draft.id;
    final DesktopPalette next = _draft.copyWith(
      id: id,
      label: label,
      desc: 'tema personalizado',
      baseId: _baseThemeId,
      isCustom: true,
      ansiPalette: _effectiveAnsi(_draft),
    );
    setState(() {
      _savingTheme = true;
      _editorNotice = null;
      _confirmDelete = false;
    });
    // Primero el servidor: el tema solo entra en la galería (y solo se anuncia
    // «guardado») cuando la petición respondió bien.
    final String? failure = await _persistPrefs(<String, Object?>{
      'user_theme': next.toUserJson(buttonStyle: ctrl.buttonStyle.value, base: _baseThemeId),
      'theme': next.id,
      'button_style': ctrl.buttonStyle.value.id,
    });
    if (!mounted) return;
    if (failure != null) {
      // Se conserva todo lo editado: borrador, nombre y pila de deshacer.
      setState(() {
        _savingTheme = false;
        _editorNotice = (
          text: 'No se guardó el tema «$label»: $failure\nTus cambios siguen en el editor; puedes volver a guardar.',
          kind: _NoticeKind.err,
        );
      });
      return;
    }
    ctrl.upsertCustomTheme(next, activate: true);
    setState(() {
      _draft = next;
      _savingTheme = false;
      _editorNotice = (
        text: creates ? 'Tema guardado como «$label».' : 'Tema «$label» actualizado.',
        kind: _NoticeKind.ok,
      );
    });
  }

  Future<void> _deleteCustomTheme() async {
    if (!_draft.isCustom || _savingTheme) return;
    if (!_confirmDelete) {
      setState(() => _confirmDelete = true);
      return;
    }
    final String id = _draft.id;
    final String label = _draft.label;
    final DesktopPaletteController ctrl = DesktopPaletteController.instance;
    final String fallbackTheme = ctrl.value.id == id ? DesktopPalette.noche.id : ctrl.value.id;
    setState(() {
      _savingTheme = true;
      _editorNotice = null;
    });
    final String? failure = await _persistPrefs(<String, Object?>{
      'user_theme_delete': id,
      'theme': fallbackTheme,
    });
    if (!mounted) return;
    if (failure != null) {
      setState(() {
        _savingTheme = false;
        _confirmDelete = false;
        _editorNotice = (text: 'No se borró el tema «$label»: $failure', kind: _NoticeKind.err);
      });
      return;
    }
    ctrl.removeCustomTheme(id);
    setState(() {
      _draft = ctrl.value;
      _baseThemeId = _draft.isCustom ? (_draft.baseId ?? 'noche') : _draft.id;
      _themeNameCtrl.text = _draft.label;
      _undo.clear();
      _redo.clear();
      _savingTheme = false;
      _confirmDelete = false;
      _editorNotice = (text: 'Tema «$label» eliminado.', kind: _NoticeKind.ok);
    });
  }

  Future<void> _pickHexColor(String label, Color current, ValueChanged<Color> onPicked) async {
    final TextEditingController hexCtrl = TextEditingController(text: colorToHex(current));
    final Color? picked = await showDialog<Color>(
      context: context,
      builder: (BuildContext ctx) {
        Color preview = current;
        return StatefulBuilder(
          builder: (BuildContext ctx, StateSetter setLocal) {
            final DesktopPalette pal = DesktopPalette.of(ctx);
            return AlertDialog(
              backgroundColor: pal.panel2,
              title: Text('Color · $label', style: TextStyle(fontSize: 14.5, color: pal.text)),
              content: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 300),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Container(
                          width: 36,
                          height: 36,
                          decoration: BoxDecoration(
                            color: preview,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: pal.line2),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: TextField(
                            controller: hexCtrl,
                            autofocus: true,
                            style: TextStyle(fontFamily: Orbita.mono, fontSize: 13, color: pal.text),
                            decoration: const InputDecoration(hintText: '#RRGGBB', isDense: true),
                            onChanged: (String v) {
                              final Color? parsed = tryParseHexColor(v);
                              if (parsed != null) setLocal(() => preview = parsed);
                            },
                            // Enter aplica, igual que el botón principal.
                            onSubmitted: (String _) => Navigator.of(ctx).pop(preview),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: <Widget>[
                        for (final Color sw in const <Color>[
                          Color(0xFF0A0D13),
                          Color(0xFF121722),
                          Color(0xFF300A24),
                          Color(0xFFF1F4F7),
                          Color(0xFF8B7CFF),
                          Color(0xFF28E7F2),
                          Color(0xFF4CE07A),
                          Color(0xFFE95420),
                          Color(0xFFE0A458),
                          Color(0xFFFF7580),
                          Color(0xFFEAF0FB),
                          Color(0xFF17202B),
                        ])
                          Material(
                            color: sw,
                            clipBehavior: Clip.antiAlias,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(6),
                              side: BorderSide(color: pal.line2),
                            ),
                            child: Semantics(
                              button: true,
                              label: 'Color ${colorToHex(sw)}',
                              child: InkWell(
                                onTap: () {
                                  hexCtrl.text = colorToHex(sw);
                                  setLocal(() => preview = sw);
                                },
                                child: const SizedBox(width: 36, height: 36),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              actions: <Widget>[
                TextButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('Cancelar')),
                FilledButton(onPressed: () => Navigator.of(ctx).pop(preview), child: const Text('Aplicar')),
              ],
            );
          },
        );
      },
    );
    hexCtrl.dispose();
    if (picked != null && mounted) onPicked(picked);
  }

  Future<void> _loadCandidates(String session) async {
    final DesktopApi? api = widget.api;
    final int gen = ++_candidatesGen;
    if (api == null) {
      _loadingCandidates = false;
      _candidatesError = 'Sin conexión con tu equipo.';
      if (mounted) setState(() {});
      return;
    }
    _loadingCandidates = true;
    _candidatesError = null;
    _candidates = const <Map<String, Object?>>[];
    _selectedCandidatePath = null;
    if (mounted) setState(() {});
    try {
      final Map<String, Object?> res = await api.getProjectIconCandidates(session: session);
      if (!mounted || gen != _candidatesGen) return;
      final List<Map<String, Object?>> items = readMapList(res, 'candidates');
      setState(() {
        _candidates = items;
        if (items.isNotEmpty) _selectedCandidatePath = readString(items.first, 'path');
        _loadingCandidates = false;
      });
    } catch (e) {
      if (!mounted || gen != _candidatesGen) return;
      setState(() {
        _loadingCandidates = false;
        _candidatesError = asyncErrorText(e);
      });
    }
  }

  Future<void> _pickImageFile() async {
    final String? path = await DesktopAudio.pickLocalFile();
    if (path == null || path.isEmpty || !mounted) return;
    try {
      final File file = File(path);
      final List<int> bytes = await file.readAsBytes();
      if (!mounted) return;
      final String lower = path.toLowerCase();
      final String mime = lower.endsWith('.svg')
          ? 'image/svg+xml'
          : lower.endsWith('.webp')
              ? 'image/webp'
              : (lower.endsWith('.jpg') || lower.endsWith('.jpeg'))
                  ? 'image/jpeg'
                  : 'image/png';
      setState(() {
        _uploadedDataUrl = 'data:$mime;base64,${base64Encode(bytes)}';
        _uploadedFileName = path.split('/').last;
        _iconNotice = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _iconNotice = (text: 'No se pudo leer la imagen: ${asyncErrorText(e)}', kind: _NoticeKind.err));
    }
  }

  void _iconHint(String text) => setState(() => _iconNotice = (text: text, kind: _NoticeKind.warn));

  Future<void> _applyProjectIcon() async {
    final DesktopApi? api = widget.api;
    final String? session = _selectedSession;
    if (session == null || _savingIcon) return;
    if (api == null) {
      setState(() => _iconNotice = (text: 'No se aplicó el ícono: sin conexión con tu equipo.', kind: _NoticeKind.err));
      return;
    }
    final Map<String, Object?> payload = <String, Object?>{
      'session': session,
      'kind': _iconKind,
    };
    if (_iconKind == 'letters' || _iconKind == 'emoji') {
      final String txt = _iconTextCtrl.text.trim();
      if (txt.isEmpty) {
        _iconHint(_iconKind == 'letters' ? 'Escribe 1 o 2 letras para el ícono.' : 'Escribe un emoji para el ícono.');
        return;
      }
      payload['text'] = txt;
      payload['color'] = colorToHex(_iconColor);
    } else if (_iconKind == 'file') {
      if (_selectedCandidatePath == null || _selectedCandidatePath!.isEmpty) {
        _iconHint('Selecciona un archivo candidato del repositorio.');
        return;
      }
      payload['file'] = _selectedCandidatePath;
    } else if (_iconKind == 'image') {
      if (_uploadedDataUrl == null || _uploadedDataUrl!.isEmpty) {
        _iconHint('Elige una imagen primero.');
        return;
      }
      payload['data'] = _uploadedDataUrl;
    }

    setState(() {
      _savingIcon = true;
      _iconNotice = null;
    });
    String? failure;
    try {
      final Map<String, Object?> res = await api.setProjectIcon(payload);
      if (res['ok'] == false) {
        final String reason = readString(res, 'error', readString(res, 'message'));
        failure = reason.isEmpty ? 'tu equipo rechazó el cambio.' : reason;
      }
    } catch (e) {
      failure = asyncErrorText(e);
    }
    if (failure == null) ProjectIcons.current?.poke();
    if (!mounted) return;
    setState(() {
      _savingIcon = false;
      // En error no se toca nada de lo elegido: se puede reintentar tal cual.
      _iconNotice = failure == null
          ? (text: 'Ícono aplicado a «$session».', kind: _NoticeKind.ok)
          : (text: 'No se aplicó el ícono a «$session»: $failure', kind: _NoticeKind.err);
    });
  }

  Widget _noticeStrip(DesktopPalette pal, _Notice notice, {required Key key, EdgeInsetsGeometry margin = EdgeInsets.zero}) {
    final (Color tone, IconData icon) = switch (notice.kind) {
      _NoticeKind.ok => (pal.done, Icons.check_circle_outline_rounded),
      _NoticeKind.warn => (pal.waiting, Icons.info_outline_rounded),
      _NoticeKind.err => (pal.err, Icons.error_outline_rounded),
    };
    return AsyncErrorStrip(key: key, message: notice.text, tone: tone, icon: icon, margin: margin);
  }

  /// Panel con borde sobre `Material`: el hover/foco de chips, interruptores y
  /// botones del interior se pinta encima del fondo (no queda tapado).
  Widget _panel(DesktopPalette pal, {Key? key, Color? borderColor, required Widget child}) {
    return Material(
      key: key,
      color: pal.panel2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(color: borderColor ?? pal.line),
      ),
      child: Padding(padding: const EdgeInsets.all(12), child: child),
    );
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final DesktopPaletteController ctrl = DesktopPaletteController.instance;

    return ValueListenableBuilder<DesktopPalette>(
      valueListenable: ctrl,
      builder: (BuildContext context, DesktopPalette current, Widget? _) {
        final List<DesktopPalette> all = ctrl.allAvailable;
        final double textContrast = wcagContrastRatio(_draft.text, _draft.bg);
        final double brandContrast = wcagContrastRatio(_draft.brand, _draft.onBrand);
        final double dimContrast = wcagContrastRatio(_draft.dim, _draft.panel);

        return Scrollbar(
          child: ListView(
            key: const ValueKey<String>('settings-tab-themes'),
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            children: <Widget>[
            if (_prefsNotice != null)
              _noticeStrip(
                pal,
                _prefsNotice!,
                key: const ValueKey<String>('theme-prefs-notice'),
                margin: const EdgeInsets.only(bottom: 12),
              ),

            // 1. Theme gallery (9 built-in + up to 40 custom)
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    'Temas (${DesktopPalette.all.length} integrados · ${ctrl.customThemes.length}/40 propios)',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, fontWeight: FontWeight.w700, color: pal.text),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  key: const ValueKey<String>('theme-editor-toggle'),
                  onPressed: () => setState(() => _editorOpen = !_editorOpen),
                  icon: Icon(_editorOpen ? Icons.expand_less_rounded : Icons.palette_outlined, size: 15),
                  label: Text(_editorOpen ? 'Ocultar editor' : 'Personalizar tema', style: const TextStyle(fontSize: 11)),
                ),
              ],
            ),
            const SizedBox(height: 10),
            LayoutBuilder(
              builder: (BuildContext _, BoxConstraints box) {
                final double cardWidth = box.maxWidth < 520
                    ? ((box.maxWidth - 8) / 2).clamp(132.0, 220.0)
                    : 168.0;
                return Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: <Widget>[
                    for (final DesktopPalette p in all)
                      Material(
                        color: p.panel,
                        clipBehavior: Clip.antiAlias,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8),
                          side: BorderSide(
                            color: current.id == p.id ? pal.brand : pal.line,
                            width: current.id == p.id ? 2 : 1,
                          ),
                        ),
                        child: InkWell(
                          key: ValueKey<String>('theme-card-${p.id}'),
                          onTap: () => unawaited(_selectPalette(p)),
                          hoverColor: p.text.withValues(alpha: 0.06),
                          focusColor: p.brand.withValues(alpha: 0.2),
                          child: Container(
                            width: cardWidth,
                        padding: const EdgeInsets.all(12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Row(
                              children: <Widget>[
                                for (final Color s in p.swatches)
                                  Container(
                                    width: 12,
                                    height: 12,
                                    margin: const EdgeInsets.only(right: 4),
                                    decoration: BoxDecoration(
                                      color: s,
                                      shape: BoxShape.circle,
                                      border: Border.all(color: p.line2, width: 0.8),
                                    ),
                                  ),
                                const Spacer(),
                                if (p.isCustom)
                                  Text('PROPIO', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: p.brand)),
                              ],
                            ),
                            const SizedBox(height: 7),
                            Text(
                              p.label,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, fontWeight: FontWeight.w700, color: p.text),
                            ),
                            Text(
                              p.desc,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: p.dim),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            );
              },
            ),

            const SizedBox(height: 14),
            // 2. Finish & Button Style + Tinte de proyecto
            _panel(
              pal,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  LayoutBuilder(
                    builder: (BuildContext _, BoxConstraints constraints) {
                      final Widget finishSection = Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text('Acabado visual', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
                          const SizedBox(height: 6),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: <Widget>[
                              for (final PaletteTreatment t in PaletteTreatment.values)
                                ChoiceChip(
                                  key: ValueKey<String>('theme-treatment-${t.id}'),
                                  label: Text(t.label, style: const TextStyle(fontSize: 11)),
                                  selected: _draft.treatment == t,
                                  onSelected: (bool sel) {
                                    if (!sel) return;
                                    _pushDraft(_draft.copyWith(treatment: t));
                                    ctrl.setTreatment(t);
                                    unawaited(_persistLive(
                                      <String, Object?>{'treatment': t.id},
                                      what: 'el acabado «${t.label}»',
                                    ));
                                  },
                                ),
                            ],
                          ),
                        ],
                      );
                      final Widget buttonStyleSection = ValueListenableBuilder<DesktopButtonStyle>(
                        valueListenable: ctrl.buttonStyle,
                        builder: (BuildContext _, DesktopButtonStyle bs, Widget? _) => Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text('Estilo de botones', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
                            const SizedBox(height: 6),
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: <Widget>[
                                for (final DesktopButtonStyle s in DesktopButtonStyle.values)
                                  ChoiceChip(
                                    key: ValueKey<String>('theme-btnstyle-${s.id}'),
                                    label: Text(s.label, style: const TextStyle(fontSize: 11)),
                                    selected: bs == s,
                                    onSelected: (bool sel) {
                                      if (!sel) return;
                                      ctrl.setButtonStyle(s);
                                      unawaited(_persistLive(
                                        <String, Object?>{'button_style': s.id},
                                        what: 'el estilo de botones «${s.label}»',
                                      ));
                                    },
                                  ),
                              ],
                            ),
                          ],
                        ),
                      );
                      if (constraints.maxWidth >= 620) {
                        return Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Expanded(child: finishSection),
                            const SizedBox(width: 14),
                            Expanded(child: buttonStyleSection),
                          ],
                        );
                      }
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: <Widget>[
                          finishSection,
                          const SizedBox(height: 12),
                          buttonStyleSection,
                        ],
                      );
                    },
                  ),
                  const SizedBox(height: 10),
                  Divider(height: 1, color: pal.line),
                  const SizedBox(height: 8),
                  ValueListenableBuilder<bool>(
                    valueListenable: ctrl.projectTint,
                    builder: (BuildContext _, bool tintOn, Widget? _) => SwitchListTile(
                      key: const ValueKey<String>('theme-project-tint-switch'),
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      title: Text(
                        'Tinte de proyecto',
                        style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, fontWeight: FontWeight.w600, color: pal.text),
                      ),
                      subtitle: Text(
                        'Tiñe filas activas/trabajando y pestañas con el color propio del ícono de cada proyecto.',
                        style: TextStyle(fontSize: 11, color: pal.dim),
                      ),
                      value: tintOn,
                      onChanged: (bool next) {
                        ctrl.setProjectTint(next);
                        unawaited(_persistLive(
                          <String, Object?>{'project_tint': next},
                          what: 'el tinte de proyecto',
                        ).then((bool _) {
                          ProjectIcons.current?.poke();
                        }));
                      },
                    ),
                  ),
                ],
              ),
            ),

            // 3. Full Custom Theme Editor (10 UI tokens + fg/cursor + 16 ANSI + WCAG + Undo/Redo)
            if (_editorOpen) ...<Widget>[
              const SizedBox(height: 14),
              _panel(
                pal,
                key: const ValueKey<String>('custom-theme-editor'),
                borderColor: pal.brand.withValues(alpha: 0.45),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        SizedBox(
                          width: 240,
                          child: TextField(
                            key: const ValueKey<String>('custom-theme-name'),
                            controller: _themeNameCtrl,
                            decoration: const InputDecoration(
                              labelText: 'Nombre del tema personalizado',
                              isDense: true,
                            ),
                          ),
                        ),
                        IconButton(
                          key: const ValueKey<String>('theme-undo-btn'),
                          tooltip: 'Deshacer',
                          onPressed: _undo.isEmpty ? null : _doUndo,
                          icon: const Icon(Icons.undo_rounded, size: 18),
                        ),
                        IconButton(
                          key: const ValueKey<String>('theme-redo-btn'),
                          tooltip: 'Rehacer',
                          onPressed: _redo.isEmpty ? null : _doRedo,
                          icon: const Icon(Icons.redo_rounded, size: 18),
                        ),
                        // Un tema integrado no se puede sobrescribir: solo «Guardar nuevo».
                        if (_draft.isCustom)
                          BusyButton(
                            key: const ValueKey<String>('theme-save-btn'),
                            label: 'Guardar',
                            icon: Icons.check_rounded,
                            enabled: !_savingTheme,
                            onPressed: () => _saveCustomTheme(asNew: false),
                          ),
                        BusyButton(
                          key: const ValueKey<String>('theme-save-new-btn'),
                          label: 'Guardar nuevo',
                          icon: Icons.add_rounded,
                          variant: _draft.isCustom ? BusyButtonVariant.neutral : BusyButtonVariant.primary,
                          enabled: !_savingTheme,
                          onPressed: () => _saveCustomTheme(asNew: true),
                        ),
                        if (_draft.isCustom)
                          BusyButton(
                            key: const ValueKey<String>('theme-delete-btn'),
                            label: _confirmDelete ? 'Confirmar borrar' : 'Borrar',
                            icon: Icons.delete_outline_rounded,
                            variant: BusyButtonVariant.danger,
                            enabled: !_savingTheme,
                            onPressed: _deleteCustomTheme,
                          ),
                      ],
                    ),
                    if (_undo.isNotEmpty)
                      Container(
                        key: const ValueKey<String>('theme-unsaved-banner'),
                        margin: const EdgeInsets.only(top: 8),
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                        decoration: BoxDecoration(
                          color: pal.waiting.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: pal.waiting.withValues(alpha: 0.45)),
                        ),
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          alignment: WrapAlignment.spaceBetween,
                          children: <Widget>[
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: <Widget>[
                                Icon(Icons.edit_note_rounded, size: 16, color: pal.waiting),
                                const SizedBox(width: 6),
                                Text(
                                  'Cambios sin guardar en el tema',
                                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 11.5, fontWeight: FontWeight.w600, color: pal.text),
                                ),
                              ],
                            ),
                            Wrap(
                              spacing: 6,
                              children: <Widget>[
                                TextButton(
                                  key: const ValueKey<String>('theme-discard-btn'),
                                  onPressed: _discardDraft,
                                  style: TextButton.styleFrom(
                                    foregroundColor: pal.dim,
                                    visualDensity: VisualDensity.compact,
                                  ),
                                  child: const Text('Descartar', style: TextStyle(fontSize: 11)),
                                ),
                                TextButton(
                                  onPressed: _savingTheme ? null : () => unawaited(_saveCustomTheme(asNew: !_draft.isCustom)),
                                  style: TextButton.styleFrom(
                                    foregroundColor: pal.brand,
                                    visualDensity: VisualDensity.compact,
                                  ),
                                  child: Text(_draft.isCustom ? 'Guardar' : 'Guardar nuevo', style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700)),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    if (_editorNotice != null)
                      _noticeStrip(
                        pal,
                        _editorNotice!,
                        key: const ValueKey<String>('theme-editor-notice'),
                        margin: const EdgeInsets.only(top: 8),
                      ),
                    const SizedBox(height: 10),
                    // Live mini theme scene preview
                    Container(
                      key: const ValueKey<String>('theme-mini-preview'),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: _draft.bg,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: _draft.line2),
                      ),
                      child: Row(
                        children: <Widget>[
                          Expanded(
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                              decoration: BoxDecoration(
                                color: _draft.panel,
                                borderRadius: BorderRadius.circular(7),
                                border: Border.all(color: _draft.line),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: <Widget>[
                                  Text('Vista previa de paleta', style: TextStyle(fontFamily: Orbita.sans, fontSize: 11.5, fontWeight: FontWeight.w700, color: _draft.text)),
                                  const SizedBox(height: 2),
                                  Text('Texto secundario y contraste real', style: TextStyle(fontFamily: Orbita.sans, fontSize: 10.5, color: _draft.dim)),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                            decoration: BoxDecoration(
                              color: _draft.brand,
                              borderRadius: BorderRadius.circular(7),
                            ),
                            child: Text(
                              'Acción',
                              style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, fontWeight: FontWeight.w700, color: _draft.onBrand),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    // WCAG contrast badges
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: <Widget>[
                        _wcagChip(pal, 'Texto / Fondo', textContrast),
                        _wcagChip(pal, 'Marca / Texto', brandContrast),
                        _wcagChip(pal, 'Secundario / Panel', dimContrast),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Text('Tokens UI (10) + Terminal (fg / cursor)', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: <Widget>[
                        for (final (String key, String label) in <(String, String)>[
                          ..._uiTokens,
                          ('fg', 'Term FG'),
                          ('cursor', 'Cursor'),
                        ])
                          _tokenSwatch(pal, key, label, _readToken(_draft, key), (Color c) {
                            final DesktopPalette next = _withToken(_draft, key, c);
                            _pushDraft(next);
                            ctrl.select(next);
                          }),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Text('Paleta ANSI 16 colores (pal0..15)', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.dim)),
                    const SizedBox(height: 6),
                    Builder(builder: (BuildContext _) {
                      final List<Color> ansi = _effectiveAnsi(_draft);
                      return Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: <Widget>[
                          for (int i = 0; i < 16; i++)
                            _tokenSwatch(pal, 'pal$i', '${i.toString().padLeft(2, '0')} ${_ansiNames[i]}', ansi[i], (Color c) {
                              final List<Color> updated = List<Color>.of(ansi)..[i] = c;
                              final DesktopPalette next = _draft.copyWith(ansiPalette: updated);
                              _pushDraft(next);
                              ctrl.select(next);
                            }),
                        ],
                      );
                    }),
                  ],
                ),
              ),
            ],

            const SizedBox(height: 16),
            // 4. Per-session Project Icon Editor
            _buildProjectIconEditor(pal),
          ],
          ),
        );
      },
    );
  }

  Widget _wcagChip(DesktopPalette pal, String label, double ratio) {
    final String badge = wcagBadge(ratio);
    final Color c = ratio >= 4.5 ? pal.done : (ratio >= 3.0 ? pal.waiting : pal.err);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: c.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(7),
        border: Border.all(color: c.withValues(alpha: 0.5)),
      ),
      child: Text(
        '$label: ${ratio.toStringAsFixed(1)}:1 · $badge',
        style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, color: c),
      ),
    );
  }

  Widget _tokenSwatch(DesktopPalette pal, String key, String label, Color color, ValueChanged<Color> onPicked) {
    return Material(
      color: pal.panel,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(color: pal.line),
      ),
      child: InkWell(
        key: ValueKey<String>('theme-token-$key'),
        onTap: () => unawaited(_pickHexColor(label, color, onPicked)),
        hoverColor: pal.text.withValues(alpha: 0.06),
        focusColor: pal.brand.withValues(alpha: 0.2),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Container(
                width: 14,
                height: 14,
                decoration: BoxDecoration(
                  color: color,
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: pal.line2),
                ),
              ),
              const SizedBox(width: 8),
              Text(label, style: TextStyle(fontSize: 11, color: pal.text)),
              const SizedBox(width: 4),
              Text(colorToHex(color), style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildProjectIconEditor(DesktopPalette pal) {
    return _panel(
      pal,
      key: const ValueKey<String>('project-icon-editor'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.apps_rounded, size: 16, color: pal.brand),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Ícono de proyecto por sesión',
                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, fontWeight: FontWeight.w700, color: pal.text),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          if (widget.sessions.isEmpty)
            Text('No hay sesiones activas para personalizar íconos.', style: TextStyle(fontSize: 12, color: pal.faint))
          else ...<Widget>[
            Row(
              children: <Widget>[
                if (_selectedSession != null) ...<Widget>[
                  if ((_iconKind == 'letters' || _iconKind == 'emoji') && _iconTextCtrl.text.trim().isNotEmpty)
                    Container(
                      key: const ValueKey<String>('icon-live-draft-avatar'),
                      width: 34,
                      height: 34,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: _iconKind == 'emoji' ? pal.panel : _iconColor,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: pal.brand, width: 1.4),
                      ),
                      child: Text(
                        _iconKind == 'letters'
                            ? _iconTextCtrl.text.trim().toUpperCase()
                            : _iconTextCtrl.text.trim(),
                        style: TextStyle(
                          fontFamily: Orbita.mono,
                          fontSize: _iconKind == 'emoji' ? 17 : 12.5,
                          fontWeight: FontWeight.w800,
                          color: _iconColor.computeLuminance() > 0.5 ? const Color(0xFF0A0D13) : Colors.white,
                        ),
                      ),
                    )
                  else
                    ProjectAvatar(
                      session: _selectedSession!,
                      label: widget.sessions
                          .firstWhere(
                            (SessionSummary s) => s.session == _selectedSession,
                            orElse: () => widget.sessions.first,
                          )
                          .label,
                      size: 34,
                      active: true,
                    ),
                  const SizedBox(width: 10),
                ],
                Expanded(
                  child: DropdownButtonFormField<String>(
                    key: const ValueKey<String>('icon-session-select'),
                    initialValue: widget.sessions.any((SessionSummary s) => s.session == _selectedSession)
                        ? _selectedSession
                        : widget.sessions.first.session,
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: 'Sesión', isDense: true),
                    items: <DropdownMenuItem<String>>[
                      for (final SessionSummary s in widget.sessions)
                        DropdownMenuItem<String>(
                          value: s.session,
                          child: Text('${s.label} (${s.session})', overflow: TextOverflow.ellipsis),
                        ),
                    ],
                    onChanged: (String? v) {
                      if (v == null || v == _selectedSession) return;
                      setState(() {
                        _selectedSession = v;
                        _iconNotice = null;
                      });
                      unawaited(_loadCandidates(v));
                    },
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: <Widget>[
                for (final (String id, String lbl) in <(String, String)>[
                  ('auto', 'Auto'),
                  ('letters', 'Letras'),
                  ('emoji', 'Emoji'),
                  ('file', 'Archivo del repo'),
                  if (!Platform.isAndroid && !Platform.isIOS) ('image', 'Subir imagen'),
                ])
                  ChoiceChip(
                    key: ValueKey<String>('icon-kind-$id'),
                    label: Text(lbl, style: const TextStyle(fontSize: 11)),
                    selected: _iconKind == id,
                    onSelected: (bool sel) {
                      if (!sel) return;
                      setState(() {
                        _iconKind = id;
                        _iconNotice = null;
                      });
                    },
                  ),
              ],
            ),
            const SizedBox(height: 10),
            if (_iconKind == 'letters' || _iconKind == 'emoji') ...<Widget>[
              Row(
                children: <Widget>[
                  SizedBox(
                    width: 140,
                    child: TextField(
                      key: const ValueKey<String>('icon-text-input'),
                      controller: _iconTextCtrl,
                      maxLength: _iconKind == 'letters' ? 2 : 4,
                      decoration: InputDecoration(
                        labelText: _iconKind == 'letters' ? '2 letras (ej. CO)' : 'Emoji (ej. 🚀)',
                        counterText: '',
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: <Widget>[
                        for (final Color c in _letterSwatches)
                          Semantics(
                            button: true,
                            selected: _iconColor == c,
                            label: 'Color de ícono ${colorToHex(c)}',
                            child: Material(
                              color: c,
                              clipBehavior: Clip.antiAlias,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(6),
                                side: BorderSide(
                                  color: _iconColor == c ? pal.text : pal.line2,
                                  width: _iconColor == c ? 2 : 1,
                                ),
                              ),
                              child: InkWell(
                                onTap: () => setState(() => _iconColor = c),
                                child: const SizedBox(width: 36, height: 36),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ] else if (_iconKind == 'file') ...<Widget>[
              if (_loadingCandidates)
                Row(
                  key: const ValueKey<String>('icon-candidates-loading'),
                  children: <Widget>[
                    const SteppedSpinner(size: 12),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Buscando íconos en el repositorio…',
                        style: TextStyle(fontSize: 11, color: pal.faint),
                      ),
                    ),
                  ],
                )
              else if (_candidatesError != null)
                // Un fallo no se presenta como «no hay íconos».
                AsyncErrorStrip(
                  key: const ValueKey<String>('icon-candidates-error'),
                  message: 'No se pudieron buscar íconos en el repositorio: $_candidatesError',
                  onRetry: _selectedSession == null ? null : () => unawaited(_loadCandidates(_selectedSession!)),
                )
              else if (_candidates.isEmpty)
                Text('No se encontraron favicons o logos en el proyecto.', style: TextStyle(fontSize: 11, color: pal.faint))
              else
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: <Widget>[
                    for (final Map<String, Object?> c in _candidates)
                      ChoiceChip(
                        label: Text(
                          readString(c, 'file', readString(c, 'rel', readString(c, 'path'))),
                          style: const TextStyle(fontFamily: Orbita.mono, fontSize: 10),
                        ),
                        selected: _selectedCandidatePath == readString(c, 'path'),
                        onSelected: (bool sel) {
                          if (sel) setState(() => _selectedCandidatePath = readString(c, 'path'));
                        },
                      ),
                  ],
                ),
            ] else if (_iconKind == 'image') ...<Widget>[
              Wrap(
                spacing: 12,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  BusyButton(
                    variant: BusyButtonVariant.neutral,
                    icon: Icons.upload_file_rounded,
                    label: 'Elegir archivo PNG/SVG/WebP',
                    onPressed: _pickImageFile,
                  ),
                  if (_uploadedFileName != null)
                    Text(_uploadedFileName!, style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.done)),
                ],
              ),
            ],
            if (_iconNotice != null)
              _noticeStrip(
                pal,
                _iconNotice!,
                key: const ValueKey<String>('icon-notice'),
                margin: const EdgeInsets.only(top: 12),
              ),
            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerRight,
              child: BusyButton(
                key: const ValueKey<String>('icon-apply-btn'),
                label: 'Aplicar ícono',
                icon: Icons.check_rounded,
                onPressed: _applyProjectIcon,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
