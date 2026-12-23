import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/api/api_client.dart';
import '../../../core/connection.dart';
import '../../../core/locator.dart';
import '../../../core/models/json_read.dart';
import '../../../ui/palettes.dart';
import '../../../ui/theme.dart';
import '../desktop_api.dart';

/// Opens M4 Remote / QR dialog (`GET /remote-state`, `GET /remote-qr.png` via `Image.memory`,
/// toggles `POST /remote-on|off` and `POST /remote-webterm-on|off`).
Future<void> showRemoteQrDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (BuildContext ctx) => Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560, maxHeight: 620),
        child: const RemoteQrDialog(),
      ),
    ),
  );
}

class RemoteQrDialog extends StatefulWidget {
  const RemoteQrDialog({super.key});

  @override
  State<RemoteQrDialog> createState() => _RemoteQrDialogState();
}

class _RemoteQrDialogState extends State<RemoteQrDialog> {
  Map<String, Object?>? _state;
  Uint8List? _qrBytes;
  bool _loading = true;
  bool _busy = false;
  String? _status;
  String? _copiedLabel;
  Timer? _copiedTimer;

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
    _copiedTimer?.cancel();
    super.dispose();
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
      final Map<String, Object?> st = await api.getRemoteState();
      Uint8List? png;
      if (st['remoteOn'] == true || st['qrAvailable'] == true) {
        try {
          png = await api.getRemoteQrPng();
        } catch (_) {
          png = null;
        }
      }
      if (!mounted) return;
      setState(() {
        _state = st;
        _qrBytes = png;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _status = 'Error consultando acceso remoto: $e';
      });
    }
  }

  Future<void> _toggleRemote(bool on) async {
    final DesktopApi? api = _api;
    if (api == null || _busy) return;
    setState(() => _busy = true);
    try {
      if (on) {
        await api.remoteOn();
      } else {
        await api.remoteOff();
      }
      await _load();
    } catch (e) {
      if (mounted) setState(() => _status = 'Error cambiando acceso remoto: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _toggleWebterm(bool on) async {
    final DesktopApi? api = _api;
    if (api == null || _busy) return;
    setState(() => _busy = true);
    try {
      if (on) {
        await api.remoteWebtermOn();
      } else {
        await api.remoteWebtermOff();
      }
      await _load();
    } catch (e) {
      if (mounted) setState(() => _status = 'Error cambiando terminal web: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _copy(String label, String url) {
    unawaited(Clipboard.setData(ClipboardData(text: url)).catchError((Object _) {}));
    _copiedTimer?.cancel();
    setState(() {
      _copiedLabel = label;
      _status = 'Copiado: $label';
    });
    _copiedTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _copiedLabel = null);
    });
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final Map<String, Object?> st = _state ?? const <String, Object?>{};
    final bool remoteOn = st['remoteOn'] == true;
    final bool webtermOn = st['webtermOn'] == true;
    final bool webtermDegraded = st['webtermDegraded'] == true;
    final String host = readString(st, 'host');
    final Map<String, Object?> urls = asMap(st['urls']) ?? const <String, Object?>{};
    final String dashUrl = readString(urls, 'dashboard');
    final String termUrl = readString(urls, 'terminal');
    final String fallbackUrl = readString(urls, 'terminalFallback');

    return Container(
      key: const ValueKey<String>('desktop-remote-dialog'),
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
                Icon(Icons.qr_code_2_rounded, size: 18, color: pal.brand),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    'Acceso Remoto & QR',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontFamily: Orbita.sans, fontSize: 15, fontWeight: FontWeight.w700, color: pal.text),
                  ),
                ),
                const SizedBox(width: 10),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: (remoteOn ? pal.done : pal.faint).withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: remoteOn ? pal.done : pal.line),
                  ),
                  child: Text(
                    remoteOn ? 'ACTIVO' : 'APAGADO',
                    style: TextStyle(
                      fontFamily: Orbita.mono,
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      color: remoteOn ? pal.done : pal.dim,
                    ),
                  ),
                ),
                const Spacer(),
                IconButton(
                  tooltip: 'Actualizar',
                  onPressed: _busy ? null : () => unawaited(_load()),
                  icon: Icon(Icons.refresh_rounded, size: 17, color: pal.dim),
                ),
                IconButton(
                  onPressed: () => Navigator.of(context).pop(),
                  icon: Icon(Icons.close_rounded, size: 18, color: pal.dim),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: pal.line),
          Expanded(
            child: _loading && _state == null
                ? Center(child: Text('Consultando estado remoto…', style: TextStyle(color: pal.dim)))
                : ListView(
                    padding: const EdgeInsets.all(16),
                    children: <Widget>[
                      if (_status != null)
                        Container(
                          margin: const EdgeInsets.only(bottom: 10),
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          decoration: BoxDecoration(
                            color: pal.brand.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(7),
                            border: Border.all(color: pal.brand.withValues(alpha: 0.45)),
                          ),
                          child: Text(_status!, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: pal.text)),
                        ),
                      if (host.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: Text('Host Tailscale: $host', style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.dim)),
                        ),
                      SwitchListTile(
                        key: const ValueKey<String>('remote-toggle-switch'),
                        contentPadding: EdgeInsets.zero,
                        title: Text('Acceso remoto Tailscale', style: TextStyle(fontWeight: FontWeight.w600, color: pal.text)),
                        subtitle: Text('Expone el tablero en tu red privada Tailscale.', style: TextStyle(fontSize: 11.5, color: pal.dim)),
                        value: remoteOn,
                        onChanged: _busy ? null : (bool v) => unawaited(_toggleRemote(v)),
                      ),
                      SwitchListTile(
                        key: const ValueKey<String>('remote-webterm-switch'),
                        contentPadding: EdgeInsets.zero,
                        title: Text('Terminal web remota', style: TextStyle(fontWeight: FontWeight.w600, color: pal.text)),
                        subtitle: Text(
                          webtermDegraded
                              ? 'Activa en modo respaldo (degraded).'
                              : 'Permite abrir terminal interactiva desde el navegador móvil.',
                          style: TextStyle(fontSize: 11.5, color: webtermDegraded ? pal.waiting : pal.dim),
                        ),
                        value: webtermOn,
                        onChanged: _busy ? null : (bool v) => unawaited(_toggleWebterm(v)),
                      ),
                      const SizedBox(height: 12),
                      if (_qrBytes != null && _qrBytes!.isNotEmpty)
                        Center(
                          child: Container(
                            key: const ValueKey<String>('remote-qr-image'),
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: pal.line2),
                            ),
                            child: Image.memory(
                              _qrBytes!,
                              width: 196,
                              height: 196,
                              fit: BoxFit.contain,
                              filterQuality: FilterQuality.none,
                              errorBuilder: (_, _, _) => const SizedBox(
                                width: 196,
                                height: 196,
                                child: Center(child: Text('QR PNG recibido')),
                              ),
                            ),
                          ),
                        )
                      else
                        Container(
                          padding: const EdgeInsets.all(16),
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: pal.panel2,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: pal.line),
                          ),
                          child: Text(
                            remoteOn
                                ? 'QR no disponible (verifica qrencode en el servidor).'
                                : 'Activa el acceso remoto para generar el código QR.',
                            style: TextStyle(fontSize: 12, color: pal.dim),
                          ),
                        ),
                      const SizedBox(height: 14),
                      if (dashUrl.isNotEmpty) _urlRow(pal, 'URL Tablero', dashUrl),
                      if (termUrl.isNotEmpty) _urlRow(pal, 'URL Terminal', termUrl),
                      if (fallbackUrl.isNotEmpty) _urlRow(pal, 'URL Respaldo', fallbackUrl),
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  Widget _urlRow(DesktopPalette pal, String label, String url) {
    final bool copied = _copiedLabel == label;
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: pal.panel2,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: copied ? pal.done : pal.line),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(label, style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: pal.faint)),
                const SizedBox(height: 2),
                SelectableText(url, style: TextStyle(fontFamily: Orbita.mono, fontSize: 11.5, color: pal.text)),
              ],
            ),
          ),
          IconButton(
            tooltip: copied ? 'Copiado' : 'Copiar $label',
            onPressed: () => _copy(label, url),
            icon: Icon(
              copied ? Icons.check_rounded : Icons.copy_rounded,
              size: 15,
              color: copied ? pal.done : pal.brand,
            ),
          ),
        ],
      ),
    );
  }
}
