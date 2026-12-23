import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/api/api_client.dart';
import '../../core/connection.dart';
import '../../core/locator.dart';
import '../../core/models/json_read.dart';
import '../../ui/palettes.dart';
import '../../ui/theme.dart';
import '../../ui/widgets/async_view.dart';
import '../../ui/widgets/busy_button.dart';
import '../../ui/widgets/skeletons.dart';
import 'desktop_api.dart';

/// Snippets dialog (`Ctrl+Shift+K`): full CRUD (`GET/POST /snippets`,
/// `POST /snippets/update`, `POST /snippets/delete`) + send directly to the active pane.
Future<void> showSnippetsDialog(
  BuildContext context, {
  required String? activeSession,
  required String? activePane,
}) {
  return showDialog<void>(
    context: context,
    builder: (BuildContext ctx) => Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 640, maxHeight: 560),
        child: SnippetsDialog(activeSession: activeSession, activePane: activePane),
      ),
    ),
  );
}

class SnippetsDialog extends StatefulWidget {
  const SnippetsDialog({super.key, required this.activeSession, required this.activePane});

  final String? activeSession;
  final String? activePane;

  @override
  State<SnippetsDialog> createState() => _SnippetsDialogState();
}

/// Acción en curso sobre un snippet (solo una a la vez).
enum _SnippetOp { paste, send, delete }

const String _kNewId = '__new__';

class _SnippetsDialogState extends State<SnippetsDialog> {
  /// Lista: carga con skeleton, refresco silencioso tras guardar/borrar y
  /// error con «Reintentar» (un fallo nunca se pinta como «sin snippets»).
  final AsyncViewController<List<SnippetItem>> _snippets = AsyncViewController<List<SnippetItem>>();

  String _query = '';
  String? _editingId;
  String? _confirmDelId;
  Timer? _confirmTimer;
  ({String id, _SnippetOp op})? _op;
  bool _saving = false;

  /// Aviso al pie (éxito o fallo), siempre con el texto completo.
  ({String text, bool error})? _notice;

  final TextEditingController _searchCtrl = TextEditingController();
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _bodyCtrl = TextEditingController();
  final TextEditingController _tagsCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode(debugLabel: 'snippets-search');
  final FocusNode _bodyFocus = FocusNode(debugLabel: 'snippet-body');

  // Filtro memoizado: no se recorre ni se pasa a minúsculas la lista en cada
  // build, solo cuando cambian los datos o la búsqueda.
  List<SnippetItem>? _memoSource;
  List<String> _memoHaystacks = const <String>[];
  String? _memoQuery;
  List<SnippetItem> _memoOut = const <SnippetItem>[];

  DesktopApi? get _api {
    final ComandosApi? raw = sl.maybe<Connection>()?.api;
    return raw == null ? null : DesktopApi(raw);
  }

  bool get _idle => _op == null && !_saving;

  bool get _hasSession => widget.activeSession != null && widget.activeSession!.isNotEmpty;

  @override
  void dispose() {
    _confirmTimer?.cancel();
    _snippets.dispose();
    _searchCtrl.dispose();
    _nameCtrl.dispose();
    _bodyCtrl.dispose();
    _tagsCtrl.dispose();
    _searchFocus.dispose();
    _bodyFocus.dispose();
    super.dispose();
  }

  Future<List<SnippetItem>> _fetch() {
    final DesktopApi? api = _api;
    if (api == null) return Future<List<SnippetItem>>.error(Exception('Sin conexión con el escritorio.'));
    return api.getSnippets();
  }

  List<SnippetItem> _filtered(List<SnippetItem> source) {
    if (!identical(source, _memoSource)) {
      _memoSource = source;
      _memoHaystacks = <String>[
        for (final SnippetItem s in source) '${s.name}\n${s.body}\n${s.tags.join(' ')}'.toLowerCase(),
      ];
      _memoQuery = null;
    }
    if (_memoQuery != _query) {
      _memoQuery = _query;
      _memoOut = _query.isEmpty
          ? source
          : <SnippetItem>[
              for (int i = 0; i < source.length; i++)
                if (_memoHaystacks[i].contains(_query)) source[i],
            ];
    }
    return _memoOut;
  }

  void _notify(String text, {bool error = false}) {
    if (!mounted) return;
    setState(() => _notice = (text: text, error: error));
  }

  void _disarmDelete() {
    _confirmTimer?.cancel();
    _confirmTimer = null;
    _confirmDelId = null;
  }

  void _startEdit([SnippetItem? item]) {
    if (!_idle) return;
    setState(() {
      _disarmDelete();
      _editingId = item?.id ?? _kNewId;
      _nameCtrl.text = item?.name ?? '';
      _bodyCtrl.text = item?.body ?? '';
      _tagsCtrl.text = item?.tags.join(', ') ?? '';
      _notice = null;
    });
  }

  /// Devuelve el foco a la búsqueda cuando la lista vuelve a ser visible (un
  /// frame después: mientras está oculta no admite foco).
  void _focusSearchNextFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _editingId == null) _searchFocus.requestFocus();
    });
  }

  void _cancelEdit() {
    if (_saving) return;
    setState(() {
      _editingId = null;
      _notice = null;
    });
    _focusSearchNextFrame();
  }

  Future<void> _save() async {
    if (_saving) return;
    final DesktopApi? api = _api;
    if (api == null) {
      _notify('Sin conexión con el escritorio: no se pudo guardar.', error: true);
      return;
    }
    final String name = _nameCtrl.text.trim();
    final String body = _bodyCtrl.text.trim();
    if (name.isEmpty || body.isEmpty) {
      _notify('Nombre y contenido son obligatorios.', error: true);
      return;
    }
    final List<String> tags = <String>[
      for (final String raw in _tagsCtrl.text.split(','))
        if (raw.trim().isNotEmpty) raw.trim(),
    ];
    final String? id = _editingId;
    // Bloqueo síncrono: Enter + clic seguidos no guardan dos veces.
    _saving = true;
    setState(() => _notice = null);
    try {
      final Map<String, Object?> res = (id == null || id == _kNewId)
          ? await api.createSnippet(name: name, body: body, tags: tags)
          : await api.updateSnippet(id: id, name: name, body: body, tags: tags);
      if (!mounted) return;
      final String err = readString(res, 'error');
      if (res['ok'] == false || err.isNotEmpty) {
        // El formulario se queda abierto con lo escrito.
        _notify(err.isNotEmpty ? 'No se pudo guardar «$name»: $err' : 'No se pudo guardar «$name».', error: true);
        return;
      }
      setState(() {
        _editingId = null;
        _notice = (text: 'Snippet «$name» guardado.', error: false);
      });
      _focusSearchNextFrame();
      await _snippets.reload();
    } catch (e) {
      _notify('No se pudo guardar «$name»: ${asyncErrorText(e)}', error: true);
    } finally {
      _saving = false;
      if (mounted) setState(() {});
    }
  }

  Future<void> _runOp(SnippetItem item, _SnippetOp op, Future<void> Function(DesktopApi api) action) async {
    if (!_idle) return;
    final DesktopApi? api = _api;
    if (api == null) {
      _notify('Sin conexión con el escritorio.', error: true);
      return;
    }
    _op = (id: item.id, op: op);
    setState(() {
      if (op != _SnippetOp.delete) _disarmDelete();
      _notice = null;
    });
    try {
      await action(api);
    } finally {
      _op = null;
      if (mounted) setState(() {});
    }
  }

  Future<void> _delete(SnippetItem item) async {
    if (!_idle) return;
    if (_confirmDelId != item.id) {
      // Primer clic: arma la confirmación (se desarma sola a los 4 s).
      _confirmTimer?.cancel();
      setState(() => _confirmDelId = item.id);
      _confirmTimer = Timer(const Duration(seconds: 4), () {
        if (mounted) setState(_disarmDelete);
      });
      return;
    }
    _disarmDelete();
    await _runOp(item, _SnippetOp.delete, (DesktopApi api) async {
      try {
        final Map<String, Object?> res = await api.deleteSnippet(item.id);
        final String err = readString(res, 'error');
        if (res['ok'] == false || err.isNotEmpty) {
          _notify(
            err.isNotEmpty ? 'No se pudo eliminar «${item.name}»: $err' : 'No se pudo eliminar «${item.name}».',
            error: true,
          );
          return;
        }
        _notify('Snippet «${item.name}» eliminado.');
        await _snippets.reload();
      } catch (e) {
        _notify('No se pudo eliminar «${item.name}»: ${asyncErrorText(e)}', error: true);
      }
    });
  }

  Future<void> _send(SnippetItem item, {required bool enter}) async {
    final String? session = widget.activeSession;
    if (session == null || session.isEmpty) return;
    await _runOp(item, enter ? _SnippetOp.send : _SnippetOp.paste, (DesktopApi api) async {
      try {
        if (enter) {
          await api.sendText(session: session, pane: widget.activePane, text: item.body, enter: true);
        } else {
          await api.sendPaste(session: session, pane: widget.activePane, text: item.body);
        }
        if (mounted) unawaited(Navigator.of(context).maybePop());
      } catch (e) {
        _notify('No se pudo enviar «${item.name}»: ${asyncErrorText(e)}', error: true);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final bool editing = _editingId != null;
    final ({String text, bool error})? notice = _notice;

    // Material (no Container opaco): hover y foco de los botones visibles.
    return Material(
      key: const ValueKey<String>('desktop-snippets-dialog'),
      color: pal.panel,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: pal.line2),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 8, 12),
            child: Row(
              children: <Widget>[
                Icon(Icons.code_rounded, size: 18, color: pal.brand),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Snippets (Ctrl+Shift+K)',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: Orbita.sans,
                      fontSize: 14.5,
                      fontWeight: FontWeight.w700,
                      color: pal.text,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                BusyButton(
                  key: const ValueKey<String>('snippets-new-btn'),
                  label: 'Nuevo',
                  icon: Icons.add_rounded,
                  enabled: _idle && !editing,
                  onPressed: () async => _startEdit(),
                ),
                const SizedBox(width: 4),
                IconButton(
                  tooltip: 'Cerrar (Esc)',
                  visualDensity: VisualDensity.compact,
                  onPressed: () => Navigator.of(context).maybePop(),
                  icon: Icon(Icons.close_rounded, size: 18, color: pal.dim),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: pal.line),
          Expanded(
            // La lista (y su búsqueda) sigue montada bajo el formulario: al
            // volver no se recarga ni pierde el filtro o el scroll.
            child: IndexedStack(
              index: editing ? 1 : 0,
              sizing: StackFit.expand,
              children: <Widget>[
                _buildList(pal),
                if (editing) _buildForm(pal) else const SizedBox.shrink(),
              ],
            ),
          ),
          if (notice != null)
            AsyncErrorStrip(
              key: const ValueKey<String>('snippets-notice'),
              message: notice.text,
              tone: notice.error ? pal.err : pal.done,
              icon: notice.error ? null : Icons.check_circle_outline_rounded,
              margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
            ),
        ],
      ),
    );
  }

  Widget _buildList(DesktopPalette pal) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
          child: TextField(
            key: const ValueKey<String>('snippets-search-input'),
            controller: _searchCtrl,
            focusNode: _searchFocus,
            autofocus: true,
            onChanged: (String v) {
              final String q = v.trim().toLowerCase();
              if (q != _query) setState(() => _query = q);
            },
            style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, color: pal.text),
            decoration: const InputDecoration(
              hintText: 'Buscar snippet por nombre, texto o etiqueta…',
              prefixIcon: Icon(Icons.search_rounded, size: 16),
              isDense: true,
            ),
          ),
        ),
        Expanded(
          child: AsyncView<List<SnippetItem>>(
            controller: _snippets,
            loader: _fetch,
            loadingLabel: 'Leyendo snippets…',
            errorTitle: 'No se pudieron leer los snippets',
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
            skeletonBuilder: (_) => const SkeletonList(rows: 4, leading: false, trailing: true, rowHeight: 56),
            isEmpty: (List<SnippetItem> items) => items.isEmpty,
            emptyMessage: 'Sin snippets todavía. Crea uno con «Nuevo».',
            builder: (BuildContext _, List<SnippetItem> items) {
              final List<SnippetItem> filtered = _filtered(items);
              if (filtered.isEmpty) {
                return Padding(
                  padding: const EdgeInsets.all(16),
                  child: AsyncEmptyView(message: 'Sin snippets para «${_searchCtrl.text.trim()}».'),
                );
              }
              return ListView.separated(
                padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
                itemCount: filtered.length,
                separatorBuilder: (_, _) => const SizedBox(height: 8),
                itemBuilder: (BuildContext _, int i) => _buildRow(pal, filtered[i]),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildRow(DesktopPalette pal, SnippetItem s) {
    final ({String id, _SnippetOp op})? op = _op;
    final _SnippetOp? mine = op != null && op.id == s.id ? op.op : null;
    final bool idle = _idle;
    final bool hasSession = _hasSession;
    final bool confirm = _confirmDelId == s.id;
    return Material(
      key: ValueKey<String>('snippet-row-${s.id}'),
      color: pal.panel2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(color: mine != null ? pal.brand.withValues(alpha: 0.6) : pal.line),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 8, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    s.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: Orbita.sans,
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: pal.text,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                BusyButton(
                  key: ValueKey<String>('snippet-paste-${s.id}'),
                  label: 'Pegar',
                  variant: BusyButtonVariant.neutral,
                  dense: true,
                  busy: mine == _SnippetOp.paste,
                  enabled: idle && hasSession,
                  tooltip: hasSession ? 'Pegar sin Enter' : 'Abre una sesión primero',
                  onPressed: () => _send(s, enter: false),
                ),
                const SizedBox(width: 4),
                BusyButton(
                  key: ValueKey<String>('snippet-send-${s.id}'),
                  label: 'Enviar',
                  dense: true,
                  busy: mine == _SnippetOp.send,
                  enabled: idle && hasSession,
                  tooltip: hasSession ? 'Enviar al pane activo' : 'Abre una sesión primero',
                  onPressed: () => _send(s, enter: true),
                ),
                IconButton(
                  key: ValueKey<String>('snippet-edit-${s.id}'),
                  tooltip: 'Editar',
                  visualDensity: VisualDensity.compact,
                  icon: Icon(Icons.edit_outlined, size: 16, color: idle ? pal.dim : pal.faint),
                  onPressed: idle ? () => _startEdit(s) : null,
                ),
                if (confirm)
                  BusyButton(
                    key: ValueKey<String>('snippet-del-${s.id}'),
                    label: 'Confirmar',
                    variant: BusyButtonVariant.danger,
                    dense: true,
                    enabled: idle,
                    tooltip: 'Pulsa otra vez para eliminar «${s.name}»',
                    onPressed: () => _delete(s),
                  )
                else
                  IconButton(
                    key: ValueKey<String>('snippet-del-${s.id}'),
                    tooltip: 'Eliminar',
                    visualDensity: VisualDensity.compact,
                    icon: mine == _SnippetOp.delete
                        ? const SizedBox(width: 16, height: 16, child: Center(child: SteppedSpinner(size: 14)))
                        : Icon(Icons.delete_outline_rounded, size: 16, color: idle ? pal.dim : pal.faint),
                    onPressed: idle ? () => unawaited(_delete(s)) : null,
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              s.body,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, height: 1.4, color: pal.dim),
            ),
            if (s.tags.isNotEmpty) ...<Widget>[
              const SizedBox(height: 8),
              Wrap(
                spacing: 4,
                runSpacing: 4,
                children: <Widget>[
                  for (final String tag in s.tags)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      decoration: BoxDecoration(
                        color: pal.panel,
                        borderRadius: BorderRadius.circular(4),
                        border: Border.all(color: pal.line),
                      ),
                      child: Text(
                        '#$tag',
                        style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint),
                      ),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildForm(DesktopPalette pal) {
    final bool isEdit = _editingId != null && _editingId != _kNewId;
    // Esc vuelve a la lista (no cierra el diálogo); Ctrl+Enter guarda desde
    // cualquier campo (el contenido es multilínea y Enter ahí es salto).
    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.escape): _cancelEdit,
        const SingleActivator(LogicalKeyboardKey.enter, control: true): () => unawaited(_save()),
      },
      child: SingleChildScrollView(
        key: const ValueKey<String>('snippets-form'),
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(
              isEdit ? 'Editar snippet' : 'Nuevo snippet',
              style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, fontWeight: FontWeight.w700, color: pal.text),
            ),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey<String>('snippet-name-input'),
              controller: _nameCtrl,
              autofocus: true,
              enabled: !_saving,
              textInputAction: TextInputAction.next,
              onSubmitted: (_) => _bodyFocus.requestFocus(),
              style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, color: pal.text),
              decoration: const InputDecoration(hintText: 'Nombre del snippet', isDense: true),
            ),
            const SizedBox(height: 8),
            TextField(
              key: const ValueKey<String>('snippet-body-input'),
              controller: _bodyCtrl,
              focusNode: _bodyFocus,
              enabled: !_saving,
              minLines: 3,
              maxLines: 6,
              style: TextStyle(fontFamily: Orbita.mono, fontSize: 12, height: 1.4, color: pal.text),
              decoration: const InputDecoration(hintText: 'Comando o prompt…'),
            ),
            const SizedBox(height: 8),
            TextField(
              key: const ValueKey<String>('snippet-tags-input'),
              controller: _tagsCtrl,
              enabled: !_saving,
              onSubmitted: (_) => unawaited(_save()),
              style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.text),
              decoration: const InputDecoration(hintText: 'Etiquetas separadas por coma', isDense: true),
            ),
            const SizedBox(height: 12),
            Wrap(
              alignment: WrapAlignment.end,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                Text(
                  'Ctrl+Enter guarda · Esc cancela',
                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 11, color: pal.faint),
                ),
                BusyButton(
                  key: const ValueKey<String>('snippet-cancel-btn'),
                  label: 'Cancelar',
                  variant: BusyButtonVariant.neutral,
                  enabled: !_saving,
                  onPressed: () async => _cancelEdit(),
                ),
                BusyButton(
                  key: const ValueKey<String>('snippet-save-btn'),
                  label: 'Guardar',
                  icon: Icons.check_rounded,
                  busy: _saving,
                  onPressed: _save,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
