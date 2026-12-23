import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../../core/models/json_read.dart';
import '../../../core/models/session_feed.dart';
import '../../../ui/palettes.dart';
import '../../../ui/theme.dart';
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
  String _baseThemeId = 'noche';
  final List<DesktopPalette> _undo = <DesktopPalette>[];
  final List<DesktopPalette> _redo = <DesktopPalette>[];
  final TextEditingController _themeNameCtrl = TextEditingController();
  bool _editorOpen = false;
  bool _confirmDelete = false;
  bool _savingTheme = false;
  String? _status;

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
  bool _savingIcon = false;

  @override
  void initState() {
    super.initState();
    _draft = DesktopPaletteController.instance.value;
    _baseThemeId = _draft.isCustom ? (_draft.baseId ?? 'noche') : _draft.id;
    _themeNameCtrl.text = _draft.label;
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
      _baseThemeId = p.isCustom ? (p.baseId ?? 'noche') : p.id;
      _themeNameCtrl.text = p.label;
      _undo.clear();
      _redo.clear();
      _confirmDelete = false;
    });
    await _persistPrefs(<String, Object?>{'theme': p.id, 'treatment': p.treatment.id});
  }

  Future<void> _persistPrefs(Map<String, Object?> patch) async {
    final DesktopApi? api = widget.api;
    if (api == null) return;
    try {
      await api.setPrefs(patch);
    } catch (e) {
      if (mounted) setState(() => _status = 'No se pudo guardar preferencia: $e');
    }
  }

  Future<void> _saveCustomTheme({required bool asNew}) async {
    if (_savingTheme) return;
    final DesktopPaletteController ctrl = DesktopPaletteController.instance;
    if ((asNew || !_draft.isCustom) && ctrl.customThemes.length >= 40) {
      setState(() => _status = 'Límite alcanzado: máximo 40 temas personalizados.');
      return;
    }
    final String label = _themeNameCtrl.text.trim().isEmpty ? 'Tema personalizado' : _themeNameCtrl.text.trim();
    final String id = (asNew || !_draft.isCustom)
        ? 'u-${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}'
        : _draft.id;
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
      _status = null;
    });
    ctrl.upsertCustomTheme(next, activate: true);
    await _persistPrefs(<String, Object?>{
      'user_theme': next.toUserJson(buttonStyle: ctrl.buttonStyle.value, base: _baseThemeId),
      'theme': next.id,
      'button_style': ctrl.buttonStyle.value.id,
    });
    if (mounted) {
      setState(() {
        _draft = next;
        _savingTheme = false;
        _status = asNew ? 'Tema guardado como «$label».' : 'Tema «$label» actualizado.';
      });
    }
  }

  Future<void> _deleteCustomTheme() async {
    if (!_draft.isCustom) return;
    if (!_confirmDelete) {
      setState(() => _confirmDelete = true);
      return;
    }
    final String id = _draft.id;
    final DesktopPaletteController ctrl = DesktopPaletteController.instance;
    ctrl.removeCustomTheme(id);
    await _persistPrefs(<String, Object?>{
      'user_theme_delete': id,
      'theme': ctrl.value.id,
    });
    if (mounted) {
      setState(() {
        _draft = ctrl.value;
        _themeNameCtrl.text = _draft.label;
        _confirmDelete = false;
        _status = 'Tema personalizado eliminado.';
      });
    }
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
              title: Text('Color · $label', style: TextStyle(fontSize: 14, color: pal.text)),
              content: SizedBox(
                width: 300,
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
                          InkWell(
                            onTap: () {
                              hexCtrl.text = colorToHex(sw);
                              setLocal(() => preview = sw);
                            },
                            child: Container(
                              width: 24,
                              height: 24,
                              decoration: BoxDecoration(
                                color: sw,
                                borderRadius: BorderRadius.circular(5),
                                border: Border.all(color: pal.line2),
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
    if (api == null) return;
    setState(() {
      _loadingCandidates = true;
      _candidates = const <Map<String, Object?>>[];
      _selectedCandidatePath = null;
    });
    try {
      final Map<String, Object?> res = await api.getProjectIconCandidates(session: session);
      if (!mounted) return;
      final List<Map<String, Object?>> items = readMapList(res, 'candidates');
      setState(() {
        _candidates = items;
        if (items.isNotEmpty) _selectedCandidatePath = readString(items.first, 'path');
        _loadingCandidates = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loadingCandidates = false);
    }
  }

  Future<void> _pickImageFile() async {
    final String? path = await DesktopAudio.pickLocalFile();
    if (path == null || path.isEmpty || !mounted) return;
    try {
      final File file = File(path);
      final List<int> bytes = await file.readAsBytes();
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
      });
    } catch (e) {
      setState(() => _status = 'No se pudo leer la imagen: $e');
    }
  }

  Future<void> _applyProjectIcon() async {
    final DesktopApi? api = widget.api;
    final String? session = _selectedSession;
    if (api == null || session == null || _savingIcon) return;
    final Map<String, Object?> payload = <String, Object?>{
      'session': session,
      'kind': _iconKind,
    };
    if (_iconKind == 'letters' || _iconKind == 'emoji') {
      final String txt = _iconTextCtrl.text.trim();
      if (txt.isEmpty) {
        setState(() => _status = _iconKind == 'letters' ? 'Escribe 1 o 2 letras para el ícono.' : 'Escribe un emoji para el ícono.');
        return;
      }
      payload['text'] = txt;
      payload['color'] = colorToHex(_iconColor);
    } else if (_iconKind == 'file') {
      if (_selectedCandidatePath == null || _selectedCandidatePath!.isEmpty) {
        setState(() => _status = 'Selecciona un archivo candidato del repositorio.');
        return;
      }
      payload['file'] = _selectedCandidatePath;
    } else if (_iconKind == 'image') {
      if (_uploadedDataUrl == null || _uploadedDataUrl!.isEmpty) {
        setState(() => _status = 'Elige una imagen primero.');
        return;
      }
      payload['data'] = _uploadedDataUrl;
    }

    setState(() {
      _savingIcon = true;
      _status = null;
    });
    try {
      await api.setProjectIcon(payload);
      ProjectIcons.current?.poke();
      if (mounted) {
        setState(() {
          _savingIcon = false;
          _status = 'Ícono aplicado a «$session».';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _savingIcon = false;
          _status = 'No se pudo aplicar el ícono: $e';
        });
      }
    }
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

        return ListView(
          key: const ValueKey<String>('settings-tab-themes'),
          children: <Widget>[
            if (_status != null)
              Container(
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                decoration: BoxDecoration(
                  color: pal.brand.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: pal.brand.withValues(alpha: 0.45)),
                ),
                child: Text(_status!, style: TextStyle(fontSize: 12, color: pal.text)),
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
                  label: Text(_editorOpen ? 'Ocultar editor' : 'Personalizar tema', style: const TextStyle(fontSize: 11.5)),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                for (final DesktopPalette p in all)
                  InkWell(
                    key: ValueKey<String>('theme-card-${p.id}'),
                    onTap: () => unawaited(_selectPalette(p)),
                    borderRadius: BorderRadius.circular(10),
                    child: Container(
                      width: 170,
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: p.panel,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: current.id == p.id ? pal.brand : pal.line,
                          width: current.id == p.id ? 2 : 1,
                        ),
                      ),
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
                                Text('PROPIO', style: TextStyle(fontFamily: Orbita.mono, fontSize: 8.5, color: p.brand)),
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
                            style: TextStyle(fontFamily: Orbita.mono, fontSize: 9.5, color: p.dim),
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),

            const SizedBox(height: 14),
            // 2. Finish & Button Style + Tinte de proyecto
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: pal.panel2,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: pal.line),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  LayoutBuilder(
                    builder: (BuildContext _, BoxConstraints constraints) {
                      final Widget finishSection = Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text('Acabado visual', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.dim)),
                          const SizedBox(height: 6),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: <Widget>[
                              for (final PaletteTreatment t in PaletteTreatment.values)
                                ChoiceChip(
                                  key: ValueKey<String>('theme-treatment-${t.id}'),
                                  label: Text(t.label, style: const TextStyle(fontSize: 11.5)),
                                  selected: _draft.treatment == t,
                                  onSelected: (bool sel) {
                                    if (!sel) return;
                                    _pushDraft(_draft.copyWith(treatment: t));
                                    ctrl.setTreatment(t);
                                    unawaited(_persistPrefs(<String, Object?>{'treatment': t.id}));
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
                            Text('Estilo de botones', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.dim)),
                            const SizedBox(height: 6),
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: <Widget>[
                                for (final DesktopButtonStyle s in DesktopButtonStyle.values)
                                  ChoiceChip(
                                    key: ValueKey<String>('theme-btnstyle-${s.id}'),
                                    label: Text(s.label, style: const TextStyle(fontSize: 11.5)),
                                    selected: bs == s,
                                    onSelected: (bool sel) {
                                      if (!sel) return;
                                      ctrl.setButtonStyle(s);
                                      unawaited(_persistPrefs(<String, Object?>{'button_style': s.id}));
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
                        style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, fontWeight: FontWeight.w600, color: pal.text),
                      ),
                      subtitle: Text(
                        'Tiñe filas activas/trabajando y pestañas con el color propio del ícono de cada proyecto.',
                        style: TextStyle(fontSize: 11.5, color: pal.dim),
                      ),
                      value: tintOn,
                      onChanged: (bool next) {
                        ctrl.setProjectTint(next);
                        unawaited(_persistPrefs(<String, Object?>{'project_tint': next}).then((_) {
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
              Container(
                key: const ValueKey<String>('custom-theme-editor'),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: pal.panel2,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: pal.brand.withValues(alpha: 0.45)),
                ),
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
                        FilledButton(
                          key: const ValueKey<String>('theme-save-btn'),
                          onPressed: _savingTheme ? null : () => unawaited(_saveCustomTheme(asNew: false)),
                          child: const Text('Guardar'),
                        ),
                        OutlinedButton(
                          key: const ValueKey<String>('theme-save-new-btn'),
                          onPressed: _savingTheme ? null : () => unawaited(_saveCustomTheme(asNew: true)),
                          child: const Text('Guardar nuevo'),
                        ),
                        if (_draft.isCustom)
                          TextButton(
                            key: const ValueKey<String>('theme-delete-btn'),
                            onPressed: _savingTheme ? null : () => unawaited(_deleteCustomTheme()),
                            child: Text(
                              _confirmDelete ? 'Confirmar borrar' : 'Borrar',
                              style: TextStyle(color: pal.err),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 10),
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
                    Text('Tokens UI (10) + Terminal (fg / cursor)', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.dim)),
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
                    Text('Paleta ANSI 16 colores (pal0..15)', style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, color: pal.dim)),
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
        style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, fontWeight: FontWeight.w700, color: c),
      ),
    );
  }

  Widget _tokenSwatch(DesktopPalette pal, String key, String label, Color color, ValueChanged<Color> onPicked) {
    return InkWell(
      key: ValueKey<String>('theme-token-$key'),
      onTap: () => unawaited(_pickHexColor(label, color, onPicked)),
      borderRadius: BorderRadius.circular(7),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        decoration: BoxDecoration(
          color: pal.panel,
          borderRadius: BorderRadius.circular(7),
          border: Border.all(color: pal.line),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Container(
              width: 14,
              height: 14,
              decoration: BoxDecoration(
                color: color,
                borderRadius: BorderRadius.circular(3.5),
                border: Border.all(color: pal.line2),
              ),
            ),
            const SizedBox(width: 6),
            Text(label, style: TextStyle(fontSize: 11, color: pal.text)),
            const SizedBox(width: 5),
            Text(colorToHex(color), style: TextStyle(fontFamily: Orbita.mono, fontSize: 9.5, color: pal.faint)),
          ],
        ),
      ),
    );
  }

  Widget _buildProjectIconEditor(DesktopPalette pal) {
    return Container(
      key: const ValueKey<String>('project-icon-editor'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: pal.panel2,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: pal.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.apps_rounded, size: 15, color: pal.brand),
              const SizedBox(width: 6),
              Text(
                'Ícono de proyecto por sesión',
                style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, fontWeight: FontWeight.w700, color: pal.text),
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
                  ProjectAvatar(
                    session: _selectedSession!,
                    label: widget.sessions
                        .firstWhere(
                          (SessionSummary s) => s.session == _selectedSession,
                          orElse: () => widget.sessions.first,
                        )
                        .label,
                    size: 32,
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
                      if (v == null) return;
                      setState(() => _selectedSession = v);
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
                for (final (String id, String lbl) in const <(String, String)>[
                  ('auto', 'Auto'),
                  ('letters', 'Letras'),
                  ('emoji', 'Emoji'),
                  ('file', 'Archivo del repo'),
                  ('image', 'Subir imagen'),
                ])
                  ChoiceChip(
                    key: ValueKey<String>('icon-kind-$id'),
                    label: Text(lbl, style: const TextStyle(fontSize: 11.5)),
                    selected: _iconKind == id,
                    onSelected: (bool sel) {
                      if (sel) setState(() => _iconKind = id);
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
                          InkWell(
                            onTap: () => setState(() => _iconColor = c),
                            child: Container(
                              width: 24,
                              height: 24,
                              decoration: BoxDecoration(
                                color: c,
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(
                                  color: _iconColor == c ? Colors.white : pal.line2,
                                  width: _iconColor == c ? 2 : 1,
                                ),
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
                Text('Buscando íconos en el repositorio…', style: TextStyle(fontSize: 11.5, color: pal.faint))
              else if (_candidates.isEmpty)
                Text('No se encontraron favicons o logos en el proyecto.', style: TextStyle(fontSize: 11.5, color: pal.faint))
              else
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: <Widget>[
                    for (final Map<String, Object?> c in _candidates)
                      ChoiceChip(
                        label: Text(
                          readString(c, 'file', readString(c, 'rel', readString(c, 'path'))),
                          style: const TextStyle(fontFamily: Orbita.mono, fontSize: 10.5),
                        ),
                        selected: _selectedCandidatePath == readString(c, 'path'),
                        onSelected: (bool sel) {
                          if (sel) setState(() => _selectedCandidatePath = readString(c, 'path'));
                        },
                      ),
                  ],
                ),
            ] else if (_iconKind == 'image') ...<Widget>[
              Row(
                children: <Widget>[
                  OutlinedButton.icon(
                    onPressed: () => unawaited(_pickImageFile()),
                    icon: const Icon(Icons.upload_file_rounded, size: 15),
                    label: const Text('Elegir archivo PNG/SVG/WebP'),
                  ),
                  const SizedBox(width: 10),
                  if (_uploadedFileName != null)
                    Text(_uploadedFileName!, style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.done)),
                ],
              ),
            ],
            const SizedBox(height: 10),
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton(
                key: const ValueKey<String>('icon-apply-btn'),
                onPressed: _savingIcon ? null : () => unawaited(_applyProjectIcon()),
                child: Text(_savingIcon ? 'Aplicando…' : 'Aplicar ícono'),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
