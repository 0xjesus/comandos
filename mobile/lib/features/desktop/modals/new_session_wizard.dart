import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/api/api_client.dart';
import '../../../core/connection.dart';
import '../../../core/locator.dart';
import '../../../core/models/json_read.dart';
import '../../../core/models/provider_registry.dart';
import '../../../ui/palettes.dart';
import '../../../ui/theme.dart';
import '../../new_session/wizard_model.dart';
import '../desktop_api.dart';

/// Opens M4 Desktop New Session Wizard (`+`, `Ctrl+T`) or «Iniciar IA aquí» (`Ctrl+Shift+A`)
/// when [configureSession] / [configurePane] are provided.
///
/// Returns the created/configured session name or `null` if cancelled.
Future<String?> showDesktopNewSessionWizard(
  BuildContext context, {
  String? configureSession,
  String? configurePane,
  String? initialCwd,
}) {
  return showDialog<String>(
    context: context,
    builder: (BuildContext ctx) => Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(20),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 780, maxHeight: 720),
        child: DesktopNewSessionWizard(
          configureSession: configureSession,
          configurePane: configurePane,
          initialCwd: initialCwd,
        ),
      ),
    ),
  );
}

class DesktopNewSessionWizard extends StatefulWidget {
  const DesktopNewSessionWizard({
    super.key,
    this.configureSession,
    this.configurePane,
    this.initialCwd,
  });

  final String? configureSession;
  final String? configurePane;
  final String? initialCwd;

  bool get isConfigureMode => configureSession != null && configureSession!.isNotEmpty;

  @override
  State<DesktopNewSessionWizard> createState() => _DesktopNewSessionWizardState();
}

class _DesktopNewSessionWizardState extends State<DesktopNewSessionWizard> {
  final TextEditingController _folderCtrl = TextEditingController();
  final TextEditingController _modelFilterCtrl = TextEditingController();
  final TextEditingController _newProfileNameCtrl = TextEditingController();

  late final WizardModel _model = WizardModel(const ProviderRegistry(), WizardSelection.defaults());

  bool _loading = true;
  bool _submitting = false;
  bool _danger = false;
  String? _status;

  // Folder browser & search state
  String _selectedCwd = '';
  String _home = '';
  bool _cwdExists = true;
  int _findSeq = 0;
  List<Map<String, Object?>> _findResults = const <Map<String, Object?>>[];
  List<Map<String, Object?>> _dirEntries = const <Map<String, Object?>>[];

  // Extra accounts / opencode models / model tiers / profiles
  List<AccountEntry> _extraHarnessAccounts = const <AccountEntry>[];
  List<AccountEntry> _extraMotorAccounts = const <AccountEntry>[];
  List<MotorModel> _opencodeModels = const <MotorModel>[];
  List<(RegExp, String)> _tierRules = const <(RegExp, String)>[];
  List<Map<String, Object?>> _profiles = const <Map<String, Object?>>[];
  String? _selectedProfileId;
  bool _showSaveProfile = false;

  DesktopApi? get _api {
    final ComandosApi? raw = sl.maybe<Connection>()?.api;
    return raw == null ? null : DesktopApi(raw);
  }

  @override
  void initState() {
    super.initState();
    if (widget.initialCwd != null && widget.initialCwd!.isNotEmpty) {
      _selectedCwd = widget.initialCwd!;
      _folderCtrl.text = widget.initialCwd!;
    }
    unawaited(_bootstrap());
  }

  @override
  void dispose() {
    _folderCtrl.dispose();
    _modelFilterCtrl.dispose();
    _newProfileNameCtrl.dispose();
    super.dispose();
  }

  Future<void> _bootstrap() async {
    final DesktopApi? api = _api;
    if (api == null) {
      setState(() {
        _loading = false;
        _status = 'Sin conexión al servidor.';
      });
      return;
    }
    setState(() => _loading = true);
    try {
      final List<Object?> res = await Future.wait<Object?>(<Future<Object?>>[
        api.getProviders(),
        api.getModelTiers().catchError((Object _) => const <String, Object?>{}),
        api.getSessionProfiles().catchError((Object _) => const <String, Object?>{}),
        api.fsDirs(path: _selectedCwd.isEmpty ? '~' : _selectedCwd).catchError((Object _) => const <String, Object?>{}),
      ]);
      if (!mounted) return;
      final ProviderRegistry? reg = ProviderRegistry.tryParse(res[0]);
      if (reg != null) {
        _model.registry = reg;
        _model.selectDefaults();
        _model.normalize();
      }
      final Map<String, Object?> tiersMap = (res[1] as Map<String, Object?>?) ?? const <String, Object?>{};
      final List<(RegExp, String)> parsedTiers = <(RegExp, String)>[];
      for (final Map<String, Object?> r in readMapList(tiersMap, 'rules')) {
        final String pat = readString(r, 'match');
        final String tier = readString(r, 'tier');
        if (pat.isNotEmpty && tier.isNotEmpty) {
          try {
            parsedTiers.add((RegExp(pat, caseSensitive: false), tier));
          } catch (_) {}
        }
      }
      final Object? rawProf = res[2];
      final List<Map<String, Object?>> profs = rawProf is List
          ? <Map<String, Object?>>[for (final Object? x in rawProf) if (asMap(x) != null) asMap(x)!]
          : readMapList(asMap(rawProf) ?? const <String, Object?>{}, 'profiles');

      final Map<String, Object?> dirsMap = (res[3] as Map<String, Object?>?) ?? const <String, Object?>{};
      _applyDirsMap(dirsMap, setDefaultCwd: _selectedCwd.isEmpty);

      setState(() {
        _tierRules = parsedTiers;
        _profiles = profs;
        _loading = false;
      });
      unawaited(_syncAccountsForSelection());
      if (_model.sel.motor == 'opencode' || _model.sel.harness == 'opencode') {
        unawaited(_loadOpencodeModels());
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _status = 'Error cargando proveedores: $e';
        });
      }
    }
  }

  void _applyDirsMap(Map<String, Object?> m, {bool setDefaultCwd = false}) {
    final String path = readString(m, 'path', readString(m, 'base'));
    final String home = readString(m, 'home');
    if (home.isNotEmpty) _home = home;
    if (setDefaultCwd && path.isNotEmpty) {
      _selectedCwd = path;
      _folderCtrl.text = path;
    }
    _cwdExists = m['exists'] != false;
    final List<Map<String, Object?>> entries = <Map<String, Object?>>[];
    final Object? rawDirs = m['dirs'] ?? m['entries'];
    if (rawDirs is List) {
      for (final Object? item in rawDirs) {
        if (item is String) {
          final String full = path.endsWith('/') ? '$path$item' : '$path/$item';
          entries.add(<String, Object?>{'name': item, 'path': full});
        } else if (item is Map) {
          entries.add(item.cast<String, Object?>());
        }
      }
    }
    _dirEntries = entries;
  }

  Future<void> _onFolderQueryChanged(String q) async {
    final DesktopApi? api = _api;
    if (api == null) return;
    final int seq = ++_findSeq;
    final String t = q.trim();
    if (t.isEmpty) {
      setState(() => _findResults = const <Map<String, Object?>>[]);
      return;
    }
    if (t.startsWith('/') || t.startsWith('~')) {
      try {
        final Map<String, Object?> d = await api.fsDirs(path: t);
        if (!mounted || seq != _findSeq) return;
        setState(() {
          _findResults = const <Map<String, Object?>>[];
          _selectedCwd = readString(d, 'path', t);
          _applyDirsMap(d);
        });
      } catch (_) {}
      return;
    }
    try {
      final Object? raw = await api.fsFind(t);
      if (!mounted || seq != _findSeq) return;
      final Map<String, Object?> rawMap = asMap(raw) ?? const <String, Object?>{};
      final List<Map<String, Object?>> fromResults = readMapList(rawMap, 'results');
      final List<Map<String, Object?>> fromDirs = readMapList(rawMap, 'dirs');
      final List<Map<String, Object?>> found = raw is List
          ? <Map<String, Object?>>[for (final Object? x in raw) if (asMap(x) != null) asMap(x)!]
          : (fromResults.isNotEmpty
              ? fromResults
              : (fromDirs.isNotEmpty ? fromDirs : readMapList(rawMap, 'items')));
      setState(() => _findResults = found);
    } catch (_) {}
  }

  String _tierForModel(String modelId) {
    for (final (RegExp re, String tier) in _tierRules) {
      if (re.hasMatch(modelId)) return tier;
    }
    return '';
  }

  Future<void> _browseDir(String path) async {
    final DesktopApi? api = _api;
    if (api == null) return;
    setState(() {
      _selectedCwd = path;
      _folderCtrl.text = path;
      _findResults = const <Map<String, Object?>>[];
    });
    try {
      final Map<String, Object?> d = await api.fsDirs(path: path);
      if (mounted) setState(() => _applyDirsMap(d));
    } catch (_) {}
  }

  Future<void> _mkdir(String path) async {
    final DesktopApi? api = _api;
    if (api == null || path.trim().isEmpty) return;
    try {
      final Map<String, Object?> r = await api.fsMkdir(path.trim());
      final String created = readString(r, 'path', path.trim());
      if (!mounted) return;
      setState(() {
        _cwdExists = true;
        _status = 'Carpeta creada: $created';
      });
      await _browseDir(created);
    } catch (e) {
      if (mounted) setState(() => _status = 'No se pudo crear carpeta: $e');
    }
  }

  Future<void> _syncAccountsForSelection() async {
    final DesktopApi? api = _api;
    if (api == null) return;
    final String h = _model.sel.harness;
    final String m = _model.sel.motor;
    try {
      final List<AccountEntry> hAcc =
          (h.isNotEmpty && h != 'shell') ? await api.getAccounts(h).catchError((Object _) => const <AccountEntry>[]) : const <AccountEntry>[];
      final List<AccountEntry> mAcc =
          (m.isNotEmpty && m != h) ? await api.getAccounts(m).catchError((Object _) => const <AccountEntry>[]) : const <AccountEntry>[];
      if (!mounted) return;
      setState(() {
        _extraHarnessAccounts = hAcc;
        _extraMotorAccounts = mAcc;
      });
    } catch (_) {}
  }

  Future<void> _loadOpencodeModels() async {
    final DesktopApi? api = _api;
    if (api == null) return;
    try {
      final Object? raw = await api.getOpencodeModels();
      final List<Object?> items = <Object?>[];
      if (raw is List) {
        items.addAll(raw);
      } else {
        final Map<String, Object?>? m = asMap(raw);
        if (m != null) {
          if (m['providers'] is List) {
            for (final Object? p in m['providers']! as List<Object?>) {
              final Map<String, Object?>? pm = asMap(p);
              if (pm != null && pm['models'] is List) {
                items.addAll(pm['models']! as List<Object?>);
              }
            }
          }
          if (items.isEmpty && m['models'] is List) {
            items.addAll(m['models']! as List<Object?>);
          }
        }
      }
      final List<MotorModel> parsed = <MotorModel>[
        for (final Object? x in items)
          if (x is String && x.isNotEmpty)
            MotorModel(id: x, name: x)
          else if (x is Map)
            MotorModel.fromJson(x.cast<String, Object?>()),
      ];
      if (mounted) setState(() => _opencodeModels = parsed);
    } catch (_) {}
  }

  Future<void> _applyProfile(String profileId) async {
    final DesktopApi? api = _api;
    if (api == null) return;
    try {
      final Map<String, Object?> res = await api.applySessionProfile(<String, Object?>{
        'profileId': profileId,
        'cwd': _selectedCwd,
      });
      if (!mounted) return;
      setState(() {
        _selectedProfileId = profileId;
        _model.applyProfileDraft(profileId, asMap(res['launchDraft']) ?? const <String, Object?>{});
        _status = readString(res, 'note', 'Perfil aplicado.');
      });
      unawaited(_syncAccountsForSelection());
      if (_model.sel.motor == 'opencode' || _model.sel.harness == 'opencode') {
        unawaited(_loadOpencodeModels());
      }
    } catch (e) {
      if (mounted) setState(() => _status = 'Error aplicando perfil: $e');
    }
  }

  Future<void> _saveCurrentProfile() async {
    final DesktopApi? api = _api;
    final String name = _newProfileNameCtrl.text.trim();
    if (api == null || name.isEmpty) return;
    try {
      await api.saveSessionProfile(<String, Object?>{
        'name': name,
        'harness': _model.sel.harness,
        'motor': _model.sel.motor,
        'model': _model.sel.model,
        'effort': _model.sel.effort,
        'harnessAccount': _model.sel.harnessAccount,
        'motorAccount': _model.sel.motorAccount,
      });
      _newProfileNameCtrl.clear();
      final Object? rawProf = await api.getSessionProfiles();
      final List<Map<String, Object?>> profs = rawProf is List
          ? <Map<String, Object?>>[for (final Object? x in rawProf) if (asMap(x) != null) asMap(x)!]
          : readMapList(asMap(rawProf) ?? const <String, Object?>{}, 'profiles');
      if (mounted) {
        setState(() {
          _profiles = profs;
          _showSaveProfile = false;
          _status = 'Perfil «$name» guardado.';
        });
      }
    } catch (e) {
      if (mounted) setState(() => _status = 'Error guardando perfil: $e');
    }
  }

  Future<void> _submit({required bool shellOnly}) async {
    final DesktopApi? api = _api;
    if (api == null || _submitting) return;
    final String cwd = _selectedCwd.trim().isEmpty ? _folderCtrl.text.trim() : _selectedCwd.trim();
    if (!widget.isConfigureMode && cwd.isEmpty) {
      setState(() => _status = 'Elige una carpeta primero.');
      return;
    }
    setState(() {
      _submitting = true;
      _status = null;
    });
    try {
      if (widget.isConfigureMode) {
        final Map<String, Object?> payload = <String, Object?>{
          'session': widget.configureSession,
          if (widget.configurePane != null && widget.configurePane!.isNotEmpty) 'pane': widget.configurePane,
          'harness': _model.sel.harness,
          'motor': _model.sel.motor,
          'routeId': _model.sel.routeId,
          'model': _model.sel.model,
          'effort': _model.sel.effort,
          'harnessAccount': _model.sel.harnessAccount,
          'motorAccount': _model.sel.motorAccount,
          'danger': _danger,
          if (_selectedProfileId != null) 'profileId': _selectedProfileId,
        };
        await api.configureSession(payload);
        if (!mounted) return;
        if (Navigator.of(context).canPop()) {
          Navigator.of(context).pop(widget.configureSession);
        } else {
          setState(() => _submitting = false);
        }
      } else {
        final Map<String, Object?> body = _model.createBody(cwd: cwd, danger: _danger, shell: shellOnly);
        final Map<String, Object?> res = await api.createSession(body);
        if (!mounted) return;
        final String created = readString(res, 'session', 'local');
        if (Navigator.of(context).canPop()) {
          Navigator.of(context).pop(created);
        } else {
          setState(() => _submitting = false);
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _submitting = false;
          _status = 'No se pudo iniciar la sesión: $e';
        });
      }
    }
  }

  List<MotorModel> _filteredModels() {
    final List<MotorModel> base =
        (_model.sel.motor == 'opencode' || _model.sel.harness == 'opencode') && _opencodeModels.isNotEmpty
            ? _opencodeModels
            : _model.modelList;
    final String q = _modelFilterCtrl.text.trim().toLowerCase();
    if (q.isEmpty) return base;
    return base
        .where((MotorModel m) => m.id.toLowerCase().contains(q) || (m.name?.toLowerCase().contains(q) ?? false))
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final List<WizardChip> presets = _model.presetChips;
    final List<WizardChip> harnesses = _model.harnessChips;
    final List<WizardChip> motors = _model.motorChips;
    final List<MotorModel> models = _filteredModels();
    final List<WizardChip> efforts = _model.effortChips;

    final List<WizardChip> harnessAccts = _model.harnessAccountChips.isNotEmpty
        ? _model.harnessAccountChips
        : <WizardChip>[
            for (final AccountEntry a in _extraHarnessAccounts)
              WizardChip(id: a.alias, label: a.alias, disabled: !a.selectable),
          ];
    final List<WizardChip> motorAccts = _model.motorAccountChips.isNotEmpty
        ? _model.motorAccountChips
        : <WizardChip>[
            for (final AccountEntry a in _extraMotorAccounts)
              WizardChip(id: a.alias, label: a.alias, disabled: !a.selectable),
          ];

    return Container(
      key: const ValueKey<String>('desktop-new-session-wizard'),
      decoration: BoxDecoration(
        color: pal.panel,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: pal.line2),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // Header
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 10, 10),
            child: Row(
              children: <Widget>[
                Icon(widget.isConfigureMode ? Icons.auto_awesome_rounded : Icons.add_box_outlined, size: 18, color: pal.brand),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    widget.isConfigureMode
                        ? 'Iniciar IA aquí · ${widget.configureSession} ${widget.configurePane ?? ''}'
                        : 'Nueva sesión (Ctrl+Shift+N)',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 14.5, fontWeight: FontWeight.w700, color: pal.text),
                  ),
                ),
                IconButton(
                  onPressed: () => Navigator.of(context).pop(),
                  icon: Icon(Icons.close_rounded, size: 18, color: pal.dim),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: pal.line),
          if (_status != null)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
              color: pal.brand.withValues(alpha: 0.12),
              child: Text(_status!, style: TextStyle(fontSize: 12, color: pal.text)),
            ),
          Expanded(
            child: _loading
                ? Center(child: Text('Cargando proveedores y carpetas…', style: TextStyle(color: pal.dim)))
                : ListView(
                    padding: const EdgeInsets.all(16),
                    children: <Widget>[
                      if (!widget.isConfigureMode) ...<Widget>[
                        _sectionTitle(pal, 'Carpeta del proyecto'),
                        Row(
                          children: <Widget>[
                            Expanded(
                              child: TextField(
                                key: const ValueKey<String>('wizard-folder-input'),
                                controller: _folderCtrl,
                                decoration: const InputDecoration(
                                  hintText: 'Buscar proyecto o escribir ruta (/ o ~)…',
                                  prefixIcon: Icon(Icons.folder_outlined, size: 16),
                                  isDense: true,
                                ),
                                onChanged: (String v) => unawaited(_onFolderQueryChanged(v)),
                                onSubmitted: (String v) => unawaited(_browseDir(v.trim())),
                              ),
                            ),
                            if (!_cwdExists && _folderCtrl.text.trim().isNotEmpty) ...<Widget>[
                              const SizedBox(width: 8),
                              OutlinedButton.icon(
                                key: const ValueKey<String>('wizard-mkdir-btn'),
                                onPressed: () => unawaited(_mkdir(_folderCtrl.text)),
                                icon: const Icon(Icons.create_new_folder_outlined, size: 15),
                                label: const Text('Crear carpeta'),
                              ),
                            ],
                          ],
                        ),
                        if (_selectedCwd.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 5),
                            child: Text(
                              'Seleccionada: ${_home.isNotEmpty && _selectedCwd.startsWith(_home) ? _selectedCwd.replaceFirst(_home, '~') : _selectedCwd}',
                              style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.brand),
                            ),
                          ),
                        if (_findResults.isNotEmpty) ...<Widget>[
                          const SizedBox(height: 6),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: <Widget>[
                              for (final Map<String, Object?> d in _findResults.take(8))
                                ActionChip(
                                  label: Text(
                                    readString(d, 'short', readString(d, 'name', readString(d, 'rel', readString(d, 'path')))),
                                    style: const TextStyle(fontFamily: Orbita.mono, fontSize: 11),
                                  ),
                                  onPressed: () => unawaited(_browseDir(readString(d, 'path', readString(d, 'rel')))),
                                ),
                            ],
                          ),
                        ] else if (_dirEntries.isNotEmpty) ...<Widget>[
                          const SizedBox(height: 6),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: <Widget>[
                              for (final Map<String, Object?> d in _dirEntries.take(8))
                                ActionChip(
                                  label: Text(readString(d, 'name'), style: const TextStyle(fontFamily: Orbita.mono, fontSize: 11)),
                                  onPressed: () => unawaited(_browseDir(readString(d, 'path'))),
                                ),
                            ],
                          ),
                        ],
                        const SizedBox(height: 16),
                      ],

                      // Profiles strip
                      Row(
                        children: <Widget>[
                          _sectionTitle(pal, 'Perfiles'),
                          const Spacer(),
                          TextButton.icon(
                            key: const ValueKey<String>('wizard-save-profile-toggle'),
                            onPressed: () => setState(() => _showSaveProfile = !_showSaveProfile),
                            icon: const Icon(Icons.bookmark_add_outlined, size: 14),
                            label: const Text('Guardar perfil', style: TextStyle(fontSize: 11)),
                          ),
                        ],
                      ),
                      if (_showSaveProfile)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: Row(
                            children: <Widget>[
                              Expanded(
                                child: TextField(
                                  key: const ValueKey<String>('wizard-profile-name-input'),
                                  controller: _newProfileNameCtrl,
                                  decoration: const InputDecoration(hintText: 'Nombre del perfil…', isDense: true),
                                ),
                              ),
                              const SizedBox(width: 8),
                              FilledButton(
                                key: const ValueKey<String>('wizard-profile-save-btn'),
                                onPressed: () => unawaited(_saveCurrentProfile()),
                                child: const Text('Guardar'),
                              ),
                            ],
                          ),
                        ),
                      if (_profiles.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 14),
                          child: Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: <Widget>[
                              for (final Map<String, Object?> p in _profiles)
                                ChoiceChip(
                                  key: ValueKey<String>('wizard-profile-${readString(p, 'id')}'),
                                  label: Text(readString(p, 'name', readString(p, 'id'))),
                                  selected: _selectedProfileId == readString(p, 'id'),
                                  onSelected: (_) => unawaited(_applyProfile(readString(p, 'id'))),
                                ),
                            ],
                          ),
                        ),

                      // Presets
                      if (presets.isNotEmpty) ...<Widget>[
                        _sectionTitle(pal, 'Atajos / Presets'),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: <Widget>[
                            for (final WizardChip c in presets)
                              ChoiceChip(
                                key: ValueKey<String>('wizard-preset-${c.id}'),
                                label: Text(c.label),
                                selected: _model.currentPresetId == c.id,
                                onSelected: c.disabled
                                    ? null
                                    : (_) {
                                        setState(() => _model.applyPresetId(c.id));
                                        unawaited(_syncAccountsForSelection());
                                        if (_model.sel.motor == 'opencode' || _model.sel.harness == 'opencode') {
                                          unawaited(_loadOpencodeModels());
                                        }
                                      },
                              ),
                          ],
                        ),
                        const SizedBox(height: 14),
                      ],

                      // Harness
                      _sectionTitle(pal, 'Harness / Agente'),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: <Widget>[
                          for (final WizardChip c in harnesses)
                            ChoiceChip(
                              key: ValueKey<String>('wizard-harness-${c.id}'),
                              label: Text(c.label),
                              selected: _model.sel.harness == c.id,
                              onSelected: c.disabled
                                  ? null
                                  : (_) {
                                      setState(() => _model.pickHarness(c.id));
                                      unawaited(_syncAccountsForSelection());
                                      if (c.id == 'opencode') unawaited(_loadOpencodeModels());
                                    },
                            ),
                        ],
                      ),

                      if (!_model.isShell) ...<Widget>[
                        const SizedBox(height: 14),
                        _sectionTitle(pal, 'Motor'),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: <Widget>[
                            for (final WizardChip c in motors)
                              ChoiceChip(
                                key: ValueKey<String>('wizard-motor-${c.id}'),
                                label: Text(c.label),
                                selected: _model.sel.motor == c.id,
                                onSelected: c.disabled
                                    ? null
                                    : (_) {
                                        setState(() => _model.pickMotor(c.id));
                                        unawaited(_syncAccountsForSelection());
                                        if (c.id == 'opencode') unawaited(_loadOpencodeModels());
                                      },
                              ),
                          ],
                        ),

                        const SizedBox(height: 14),
                        Wrap(
                          spacing: 10,
                          runSpacing: 6,
                          alignment: WrapAlignment.spaceBetween,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: <Widget>[
                            _sectionTitle(pal, 'Modelo'),
                            SizedBox(
                              width: 220,
                              child: TextField(
                                key: const ValueKey<String>('wizard-model-filter'),
                                controller: _modelFilterCtrl,
                                decoration: const InputDecoration(
                                  hintText: 'Filtrar modelo…',
                                  prefixIcon: Icon(Icons.search_rounded, size: 15),
                                  isDense: true,
                                ),
                                onChanged: (_) => setState(() {}),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: <Widget>[
                            for (final MotorModel m in models.take(24))
                              Builder(builder: (BuildContext _) {
                                final String tier = _tierForModel(m.id);
                                return ChoiceChip(
                                  key: ValueKey<String>('wizard-model-${m.id}'),
                                  label: Text(
                                    tier.isNotEmpty ? '${m.name ?? m.id} · $tier' : (m.name ?? m.id),
                                    style: const TextStyle(fontFamily: Orbita.mono, fontSize: 11),
                                  ),
                                  selected: _model.sel.model == m.id,
                                  onSelected: (_) => setState(() => _model.pickModel(m.id)),
                                );
                              }),
                          ],
                        ),

                        if (efforts.isNotEmpty) ...<Widget>[
                          const SizedBox(height: 14),
                          _sectionTitle(pal, 'Esfuerzo / Pensamiento'),
                          Wrap(
                            spacing: 6,
                            children: <Widget>[
                              for (final WizardChip e in efforts)
                                ChoiceChip(
                                  key: ValueKey<String>('wizard-effort-${e.id}'),
                                  label: Text(e.label),
                                  selected: _model.sel.effort == e.id,
                                  onSelected: (_) => setState(() => _model.pickEffort(e.id)),
                                ),
                            ],
                          ),
                        ],
                      ],

                      if (harnessAccts.isNotEmpty) ...<Widget>[
                        const SizedBox(height: 14),
                        _sectionTitle(pal, 'Cuenta del harness'),
                        Wrap(
                          spacing: 6,
                          children: <Widget>[
                            for (final WizardChip a in harnessAccts)
                              ChoiceChip(
                                key: ValueKey<String>('wizard-hacct-${a.id}'),
                                label: Text(a.label),
                                selected: _model.sel.harnessAccount == a.id,
                                onSelected: a.disabled ? null : (_) => setState(() => _model.pickHarnessAccount(a.id)),
                              ),
                          ],
                        ),
                      ],

                      if (motorAccts.isNotEmpty) ...<Widget>[
                        const SizedBox(height: 14),
                        _sectionTitle(pal, 'Cuenta del motor'),
                        Wrap(
                          spacing: 6,
                          children: <Widget>[
                            for (final WizardChip a in motorAccts)
                              ChoiceChip(
                                key: ValueKey<String>('wizard-macct-${a.id}'),
                                label: Text(a.label),
                                selected: _model.sel.motorAccount == a.id,
                                onSelected: a.disabled ? null : (_) => setState(() => _model.pickMotorAccount(a.id)),
                              ),
                          ],
                        ),
                      ],

                      const SizedBox(height: 12),
                      SwitchListTile(
                        key: const ValueKey<String>('wizard-danger-switch'),
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                        title: Text(
                          'dangerously-skip-permissions',
                          style: TextStyle(fontFamily: Orbita.mono, fontSize: 12, fontWeight: FontWeight.w700, color: pal.waiting),
                        ),
                        subtitle: Text(
                          'Inicia el agente sin pedir confirmación interactiva para comandos.',
                          style: TextStyle(fontSize: 11, color: pal.dim),
                        ),
                        value: _danger,
                        onChanged: (bool v) => setState(() => _danger = v),
                      ),
                    ],
                  ),
          ),
          Divider(height: 1, color: pal.line),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
            child: Row(
              children: <Widget>[
                if (!widget.isConfigureMode)
                  OutlinedButton.icon(
                    key: const ValueKey<String>('wizard-shell-only-btn'),
                    onPressed: _submitting ? null : () => unawaited(_submit(shellOnly: true)),
                    icon: const Icon(Icons.terminal_rounded, size: 15),
                    label: const Text('Solo terminal'),
                  ),
                const Spacer(),
                TextButton(
                  onPressed: _submitting ? null : () => Navigator.of(context).pop(),
                  child: const Text('Cancelar'),
                ),
                const SizedBox(width: 8),
                FilledButton.icon(
                  key: const ValueKey<String>('wizard-submit-btn'),
                  onPressed: _submitting ? null : () => unawaited(_submit(shellOnly: false)),
                  icon: Icon(widget.isConfigureMode ? Icons.auto_awesome_rounded : Icons.rocket_launch_rounded, size: 15),
                  label: Text(
                    _submitting
                        ? 'Iniciando…'
                        : (widget.isConfigureMode ? 'Iniciar IA aquí' : 'Crear sesión'),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _sectionTitle(DesktopPalette pal, String text) => Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Text(
          text,
          style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, color: pal.dim),
        ),
      );
}
