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
  const ServersManagerDialog({
    super.key,
    this.onOpenSession,
    this.fullscreen = false,
  });

  final void Function(String session, {String? note})? onOpenSession;
  final bool fullscreen;

  @override
  State<ServersManagerDialog> createState() => _ServersManagerDialogState();
}

/// Acción en curso sobre una fila (un solo host trabaja a la vez).
enum _HostOp { key, connect, newTab, delete }

class _ServersManagerDialogState extends State<ServersManagerDialog> {
  /// Lista de hosts: carga, refresco silencioso tras guardar/borrar y error
  /// con «Reintentar» los lleva [AsyncView].
  final AsyncViewController<List<SshHostEntry>> _hosts = AsyncViewController<List<SshHostEntry>>();

  String? _editingOrig; // null = list, '' = new, '<host>' = edit
  String? _confirmDelHost;
  Timer? _confirmTimer;

  /// Host y acción en curso: pinta el progreso en SU fila y bloquea el resto.
  ({String host, _HostOp op})? _op;
  bool _saving = false;

  /// Aviso al pie (éxito o fallo), siempre con el texto completo.
  ({String text, bool error})? _notice;

  final TextEditingController _hostCtrl = TextEditingController();
  final TextEditingController _hostnameCtrl = TextEditingController();
  final TextEditingController _userCtrl = TextEditingController();
  final TextEditingController _portCtrl = TextEditingController();
  final TextEditingController _identityCtrl = TextEditingController();

  DesktopApi? get _api {
    final ComandosApi? raw = sl.maybe<Connection>()?.api;
    return raw == null ? null : DesktopApi(raw);
  }

  bool get _idle => _op == null && !_saving;

  @override
  void dispose() {
    _confirmTimer?.cancel();
    _hosts.dispose();
    _hostCtrl.dispose();
    _hostnameCtrl.dispose();
    _userCtrl.dispose();
    _portCtrl.dispose();
    _identityCtrl.dispose();
    super.dispose();
  }

  Future<List<SshHostEntry>> _fetchHosts() {
    final DesktopApi? api = _api;
    if (api == null) return Future<List<SshHostEntry>>.error(Exception('Sin conexión con el escritorio.'));
    return api.getSshHosts();
  }

  void _notify(String text, {bool error = false}) {
    if (!mounted) return;
    setState(() => _notice = (text: text, error: error));
  }

  void _disarmDelete() {
    _confirmTimer?.cancel();
    _confirmTimer = null;
    _confirmDelHost = null;
  }

  void _openForm([SshHostEntry? h]) {
    if (!_idle) return;
    setState(() {
      _disarmDelete();
      _editingOrig = h == null ? '' : h.host;
      _hostCtrl.text = h?.host ?? '';
      _hostnameCtrl.text = h?.hostname ?? '';
      _userCtrl.text = h?.user ?? '';
      _portCtrl.text = h?.port ?? '';
      _identityCtrl.text = h?.identityFile ?? '';
      _notice = null;
    });
  }

  void _cancelForm() {
    if (_saving) return;
    setState(() {
      _editingOrig = null;
      _notice = null;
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
    if (_saving) return;
    final DesktopApi? api = _api;
    if (api == null) {
      _notify('Sin conexión con el escritorio: no se pudo guardar.', error: true);
      return;
    }
    final String host = _hostCtrl.text.trim();
    final String hostname = _hostnameCtrl.text.trim();
    if (host.isEmpty || hostname.isEmpty) {
      _notify('Alias y Hostname/IP son obligatorios.', error: true);
      return;
    }
    final String? orig = _editingOrig;
    final Map<String, Object?> payload = <String, Object?>{
      'host': host,
      'hostname': hostname,
      if (_userCtrl.text.trim().isNotEmpty) 'user': _userCtrl.text.trim(),
      if (_portCtrl.text.trim().isNotEmpty) 'port': _portCtrl.text.trim(),
      if (_identityCtrl.text.trim().isNotEmpty) 'identity': _identityCtrl.text.trim(),
    };
    // Bloqueo síncrono: Enter + clic seguidos no envían dos veces.
    _saving = true;
    setState(() => _notice = null);
    try {
      final Map<String, Object?> res = (orig == null || orig.isEmpty)
          ? await api.addSshHost(payload)
          : await api.updateSshHost(<String, Object?>{'orig': orig, ...payload});
      if (!mounted) return;
      final String err = readString(res, 'error');
      if (res['ok'] == false || err.isNotEmpty) {
        // El formulario se queda abierto con lo escrito. El motivo del
        // escritorio se muestra tal cual (ya viene redactado y completo).
        _notify(err.isNotEmpty ? err : 'No se pudo guardar el servidor «$host».', error: true);
        return;
      }
      _clearFormFields();
      setState(() {
        _editingOrig = null;
        _notice = (text: 'Servidor «$host» guardado.', error: false);
      });
      await _hosts.reload();
    } catch (e) {
      _notify('No se pudo guardar «$host»: ${asyncErrorText(e)}', error: true);
    } finally {
      _saving = false;
      if (mounted) setState(() {});
    }
  }

  /// Ejecuta [action] sobre [host] con la fila marcada como ocupada.
  Future<void> _runHostOp(String host, _HostOp op, Future<void> Function(DesktopApi api) action) async {
    if (!_idle) return;
    final DesktopApi? api = _api;
    if (api == null) {
      _notify('Sin conexión con el escritorio.', error: true);
      return;
    }
    _op = (host: host, op: op);
    setState(() {
      if (op != _HostOp.delete) _disarmDelete();
      _notice = null;
    });
    try {
      await action(api);
    } finally {
      _op = null;
      if (mounted) setState(() {});
    }
  }

  Future<void> _deleteHost(String host) async {
    if (!_idle) return;
    if (_confirmDelHost != host) {
      // Primer clic: arma la confirmación (se desarma sola a los 4 s).
      _confirmTimer?.cancel();
      setState(() => _confirmDelHost = host);
      _confirmTimer = Timer(const Duration(seconds: 4), () {
        if (mounted) setState(_disarmDelete);
      });
      return;
    }
    _disarmDelete();
    await _runHostOp(host, _HostOp.delete, (DesktopApi api) async {
      try {
        final Map<String, Object?> res = await api.deleteSshHost(host);
        final String err = readString(res, 'error');
        if (res['ok'] == false || err.isNotEmpty) {
          _notify(err.isNotEmpty ? 'No se pudo eliminar «$host»: $err' : 'No se pudo eliminar «$host».', error: true);
          return;
        }
        _notify('Servidor «$host» eliminado.');
        await _hosts.reload();
      } catch (e) {
        _notify('No se pudo eliminar «$host»: ${asyncErrorText(e)}', error: true);
      }
    });
  }

  Future<void> _setupKey(String host) => _runHostOp(host, _HostOp.key, (DesktopApi api) async {
        try {
          final Map<String, Object?> res = await api.setupSshKey(<String, Object?>{'host': host});
          final String err = readString(res, 'error');
          if (res['ok'] == false || err.isNotEmpty) {
            _notify(
              err.isNotEmpty
                  ? 'No se pudo preparar la llave de «$host»: $err'
                  : 'No se pudo preparar la llave de «$host».',
              error: true,
            );
            return;
          }
          final String session = readString(res, 'session');
          if (session.isNotEmpty) {
            widget.onOpenSession?.call(session, note: 'Configurando llave SSH para $host');
            if (mounted && Navigator.of(context).canPop()) Navigator.of(context).pop();
          } else {
            _notify('Llave SSH iniciada para «$host».');
          }
        } catch (e) {
          _notify('No se pudo preparar la llave de «$host»: ${asyncErrorText(e)}', error: true);
        }
      });

  Future<void> _connect(String host, {required bool newTab}) =>
      _runHostOp(host, newTab ? _HostOp.newTab : _HostOp.connect, (DesktopApi api) async {
        try {
          final Map<String, Object?> res = newTab ? await api.newTabSsh(host) : await api.connectSsh(host);
          final String err = readString(res, 'error');
          final String session = readString(res, 'session');
          if (res['ok'] == false || err.isNotEmpty || session.isEmpty) {
            _notify(
              err.isNotEmpty
                  ? 'No se pudo conectar a «$host»: $err'
                  : 'No se pudo conectar a «$host»: el escritorio no devolvió la sesión SSH.',
              error: true,
            );
            return;
          }
          widget.onOpenSession?.call(session);
          if (mounted && Navigator.of(context).canPop()) Navigator.of(context).pop();
        } catch (e) {
          _notify('No se pudo conectar a «$host»: ${asyncErrorText(e)}', error: true);
        }
      });

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final bool editing = _editingOrig != null;
    final ({String text, bool error})? notice = _notice;

    // Material (no Container opaco): el hover/foco de los botones se pinta
    // sobre el panel y no debajo de él.
    return Material(
      key: const ValueKey<String>('desktop-servers-dialog'),
      color: pal.panel,
      shape: widget.fullscreen
          ? null
          : RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
              side: BorderSide(color: pal.line2),
            ),
      clipBehavior: widget.fullscreen ? Clip.none : Clip.antiAlias,
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints box) {
          final bool compact = box.maxWidth < 480;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Padding(
                padding: EdgeInsets.fromLTRB(compact ? 12 : 16, 12, 8, 12),
                child: Row(
                  children: <Widget>[
                    Icon(Icons.dns_outlined, size: 18, color: pal.brand),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        compact ? 'Servidores SSH' : 'Gestor de Servidores SSH',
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
                      key: const ValueKey<String>('servers-add-btn'),
                      label: compact ? 'Agregar' : 'Agregar servidor',
                      icon: Icons.add_rounded,
                      enabled: _idle && !editing,
                      onPressed: () async => _openForm(),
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
            // La lista sigue montada debajo del formulario: al volver no se
            // recarga ni pierde el scroll.
            child: IndexedStack(
              index: editing ? 1 : 0,
              sizing: StackFit.expand,
              children: <Widget>[
                AsyncView<List<SshHostEntry>>(
                  controller: _hosts,
                  loader: _fetchHosts,
                  loadingLabel: 'Leyendo servidores de ~/.ssh/config…',
                  errorTitle: 'No se pudieron leer los servidores',
                  skeletonBuilder: (_) => const SkeletonList(rows: 4, trailing: true, rowHeight: 48),
                  isEmpty: (List<SshHostEntry> hosts) => hosts.isEmpty,
                  emptyMessage: 'Sin servidores en ~/.ssh/config.\nAñade el primero con «Agregar servidor».',
                  builder: (BuildContext _, List<SshHostEntry> hosts) => ListView.separated(
                    padding: const EdgeInsets.all(12),
                    itemCount: hosts.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 8),
                    itemBuilder: (BuildContext _, int i) => _buildHostRow(pal, hosts[i]),
                  ),
                ),
                if (editing) _buildForm(pal) else const SizedBox.shrink(),
              ],
            ),
          ),
          if (notice != null)
            AsyncErrorStrip(
              key: const ValueKey<String>('servers-notice'),
              message: notice.text,
              tone: notice.error ? pal.err : pal.done,
              icon: notice.error ? null : Icons.check_circle_outline_rounded,
              margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
            ),
            ],
          );
        },
      ),
    );
  }

  InputDecoration _fieldDecoration(String label, String hint) =>
      InputDecoration(labelText: label, hintText: hint, isDense: true);

  Widget _buildForm(DesktopPalette pal) {
    final bool isEdit = _editingOrig != null && _editingOrig!.isNotEmpty;
    final TextStyle fieldStyle = TextStyle(fontFamily: Orbita.sans, fontSize: 13, color: pal.text);
    final TextStyle monoStyle = TextStyle(fontFamily: Orbita.mono, fontSize: 13, color: pal.text);
    void submit(String _) => unawaited(_saveForm());

    // Esc vuelve a la lista (no cierra el gestor); Enter en cualquier campo guarda.
    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.escape): _cancelForm,
      },
      child: ListView(
        key: const ValueKey<String>('servers-form'),
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          Text(
            isEdit ? 'Editar servidor «$_editingOrig»' : 'Nuevo servidor SSH',
            style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, fontWeight: FontWeight.w700, color: pal.text),
          ),
          const SizedBox(height: 12),
          LayoutBuilder(
            builder: (BuildContext _, BoxConstraints box) {
              final Widget aliasField = TextField(
                key: const ValueKey<String>('server-host-input'),
                controller: _hostCtrl,
                autofocus: true,
                enabled: !_saving,
                style: fieldStyle,
                textInputAction: TextInputAction.next,
                onSubmitted: submit,
                decoration: _fieldDecoration('Alias (Host)', 'mi-vps'),
              );
              final Widget hostField = TextField(
                key: const ValueKey<String>('server-hostname-input'),
                controller: _hostnameCtrl,
                enabled: !_saving,
                style: monoStyle,
                onSubmitted: submit,
                decoration: _fieldDecoration('Hostname o IP', '192.168.1.10'),
              );
              if (box.maxWidth < 440) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[aliasField, const SizedBox(height: 12), hostField],
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Expanded(child: aliasField),
                  const SizedBox(width: 12),
                  Expanded(flex: 2, child: hostField),
                ],
              );
            },
          ),
          const SizedBox(height: 12),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Expanded(
                child: TextField(
                  key: const ValueKey<String>('server-user-input'),
                  controller: _userCtrl,
                  enabled: !_saving,
                  style: monoStyle,
                  onSubmitted: submit,
                  decoration: _fieldDecoration('Usuario', 'root'),
                ),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: 112,
                child: TextField(
                  key: const ValueKey<String>('server-port-input'),
                  controller: _portCtrl,
                  enabled: !_saving,
                  style: monoStyle,
                  keyboardType: TextInputType.number,
                  inputFormatters: <TextInputFormatter>[
                    FilteringTextInputFormatter.digitsOnly,
                    LengthLimitingTextInputFormatter(5),
                  ],
                  onSubmitted: submit,
                  decoration: _fieldDecoration('Puerto', '22'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          TextField(
            key: const ValueKey<String>('server-identity-input'),
            controller: _identityCtrl,
            enabled: !_saving,
            style: monoStyle,
            onSubmitted: submit,
            decoration: _fieldDecoration('IdentityFile (opcional)', '~/.ssh/id_ed25519'),
          ),
          const SizedBox(height: 16),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              BusyButton(
                key: const ValueKey<String>('server-cancel-btn'),
                label: 'Cancelar',
                variant: BusyButtonVariant.neutral,
                enabled: !_saving,
                onPressed: () async => _cancelForm(),
              ),
              BusyButton(
                key: const ValueKey<String>('server-save-btn'),
                label: isEdit ? 'Guardar cambios' : 'Agregar',
                icon: Icons.check_rounded,
                busy: _saving,
                onPressed: _saveForm,
              ),
            ],
          ),
        ],
      ),
    );
  }

  static String _opLabel(_HostOp op) => switch (op) {
        _HostOp.key => 'Preparando llave SSH…',
        _HostOp.connect => 'Conectando…',
        _HostOp.newTab => 'Abriendo pestaña SSH…',
        _HostOp.delete => 'Borrando…',
      };

  Widget _buildHostRow(DesktopPalette pal, SshHostEntry h) {
    final bool confirm = _confirmDelHost == h.host;
    final ({String host, _HostOp op})? op = _op;
    final _HostOp? mine = op != null && op.host == h.host ? op.op : null;
    final bool idle = _idle;
    return Material(
      key: ValueKey<String>('server-row-${h.host}'),
      color: pal.panel2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(color: mine != null ? pal.brand.withValues(alpha: 0.6) : pal.line),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Wrap(
          spacing: 8,
          runSpacing: 8,
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Tooltip(
                  message: h.live ? 'Con sesión SSH abierta' : 'Sin sesión abierta',
                  child: Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(color: h.live ? pal.done : pal.faint, shape: BoxShape.circle),
                  ),
                ),
                const SizedBox(width: 12),
                ConstrainedBox(
                  constraints: const BoxConstraints(minWidth: 120, maxWidth: 220),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        h.host,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: Orbita.sans,
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: pal.text,
                        ),
                      ),
                      // Misma línea para el detalle y para el progreso: la
                      // fila no cambia de alto mientras trabaja.
                      Text(
                        mine != null ? _opLabel(mine) : '${h.detail}${h.port.isNotEmpty ? ':${h.port}' : ''}',
                        key: mine != null ? ValueKey<String>('server-busy-${h.host}') : null,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: Orbita.mono,
                          fontSize: 11,
                          color: mine != null ? pal.waiting : pal.dim,
                        ),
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
                BusyButton(
                  key: ValueKey<String>('server-key-${h.host}'),
                  label: 'Recordar llave',
                  variant: BusyButtonVariant.neutral,
                  dense: true,
                  busy: mine == _HostOp.key,
                  enabled: idle,
                  onPressed: () => _setupKey(h.host),
                ),
                BusyButton(
                  key: ValueKey<String>('server-connect-${h.host}'),
                  label: 'Conectar',
                  dense: true,
                  busy: mine == _HostOp.connect,
                  enabled: idle,
                  onPressed: () => _connect(h.host, newTab: false),
                ),
                IconButton(
                  key: ValueKey<String>('server-newtab-${h.host}'),
                  tooltip: 'Nueva pestaña SSH',
                  visualDensity: VisualDensity.compact,
                  onPressed: idle ? () => unawaited(_connect(h.host, newTab: true)) : null,
                  icon: mine == _HostOp.newTab
                      ? const SizedBox(width: 16, height: 16, child: Center(child: SteppedSpinner(size: 14)))
                      : Icon(Icons.add_box_outlined, size: 16, color: idle ? pal.brand : pal.faint),
                ),
                IconButton(
                  key: ValueKey<String>('server-edit-${h.host}'),
                  tooltip: 'Editar',
                  visualDensity: VisualDensity.compact,
                  onPressed: idle ? () => _openForm(h) : null,
                  icon: Icon(Icons.edit_outlined, size: 16, color: idle ? pal.dim : pal.faint),
                ),
                // Ancho fijo: «Borrar» → «Confirmar» no mueve los demás botones.
                SizedBox(
                  width: 88,
                  child: BusyButton(
                    key: ValueKey<String>('server-del-${h.host}'),
                    label: confirm ? 'Confirmar' : 'Borrar',
                    variant: confirm ? BusyButtonVariant.danger : BusyButtonVariant.neutral,
                    dense: true,
                    expand: true,
                    busy: mine == _HostOp.delete,
                    enabled: idle,
                    tooltip: confirm ? 'Pulsa otra vez para borrar «${h.host}»' : null,
                    onPressed: () => _deleteHost(h.host),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
