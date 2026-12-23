import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/api/api_client.dart';
import '../../core/connection.dart';
import '../../core/locator.dart';
import '../../ui/palettes.dart';
import '../../ui/theme.dart';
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

class _SnippetsDialogState extends State<SnippetsDialog> {
  List<SnippetItem> _items = const <SnippetItem>[];
  bool _loading = true;
  bool _busy = false;
  String _query = '';
  String? _editingId;
  String? _confirmDelId;
  String? _status;

  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _bodyCtrl = TextEditingController();
  final TextEditingController _tagsCtrl = TextEditingController();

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
    _nameCtrl.dispose();
    _bodyCtrl.dispose();
    _tagsCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final DesktopApi? api = _api;
    if (api == null) {
      if (mounted) {
        setState(() {
          _loading = false;
          _status = 'Sin conexión con el servidor.';
        });
      }
      return;
    }
    setState(() => _loading = true);
    try {
      final List<SnippetItem> list = await api.getSnippets();
      if (mounted) setState(() => _items = list);
    } catch (e) {
      if (mounted) setState(() => _status = 'Error cargando snippets: $e');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _startEdit([SnippetItem? item]) {
    setState(() {
      _editingId = item?.id ?? '__new__';
      _nameCtrl.text = item?.name ?? '';
      _bodyCtrl.text = item?.body ?? '';
      _tagsCtrl.text = item?.tags.join(', ') ?? '';
      _status = null;
    });
  }

  Future<void> _save() async {
    final DesktopApi? api = _api;
    if (api == null || _busy) return;
    final String name = _nameCtrl.text.trim();
    final String body = _bodyCtrl.text.trim();
    if (name.isEmpty || body.isEmpty) {
      setState(() => _status = 'Nombre y contenido son obligatorios.');
      return;
    }
    final List<String> tags = _tagsCtrl.text
        .split(',')
        .map((String s) => s.trim())
        .where((String s) => s.isNotEmpty)
        .toList();
    setState(() => _busy = true);
    try {
      if (_editingId == '__new__' || _editingId == null) {
        await api.createSnippet(name: name, body: body, tags: tags);
      } else {
        await api.updateSnippet(id: _editingId!, name: name, body: body, tags: tags);
      }
      if (!mounted) return;
      setState(() {
        _editingId = null;
        _status = 'Snippet guardado.';
      });
      await _load();
    } catch (e) {
      if (mounted) setState(() => _status = 'Error guardando snippet: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete(SnippetItem item) async {
    final DesktopApi? api = _api;
    if (api == null || _busy) return;
    if (_confirmDelId != item.id) {
      setState(() => _confirmDelId = item.id);
      return;
    }
    setState(() {
      _busy = true;
      _confirmDelId = null;
    });
    try {
      await api.deleteSnippet(item.id);
      if (mounted) setState(() => _status = 'Snippet eliminado.');
      await _load();
    } catch (e) {
      if (mounted) setState(() => _status = 'Error eliminando snippet: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _send(SnippetItem item, {required bool enter}) async {
    final DesktopApi? api = _api;
    final String? session = widget.activeSession;
    if (api == null || session == null || session.isEmpty || _busy) return;
    setState(() => _busy = true);
    try {
      if (enter) {
        await api.sendText(session: session, pane: widget.activePane, text: item.body, enter: true);
      } else {
        await api.sendPaste(session: session, pane: widget.activePane, text: item.body);
      }
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      if (mounted) setState(() => _status = 'No se pudo enviar: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final List<SnippetItem> filtered = _query.isEmpty
        ? _items
        : _items
            .where((SnippetItem s) =>
                s.name.toLowerCase().contains(_query) ||
                s.body.toLowerCase().contains(_query) ||
                s.tags.any((String t) => t.toLowerCase().contains(_query)))
            .toList();

    return Container(
      key: const ValueKey<String>('desktop-snippets-dialog'),
      decoration: BoxDecoration(
        color: pal.panel,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: pal.line2),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 10, 10),
            child: Row(
              children: <Widget>[
                Icon(Icons.code_rounded, size: 17, color: pal.brand),
                const SizedBox(width: 8),
                Text(
                  'Snippets (Ctrl+Shift+K)',
                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 14, fontWeight: FontWeight.w700, color: pal.text),
                ),
                const Spacer(),
                FilledButton.icon(
                  key: const ValueKey<String>('snippets-new-btn'),
                  onPressed: () => _startEdit(),
                  icon: const Icon(Icons.add_rounded, size: 15),
                  label: const Text('Nuevo'),
                ),
                const SizedBox(width: 6),
                IconButton(
                  onPressed: () => Navigator.of(context).pop(),
                  icon: Icon(Icons.close_rounded, size: 18, color: pal.dim),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: pal.line),
          if (_status != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 8, 14, 0),
              child: Text(_status!, style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.brand)),
            ),
          if (_editingId != null)
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    TextField(
                      key: const ValueKey<String>('snippet-name-input'),
                      controller: _nameCtrl,
                      autofocus: true,
                      style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, color: pal.text),
                      decoration: const InputDecoration(hintText: 'Nombre del snippet', isDense: true),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      key: const ValueKey<String>('snippet-body-input'),
                      controller: _bodyCtrl,
                      minLines: 3,
                      maxLines: 6,
                      style: TextStyle(fontFamily: Orbita.mono, fontSize: 12, color: pal.text),
                      decoration: const InputDecoration(hintText: 'Comando o prompt…'),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _tagsCtrl,
                      onSubmitted: (_) => unawaited(_save()),
                      style: TextStyle(fontFamily: Orbita.sans, fontSize: 12.5, color: pal.text),
                      decoration: const InputDecoration(hintText: 'Etiquetas separadas por coma', isDense: true),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: <Widget>[
                        TextButton(onPressed: () => setState(() => _editingId = null), child: const Text('Cancelar')),
                        const SizedBox(width: 8),
                        FilledButton(
                          key: const ValueKey<String>('snippet-save-btn'),
                          onPressed: _busy ? null : () => unawaited(_save()),
                          child: const Text('Guardar'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            )
          else ...<Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
              child: TextField(
                autofocus: true,
                onChanged: (String v) => setState(() => _query = v.trim().toLowerCase()),
                style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, color: pal.text),
                decoration: const InputDecoration(
                  hintText: 'Buscar snippet por nombre, texto o etiqueta…',
                  prefixIcon: Icon(Icons.search_rounded, size: 16),
                  isDense: true,
                ),
              ),
            ),
            Expanded(
              child: _loading
                  ? Center(child: Text('Cargando…', style: TextStyle(color: pal.faint)))
                  : filtered.isEmpty
                      ? Center(
                          child: Text(
                            _query.isNotEmpty
                                ? 'Sin snippets para «$_query».'
                                : 'Sin snippets todavía. Crea uno con «Nuevo».',
                            style: TextStyle(color: pal.faint, fontSize: 12.5),
                          ),
                        )
                      : ListView.separated(
                          padding: const EdgeInsets.fromLTRB(14, 4, 14, 14),
                          itemCount: filtered.length,
                          separatorBuilder: (_, _) => const SizedBox(height: 8),
                          itemBuilder: (BuildContext _, int i) {
                            final SnippetItem s = filtered[i];
                            final bool hasSession = widget.activeSession != null && widget.activeSession!.isNotEmpty;
                            return Container(
                              key: ValueKey<String>('snippet-row-${s.id}'),
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                color: pal.panel2,
                                borderRadius: BorderRadius.circular(9),
                                border: Border.all(color: pal.line),
                              ),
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
                                      Tooltip(
                                        message: hasSession ? 'Pegar sin Enter' : 'Abre una sesión primero',
                                        child: TextButton(
                                          onPressed: (_busy || !hasSession) ? null : () => unawaited(_send(s, enter: false)),
                                          child: const Text('Pegar'),
                                        ),
                                      ),
                                      Tooltip(
                                        message: hasSession ? 'Enviar al pane activo' : 'Abre una sesión primero',
                                        child: FilledButton(
                                          key: ValueKey<String>('snippet-send-${s.id}'),
                                          onPressed: (_busy || !hasSession) ? null : () => unawaited(_send(s, enter: true)),
                                          child: const Text('Enviar'),
                                        ),
                                      ),
                                      IconButton(
                                        tooltip: 'Editar',
                                        icon: Icon(Icons.edit_outlined, size: 15, color: pal.dim),
                                        onPressed: () => _startEdit(s),
                                      ),
                                      IconButton(
                                        tooltip: _confirmDelId == s.id ? 'Confirmar eliminar' : 'Eliminar',
                                        icon: Icon(
                                          Icons.delete_outline_rounded,
                                          size: 15,
                                          color: _confirmDelId == s.id ? pal.err : pal.dim,
                                        ),
                                        onPressed: () => unawaited(_delete(s)),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    s.body,
                                    maxLines: 3,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontFamily: Orbita.mono, fontSize: 11.5, color: pal.dim),
                                  ),
                                  if (s.tags.isNotEmpty) ...<Widget>[
                                    const SizedBox(height: 6),
                                    Wrap(
                                      spacing: 5,
                                      runSpacing: 4,
                                      children: <Widget>[
                                        for (final String tag in s.tags)
                                          Container(
                                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                            decoration: BoxDecoration(
                                              color: pal.panel,
                                              borderRadius: BorderRadius.circular(5),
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
                            );
                          },
                        ),
            ),
          ],
        ],
      ),
    );
  }
}
