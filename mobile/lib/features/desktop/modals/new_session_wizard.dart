import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/api/api_client.dart';
import '../../../core/api/api_errors.dart';
import '../../../core/connection.dart';
import '../../../core/locator.dart';
import '../../../core/models/json_read.dart';
import '../../../core/models/provider_registry.dart';
import '../../../ui/palettes.dart';
import '../../../ui/theme.dart';
import '../../../ui/widgets/async_view.dart';
import '../../../ui/widgets/busy_button.dart';
import '../../../ui/widgets/skeletons.dart';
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

enum _NoticeTone { ok, err, info }

/// Aviso bajo la cabecera: siempre con el texto completo.
class _Notice {
  const _Notice(this.text, this.tone);

  final String text;
  final _NoticeTone tone;
}

class _DesktopNewSessionWizardState extends State<DesktopNewSessionWizard> {
  /// Partes opcionales del arranque: si fallan, el asistente sigue sirviendo y
  /// se avisa con «Reintentar» (no se tragan en silencio).
  static const String _kTiers = 'niveles de modelo';
  static const String _kProfiles = 'perfiles';
  static const String _kDirs = 'carpetas';
  static const Object _failed = Object();

  final TextEditingController _folderCtrl = TextEditingController();
  final TextEditingController _modelFilterCtrl = TextEditingController();
  final TextEditingController _newProfileNameCtrl = TextEditingController();

  late final WizardModel _model = WizardModel(const ProviderRegistry(), WizardSelection.defaults());

  bool _loading = true;

  /// La carga lleva más de ~5 s.
  bool _slow = false;

  /// Motivo por el que no se pudieron leer los proveedores (sin ellos no hay
  /// formulario: nunca se muestran opciones por defecto como si fueran reales).
  String? _loadError;
  final Set<String> _softFailed = <String>{};
  bool _retryingSoft = false;
  bool _submitting = false;
  bool _danger = false;
  _Notice? _notice;

  /// Generaciones: descartan respuestas tardías de una petición ya sustituida.
  int _bootGen = 0;
  int _dirSeq = 0;
  int _accountsSeq = 0;
  int _opencodeSeq = 0;
  Timer? _slowTimer;

  // Folder browser & search state
  String _selectedCwd = '';
  String _home = '';
  bool _cwdExists = true;
  int _findSeq = 0;
  Timer? _findTimer;
  DateTime? _lastFindAt;
  List<Map<String, Object?>> _findResults = const <Map<String, Object?>>[];
  List<Map<String, Object?>> _dirEntries = const <Map<String, Object?>>[];

  // Extra accounts / opencode models / model tiers / profiles
  List<AccountEntry> _extraHarnessAccounts = const <AccountEntry>[];
  List<AccountEntry> _extraMotorAccounts = const <AccountEntry>[];
  List<MotorModel> _opencodeModels = const <MotorModel>[];
  String? _opencodeError;
  List<(RegExp, String)> _tierRules = const <(RegExp, String)>[];
  final Map<String, String> _tierCache = <String, String>{};
  List<Map<String, Object?>> _profiles = const <Map<String, Object?>>[];
  String? _selectedProfileId;
  String? _applyingProfileId;
  bool _showSaveProfile = false;

  // Memo de la lista de modelos filtrada (no se recalcula en cada build).
  List<MotorModel>? _modelsCache;
  Object? _modelsCacheBase;
  String _modelsCacheQuery = '';

  DesktopApi? get _api {
    final ComandosApi? raw = sl.maybe<Connection>()?.api;
    return raw == null ? null : DesktopApi(raw);
  }

  bool get _usesOpencode => _model.sel.motor == 'opencode' || _model.sel.harness == 'opencode';

  /// El formulario es real (proveedores leídos) y se puede enviar.
  bool get _ready => !_loading && _loadError == null;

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
    _bootGen++;
    _slowTimer?.cancel();
    _findTimer?.cancel();
    _folderCtrl.dispose();
    _modelFilterCtrl.dispose();
    _newProfileNameCtrl.dispose();
    super.dispose();
  }

  void _update(VoidCallback change) {
    if (!mounted) return;
    setState(change);
  }

  void _say(String text, [_NoticeTone tone = _NoticeTone.info]) => _update(() => _notice = _Notice(text, tone));

  /// Una petición opcional: su fallo no tumba el arranque, pero queda anotado.
  static Future<Object?> _soft(Future<Object?> Function() run) async {
    try {
      return await run();
    } catch (_) {
      return _failed;
    }
  }

  Future<void> _bootstrap() async {
    final int gen = ++_bootGen;
    _slowTimer?.cancel();
    _slowTimer = null;
    final DesktopApi? api = _api;
    if (api == null) {
      _update(() {
        _loading = false;
        _slow = false;
        _loadError = 'Sin conexión con el escritorio.';
      });
      return;
    }
    _update(() {
      _loading = true;
      _slow = false;
      _loadError = null;
    });
    _slowTimer = Timer(const Duration(seconds: 5), () {
      if (gen == _bootGen) _update(() => _slow = true);
    });
    try {
      final List<Object?> res = await Future.wait<Object?>(<Future<Object?>>[
        api.getProviders(),
        _soft(api.getModelTiers),
        _soft(api.getSessionProfiles),
        // «Iniciar IA aquí» no elige carpeta: no se pide el listado.
        if (!widget.isConfigureMode) _soft(() => api.fsDirs(path: _selectedCwd.isEmpty ? '~' : _selectedCwd)),
      ]);
      if (!mounted || gen != _bootGen) return;
      _slowTimer?.cancel();
      _slowTimer = null;
      final ProviderRegistry? reg = ProviderRegistry.tryParse(res[0]);
      if (reg == null) {
        throw const BadResponseException(message: 'Tu equipo respondió sin la lista de proveedores.');
      }
      _model.registry = reg;
      _model.selectDefaults();
      _model.normalize();

      final Set<String> soft = <String>{};
      List<(RegExp, String)> tiers = _tierRules;
      if (identical(res[1], _failed)) {
        soft.add(_kTiers);
      } else {
        tiers = _parseTiers(res[1]);
      }
      List<Map<String, Object?>> profs = _profiles;
      if (identical(res[2], _failed)) {
        soft.add(_kProfiles);
      } else {
        profs = _parseProfiles(res[2]);
      }
      if (!widget.isConfigureMode) {
        if (identical(res[3], _failed)) {
          soft.add(_kDirs);
        } else {
          _applyDirsMap(asMap(res[3]) ?? const <String, Object?>{}, setDefaultCwd: _selectedCwd.isEmpty);
        }
      }

      setState(() {
        _tierRules = tiers;
        _tierCache.clear();
        _profiles = profs;
        _softFailed
          ..clear()
          ..addAll(soft);
        _modelsCache = null;
        _loading = false;
        _slow = false;
      });
      unawaited(_syncAccountsForSelection());
      if (_usesOpencode) unawaited(_loadOpencodeModels());
    } catch (e) {
      if (!mounted || gen != _bootGen) return;
      _slowTimer?.cancel();
      _slowTimer = null;
      setState(() {
        _loading = false;
        _slow = false;
        _loadError = asyncErrorText(e);
      });
    }
  }

  /// Vuelve a pedir solo lo opcional que falló, sin tocar lo ya elegido.
  Future<void> _retrySoft() async {
    final DesktopApi? api = _api;
    if (api == null || _retryingSoft || _softFailed.isEmpty) return;
    final int gen = _bootGen;
    final Set<String> pending = Set<String>.of(_softFailed);
    setState(() => _retryingSoft = true);
    final Object? tiers = pending.contains(_kTiers) ? await _soft(api.getModelTiers) : null;
    final Object? profs = pending.contains(_kProfiles) ? await _soft(api.getSessionProfiles) : null;
    final Object? dirs = pending.contains(_kDirs)
        ? await _soft(() => api.fsDirs(path: _selectedCwd.isEmpty ? '~' : _selectedCwd))
        : null;
    if (!mounted || gen != _bootGen) return;
    setState(() {
      _retryingSoft = false;
      if (pending.contains(_kTiers) && !identical(tiers, _failed)) {
        _tierRules = _parseTiers(tiers);
        _tierCache.clear();
        _softFailed.remove(_kTiers);
      }
      if (pending.contains(_kProfiles) && !identical(profs, _failed)) {
        _profiles = _parseProfiles(profs);
        _softFailed.remove(_kProfiles);
      }
      if (pending.contains(_kDirs) && !identical(dirs, _failed)) {
        _applyDirsMap(asMap(dirs) ?? const <String, Object?>{}, setDefaultCwd: _selectedCwd.isEmpty);
        _softFailed.remove(_kDirs);
      }
    });
  }

  static List<(RegExp, String)> _parseTiers(Object? raw) {
    final List<(RegExp, String)> parsed = <(RegExp, String)>[];
    for (final Map<String, Object?> r in readMapList(asMap(raw) ?? const <String, Object?>{}, 'rules')) {
      final String pat = readString(r, 'match');
      final String tier = readString(r, 'tier');
      if (pat.isNotEmpty && tier.isNotEmpty) {
        try {
          parsed.add((RegExp(pat, caseSensitive: false), tier));
        } catch (_) {}
      }
    }
    return parsed;
  }

  static List<Map<String, Object?>> _parseProfiles(Object? raw) => raw is List
      ? <Map<String, Object?>>[for (final Object? x in raw) if (asMap(x) != null) asMap(x)!]
      : readMapList(asMap(raw) ?? const <String, Object?>{}, 'profiles');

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

  /// Búsqueda de carpeta al teclear: la primera tecla sale al momento y las
  /// siguientes se agrupan (una petición cada ~250 ms como mucho), en vez de
  /// una petición por tecla.
  void _onFolderTyped(String q) {
    _findTimer?.cancel();
    final DateTime now = DateTime.now();
    final DateTime? last = _lastFindAt;
    const Duration gap = Duration(milliseconds: 250);
    if (last == null || now.difference(last) >= gap) {
      _lastFindAt = now;
      unawaited(_onFolderQueryChanged(q));
      return;
    }
    _findTimer = Timer(gap - now.difference(last), () {
      _lastFindAt = DateTime.now();
      unawaited(_onFolderQueryChanged(_folderCtrl.text));
    });
  }

  Future<void> _onFolderQueryChanged(String q) async {
    final DesktopApi? api = _api;
    if (api == null || !mounted) return;
    final int seq = ++_findSeq;
    final String t = q.trim();
    if (t.isEmpty) {
      setState(() => _findResults = const <Map<String, Object?>>[]);
      return;
    }
    if (t.startsWith('/') || t.startsWith('~')) {
      final int dirSeq = ++_dirSeq;
      try {
        final Map<String, Object?> d = await api.fsDirs(path: t);
        if (!mounted || seq != _findSeq || dirSeq != _dirSeq) return;
        setState(() {
          _findResults = const <Map<String, Object?>>[];
          _selectedCwd = readString(d, 'path', t);
          _applyDirsMap(d);
        });
      } catch (_) {
        // Ruta a medio escribir: la siguiente tecla lo vuelve a intentar.
      }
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
    } catch (_) {
      // Búsqueda incremental: la siguiente tecla lo vuelve a intentar.
    }
  }

  /// Nivel del modelo según las reglas, con memo: las expresiones regulares no
  /// se evalúan en cada build.
  String _tierForModel(String modelId) => _tierCache.putIfAbsent(modelId, () {
        for (final (RegExp re, String tier) in _tierRules) {
          if (re.hasMatch(modelId)) return tier;
        }
        return '';
      });

  Future<void> _browseDir(String path) async {
    final DesktopApi? api = _api;
    if (api == null || path.isEmpty) return;
    final int seq = ++_dirSeq;
    _findSeq++;
    _findTimer?.cancel();
    setState(() {
      _selectedCwd = path;
      _folderCtrl.text = path;
      _findResults = const <Map<String, Object?>>[];
    });
    try {
      final Map<String, Object?> d = await api.fsDirs(path: path);
      if (!mounted || seq != _dirSeq) return;
      setState(() {
        _applyDirsMap(d);
        _softFailed.remove(_kDirs);
      });
    } catch (e) {
      if (!mounted || seq != _dirSeq) return;
      _say('No se pudo leer la carpeta «$path»: ${asyncErrorText(e)}', _NoticeTone.err);
    }
  }

  Future<void> _mkdir() async {
    final DesktopApi? api = _api;
    final String path = _folderCtrl.text.trim();
    if (api == null || path.isEmpty) return;
    try {
      final Map<String, Object?> r = await api.fsMkdir(path);
      final String created = readString(r, 'path', path);
      if (!mounted) return;
      setState(() {
        _cwdExists = true;
        _notice = _Notice('Carpeta creada: $created', _NoticeTone.ok);
      });
      await _browseDir(created);
    } catch (e) {
      _say('No se pudo crear la carpeta «$path»: ${asyncErrorText(e)}', _NoticeTone.err);
    }
  }

  Future<void> _syncAccountsForSelection() async {
    final DesktopApi? api = _api;
    if (api == null) return;
    final int seq = ++_accountsSeq;
    final String h = _model.sel.harness;
    final String m = _model.sel.motor;
    Future<List<AccountEntry>> accounts(String provider) async {
      try {
        return await api.getAccounts(provider);
      } catch (_) {
        return const <AccountEntry>[];
      }
    }

    final List<AccountEntry> hAcc = (h.isNotEmpty && h != 'shell') ? await accounts(h) : const <AccountEntry>[];
    final List<AccountEntry> mAcc = (m.isNotEmpty && m != h) ? await accounts(m) : const <AccountEntry>[];
    if (!mounted || seq != _accountsSeq) return;
    setState(() {
      _extraHarnessAccounts = hAcc;
      _extraMotorAccounts = mAcc;
    });
  }

  Future<void> _loadOpencodeModels() async {
    final DesktopApi? api = _api;
    if (api == null) return;
    final int seq = ++_opencodeSeq;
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
      if (!mounted || seq != _opencodeSeq) return;
      setState(() {
        _opencodeModels = parsed;
        _opencodeError = null;
        _modelsCache = null;
      });
    } catch (e) {
      if (!mounted || seq != _opencodeSeq) return;
      setState(() => _opencodeError = asyncErrorText(e));
    }
  }

  Future<void> _applyProfile(String profileId) async {
    final DesktopApi? api = _api;
    if (api == null || _applyingProfileId != null) return;
    setState(() => _applyingProfileId = profileId);
    try {
      final Map<String, Object?> res = await api.applySessionProfile(<String, Object?>{
        'profileId': profileId,
        'cwd': _selectedCwd,
      });
      if (!mounted) return;
      setState(() {
        _selectedProfileId = profileId;
        _model.applyProfileDraft(profileId, asMap(res['launchDraft']) ?? const <String, Object?>{});
        _modelsCache = null;
        _notice = _Notice(readString(res, 'note', 'Perfil aplicado.'), _NoticeTone.ok);
      });
      unawaited(_syncAccountsForSelection());
      if (_usesOpencode) unawaited(_loadOpencodeModels());
    } catch (e) {
      _say('No se pudo aplicar el perfil: ${asyncErrorText(e)}', _NoticeTone.err);
    } finally {
      _update(() => _applyingProfileId = null);
    }
  }

  Future<void> _saveCurrentProfile() async {
    final DesktopApi? api = _api;
    final String name = _newProfileNameCtrl.text.trim();
    if (api == null) return;
    if (name.isEmpty) {
      _say('Escribe un nombre para el perfil.');
      return;
    }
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
    } catch (e) {
      // El nombre escrito se conserva para poder reintentar.
      _say('No se guardó el perfil «$name»: ${asyncErrorText(e)}', _NoticeTone.err);
      return;
    }
    if (!mounted) return;
    setState(() {
      _newProfileNameCtrl.clear();
      _showSaveProfile = false;
      _notice = _Notice('Perfil «$name» guardado.', _NoticeTone.ok);
    });
    // Guardado confirmado; refrescar la lista es aparte y su fallo se dice tal cual.
    try {
      final List<Map<String, Object?>> profs = _parseProfiles(await api.getSessionProfiles());
      _update(() {
        _profiles = profs;
        _softFailed.remove(_kProfiles);
      });
    } catch (e) {
      _say(
        'Perfil «$name» guardado, pero no se pudo actualizar la lista de perfiles: ${asyncErrorText(e)}',
        _NoticeTone.err,
      );
    }
  }

  Future<void> _submit({required bool shellOnly}) async {
    final DesktopApi? api = _api;
    if (api == null || _submitting || !_ready) return;
    final String cwd = _selectedCwd.trim().isEmpty ? _folderCtrl.text.trim() : _selectedCwd.trim();
    if (!widget.isConfigureMode && cwd.isEmpty) {
      _say('Elige una carpeta primero.');
      return;
    }
    setState(() {
      _submitting = true;
      _notice = null;
    });
    try {
      final String session;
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
        session = widget.configureSession!;
      } else {
        final Map<String, Object?> body = _model.createBody(cwd: cwd, danger: _danger, shell: shellOnly);
        final Map<String, Object?> res = await api.createSession(body);
        session = readString(res, 'session', 'local');
      }
      if (!mounted) return;
      if (Navigator.of(context).canPop()) {
        Navigator.of(context).pop(session);
      } else {
        setState(() => _submitting = false);
      }
    } catch (e) {
      // Lo elegido se conserva; el motivo se dice entero.
      _update(() {
        _submitting = false;
        _notice = _Notice('No se pudo iniciar la sesión: ${asyncErrorText(e)}', _NoticeTone.err);
      });
    }
  }

  void _afterSelectionChanged({String? picked}) {
    _modelsCache = null;
    unawaited(_syncAccountsForSelection());
    if (picked == 'opencode' || (picked == null && _usesOpencode)) unawaited(_loadOpencodeModels());
  }

  List<MotorModel> _filteredModels() {
    final List<MotorModel> base = _usesOpencode && _opencodeModels.isNotEmpty ? _opencodeModels : _model.modelList;
    final String q = _modelFilterCtrl.text.trim().toLowerCase();
    final List<MotorModel>? cached = _modelsCache;
    if (cached != null && identical(base, _modelsCacheBase) && q == _modelsCacheQuery) return cached;
    final List<MotorModel> out = q.isEmpty
        ? base
        : base
            .where((MotorModel m) => m.id.toLowerCase().contains(q) || (m.name?.toLowerCase().contains(q) ?? false))
            .toList();
    _modelsCache = out;
    _modelsCacheBase = base;
    _modelsCacheQuery = q;
    return out;
  }

  void _close() => unawaited(Navigator.of(context).maybePop());

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final bool ready = _ready;
    final _Notice? notice = _notice;

    final Widget wizard = Material(
      key: const ValueKey<String>('desktop-new-session-wizard'),
      color: pal.panel,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: pal.line2),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // Header
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
            child: Row(
              children: <Widget>[
                Icon(widget.isConfigureMode ? Icons.auto_awesome_rounded : Icons.add_box_outlined, size: 20, color: pal.brand),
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
                  tooltip: 'Cerrar (Esc)',
                  onPressed: _submitting ? null : _close,
                  icon: Icon(Icons.close_rounded, size: 20, color: pal.dim),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: pal.line),
          if (notice != null)
            // Texto completo; si es muy largo hace scroll en su franja en vez
            // de comerse el formulario en una ventana baja.
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 96),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: AsyncErrorStrip(
                  key: const ValueKey<String>('wizard-notice'),
                  message: notice.text,
                  tone: switch (notice.tone) {
                    _NoticeTone.ok => pal.done,
                    _NoticeTone.err => pal.err,
                    _NoticeTone.info => pal.waiting,
                  },
                  icon: switch (notice.tone) {
                    _NoticeTone.ok => Icons.check_circle_outline_rounded,
                    _NoticeTone.err => Icons.error_outline_rounded,
                    _NoticeTone.info => Icons.info_outline_rounded,
                  },
                ),
              ),
            ),
          Expanded(
            child: _loading
                ? AsyncLoadingView(
                    label: widget.isConfigureMode
                        ? 'Leyendo proveedores y modelos…'
                        : 'Leyendo proveedores, perfiles y carpetas…',
                    slow: _slow,
                    onRetry: _slow ? () => unawaited(_bootstrap()) : null,
                    skeleton: _WizardSkeleton(withFolder: !widget.isConfigureMode),
                  )
                : _loadError != null
                    ? AsyncErrorView(
                        key: const ValueKey<String>('wizard-load-error'),
                        title: 'No se pudieron leer los proveedores',
                        message: _loadError!,
                        onRetry: () => unawaited(_bootstrap()),
                      )
                    : _buildForm(pal),
          ),
          Divider(height: 1, color: pal.line),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
            child: LayoutBuilder(
              builder: (BuildContext _, BoxConstraints constraints) => SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: ConstrainedBox(
                  constraints: BoxConstraints(minWidth: constraints.maxWidth),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: <Widget>[
                      if (!widget.isConfigureMode)
                        BusyButton(
                          key: const ValueKey<String>('wizard-shell-only-btn'),
                          label: 'Solo terminal',
                          icon: Icons.terminal_rounded,
                          variant: BusyButtonVariant.neutral,
                          enabled: ready && !_submitting,
                          tooltip: 'Abre la carpeta en una terminal sin iniciar ningún agente',
                          onPressed: () => _submit(shellOnly: true),
                        )
                      else
                        const SizedBox.shrink(),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          const SizedBox(width: 16),
                          BusyButton(
                            key: const ValueKey<String>('wizard-cancel-btn'),
                            label: 'Cancelar',
                            variant: BusyButtonVariant.neutral,
                            enabled: !_submitting,
                            onPressed: () async => _close(),
                          ),
                          const SizedBox(width: 8),
                          BusyButton(
                            key: const ValueKey<String>('wizard-submit-btn'),
                            label: widget.isConfigureMode ? 'Iniciar IA aquí' : 'Crear sesión',
                            icon: widget.isConfigureMode ? Icons.auto_awesome_rounded : Icons.rocket_launch_rounded,
                            enabled: ready && !_submitting,
                            tooltip: 'Ctrl+Enter',
                            onPressed: () => _submit(shellOnly: false),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );

    // Ctrl+Enter envía desde cualquier campo (Enter a secas sigue siendo del
    // campo: navegar a la carpeta, guardar el perfil). Esc lo atiende el diálogo.
    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.enter, control: true): () => unawaited(_submit(shellOnly: false)),
        const SingleActivator(LogicalKeyboardKey.numpadEnter, control: true): () =>
            unawaited(_submit(shellOnly: false)),
      },
      child: wizard,
    );
  }

  Widget _buildForm(DesktopPalette pal) {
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
    const int modelLimit = 24;

    return ListView(
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        if (_softFailed.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: AsyncErrorStrip(
              key: const ValueKey<String>('wizard-soft-failed'),
              message: 'No se pudieron leer: ${_softFailed.join(', ')}. '
                  'Puedes continuar sin eso o reintentar.',
              tone: pal.waiting,
              icon: Icons.info_outline_rounded,
              onRetry: _retryingSoft ? null : () => unawaited(_retrySoft()),
            ),
          ),
        if (!widget.isConfigureMode) ...<Widget>[
          _sectionTitle(pal, 'Carpeta del proyecto'),
          Row(
            children: <Widget>[
              Expanded(
                child: TextField(
                  key: const ValueKey<String>('wizard-folder-input'),
                  controller: _folderCtrl,
                  autofocus: true,
                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, color: pal.text),
                  decoration: const InputDecoration(
                    hintText: 'Buscar proyecto o escribir ruta (/ o ~)…',
                    prefixIcon: Icon(Icons.folder_outlined, size: 16),
                    isDense: true,
                  ),
                  onChanged: _onFolderTyped,
                  onSubmitted: (String v) => unawaited(_browseDir(v.trim())),
                ),
              ),
              if (!_cwdExists && _folderCtrl.text.trim().isNotEmpty) ...<Widget>[
                const SizedBox(width: 8),
                BusyButton(
                  key: const ValueKey<String>('wizard-mkdir-btn'),
                  label: 'Crear carpeta',
                  icon: Icons.create_new_folder_outlined,
                  variant: BusyButtonVariant.neutral,
                  onPressed: _mkdir,
                ),
              ],
            ],
          ),
          if (_selectedCwd.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                'Seleccionada: ${_home.isNotEmpty && _selectedCwd.startsWith(_home) ? _selectedCwd.replaceFirst(_home, '~') : _selectedCwd}',
                style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.brand),
              ),
            ),
          if (_findResults.isNotEmpty) ...<Widget>[
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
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
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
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
            const SizedBox(width: 8),
            // Hueco fijo: el indicador de «aplicando perfil» no mueve nada.
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: SizedBox(
                width: 12,
                height: 12,
                child: _applyingProfileId != null ? const SteppedSpinner(size: 12) : null,
              ),
            ),
            const Spacer(),
            TextButton.icon(
              key: const ValueKey<String>('wizard-save-profile-toggle'),
              onPressed: () => setState(() => _showSaveProfile = !_showSaveProfile),
              icon: Icon(_showSaveProfile ? Icons.close_rounded : Icons.bookmark_add_outlined, size: 14),
              label: Text(_showSaveProfile ? 'Cerrar' : 'Guardar perfil', style: const TextStyle(fontSize: 11)),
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
                    autofocus: true,
                    textInputAction: TextInputAction.done,
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, color: pal.text),
                    decoration: const InputDecoration(hintText: 'Nombre del perfil…', isDense: true),
                    onSubmitted: (_) => unawaited(_saveCurrentProfile()),
                  ),
                ),
                const SizedBox(width: 8),
                BusyButton(
                  key: const ValueKey<String>('wizard-profile-save-btn'),
                  label: 'Guardar',
                  onPressed: _saveCurrentProfile,
                ),
              ],
            ),
          ),
        if (_profiles.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 16),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                for (final Map<String, Object?> p in _profiles)
                  ChoiceChip(
                    key: ValueKey<String>('wizard-profile-${readString(p, 'id')}'),
                    label: Text(readString(p, 'name', readString(p, 'id'))),
                    selected: _selectedProfileId == readString(p, 'id'),
                    // Un perfil a la vez: `_applyProfile` descarta el segundo toque.
                    onSelected: (_) => unawaited(_applyProfile(readString(p, 'id'))),
                  ),
              ],
            ),
          )
        else if (!_softFailed.contains(_kProfiles))
          Padding(
            padding: const EdgeInsets.only(bottom: 16),
            child: Text(
              'Aún no hay perfiles guardados.',
              style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, color: pal.faint),
            ),
          ),

        // Presets
        if (presets.isNotEmpty) ...<Widget>[
          _sectionTitle(pal, 'Atajos / Presets'),
          Wrap(
            spacing: 8,
            runSpacing: 8,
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
                          _afterSelectionChanged();
                        },
                ),
            ],
          ),
          const SizedBox(height: 16),
        ],

        // Harness
        _sectionTitle(pal, 'Harness / Agente'),
        Wrap(
          spacing: 8,
          runSpacing: 8,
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
                        _afterSelectionChanged(picked: c.id);
                      },
              ),
          ],
        ),

        if (!_model.isShell) ...<Widget>[
          const SizedBox(height: 16),
          _sectionTitle(pal, 'Motor'),
          Wrap(
            spacing: 8,
            runSpacing: 8,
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
                          _afterSelectionChanged(picked: c.id);
                        },
                ),
            ],
          ),

          const SizedBox(height: 16),
          Wrap(
            spacing: 12,
            runSpacing: 8,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              _sectionTitle(pal, 'Modelo'),
              SizedBox(
                width: 220,
                child: TextField(
                  key: const ValueKey<String>('wizard-model-filter'),
                  controller: _modelFilterCtrl,
                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, color: pal.text),
                  decoration: const InputDecoration(
                    hintText: 'Filtrar modelo…',
                    prefixIcon: Icon(Icons.search_rounded, size: 16),
                    isDense: true,
                  ),
                  onChanged: (_) => setState(() {}),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (_usesOpencode && _opencodeError != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: AsyncErrorStrip(
                message: 'No se pudo leer la lista de modelos de opencode: $_opencodeError',
                onRetry: () => unawaited(_loadOpencodeModels()),
              ),
            ),
          if (models.isEmpty)
            Text(
              _modelFilterCtrl.text.trim().isEmpty
                  ? 'Este motor no publica modelos.'
                  : 'Ningún modelo coincide con «${_modelFilterCtrl.text.trim()}».',
              style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, color: pal.faint),
            )
          else
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                for (final MotorModel m in models.take(modelLimit))
                  ChoiceChip(
                    key: ValueKey<String>('wizard-model-${m.id}'),
                    label: Text(
                      _tierForModel(m.id).isNotEmpty ? '${m.name ?? m.id} · ${_tierForModel(m.id)}' : (m.name ?? m.id),
                      style: const TextStyle(fontFamily: Orbita.mono, fontSize: 11),
                    ),
                    selected: _model.sel.model == m.id,
                    onSelected: (_) => setState(() => _model.pickModel(m.id)),
                  ),
              ],
            ),
          if (models.length > modelLimit)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                'Se muestran $modelLimit de ${models.length} modelos. Escribe en el filtro para ver el resto.',
                style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, color: pal.faint),
              ),
            ),

          if (efforts.isNotEmpty) ...<Widget>[
            const SizedBox(height: 16),
            _sectionTitle(pal, 'Esfuerzo / Pensamiento'),
            Wrap(
              spacing: 8,
              runSpacing: 8,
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
          const SizedBox(height: 16),
          _sectionTitle(pal, 'Cuenta del harness'),
          Wrap(
            spacing: 8,
            runSpacing: 8,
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
          const SizedBox(height: 16),
          _sectionTitle(pal, 'Cuenta del motor'),
          Wrap(
            spacing: 8,
            runSpacing: 8,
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
            style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, color: pal.dim),
          ),
          value: _danger,
          onChanged: (bool v) => setState(() => _danger = v),
        ),
      ],
    );
  }

  Widget _sectionTitle(DesktopPalette pal, String text) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Text(
          text,
          style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, color: pal.dim),
        ),
      );
}

/// Skeleton con la forma del asistente: campo de carpeta y filas de chips.
class _WizardSkeleton extends StatelessWidget {
  const _WizardSkeleton({required this.withFolder});

  final bool withFolder;

  @override
  Widget build(BuildContext context) {
    Widget chips(List<double> widths) => Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[for (final double w in widths) SkeletonBox(width: w, height: 28, radius: 8)],
        );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        if (withFolder) ...<Widget>[
          const SkeletonLine(width: 120, height: 10),
          const SizedBox(height: 8),
          const SkeletonBox(height: 36),
          const SizedBox(height: 8),
          chips(const <double>[96, 120, 80, 104]),
          const SizedBox(height: 16),
        ],
        const SkeletonLine(width: 64, height: 10),
        const SizedBox(height: 8),
        chips(const <double>[112, 88]),
        const SizedBox(height: 16),
        const SkeletonLine(width: 104, height: 10),
        const SizedBox(height: 8),
        chips(const <double>[104, 88, 72, 96, 80]),
        const SizedBox(height: 16),
        const SkeletonLine(width: 48, height: 10),
        const SizedBox(height: 8),
        chips(const <double>[136, 120, 152]),
      ],
    );
  }
}
