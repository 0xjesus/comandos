import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/api/api_client.dart';
import '../../../core/connection.dart';
import '../../../core/locator.dart';
import '../../../core/models/json_read.dart';
import '../../../ui/palettes.dart';
import '../../../ui/theme.dart';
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
  const _ExtRow({
    required this.id,
    required this.name,
    required this.kind,
    required this.origin,
    required this.defaultEnabled,
    required this.tokens,
    required this.calls,
  });

  final String id;
  final String name;
  final String kind; // 'mcps' | 'skills'
  final String origin;
  final bool defaultEnabled;
  final int tokens;
  final int? calls; // null = sin dato, 0 = explícitamente cero usos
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
  bool _loading = true;
  bool _busy = false;
  String? _status;

  Map<String, Object?> _data = const <String, Object?>{};
  List<_ExtRow> _rows = const <_ExtRow>[];
  final Map<String, bool> _selectedMcps = <String, bool>{};
  final Map<String, bool> _selectedSkills = <String, bool>{};
  List<Map<String, Object?>> _templates = const <Map<String, Object?>>[];
  final TextEditingController _templateNameCtrl = TextEditingController();
  bool _showSaveTemplate = false;
  Timer? _opPollTimer;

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
    _opPollTimer?.cancel();
    _templateNameCtrl.dispose();
    super.dispose();
  }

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

  Future<void> _pollOperationStatus() async {
    final DesktopApi? api = _api;
    if (api == null || !mounted) return;
    try {
      final Map<String, Object?> res = await api.getPaneExtensions(
        session: widget.session,
        pane: widget.pane,
        harness: _harness,
        account: widget.account,
      );
      if (!mounted) return;
      final bool stillPending = asMap(res['operation'])?['pending'] == true;
      if (!stillPending) {
        _ingestPayload(res);
      } else {
        setState(() {
          _data = res;
        });
      }
      _syncOpPolling(res);
    } catch (_) {}
  }

  static String _fmtTokBudget(int tokens) {
    if (tokens >= 1000) return '~${(tokens / 1000).toStringAsFixed(1)}k tok';
    return '~$tokens tok';
  }

  Future<void> _load() async {
    final DesktopApi? api = _api;
    if (api == null) {
      setState(() {
        _loading = false;
        _status = 'Sin conexión al servidor.';
      });
      return;
    }
    setState(() {
      _loading = true;
      _status = null;
    });
    try {
      final Map<String, Object?> res = await api.getPaneExtensions(
        session: widget.session,
        pane: widget.pane,
        harness: _harness,
        account: widget.account,
      );
      if (!mounted) return;
      _ingestPayload(res);
    } catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _status = 'No se pudieron cargar extensiones: $e';
        });
      }
    }
  }

  void _ingestPayload(Map<String, Object?> res) {
    final Map<String, Object?> inv = asMap(res['inventory']) ?? const <String, Object?>{};
    final Map<String, Object?> desired = asMap(res['desired']) ?? const <String, Object?>{};
    final Map<String, Object?> desiredMcps = asMap(desired['mcps']) ?? const <String, Object?>{};
    final Map<String, Object?> desiredSkills = asMap(desired['skills']) ?? const <String, Object?>{};
    final Map<String, Object?>? usageCountsMap = asMap(asMap(res['usage'])?['counts']);
    final bool hasUsageData = usageCountsMap != null;
    final Map<String, Object?> usageCounts = usageCountsMap ?? const <String, Object?>{};
    final Map<String, Object?> mcpCalls = asMap(usageCounts['mcps']) ?? const <String, Object?>{};
    final Map<String, Object?> skillCalls = asMap(usageCounts['skills']) ?? const <String, Object?>{};

    final List<_ExtRow> parsed = <_ExtRow>[];
    _selectedMcps.clear();
    _selectedSkills.clear();

    for (final String kind in const <String>['mcps', 'skills']) {
      final Map<String, Object?> dMap = kind == 'mcps' ? desiredMcps : desiredSkills;
      final Map<String, Object?> cMap = kind == 'mcps' ? mcpCalls : skillCalls;
      for (final Map<String, Object?> r in readMapList(inv, kind)) {
        final String id = readString(r, 'id', readString(r, 'name'));
        if (id.isEmpty) continue;
        final String name = readString(r, 'name', id);
        final Map<String, Object?>? originMap = asMap(r['origin']);
        final String origin = originMap != null
            ? readString(originMap, 'label', readString(originMap, 'id', 'global'))
            : readString(r, 'origin', readString(r, 'scope', readString(r, 'source', 'global')));
        final bool defOn = r['enabled'] != false;
        final bool sel = dMap.containsKey(id) ? dMap[id] == true : defOn;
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
      _loading = false;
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
    });
  }

  List<_ExtRow> get _zeroUsageSelected =>
      _rows.where((_ExtRow r) => _isSelected(r) && r.calls == 0).toList();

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

  Future<void> _saveSelection() async {
    final DesktopApi? api = _api;
    if (api == null || _busy) return;
    setState(() => _busy = true);
    try {
      await api.savePaneExtensions(_baseTargetPayload());
      if (mounted) setState(() => _status = 'Selección guardada.');
      await _load();
    } catch (e) {
      if (mounted) setState(() => _status = 'Error guardando selección: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _apply({bool interrupt = false}) async {
    final DesktopApi? api = _api;
    if (api == null || _busy) return;
    setState(() => _busy = true);
    try {
      final Map<String, Object?> saved = await api.savePaneExtensions(_baseTargetPayload());
      final Object? freshRev = saved['revision'] ?? _data['revision'];
      final Object? freshConv = saved['conversationId'] ?? _data['conversationId'];
      final String reqId = 'req-${DateTime.now().microsecondsSinceEpoch}';
      await api.applyPaneExtensions(<String, Object?>{
        ..._baseTargetPayload(),
        'expectedRevision': ?freshRev,
        'expectedConversationId': ?freshConv,
        'requestId': reqId,
        'interrupt': interrupt,
      });
      if (mounted) setState(() => _status = 'Extensiones aplicadas al pane.');
      await _load();
    } catch (e) {
      if (mounted) setState(() => _status = 'Error aplicando extensiones: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _saveTemplate() async {
    final DesktopApi? api = _api;
    final String name = _templateNameCtrl.text.trim();
    if (api == null || name.isEmpty || _busy) return;
    setState(() => _busy = true);
    try {
      await api.applyPaneExtensionsTemplate(<String, Object?>{
        ..._baseTargetPayload(),
        'name': name,
      });
      _templateNameCtrl.clear();
      if (mounted) {
        setState(() {
          _showSaveTemplate = false;
          _status = 'Plantilla «$name» guardada.';
        });
      }
      await _load();
    } catch (e) {
      if (mounted) setState(() => _status = 'Error guardando plantilla: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _applyTemplate(String templateId) async {
    final DesktopApi? api = _api;
    if (api == null || _busy) return;
    setState(() => _busy = true);
    try {
      await api.applyPaneExtensionsTemplate(<String, Object?>{
        ..._baseTargetPayload(),
        'templateId': templateId,
      });
      if (mounted) setState(() => _status = 'Plantilla aplicada.');
      await _load();
    } catch (e) {
      if (mounted) setState(() => _status = 'Error aplicando plantilla: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _cancelOperation(String opId) async {
    final DesktopApi? api = _api;
    if (api == null || _busy) return;
    setState(() => _busy = true);
    try {
      await api.cancelPaneExtensions(<String, Object?>{
        'session': widget.session,
        'pane': widget.pane,
        'harness': _harness,
        'operationId': opId,
      });
      if (mounted) setState(() => _status = 'Operación cancelada.');
      await _load();
    } catch (e) {
      if (mounted) setState(() => _status = 'Error cancelando: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _recoverOperation(String opId) async {
    final DesktopApi? api = _api;
    if (api == null || _busy) return;
    setState(() => _busy = true);
    try {
      await api.recoverPaneExtensions(<String, Object?>{
        'session': widget.session,
        'pane': widget.pane,
        'harness': _harness,
        'operationId': opId,
      });
      if (mounted) setState(() => _status = 'Recuperación iniciada.');
      await _load();
    } catch (e) {
      if (mounted) setState(() => _status = 'Error recuperando: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final List<_ExtRow> visible = _rows.where((_ExtRow r) {
      if (_filter != 'all' && r.kind != _filter) return false;
      if (_query.isNotEmpty &&
          !r.name.toLowerCase().contains(_query) &&
          !r.origin.toLowerCase().contains(_query)) {
        return false;
      }
      return true;
    }).toList();

    final List<_ExtRow> selected = visible.where(_isSelected).toList();
    final List<_ExtRow> unselected = visible.where((_ExtRow r) => !_isSelected(r)).toList();
    final int selectedTokens = _rows.where(_isSelected).fold<int>(0, (int s, _ExtRow r) => s + r.tokens);
    final List<_ExtRow> zeroUse = _zeroUsageSelected;
    final Map<String, Object?>? op = asMap(_data['operation']);
    final String opId = op == null ? '' : readString(op, 'operationId', readString(op, 'id'));
    final bool opPending = op?['pending'] == true;
    final bool busyPane = _data['busy'] == true;
    final bool applySupported = _data['applySupported'] != false;
    final String applyReason = readString(_data, 'reason');

    final List<Widget> toolbarControls = <Widget>[
      for (final String cli in _clis)
        ChoiceChip(
          key: ValueKey<String>('ext-cli-$cli'),
          label: Text(cli, style: const TextStyle(fontFamily: Orbita.mono, fontSize: 10.5)),
          selected: _harness == cli,
          visualDensity: VisualDensity.compact,
          onSelected: (bool sel) {
            if (!sel || _harness == cli) return;
            setState(() => _harness = cli);
            unawaited(_load());
          },
        ),
      SizedBox(
        width: 180,
        height: 30,
        child: TextField(
          key: const ValueKey<String>('ext-search-input'),
          style: TextStyle(fontSize: 12, color: pal.text),
          decoration: const InputDecoration(
            hintText: 'Buscar MCP o skill…',
            prefixIcon: Icon(Icons.search_rounded, size: 14),
            isDense: true,
            contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          ),
          onChanged: (String v) => setState(() => _query = v.trim().toLowerCase()),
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
          onSelected: (_) => setState(() => _filter = id),
        ),
      OutlinedButton(
        key: const ValueKey<String>('ext-select-all'),
        style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
        onPressed: () {
          setState(() {
            for (final _ExtRow r in visible) {
              if (r.kind == 'mcps') {
                _selectedMcps[r.id] = true;
              } else {
                _selectedSkills[r.id] = true;
              }
            }
          });
        },
        child: const Text('Seleccionar todo', style: TextStyle(fontSize: 11)),
      ),
      OutlinedButton(
        key: const ValueKey<String>('ext-clear-all'),
        style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
        onPressed: () {
          setState(() {
            for (final _ExtRow r in visible) {
              if (r.kind == 'mcps') {
                _selectedMcps[r.id] = false;
              } else {
                _selectedSkills[r.id] = false;
              }
            }
          });
        },
        child: const Text('Limpiar', style: TextStyle(fontSize: 11)),
      ),
      if (zeroUse.isNotEmpty)
        FilledButton.tonalIcon(
          key: const ValueKey<String>('ext-prune-zero-btn'),
          style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
          onPressed: () {
            setState(() {
              for (final _ExtRow r in zeroUse) {
                if (r.kind == 'mcps') {
                  _selectedMcps[r.id] = false;
                } else {
                  _selectedSkills[r.id] = false;
                }
              }
              _status = 'Se desmarcaron ${zeroUse.length} extensiones con cero usos.';
            });
          },
          icon: const Icon(Icons.cleaning_services_outlined, size: 13),
          label: Text('Quitar ${zeroUse.length} con cero usos', style: const TextStyle(fontSize: 11)),
        ),
    ];

    return Container(
      key: const ValueKey<String>('desktop-extensions-shelf'),
      decoration: BoxDecoration(
        color: pal.panel,
        borderRadius: widget.docked ? BorderRadius.zero : BorderRadius.circular(14),
        border: widget.docked ? null : Border.all(color: pal.line2),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          // Compact Header
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 5, 8, 5),
            child: Row(
              children: <Widget>[
                Icon(Icons.extension_outlined, size: 15, color: pal.brand),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    'Extensiones · ${widget.session} ${widget.pane}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, fontWeight: FontWeight.w700, color: pal.text),
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: pal.panel2,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: pal.line),
                  ),
                  child: Text(
                    '${selected.length} sel · ${_fmtTokBudget(selectedTokens)}',
                    style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, fontWeight: FontWeight.w700, color: pal.brand),
                  ),
                ),
                if (opPending) ...<Widget>[
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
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
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                  onPressed: widget.onClose ?? () => Navigator.of(context).pop(),
                  icon: Icon(Icons.close_rounded, size: 16, color: pal.dim),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: pal.line),
          // CLI selector + search + filter pills + batch actions (single-row scroll when docked to avoid 320px vertical overflow)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 5, 12, 5),
            child: widget.docked
                ? SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: <Widget>[
                        for (int i = 0; i < toolbarControls.length; i++) ...<Widget>[
                          if (i > 0) const SizedBox(width: 6),
                          toolbarControls[i],
                        ],
                      ],
                    ),
                  )
                : Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: toolbarControls,
                  ),
          ),
          if (_status != null || (!applySupported && applyReason.isNotEmpty))
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
              child: Text(
                _status ?? applyReason,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: _status != null ? pal.brand : pal.waiting),
              ),
            ),
          Divider(height: 1, color: pal.line),
          // Exact 3-column body: 142px Plantillas | Seleccionadas | Sin seleccionar
          Expanded(
            child: _loading
                ? Center(child: Text('Cargando inventario de extensiones…', style: TextStyle(color: pal.dim)))
                : Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      SizedBox(
                        width: 142,
                        child: _buildTemplatesColumn(pal),
                      ),
                      Container(width: 1, color: pal.line),
                      Expanded(
                        child: _buildZone(
                          pal,
                          key: const ValueKey<String>('ext-zone-selected'),
                          title: 'Seleccionadas (${selected.length})',
                          rows: selected,
                          selectedZone: true,
                        ),
                      ),
                      Container(width: 1, color: pal.line),
                      Expanded(
                        child: _buildZone(
                          pal,
                          key: const ValueKey<String>('ext-zone-unselected'),
                          title: 'Sin seleccionar (${unselected.length})',
                          rows: unselected,
                          selectedZone: false,
                        ),
                      ),
                    ],
                  ),
          ),
          Divider(height: 1, color: pal.line),
          // Footer: Save, Apply, Interrupt, Cancel, Recover
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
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
                            if (opPending)
                              OutlinedButton(
                                key: const ValueKey<String>('ext-cancel-op-btn'),
                                style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
                                onPressed: _busy ? null : () => unawaited(_cancelOperation(opId)),
                                child: const Text('Cancelar'),
                              ),
                            const SizedBox(width: 6),
                            OutlinedButton(
                              key: const ValueKey<String>('ext-recover-op-btn'),
                              style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
                              onPressed: _busy ? null : () => unawaited(_recoverOperation(opId)),
                              child: const Text('Recuperar'),
                            ),
                            const SizedBox(width: 12),
                          ],
                        ],
                      ),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          OutlinedButton(
                            key: const ValueKey<String>('ext-save-btn'),
                            style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
                            onPressed: _busy ? null : () => unawaited(_saveSelection()),
                            child: const Text('Guardar borrador'),
                          ),
                          const SizedBox(width: 8),
                          if (busyPane) ...<Widget>[
                            FilledButton.tonal(
                              key: const ValueKey<String>('ext-interrupt-apply-btn'),
                              style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
                              onPressed: (_busy || !applySupported) ? null : () => unawaited(_apply(interrupt: true)),
                              child: const Text('Interrumpir y aplicar'),
                            ),
                            const SizedBox(width: 8),
                          ],
                          FilledButton(
                            key: const ValueKey<String>('ext-apply-btn'),
                            style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
                            onPressed: (_busy || !applySupported) ? null : () => unawaited(_apply(interrupt: false)),
                            child: Text(_busy ? 'Aplicando…' : 'Aplicar'),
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
  }

  Widget _buildTemplatesColumn(DesktopPalette pal) {
    return Column(
      key: const ValueKey<String>('ext-zone-templates'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          color: pal.bar,
          child: Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  'Plantillas',
                  style: TextStyle(fontFamily: Orbita.mono, fontSize: 10.5, fontWeight: FontWeight.w700, color: pal.text),
                ),
              ),
              InkWell(
                key: const ValueKey<String>('ext-template-toggle'),
                onTap: () => setState(() => _showSaveTemplate = !_showSaveTemplate),
                borderRadius: BorderRadius.circular(4),
                child: Icon(
                  _showSaveTemplate ? Icons.close_rounded : Icons.add_rounded,
                  size: 14,
                  color: pal.brand,
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.all(6),
            children: <Widget>[
              if (_showSaveTemplate) ...<Widget>[
                TextField(
                  key: const ValueKey<String>('ext-template-name-input'),
                  controller: _templateNameCtrl,
                  style: TextStyle(fontSize: 11, color: pal.text),
                  decoration: const InputDecoration(hintText: 'Nombre…', isDense: true),
                ),
                const SizedBox(height: 4),
                FilledButton(
                  key: const ValueKey<String>('ext-template-save-btn'),
                  onPressed: _busy ? null : () => unawaited(_saveTemplate()),
                  style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 4)),
                  child: const Text('Guardar', style: TextStyle(fontSize: 11)),
                ),
                const SizedBox(height: 6),
              ],
              if (_templates.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 4),
                  child: Text(
                    'Sin plantillas',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 11, color: pal.faint),
                  ),
                )
              else
                for (final Map<String, Object?> t in _templates)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: InkWell(
                      key: ValueKey<String>('ext-tpl-${readString(t, 'id')}'),
                      onTap: _busy ? null : () => unawaited(_applyTemplate(readString(t, 'id'))),
                      borderRadius: BorderRadius.circular(7),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                        decoration: BoxDecoration(
                          color: pal.panel2,
                          borderRadius: BorderRadius.circular(7),
                          border: Border.all(color: pal.line),
                        ),
                        child: Text(
                          readString(t, 'name', readString(t, 'id')),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11.5, color: pal.text),
                        ),
                      ),
                    ),
                  ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildZone(
    DesktopPalette pal, {
    required Key key,
    required String title,
    required List<_ExtRow> rows,
    required bool selectedZone,
  }) {
    final Map<String, List<_ExtRow>> byOrigin = <String, List<_ExtRow>>{};
    for (final _ExtRow r in rows) {
      byOrigin.putIfAbsent(r.origin, () => <_ExtRow>[]).add(r);
    }

    return Column(
      key: key,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          color: pal.bar,
          child: Text(
            title,
            style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, fontWeight: FontWeight.w700, color: pal.text),
          ),
        ),
        Expanded(
          child: rows.isEmpty
              ? Center(child: Text('Sin elementos.', style: TextStyle(fontSize: 12, color: pal.faint)))
              : ListView(
                  padding: const EdgeInsets.all(12),
                  children: <Widget>[
                    for (final MapEntry<String, List<_ExtRow>> g in byOrigin.entries) ...<Widget>[
                      Padding(
                        padding: const EdgeInsets.only(top: 4, bottom: 4),
                        child: Text(
                          g.key.toUpperCase(),
                          style: TextStyle(fontFamily: Orbita.mono, fontSize: 9.5, fontWeight: FontWeight.w700, color: pal.faint),
                        ),
                      ),
                      for (final _ExtRow r in g.value)
                        Container(
                          key: ValueKey<String>('ext-row-${r.kind}-${r.id}'),
                          margin: const EdgeInsets.only(bottom: 6),
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                          decoration: BoxDecoration(
                            color: pal.panel2,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: pal.line),
                          ),
                          child: Row(
                            children: <Widget>[
                              Checkbox(
                                value: selectedZone,
                                visualDensity: VisualDensity.compact,
                                onChanged: (bool? v) => _setSelected(r, v == true),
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
                                      '${r.kind == 'mcps' ? 'MCP' : 'Skill'} · ${r.calls == null ? 'sin dato' : (r.calls == 0 ? '0 usos' : '${r.calls} usos')}${r.tokens > 0 ? ' · ~${r.tokens} tok' : ''}',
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
                    ],
                  ],
                ),
        ),
      ],
    );
  }
}
