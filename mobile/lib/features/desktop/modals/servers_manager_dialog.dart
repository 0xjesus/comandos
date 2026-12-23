import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/api/api_client.dart';
import '../../../core/connection.dart';
import '../../../core/locator.dart';
import '../../../core/models/json_read.dart';
import '../../../ui/palettes.dart';
import '../../../ui/theme.dart';
import '../desktop_api.dart';

/// Opens M4 Servers CRUD Manager (`GET /ssh`, `POST /ssh-add`, `/ssh-update`,
/// `/ssh-del`, `/ssh-key-setup`, `/ssh-connect`, `/ssh-new-tab`).
Future<void> showServersManagerDialog(
  BuildContext context, {
  void Function(String session, {String? note})? onOpenSession,
}) {
  return showDialog<void>(
    context: context,
    builder: (BuildContext ctx) => Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 740, maxHeight: 620),
        child: ServersManagerDialog(onOpenSession: onOpenSession),
      ),
    ),
  );
}

class ServersManagerDialog extends StatefulWidget {
  const ServersManagerDialog({super.key, this.onOpenSession});

  final void Function(String session, {String? note})? onOpenSession;

  @override
  State<ServersManagerDialog> createState() => _ServersManagerDialogState();
}

class _ServersManagerDialogState extends State<ServersManagerDialog> {
  List<SshHostEntry> _hosts = const <SshHostEntry>[];
  bool _loading = true;
  bool _busy = false;
  String? _editingOrig; // null = list, '' = new, '<host>' = edit
  String? _confirmDelHost;
  String? _status;
  bool _statusIsError = false;

  final TextEditingController _hostCtrl = TextEditingController();
  final TextEditingController _hostnameCtrl = TextEditingController();
  final TextEditingController _userCtrl = TextEditingController();
  final TextEditingController _portCtrl = TextEditingController();
  final TextEditingController _identityCtrl = TextEditingController();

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
    _hostCtrl.dispose();
    _hostnameCtrl.dispose();
    _userCtrl.dispose();
    _portCtrl.dispose();
    _identityCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final DesktopApi? api = _api;
    if (api == null) {
      setState(() => _loading = false);
      return;
    }
    setState(() => _loading = true);
    try {
      final List<SshHostEntry> list = await api.getSshHosts();
      if (mounted) {
        setState(() {
          _hosts = list;
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _status = 'Error cargando servidores: $e';
          _statusIsError = true;
          _loading = false;
        });
      }
    }
  }

  void _openForm([SshHostEntry? h]) {
    setState(() {
      _editingOrig = h == null ? '' : h.host;
      _hostCtrl.text = h?.host ?? '';
      _hostnameCtrl.text = h?.hostname ?? '';
      _userCtrl.text = h?.user ?? '';
      _portCtrl.text = h?.port ?? '';
      _identityCtrl.text = h?.identityFile ?? '';
      _status = null;
      _statusIsError = false;
    });
  }

  void _clearFormFields() {
    _hostCtrl.clear();
    _hostnameCtrl.clear();
    _userCtrl.clear();
    _portCtrl.clear();
    _identityCtrl.clear();
  }

  Future<void> _saveForm() async {
    final DesktopApi? api = _api;
    if (api == null || _busy) return;
    final String host = _hostCtrl.text.trim();
    final String hostname = _hostnameCtrl.text.trim();
    if (host.isEmpty || hostname.isEmpty) {
      setState(() {
        _status = 'Alias y Hostname/IP son obligatorios.';
        _statusIsError = true;
      });
      return;
    }
    final Map<String, Object?> payload = <String, Object?>{
      'host': host,
      'hostname': hostname,
      if (_userCtrl.text.trim().isNotEmpty) 'user': _userCtrl.text.trim(),
      if (_portCtrl.text.trim().isNotEmpty) 'port': _portCtrl.text.trim(),
      if (_identityCtrl.text.trim().isNotEmpty) 'identity': _identityCtrl.text.trim(),
    };
    setState(() {
      _busy = true;
      _status = null;
      _statusIsError = false;
    });
    try {
      final Map<String, Object?> res = (_editingOrig == null || _editingOrig!.isEmpty)
          ? await api.addSshHost(payload)
          : await api.updateSshHost(<String, Object?>{'orig': _editingOrig, ...payload});
      if (!mounted) return;
      final String err = readString(res, 'error');
      final bool isOk = res['ok'] != false && err.isEmpty;
      if (!isOk) {
        setState(() {
          _status = err.isNotEmpty ? err : 'No se pudo guardar el servidor.';
          _statusIsError = true;
        });
        return;
      }
      _clearFormFields();
      setState(() {
        _editingOrig = null;
        _status = 'Servidor «$host» guardado.';
        _statusIsError = false;
      });
      await _load();
    } catch (e) {
      if (mounted) {
        setState(() {
          _status = 'No se pudo guardar: $e';
          _statusIsError = true;
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _deleteHost(String host) async {
    final DesktopApi? api = _api;
    if (api == null || _busy) return;
    if (_confirmDelHost != host) {
      setState(() => _confirmDelHost = host);
      return;
    }
    setState(() {
      _busy = true;
      _confirmDelHost = null;
    });
    try {
      await api.deleteSshHost(host);
      if (mounted) setState(() => _status = 'Servidor «$host» eliminado.');
      await _load();
    } catch (e) {
      if (mounted) setState(() => _status = 'No se pudo eliminar: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _setupKey(String host) async {
    final DesktopApi? api = _api;
    if (api == null || _busy) return;
    setState(() => _busy = true);
    try {
      final Map<String, Object?> res = await api.setupSshKey(<String, Object?>{'host': host});
      final String session = readString(res, 'session');
      if (session.isNotEmpty) {
        widget.onOpenSession?.call(session, note: 'Configurando llave SSH para $host');
        if (mounted && Navigator.of(context).canPop()) Navigator.of(context).pop();
      } else if (mounted) {
        setState(() => _status = 'Llave SSH iniciada para «$host».');
      }
    } catch (e) {
      if (mounted) setState(() => _status = 'Error en Recordar llave: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _connect(String host, {required bool newTab}) async {
    final DesktopApi? api = _api;
    if (api == null || _busy) return;
    setState(() => _busy = true);
    try {
      final Map<String, Object?> res = newTab ? await api.newTabSsh(host) : await api.connectSsh(host);
      final String session = readString(res, 'session');
      if (session.isNotEmpty) {
        widget.onOpenSession?.call(session);
        if (mounted && Navigator.of(context).canPop()) Navigator.of(context).pop();
      }
    } catch (e) {
      if (mounted) setState(() => _status = 'Error conectando a $host: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);

    return Container(
      key: const ValueKey<String>('desktop-servers-dialog'),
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
                Icon(Icons.dns_outlined, size: 18, color: pal.brand),
                const SizedBox(width: 8),
                Text(
                  'Gestor de Servidores SSH',
                  style: TextStyle(fontFamily: Orbita.sans, fontSize: 15, fontWeight: FontWeight.w700, color: pal.text),
                ),
                const Spacer(),
                FilledButton.icon(
                  key: const ValueKey<String>('servers-add-btn'),
                  onPressed: _busy ? null : () => _openForm(),
                  icon: const Icon(Icons.add_rounded, size: 15),
                  label: const Text('Agregar servidor'),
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
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Text(_status!, style: TextStyle(fontSize: 12, color: _statusIsError ? pal.err : pal.brand)),
            ),
          Expanded(
            child: _editingOrig != null
                ? _buildForm(pal)
                : _loading
                    ? Center(child: Text('Cargando servidores…', style: TextStyle(color: pal.dim)))
                    : _hosts.isEmpty
                        ? Center(child: Text('Sin servidores en ~/.ssh/config.', style: TextStyle(color: pal.faint)))
                        : ListView.separated(
                            padding: const EdgeInsets.all(14),
                            itemCount: _hosts.length,
                            separatorBuilder: (_, _) => const SizedBox(height: 8),
                            itemBuilder: (BuildContext _, int i) => _buildHostRow(pal, _hosts[i]),
                          ),
          ),
        ],
      ),
    );
  }

  Widget _buildForm(DesktopPalette pal) {
    final bool isEdit = _editingOrig != null && _editingOrig!.isNotEmpty;
    return ListView(
      key: const ValueKey<String>('servers-form'),
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        Text(
          isEdit ? 'Editar servidor «$_editingOrig»' : 'Nuevo servidor SSH',
          style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: pal.text),
        ),
        const SizedBox(height: 12),
        Row(
          children: <Widget>[
            Expanded(
              child: TextField(
                key: const ValueKey<String>('server-host-input'),
                controller: _hostCtrl,
                decoration: const InputDecoration(labelText: 'Alias (Host)', hintText: 'mi-vps', isDense: true),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              flex: 2,
              child: TextField(
                key: const ValueKey<String>('server-hostname-input'),
                controller: _hostnameCtrl,
                decoration: const InputDecoration(labelText: 'Hostname o IP', hintText: '192.168.1.10', isDense: true),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: <Widget>[
            Expanded(
              child: TextField(
                key: const ValueKey<String>('server-user-input'),
                controller: _userCtrl,
                decoration: const InputDecoration(labelText: 'Usuario', hintText: 'root', isDense: true),
              ),
            ),
            const SizedBox(width: 10),
            SizedBox(
              width: 110,
              child: TextField(
                key: const ValueKey<String>('server-port-input'),
                controller: _portCtrl,
                decoration: const InputDecoration(labelText: 'Puerto', hintText: '22', isDense: true),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        TextField(
          key: const ValueKey<String>('server-identity-input'),
          controller: _identityCtrl,
          decoration: const InputDecoration(labelText: 'IdentityFile (opcional)', hintText: '~/.ssh/id_ed25519', isDense: true),
        ),
        const SizedBox(height: 16),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: <Widget>[
            TextButton(onPressed: () => setState(() => _editingOrig = null), child: const Text('Cancelar')),
            const SizedBox(width: 8),
            FilledButton(
              key: const ValueKey<String>('server-save-btn'),
              onPressed: _busy ? null : () => unawaited(_saveForm()),
              child: Text(isEdit ? 'Guardar cambios' : 'Agregar'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildHostRow(DesktopPalette pal, SshHostEntry h) {
    final bool confirm = _confirmDelHost == h.host;
    return Container(
      key: ValueKey<String>('server-row-${h.host}'),
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: pal.panel2,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: pal.line),
      ),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(color: h.live ? pal.done : pal.faint, shape: BoxShape.circle),
              ),
              const SizedBox(width: 10),
              ConstrainedBox(
                constraints: const BoxConstraints(minWidth: 120, maxWidth: 220),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      h.host,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, fontWeight: FontWeight.w700, color: pal.text),
                    ),
                    Text(
                      '${h.detail}${h.port.isNotEmpty ? ':${h.port}' : ''}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.dim),
                    ),
                  ],
                ),
              ),
            ],
          ),
          Wrap(
            spacing: 4,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              OutlinedButton(
                key: ValueKey<String>('server-key-${h.host}'),
                style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
                onPressed: _busy ? null : () => unawaited(_setupKey(h.host)),
                child: const Text('Recordar llave', style: TextStyle(fontSize: 11.5)),
              ),
              FilledButton(
                key: ValueKey<String>('server-connect-${h.host}'),
                style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
                onPressed: _busy ? null : () => unawaited(_connect(h.host, newTab: false)),
                child: const Text('Conectar', style: TextStyle(fontSize: 11.5)),
              ),
              IconButton(
                key: ValueKey<String>('server-newtab-${h.host}'),
                tooltip: 'Nueva pestaña SSH',
                onPressed: _busy ? null : () => unawaited(_connect(h.host, newTab: true)),
                icon: Icon(Icons.add_box_outlined, size: 17, color: pal.brand),
              ),
              IconButton(
                key: ValueKey<String>('server-edit-${h.host}'),
                tooltip: 'Editar',
                onPressed: _busy ? null : () => _openForm(h),
                icon: Icon(Icons.edit_outlined, size: 16, color: pal.dim),
              ),
              TextButton(
                key: ValueKey<String>('server-del-${h.host}'),
                onPressed: _busy ? null : () => unawaited(_deleteHost(h.host)),
                child: Text(
                  confirm ? 'Confirmar' : 'Borrar',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: confirm ? pal.err : pal.dim,
                    fontWeight: confirm ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
