import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/api/api_client.dart';
import '../../../core/connection.dart';
import '../../../core/locator.dart';
import '../../../core/models/json_read.dart';
import '../../../ui/palettes.dart';
import '../../../ui/theme.dart';
import '../../../ui/widgets/async_view.dart';
import '../../../ui/widgets/busy_button.dart';
import '../../../ui/widgets/skeletons.dart';
import '../desktop_api.dart';

/// Opens M4 Extensions Shelf (`GET/POST /pane-extensions`, `/apply`, `/template`,
/// `/cancel`, `/recover`).
Future<void> showExtensionsShelfDialog(
  BuildContext context, {
  required String session,
  required String pane,
  String harness = 'claude',
  String account = '',
}) {
  return showDialog<void>(
    context: context,
    builder: (BuildContext ctx) => Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(20),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 940, maxHeight: 720),
        child: ExtensionsShelfDialog(
          session: session,
          pane: pane,
          initialHarness: harness,
          account: account,
        ),
      ),
    ),
  );
}

class _ExtRow {
  _ExtRow({
    required this.id,
    required this.name,
    required this.kind,
    required this.origin,
    required this.defaultEnabled,
    required this.tokens,
    required this.calls,
  }) : search = '$name\n$origin'.toLowerCase();

  final String id;
  final String name;
  final String kind; // 'mcps' | 'skills'
  final String origin;
  final bool defaultEnabled;
  final int tokens;
  final int? calls; // null = sin dato, 0 = explícitamente cero usos

  /// Nombre y origen en minúsculas, calculado una vez (el buscador no vuelve a
  /// pasar a minúsculas cada fila en cada tecla).
  final String search;
}

enum _NoticeTone { ok, err, info }

/// Aviso bajo la barra de herramientas: siempre con el texto completo.
class _Notice {
  const _Notice(this.text, this.tone, {this.retry = false});

  final String text;
  final _NoticeTone tone;

  /// Ofrece «Reintentar» (refresco del inventario fallido con datos en pantalla).
  final bool retry;
}

/// Listas derivadas del inventario (filtro, búsqueda y selección). Se calculan
/// una vez por cambio, no en cada `build`.
class _ShelfView {
  const _ShelfView({
    required this.visible,
    required this.selected,
    required this.unselected,
    required this.selectedVisible,
    required this.unselectedVisible,
    required this.selectedTotal,
    required this.selectedTokens,
    required this.zeroUse,
  });

  final List<_ExtRow> visible;

  /// Filas aplanadas para la lista perezosa: `String` = cabecera de origen,
  /// `_ExtRow` = fila.
  final List<Object> selected;
  final List<Object> unselected;
  final int selectedVisible;
  final int unselectedVisible;
  final int selectedTotal;
  final int selectedTokens;
  final List<_ExtRow> zeroUse;
}

class ExtensionsShelfDialog extends StatefulWidget {
  const ExtensionsShelfDialog({
    super.key,
    required this.session,
    required this.pane,
    this.initialHarness = 'claude',
    this.account = '',
    this.docked = false,
    this.onClose,
  });

  final String session;
  final String pane;
  final String initialHarness;
  final String account;

  /// True when mounted as the bottom resizable drawer inside [DesktopShell].
  final bool docked;
  final VoidCallback? onClose;

  @override
  State<ExtensionsShelfDialog> createState() => _ExtensionsShelfDialogState();
}

class _ExtensionsShelfDialogState extends State<ExtensionsShelfDialog> {
  static const List<String> _clis = <String>['claude', 'codex', 'grok', 'opencode', 'agy'];

  late String _harness = _clis.contains(widget.initialHarness) ? widget.initialHarness : 'claude';
  String _filter = 'all'; // 'all' | 'mcps' | 'skills'
  String _query = '';

  /// Hay un inventario correcto en pantalla (para el CLI actual).
  bool _hasData = false;

  /// Petición de inventario en curso (primera carga o refresco silencioso).
  bool _loading = true;

  /// La primera carga lleva más de ~5 s.
  bool _slow = false;

  /// Motivo del fallo cuando no hay ningún inventario que mostrar.
  String? _loadError;

  /// Una acción (guardar, aplicar, plantilla…) está en curso.
  bool _busy = false;
  String? _busyTemplateId;
  _Notice? _notice;

  /// Generación de la carga vigente: descarta respuestas tardías (p. ej. tras
  /// cambiar de CLI con la petición anterior aún en vuelo).
  int _loadGen = 0;
  bool _pollInFlight = false;

  Map<String, Object?> _data = const <String, Object?>{};
  List<_ExtRow> _rows = const <_ExtRow>[];
  final Map<String, bool> _selectedMcps = <String, bool>{};
  final Map<String, bool> _selectedSkills = <String, bool>{};
  List<Map<String, Object?>> _templates = const <Map<String, Object?>>[];
  final TextEditingController _templateNameCtrl = TextEditingController();
  bool _showSaveTemplate = false;
  Timer? _opPollTimer;
  Timer? _slowTimer;

  _ShelfView? _viewCache;

  DesktopApi? get _api {
    final ComandosApi? raw = sl.maybe<Connection>()?.api;
    return raw == null ? null : DesktopApi(raw);
  }

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _loadGen++;
    _opPollTimer?.cancel();
    _slowTimer?.cancel();
    _templateNameCtrl.dispose();
    super.dispose();
  }

  void _update(VoidCallback change) {
    if (!mounted) return;
    setState(change);
  }

  // ---- Vista derivada (memoizada) ------------------------------------------

  _ShelfView get _view => _viewCache ??= _computeView();

  _ShelfView _computeView() {
    final List<_ExtRow> visible = <_ExtRow>[];
    final List<_ExtRow> zeroUse = <_ExtRow>[];
    final Map<String, List<_ExtRow>> selByOrigin = <String, List<_ExtRow>>{};
    final Map<String, List<_ExtRow>> unselByOrigin = <String, List<_ExtRow>>{};
    int selectedVisible = 0;
    int unselectedVisible = 0;
    int selectedTotal = 0;
    int selectedTokens = 0;
    for (final _ExtRow r in _rows) {
      final bool sel = _isSelected(r);
      if (sel) {
        selectedTotal++;
        selectedTokens += r.tokens;
        if (r.calls == 0) zeroUse.add(r);
      }
      if (_filter != 'all' && r.kind != _filter) continue;
      if (_query.isNotEmpty && !r.search.contains(_query)) continue;
      visible.add(r);
      if (sel) {
        selectedVisible++;
        selByOrigin.putIfAbsent(r.origin, () => <_ExtRow>[]).add(r);
      } else {
        unselectedVisible++;
        unselByOrigin.putIfAbsent(r.origin, () => <_ExtRow>[]).add(r);
      }
    }
    List<Object> flatten(Map<String, List<_ExtRow>> groups) => <Object>[
          for (final MapEntry<String, List<_ExtRow>> g in groups.entries) ...<Object>[g.key.toUpperCase(), ...g.value],
        ];
    return _ShelfView(
      visible: visible,
      selected: flatten(selByOrigin),
      unselected: flatten(unselByOrigin),
      selectedVisible: selectedVisible,
      unselectedVisible: unselectedVisible,
      selectedTotal: selectedTotal,
      selectedTokens: selectedTokens,
      zeroUse: zeroUse,
    );
  }

  // ---- Sondeo de la operación pendiente ------------------------------------

  void _syncOpPolling(Map<String, Object?> res) {
    final bool pending = asMap(res['operation'])?['pending'] == true;
    if (!pending) {
      _opPollTimer?.cancel();
      _opPollTimer = null;
      return;
    }
    if (_opPollTimer != null && _opPollTimer!.isActive) return;
    int ticks = 0;
    _opPollTimer = Timer.periodic(const Duration(seconds: 2), (Timer t) {
      ticks++;
      if (!mounted || ticks > 45) {
        t.cancel();
        if (_opPollTimer == t) _opPollTimer = null;
        return;
      }
      unawaited(_pollOperationStatus());
    });
  }

  /// Lo que la cabecera y el pie pintan de la respuesta: si no cambia entre dos
  /// sondeos, no hace falta reconstruir el cajón.
  static String _chromeSignature(Map<String, Object?> d) {
    final Map<String, Object?>? op = asMap(d['operation']);
    return '${op?['operationId'] ?? op?['id']}|${op?['pending']}|${d['busy']}|${d['applySupported']}|'
        '${d['reason']}|${d['revision']}|${d['conversationId']}';
  }

  Future<void> _pollOperationStatus() async {
    final DesktopApi? api = _api;
    // Un sondeo a la vez, y nunca mientras hay una carga o acción en curso.
    if (api == null || !mounted || _pollInFlight || _loading || _busy) return;
    final int gen = _loadGen;
    _pollInFlight = true;
    try {
      final Map<String, Object?> res = await api.getPaneExtensions(
        session: widget.session,
        pane: widget.pane,
        harness: _harness,
        account: widget.account,
      );
      if (!mounted || gen != _loadGen) return;
      final bool stillPending = asMap(res['operation'])?['pending'] == true;
      if (!stillPending) {
        // La operación terminó: se actualiza el inventario conservando lo que
        // la persona haya marcado mientras tanto.
        _ingestPayload(res, keepSelection: true);
      } else if (_chromeSignature(res) != _chromeSignature(_data)) {
        setState(() => _data = res);
      } else {
        _data = res;
      }
      _syncOpPolling(res);
    } catch (_) {
      // Fallo transitorio: el siguiente sondeo lo vuelve a intentar.
    } finally {
      _pollInFlight = false;
    }
  }

  static String _fmtTokBudget(int tokens) {
    if (tokens >= 1000) return '~${(tokens / 1000).toStringAsFixed(1)}k tok';
    return '~$tokens tok';
  }

  // ---- Carga ---------------------------------------------------------------

  /// Pide el inventario.
  ///
  /// Con datos en pantalla es un refresco silencioso: el cajón NO vuelve a
  /// «cargando» ni se borran los avisos; solo aparece una línea de progreso.
  /// [reset] descarta el inventario actual (cambio de CLI). [keepSelection]
  /// conserva lo marcado en pantalla frente a lo que diga el servidor.
  Future<void> _load({bool reset = false, bool keepSelection = false}) async {
    final int gen = ++_loadGen;
    _slowTimer?.cancel();
    _slowTimer = null;
    if (reset) {
      _hasData = false;
      _data = const <String, Object?>{};
      _rows = const <_ExtRow>[];
      _templates = const <Map<String, Object?>>[];
      _selectedMcps.clear();
      _selectedSkills.clear();
      _viewCache = null;
      _notice = null;
      _opPollTimer?.cancel();
      _opPollTimer = null;
    }
    final DesktopApi? api = _api;
    if (api == null) {
      _update(() {
        _loading = false;
        _slow = false;
        if (_hasData) {
          _notice = const _Notice('Sin conexión con el escritorio.', _NoticeTone.err, retry: true);
        } else {
          _loadError = 'Sin conexión con el escritorio.';
        }
      });
      return;
    }
    _update(() {
      _loading = true;
      _slow = false;
      _loadError = null;
    });
    if (!_hasData) {
      _slowTimer = Timer(const Duration(seconds: 5), () {
        if (gen == _loadGen) _update(() => _slow = true);
      });
    }
    try {
      final Map<String, Object?> res = await api.getPaneExtensions(
        session: widget.session,
        pane: widget.pane,
        harness: _harness,
        account: widget.account,
      );
      if (!mounted || gen != _loadGen) return;
      _slowTimer?.cancel();
      _slowTimer = null;
      if (_notice?.retry == true) _notice = null;
      _ingestPayload(res, keepSelection: keepSelection);
    } catch (e) {
      if (!mounted || gen != _loadGen) return;
      _slowTimer?.cancel();
      _slowTimer = null;
      final String why = asyncErrorText(e);
      setState(() {
        _loading = false;
        _slow = false;
        if (_hasData) {
          // El contenido se queda; el fallo se dice entero y se puede reintentar.
          final _Notice? prev = _notice;
          final String lead = prev != null && prev.tone == _NoticeTone.ok ? '${prev.text} ' : '';
          _notice = _Notice('${lead}No se pudo actualizar el inventario: $why', _NoticeTone.err, retry: true);
        } else {
          _loadError = why;
        }
      });
    }
  }

  void _ingestPayload(Map<String, Object?> res, {bool keepSelection = false}) {
    final Map<String, Object?> inv = asMap(res['inventory']) ?? const <String, Object?>{};
    final Map<String, Object?> desired = asMap(res['desired']) ?? const <String, Object?>{};
    final Map<String, Object?> desiredMcps = asMap(desired['mcps']) ?? const <String, Object?>{};
    final Map<String, Object?> desiredSkills = asMap(desired['skills']) ?? const <String, Object?>{};
    final Map<String, Object?>? usageCountsMap = asMap(asMap(res['usage'])?['counts']);
    final bool hasUsageData = usageCountsMap != null;
    final Map<String, Object?> usageCounts = usageCountsMap ?? const <String, Object?>{};
    final Map<String, Object?> mcpCalls = asMap(usageCounts['mcps']) ?? const <String, Object?>{};
    final Map<String, Object?> skillCalls = asMap(usageCounts['skills']) ?? const <String, Object?>{};

    final Map<String, bool> prevMcps = keepSelection ? Map<String, bool>.of(_selectedMcps) : const <String, bool>{};
    final Map<String, bool> prevSkills =
        keepSelection ? Map<String, bool>.of(_selectedSkills) : const <String, bool>{};

    final List<_ExtRow> parsed = <_ExtRow>[];
    _selectedMcps.clear();
    _selectedSkills.clear();

    for (final String kind in const <String>['mcps', 'skills']) {
      final Map<String, Object?> dMap = kind == 'mcps' ? desiredMcps : desiredSkills;
      final Map<String, Object?> cMap = kind == 'mcps' ? mcpCalls : skillCalls;
      final Map<String, bool> prev = kind == 'mcps' ? prevMcps : prevSkills;
      for (final Map<String, Object?> r in readMapList(inv, kind)) {
        final String id = readString(r, 'id', readString(r, 'name'));
        if (id.isEmpty) continue;
        final String name = readString(r, 'name', id);
        final Map<String, Object?>? originMap = asMap(r['origin']);
        final String origin = originMap != null
            ? readString(originMap, 'label', readString(originMap, 'id', 'global'))
            : readString(r, 'origin', readString(r, 'scope', readString(r, 'source', 'global')));
        final bool defOn = r['enabled'] != false;
        final bool sel = prev[id] ?? (dMap.containsKey(id) ? dMap[id] == true : defOn);
        final int tokens = readInt(asMap(r['size']) ?? const <String, Object?>{}, 'tokens', readInt(r, 'tokens'));
        final bool hasKey = cMap.containsKey(id) || cMap.containsKey(name);
        final Object? rawCalls = cMap.containsKey(id) ? cMap[id] : cMap[name];
        final int? calls = !hasUsageData
            ? null
            : (hasKey ? (rawCalls is num ? rawCalls.toInt() : null) : 0);
        parsed.add(_ExtRow(
          id: id,
          name: name,
          kind: kind,
          origin: origin,
          defaultEnabled: defOn,
          tokens: tokens,
          calls: calls,
        ));
        if (kind == 'mcps') {
          _selectedMcps[id] = sel;
        } else {
          _selectedSkills[id] = sel;
        }
      }
    }

    setState(() {
      _data = res;
      _rows = parsed;
      _templates = readMapList(res, 'templates');
      _viewCache = null;
      _hasData = true;
      _loading = false;
      _slow = false;
      _loadError = null;
    });
    _syncOpPolling(res);
  }

  bool _isSelected(_ExtRow r) => (r.kind == 'mcps' ? _selectedMcps[r.id] : _selectedSkills[r.id]) == true;

  void _setSelected(_ExtRow r, bool value) {
    setState(() {
      if (r.kind == 'mcps') {
        _selectedMcps[r.id] = value;
      } else {
        _selectedSkills[r.id] = value;
      }
      _viewCache = null;
    });
  }

  void _setAll(Iterable<_ExtRow> rows, bool value, {_Notice? notice}) {
    setState(() {
      for (final _ExtRow r in rows) {
        if (r.kind == 'mcps') {
          _selectedMcps[r.id] = value;
        } else {
          _selectedSkills[r.id] = value;
        }
      }
      _viewCache = null;
      if (notice != null) _notice = notice;
    });
  }

  Map<String, Object?> _baseTargetPayload() => <String, Object?>{
        'session': widget.session,
        'pane': widget.pane,
        'harness': _harness,
        'account': widget.account,
        if (_data['revision'] != null) 'expectedRevision': _data['revision'],
        if (_data['conversationId'] != null) 'expectedConversationId': _data['conversationId'],
        'desired': <String, Object?>{
          'mcps': Map<String, bool>.of(_selectedMcps),
          'skills': Map<String, bool>.of(_selectedSkills),
        },
      };

  // ---- Acciones ------------------------------------------------------------

  /// Ejecuta una acción del pie: una sola a la vez (el bloqueo se toma antes
  /// del primer `await`), confirma SOLO si la petición respondió bien y luego
  /// refresca en silencio; si falla, dice el motivo completo y no toca nada.
  Future<void> _act({
    required String failPrefix,
    required Future<String> Function(DesktopApi api) run,
    bool keepSelection = true,
  }) async {
    if (_busy) return;
    final DesktopApi? api = _api;
    if (api == null) {
      _update(() => _notice = _Notice('$failPrefix: sin conexión con el escritorio.', _NoticeTone.err));
      return;
    }
    setState(() => _busy = true);
    try {
      final String okMessage = await run(api);
      if (!mounted) return;
      setState(() => _notice = _Notice(okMessage, _NoticeTone.ok));
      await _load(keepSelection: keepSelection);
    } catch (e) {
      _update(() => _notice = _Notice('$failPrefix: ${asyncErrorText(e)}', _NoticeTone.err));
    } finally {
      _update(() {
        _busy = false;
        _busyTemplateId = null;
      });
    }
  }

  /// Adopta en sitio la revisión que devuelve el servidor al guardar, para que
  /// la siguiente acción no dependa de que el refresco llegue.
  void _adoptRevision(Map<String, Object?> saved) {
    final Object? rev = saved['revision'];
    final Object? conv = saved['conversationId'];
    if (rev == null && conv == null) return;
    _data = <String, Object?>{..._data, 'revision': ?rev, 'conversationId': ?conv};
  }

  Future<void> _saveSelection() => _act(
        failPrefix: 'No se guardó la selección',
        run: (DesktopApi api) async {
          _adoptRevision(await api.savePaneExtensions(_baseTargetPayload()));
          return 'Selección guardada.';
        },
      );

  Future<void> _apply({bool interrupt = false}) => _act(
        failPrefix: 'No se aplicaron las extensiones',
        run: (DesktopApi api) async {
          final Map<String, Object?> saved = await api.savePaneExtensions(_baseTargetPayload());
          final Object? freshRev = saved['revision'] ?? _data['revision'];
          final Object? freshConv = saved['conversationId'] ?? _data['conversationId'];
          _adoptRevision(saved);
          final String reqId = 'req-${DateTime.now().microsecondsSinceEpoch}';
          final Map<String, Object?> init = await api.applyPaneExtensions(<String, Object?>{
            ..._baseTargetPayload(),
            'expectedRevision': ?freshRev,
            'expectedConversationId': ?freshConv,
            'requestId': reqId,
            'interrupt': interrupt,
          });
          await api.waitForOperation(
            session: widget.session,
            pane: widget.pane,
            initialResponse: init,
          );
          return 'Extensiones aplicadas al pane.';
        },
      );

  Future<void> _saveTemplate() async {
    final String name = _templateNameCtrl.text.trim();
    if (name.isEmpty) {
      _update(() => _notice = const _Notice('Escribe un nombre para la plantilla.', _NoticeTone.info));
      return;
    }
    await _act(
      failPrefix: 'No se guardó la plantilla «$name»',
      run: (DesktopApi api) async {
        await api.applyPaneExtensionsTemplate(<String, Object?>{
          ..._baseTargetPayload(),
          'name': name,
        });
        // El nombre solo se borra cuando el servidor confirmó.
        if (mounted) {
          _templateNameCtrl.clear();
          _showSaveTemplate = false;
        }
        return 'Plantilla «$name» guardada.';
      },
    );
  }

  Future<void> _applyTemplate(String templateId, String name) async {
    if (_busy) return;
    setState(() => _busyTemplateId = templateId);
    await _act(
      failPrefix: 'No se aplicó la plantilla «$name»',
      // La plantilla define la selección: manda lo que diga el servidor.
      keepSelection: false,
      run: (DesktopApi api) async {
        await api.applyPaneExtensionsTemplate(<String, Object?>{
          ..._baseTargetPayload(),
          'templateId': templateId,
        });
        return 'Plantilla «$name» aplicada.';
      },
    );
  }

  Future<void> _cancelOperation(String opId) => _act(
        failPrefix: 'No se canceló la operación',
        run: (DesktopApi api) async {
          await api.cancelPaneExtensions(<String, Object?>{
            'session': widget.session,
            'pane': widget.pane,
            'harness': _harness,
            'operationId': opId,
          });
          return 'Operación cancelada.';
        },
      );

  Future<void> _recoverOperation(String opId) => _act(
        failPrefix: 'No se pudo recuperar la operación',
        run: (DesktopApi api) async {
          await api.recoverPaneExtensions(<String, Object?>{
            'session': widget.session,
            'pane': widget.pane,
            'harness': _harness,
            'operationId': opId,
          });
          return 'Recuperación iniciada.';
        },
      );

  void _close() {
    final VoidCallback? onClose = widget.onClose;
    if (onClose != null) {
      onClose();
    } else {
      Navigator.of(context).maybePop();
    }
  }

  // ---- UI ------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final _ShelfView view = _view;
    final Map<String, Object?>? op = asMap(_data['operation']);
    final String opId = op == null ? '' : readString(op, 'operationId', readString(op, 'id'));
    final bool opPending = op?['pending'] == true;
    final bool busyPane = _data['busy'] == true;
    final bool applySupported = _data['applySupported'] != false;
    final String applyReason = readString(_data, 'reason');
    final bool ready = _hasData;
    final bool canAct = ready && !_busy;

    final List<Widget> toolbarControls = <Widget>[
      for (final String cli in _clis)
        ChoiceChip(
          key: ValueKey<String>('ext-cli-$cli'),
          label: Text(cli, style: const TextStyle(fontFamily: Orbita.mono, fontSize: 10)),
          selected: _harness == cli,
          visualDensity: VisualDensity.compact,
          onSelected: _busy
              ? null
              : (bool sel) {
                  if (!sel || _harness == cli) return;
                  setState(() => _harness = cli);
                  // Otro CLI = otro inventario: aquí sí vuelve el skeleton.
                  unawaited(_load(reset: true));
                },
        ),
      SizedBox(
        width: 180,
        height: 30,
        child: TextField(
          key: const ValueKey<String>('ext-search-input'),
          // En diálogo el foco inicial va al buscador; acoplado no se le quita
          // el foco a la terminal.
          autofocus: !widget.docked,
          style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.text),
          decoration: const InputDecoration(
            hintText: 'Buscar MCP o skill…',
            prefixIcon: Icon(Icons.search_rounded, size: 14),
            isDense: true,
            contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          ),
          onChanged: (String v) {
            final String q = v.trim().toLowerCase();
            if (q == _query) return;
            setState(() {
              _query = q;
              _viewCache = null;
            });
          },
        ),
      ),
      for (final (String id, String lbl) in const <(String, String)>[
        ('all', 'Todas'),
        ('mcps', 'MCPs'),
        ('skills', 'Skills'),
      ])
        ChoiceChip(
          key: ValueKey<String>('ext-filter-$id'),
          label: Text(lbl, style: const TextStyle(fontSize: 11)),
          selected: _filter == id,
          visualDensity: VisualDensity.compact,
          onSelected: (_) {
            if (_filter == id) return;
            setState(() {
              _filter = id;
              _viewCache = null;
            });
          },
        ),
      OutlinedButton(
        key: const ValueKey<String>('ext-select-all'),
        style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
        onPressed: ready && view.unselectedVisible > 0 ? () => _setAll(view.visible, true) : null,
        child: const Text('Seleccionar todo', style: TextStyle(fontSize: 11)),
      ),
      OutlinedButton(
        key: const ValueKey<String>('ext-clear-all'),
        style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
        onPressed: ready && view.selectedVisible > 0 ? () => _setAll(view.visible, false) : null,
        child: const Text('Limpiar', style: TextStyle(fontSize: 11)),
      ),
      if (view.zeroUse.isNotEmpty)
        FilledButton.tonalIcon(
          key: const ValueKey<String>('ext-prune-zero-btn'),
          style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
          onPressed: () => _setAll(
            view.zeroUse,
            false,
            notice: _Notice(
              view.zeroUse.length == 1
                  ? 'Se desmarcó 1 extensión con cero usos. Guarda o aplica para que surta efecto.'
                  : 'Se desmarcaron ${view.zeroUse.length} extensiones con cero usos. '
                      'Guarda o aplica para que surta efecto.',
              _NoticeTone.info,
            ),
          ),
          icon: const Icon(Icons.cleaning_services_outlined, size: 13),
          label: Text('Quitar ${view.zeroUse.length} con cero usos', style: const TextStyle(fontSize: 11)),
        ),
    ];

    final _Notice? notice = _notice;
    final bool showReason = notice == null && ready && !applySupported && applyReason.isNotEmpty;

    Widget shelf = Material(
      key: const ValueKey<String>('desktop-extensions-shelf'),
      color: pal.panel,
      clipBehavior: widget.docked ? Clip.none : Clip.antiAlias,
      shape: widget.docked
          ? const RoundedRectangleBorder()
          : RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
              side: BorderSide(color: pal.line2),
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // Compact Header
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 8, 4),
            child: Row(
              children: <Widget>[
                Icon(Icons.extension_outlined, size: 16, color: pal.brand),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    'Extensiones · ${widget.session} ${widget.pane}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, fontWeight: FontWeight.w700, color: pal.text),
                  ),
                ),
                // El recuento solo aparece con el inventario real: mientras
                // carga no se muestra un «0 sel» que parezca un dato.
                if (ready) ...<Widget>[
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                      color: pal.panel2,
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: pal.line),
                    ),
                    child: Text(
                      '${view.selectedTotal} sel · ${_fmtTokBudget(view.selectedTokens)}',
                      style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, color: pal.brand),
                    ),
                  ),
                ],
                if (opPending) ...<Widget>[
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                      color: pal.waiting.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: pal.waiting.withValues(alpha: 0.5)),
                    ),
                    child: Text(
                      'Aplicando…',
                      style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, color: pal.waiting),
                    ),
                  ),
                ],
                const Spacer(),
                IconButton(
                  tooltip: 'Cerrar (Esc)',
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                  onPressed: _close,
                  icon: Icon(Icons.close_rounded, size: 16, color: pal.dim),
                ),
              ],
            ),
          ),
          // Divisor + línea de refresco superpuesta: no añade alto ni mueve nada.
          SizedBox(
            height: 2,
            child: Stack(
              children: <Widget>[
                Positioned(left: 0, right: 0, top: 0, child: Container(height: 1, color: pal.line)),
                if (_loading && ready) const Positioned.fill(child: SkeletonProgressLine()),
              ],
            ),
          ),
          // CLI selector + search + filter pills + batch actions (single-row scroll when docked to avoid 320px vertical overflow)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
            child: widget.docked
                ? SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: <Widget>[
                        for (int i = 0; i < toolbarControls.length; i++) ...<Widget>[
                          if (i > 0) const SizedBox(width: 8),
                          toolbarControls[i],
                        ],
                      ],
                    ),
                  )
                : Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: toolbarControls,
                  ),
          ),
          if (notice != null || showReason)
            // Texto completo (varias líneas si hace falta); en un cajón bajo
            // hace scroll dentro de su franja en vez de aplastar las columnas.
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: widget.docked ? 40 : 76),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
                child: notice != null
                    ? AsyncErrorStrip(
                        key: const ValueKey<String>('ext-notice'),
                        message: notice.text,
                        tone: switch (notice.tone) {
                          _NoticeTone.ok => pal.done,
                          _NoticeTone.err => pal.err,
                          _NoticeTone.info => pal.dim,
                        },
                        icon: switch (notice.tone) {
                          _NoticeTone.ok => Icons.check_circle_outline_rounded,
                          _NoticeTone.err => Icons.error_outline_rounded,
                          _NoticeTone.info => Icons.info_outline_rounded,
                        },
                        onRetry: notice.retry && !_loading ? () => unawaited(_load(keepSelection: true)) : null,
                      )
                    : AsyncErrorStrip(
                        key: const ValueKey<String>('ext-apply-reason'),
                        message: applyReason,
                        tone: pal.waiting,
                        icon: Icons.info_outline_rounded,
                      ),
              ),
            ),
          Container(height: 1, color: pal.line),
          // Exact 3-column body: 142px Plantillas | Seleccionadas | Sin seleccionar
          Expanded(
            child: ClipRect(
              child: !ready && _loadError != null
                  ? AsyncErrorView(
                      key: const ValueKey<String>('ext-load-error'),
                      title: 'No se pudieron cargar las extensiones de $_harness',
                      message: _loadError!,
                      onRetry: () => unawaited(_load()),
                      padding: const EdgeInsets.all(12),
                    )
                  : LayoutBuilder(
                      builder: (BuildContext context, BoxConstraints c) {
                        // Con el cajón al mínimo no caben las cabeceras de columna.
                        final bool headers = c.maxHeight >= 56;
                        final bool showTemplates = c.maxWidth >= 640;
                        return Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: <Widget>[
                            if (showTemplates) ...<Widget>[
                              SizedBox(width: 142, child: _buildTemplatesColumn(pal, headers: headers)),
                              Container(width: 1, color: pal.line),
                            ],
                            Expanded(
                              child: _buildZone(
                                pal,
                                key: const ValueKey<String>('ext-zone-selected'),
                                title: ready ? 'Seleccionadas (${view.selectedVisible})' : 'Seleccionadas',
                                items: view.selected,
                                selectedZone: true,
                                headers: headers,
                              ),
                            ),
                            Container(width: 1, color: pal.line),
                            Expanded(
                              child: _buildZone(
                                pal,
                                key: const ValueKey<String>('ext-zone-unselected'),
                                title: ready ? 'Sin seleccionar (${view.unselectedVisible})' : 'Sin seleccionar',
                                items: view.unselected,
                                selectedZone: false,
                                headers: headers,
                              ),
                            ),
                          ],
                        );
                      },
                    ),
            ),
          ),
          Container(height: 1, color: pal.line),
          // Footer: Save, Apply, Interrupt, Cancel, Recover
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
            child: LayoutBuilder(
              builder: (BuildContext _, BoxConstraints constraints) => SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: ConstrainedBox(
                  constraints: BoxConstraints(minWidth: constraints.maxWidth),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: <Widget>[
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          if (opId.isNotEmpty) ...<Widget>[
                            if (opPending) ...<Widget>[
                              BusyButton(
                                key: const ValueKey<String>('ext-cancel-op-btn'),
                                label: 'Cancelar operación',
                                variant: BusyButtonVariant.neutral,
                                dense: true,
                                enabled: canAct,
                                onPressed: () => _cancelOperation(opId),
                              ),
                              const SizedBox(width: 8),
                            ],
                            BusyButton(
                              key: const ValueKey<String>('ext-recover-op-btn'),
                              label: 'Recuperar',
                              variant: BusyButtonVariant.neutral,
                              dense: true,
                              enabled: canAct,
                              tooltip: 'Recupera la última operación de extensiones de este pane',
                              onPressed: () => _recoverOperation(opId),
                            ),
                            const SizedBox(width: 12),
                          ],
                        ],
                      ),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          BusyButton(
                            key: const ValueKey<String>('ext-save-btn'),
                            label: 'Guardar borrador',
                            variant: BusyButtonVariant.neutral,
                            dense: true,
                            enabled: canAct,
                            onPressed: _saveSelection,
                          ),
                          const SizedBox(width: 8),
                          if (busyPane) ...<Widget>[
                            BusyButton(
                              key: const ValueKey<String>('ext-interrupt-apply-btn'),
                              label: 'Interrumpir y aplicar',
                              variant: BusyButtonVariant.danger,
                              dense: true,
                              enabled: canAct && applySupported,
                              tooltip: 'El pane está trabajando: interrumpe el turno y aplica ya',
                              onPressed: () => _apply(interrupt: true),
                            ),
                            const SizedBox(width: 8),
                          ],
                          BusyButton(
                            key: const ValueKey<String>('ext-apply-btn'),
                            label: 'Aplicar',
                            dense: true,
                            enabled: canAct && applySupported,
                            onPressed: () => _apply(interrupt: false),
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

    if (widget.docked && widget.onClose != null) {
      // Acoplado no hay ruta de diálogo que atienda Esc: lo cierra el cajón
      // (solo cuando el foco está dentro de él).
      shelf = CallbackShortcuts(
        bindings: <ShortcutActivator, VoidCallback>{
          const SingleActivator(LogicalKeyboardKey.escape): _close,
        },
        child: shelf,
      );
    }
    return shelf;
  }

  Widget _columnHeader(DesktopPalette pal, {required Widget child, EdgeInsetsGeometry? padding}) => Material(
        color: pal.bar,
        child: Padding(
          padding: padding ?? const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: child,
        ),
      );

  Widget _buildTemplatesColumn(DesktopPalette pal, {required bool headers}) {
    final int extra = _showSaveTemplate ? 1 : 0;
    return Column(
      key: const ValueKey<String>('ext-zone-templates'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (headers)
          _columnHeader(
            pal,
            padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    'Plantillas',
                    style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, color: pal.text),
                  ),
                ),
                Tooltip(
                  message: _showSaveTemplate ? 'Cancelar' : 'Guardar la selección como plantilla',
                  child: InkWell(
                    key: const ValueKey<String>('ext-template-toggle'),
                    onTap: _hasData ? () => setState(() => _showSaveTemplate = !_showSaveTemplate) : null,
                    borderRadius: BorderRadius.circular(4),
                    child: Padding(
                      padding: const EdgeInsets.all(4),
                      child: Icon(
                        _showSaveTemplate ? Icons.close_rounded : Icons.add_rounded,
                        size: 14,
                        color: _hasData ? pal.brand : pal.faint,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        Expanded(
          child: !_hasData
              ? const AsyncLoadingView(
                  label: '',
                  padding: EdgeInsets.all(8),
                  skeleton: SkeletonList(rows: 3, leading: false, rowHeight: 32),
                )
              : ListView.builder(
                  padding: const EdgeInsets.all(8),
                  itemCount: extra + (_templates.isEmpty ? 1 : _templates.length),
                  itemBuilder: (BuildContext context, int index) {
                    if (index < extra) return _buildTemplateForm(pal);
                    if (_templates.isEmpty) {
                      return Padding(
                        padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 4),
                        child: Text(
                          'Sin plantillas',
                          textAlign: TextAlign.center,
                          style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, color: pal.faint),
                        ),
                      );
                    }
                    final Map<String, Object?> t = _templates[index - extra];
                    final String id = readString(t, 'id');
                    final String name = readString(t, 'name', id);
                    final bool working = _busyTemplateId == id;
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Material(
                        color: pal.panel2,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8),
                          side: BorderSide(color: working ? pal.brand : pal.line),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          key: ValueKey<String>('ext-tpl-$id'),
                          onTap: _busy ? null : () => unawaited(_applyTemplate(id, name)),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                            child: Row(
                              children: <Widget>[
                                Expanded(
                                  child: Text(
                                    name,
                                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, color: pal.text),
                                  ),
                                ),
                                // Hueco fijo: el indicador no mueve el texto.
                                SizedBox(
                                  width: 12,
                                  height: 12,
                                  child: working ? const SteppedSpinner(size: 12) : null,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildTemplateForm(DesktopPalette pal) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            TextField(
              key: const ValueKey<String>('ext-template-name-input'),
              controller: _templateNameCtrl,
              autofocus: true,
              enabled: !_busy,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => unawaited(_saveTemplate()),
              style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, color: pal.text),
              decoration: const InputDecoration(hintText: 'Nombre…', isDense: true),
            ),
            const SizedBox(height: 4),
            BusyButton(
              key: const ValueKey<String>('ext-template-save-btn'),
              label: 'Guardar',
              dense: true,
              expand: true,
              enabled: !_busy,
              onPressed: _saveTemplate,
            ),
          ],
        ),
      );

  Widget _buildZone(
    DesktopPalette pal, {
    required Key key,
    required String title,
    required List<Object> items,
    required bool selectedZone,
    required bool headers,
  }) {
    final Widget body;
    if (!_hasData) {
      body = AsyncLoadingView(
        label: selectedZone ? 'Leyendo el inventario de extensiones de $_harness…' : '',
        slow: selectedZone && _slow,
        onRetry: selectedZone && _slow ? () => unawaited(_load()) : null,
        padding: const EdgeInsets.all(12),
        skeleton: SkeletonList(rows: selectedZone ? 4 : 5, rowHeight: 40),
      );
    } else if (items.isEmpty) {
      final String message;
      if (_rows.isEmpty) {
        message = selectedZone ? 'Este CLI no tiene MCPs ni skills instalados.' : '';
      } else if (_query.isNotEmpty) {
        message = 'Nada coincide con «$_query».';
      } else if (selectedZone) {
        message = _filter == 'all' ? 'No hay nada seleccionado.' : 'No hay nada seleccionado en este filtro.';
      } else {
        message = _filter == 'all' ? 'Todo está seleccionado.' : 'Todo lo de este filtro está seleccionado.';
      }
      body = message.isEmpty
          ? const SizedBox.shrink()
          : Padding(padding: const EdgeInsets.all(12), child: AsyncEmptyView(message: message));
    } else {
      body = ListView.builder(
        padding: const EdgeInsets.all(12),
        itemCount: items.length,
        itemBuilder: (BuildContext context, int index) {
          final Object item = items[index];
          if (item is String) {
            return Padding(
              padding: const EdgeInsets.only(top: 4, bottom: 4),
              child: Text(
                item,
                style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, color: pal.faint),
              ),
            );
          }
          final _ExtRow r = item as _ExtRow;
          return _ExtRowTile(
            key: ValueKey<String>('ext-row-${r.kind}-${r.id}'),
            row: r,
            selected: selectedZone,
            onChanged: (bool v) => _setSelected(r, v),
          );
        },
      );
    }

    return Column(
      key: key,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (headers)
          _columnHeader(
            pal,
            child: Text(
              title,
              style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w700, color: pal.text),
            ),
          ),
        Expanded(child: body),
      ],
    );
  }
}

/// Una fila del inventario: toda la fila es el control (hover y foco visibles).
class _ExtRowTile extends StatelessWidget {
  const _ExtRowTile({super.key, required this.row, required this.selected, required this.onChanged});

  final _ExtRow row;
  final bool selected;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final _ExtRow r = row;
    final String usage = r.calls == null ? 'sin dato' : (r.calls == 0 ? '0 usos' : '${r.calls} usos');
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: pal.panel2,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: BorderSide(color: pal.line),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => onChanged(!selected),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Row(
              children: <Widget>[
                // La casilla solo muestra el estado: el control es la fila.
                ExcludeFocus(
                  child: IgnorePointer(
                    child: Checkbox(
                      value: selected,
                      visualDensity: VisualDensity.compact,
                      onChanged: (_) {},
                    ),
                  ),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        r.name,
                        style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, fontWeight: FontWeight.w600, color: pal.text),
                      ),
                      Text(
                        '${r.kind == 'mcps' ? 'MCP' : 'Skill'} · $usage${r.tokens > 0 ? ' · ~${r.tokens} tok' : ''}',
                        style: TextStyle(
                          fontFamily: Orbita.mono,
                          fontSize: 10,
                          color: (r.calls ?? 0) == 0 ? pal.faint : pal.done,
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
}
