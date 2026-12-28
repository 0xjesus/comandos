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
import '../../../ui/widgets/skeletons.dart';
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
  const RemoteQrDialog({super.key, this.embedded = false, this.fullscreen = false});

  final bool embedded;
  final bool fullscreen;

  @override
  State<RemoteQrDialog> createState() => _RemoteQrDialogState();
}

/// Estado remoto ya leído: el mapa de `/remote-state` y el PNG del QR.
typedef _Remote = ({Map<String, Object?> state, Uint8List? qr});

enum _RemoteSwitch { remote, webterm }

/// Lado del QR y su marco (el skeleton reserva exactamente el mismo hueco).
const double _kQrSide = 196;
const double _kQrPad = 10;

class _RemoteQrDialogState extends State<RemoteQrDialog> {
  /// Carga, refresco silencioso tras cada cambio y error con «Reintentar».
  /// Mientras no hay respuesta NO se pinta ningún interruptor: un estado
  /// desconocido no debe parecer «apagado».
  final AsyncViewController<_Remote> _remote = AsyncViewController<_Remote>();

  /// Interruptor que se está cambiando y el valor pedido.
  ({_RemoteSwitch which, bool target})? _pending;

  /// Aviso al pie (solo fallos de un cambio), con el texto completo.
  String? _error;

  String? _copiedLabel;
  Timer? _copiedTimer;

  DesktopApi? get _api {
    final ComandosApi? raw = sl.maybe<Connection>()?.api;
    return raw == null ? null : DesktopApi(raw);
  }

  @override
  void dispose() {
    _copiedTimer?.cancel();
    _remote.dispose();
    super.dispose();
  }

  Future<_Remote> _fetch() async {
    final DesktopApi? api = _api;
    if (api == null) throw Exception('Sin conexión con el escritorio.');
    final Map<String, Object?> st = await api.getRemoteState();
    Uint8List? png;
    if (st['remoteOn'] == true || st['qrAvailable'] == true) {
      try {
        png = await api.getRemoteQrPng();
      } catch (_) {
        // Sin QR se sigue mostrando el estado y las URLs (aviso en su hueco).
        png = null;
      }
    }
    return (state: st, qr: png);
  }

  Future<void> _toggle(_RemoteSwitch which, bool on) async {
    if (_pending != null) return; // sin doble disparo
    final String what = which == _RemoteSwitch.remote ? 'el acceso remoto' : 'la terminal web';
    final String verb = on ? 'activar' : 'apagar';
    final DesktopApi? api = _api;
    if (api == null) {
      setState(() => _error = 'No se pudo $verb $what: sin conexión con el escritorio.');
      return;
    }
    _pending = (which: which, target: on);
    setState(() => _error = null);
    try {
      final Map<String, Object?> res = switch ((which, on)) {
        (_RemoteSwitch.remote, true) => await api.remoteOn(),
        (_RemoteSwitch.remote, false) => await api.remoteOff(),
        (_RemoteSwitch.webterm, true) => await api.remoteWebtermOn(),
        (_RemoteSwitch.webterm, false) => await api.remoteWebtermOff(),
      };
      final String err = readString(res, 'error');
      if (res['ok'] == false || err.isNotEmpty) {
        if (mounted) {
          setState(() => _error = err.isNotEmpty ? 'No se pudo $verb $what: $err' : 'No se pudo $verb $what.');
        }
      }
      // El interruptor muestra lo que diga el escritorio, no lo que se pidió.
      await _remote.reload();
    } catch (e) {
      if (mounted) setState(() => _error = 'No se pudo $verb $what: ${asyncErrorText(e)}');
    } finally {
      _pending = null;
      if (mounted) setState(() {});
    }
  }

  void _copy(String label, String url) {
    unawaited(Clipboard.setData(ClipboardData(text: url)).catchError((Object _) {}));
    _copiedTimer?.cancel();
    setState(() => _copiedLabel = label);
    _copiedTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _copiedLabel = null);
    });
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette pal = DesktopPalette.of(context);
    final String? error = _error;

    final bool flat = widget.embedded || widget.fullscreen;
    return Material(
      key: const ValueKey<String>('desktop-remote-dialog'),
      color: pal.panel,
      shape: flat
          ? null
          : RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
              side: BorderSide(color: pal.line2),
            ),
      clipBehavior: flat ? Clip.none : Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: EdgeInsets.fromLTRB(widget.embedded ? 4 : 16, widget.embedded ? 4 : 12, 4, 10),
            // Solo la cabecera escucha al controlador: el cuerpo no se
            // reconstruye por cambios de fase.
            child: ListenableBuilder(
              listenable: _remote,
              builder: (BuildContext context, Widget? _) => _buildHeader(context, pal),
            ),
          ),
          Divider(height: 1, color: pal.line),
          Expanded(
            child: AsyncView<_Remote>(
              controller: _remote,
              loader: _fetch,
              loadingLabel: 'Consultando el acceso remoto…',
              errorTitle: 'No se pudo consultar el acceso remoto',
              skeletonBuilder: (_) => const _RemoteSkeleton(),
              builder: (BuildContext _, _Remote data) => _buildBody(pal, data),
            ),
          ),
          if (error != null)
            AsyncErrorStrip(
              key: const ValueKey<String>('remote-notice'),
              message: error,
              margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
            ),
        ],
      ),
    );
  }

  Widget _buildHeader(BuildContext context, DesktopPalette pal) {
    final _Remote? data = _remote.data;
    final bool known = data != null;
    final bool remoteOn = known && data.state['remoteOn'] == true;
    // Tres estados, nunca «APAGADO» por defecto.
    final (String label, Color tone) = !known
        ? (_remote.phase == AsyncPhase.failed ? ('SIN DATOS', pal.err) : ('CONSULTANDO', pal.faint))
        : (remoteOn ? ('ACTIVO', pal.done) : ('APAGADO', pal.dim));
    return Row(
      children: <Widget>[
        Icon(Icons.qr_code_2_rounded, size: 18, color: pal.brand),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            'Acceso Remoto & QR',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontFamily: Orbita.sans, fontSize: 14.5, fontWeight: FontWeight.w700, color: pal.text),
          ),
        ),
        const SizedBox(width: 8),
        Container(
          key: const ValueKey<String>('remote-state-badge'),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: tone.withValues(alpha: 0.16),
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: remoteOn ? pal.done : pal.line),
          ),
          child: Text(
            label,
            style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, fontWeight: FontWeight.w700, color: tone),
          ),
        ),
        const SizedBox(width: 4),
        IconButton(
          tooltip: 'Actualizar',
          visualDensity: VisualDensity.compact,
          onPressed: _pending != null || _remote.isLoading ? null : () => unawaited(_remote.reload()),
          icon: Icon(Icons.refresh_rounded, size: 16, color: pal.dim),
        ),
        if (!widget.embedded)
          IconButton(
            tooltip: 'Cerrar (Esc)',
            visualDensity: VisualDensity.compact,
            onPressed: () => Navigator.of(context).maybePop(),
            icon: Icon(Icons.close_rounded, size: 18, color: pal.dim),
          ),
      ],
    );
  }

  Widget _buildBody(DesktopPalette pal, _Remote data) {
    final Map<String, Object?> st = data.state;
    final bool remoteOn = st['remoteOn'] == true;
    final bool webtermOn = st['webtermOn'] == true;
    final bool webtermDegraded = st['webtermDegraded'] == true;
    final String host = readString(st, 'host');
    final Map<String, Object?> urls = asMap(st['urls']) ?? const <String, Object?>{};
    final String dashUrl = readString(urls, 'dashboard');
    final String termUrl = readString(urls, 'terminal');
    final String fallbackUrl = readString(urls, 'terminalFallback');
    final Uint8List? qr = data.qr;

    return ListView(
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        if (host.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              'Host Tailscale: $host',
              style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.dim),
            ),
          ),
        _switchTile(
          pal,
          key: const ValueKey<String>('remote-toggle-switch'),
          which: _RemoteSwitch.remote,
          value: remoteOn,
          title: 'Acceso remoto Tailscale',
          subtitle: 'Expone el tablero en tu red privada Tailscale.',
        ),
        _switchTile(
          pal,
          key: const ValueKey<String>('remote-webterm-switch'),
          which: _RemoteSwitch.webterm,
          value: webtermOn,
          title: 'Terminal web remota',
          subtitle: webtermDegraded
              ? 'Activa en modo respaldo (degraded).'
              : 'Permite abrir terminal interactiva desde el navegador móvil.',
          subtitleTone: webtermDegraded ? pal.waiting : null,
        ),
        const SizedBox(height: 12),
        if (qr != null && qr.isNotEmpty)
          Center(
            child: Container(
              key: const ValueKey<String>('remote-qr-image'),
              padding: const EdgeInsets.all(_kQrPad),
              decoration: BoxDecoration(
                // Blanco fijo a propósito: un QR solo se escanea bien sobre
                // fondo blanco, sea cual sea el tema.
                color: Colors.white,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: pal.line2),
              ),
              child: Image.memory(
                qr,
                width: _kQrSide,
                height: _kQrSide,
                fit: BoxFit.contain,
                filterQuality: FilterQuality.none,
                gaplessPlayback: true,
                errorBuilder: (_, _, _) => SizedBox(
                  width: _kQrSide,
                  height: _kQrSide,
                  child: ColoredBox(
                    color: pal.panel2,
                    child: Center(
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Text(
                          'No se pudo dibujar el QR. Usa las URLs de abajo.',
                          textAlign: TextAlign.center,
                          style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.dim),
                        ),
                      ),
                    ),
                  ),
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
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: pal.line),
            ),
            child: Text(
              remoteOn
                  ? 'QR no disponible (verifica qrencode en el servidor).'
                  : 'Activa el acceso remoto para generar el código QR.',
              textAlign: TextAlign.center,
              style: TextStyle(fontFamily: Orbita.sans, fontSize: 12, color: pal.dim),
            ),
          ),
        const SizedBox(height: 16),
        if (dashUrl.isNotEmpty) _urlRow(pal, 'URL Tablero', dashUrl),
        if (termUrl.isNotEmpty) _urlRow(pal, 'URL Terminal', termUrl),
        if (fallbackUrl.isNotEmpty) _urlRow(pal, 'URL Respaldo', fallbackUrl),
      ],
    );
  }

  Widget _switchTile(
    DesktopPalette pal, {
    required Key key,
    required _RemoteSwitch which,
    required bool value,
    required String title,
    required String subtitle,
    Color? subtitleTone,
  }) {
    final ({_RemoteSwitch which, bool target})? pending = _pending;
    final bool mine = pending != null && pending.which == which;
    final TextStyle subStyle = TextStyle(
      fontFamily: Orbita.sans,
      fontSize: 11,
      height: 1.4,
      color: mine ? pal.waiting : (subtitleTone ?? pal.dim),
    );
    return SwitchListTile(
      key: key,
      contentPadding: EdgeInsets.zero,
      title: Text(
        title,
        style: TextStyle(fontFamily: Orbita.sans, fontSize: 13, fontWeight: FontWeight.w600, color: pal.text),
      ),
      subtitle: mine
          ? Row(
              children: <Widget>[
                SteppedSpinner(size: 10, color: pal.waiting, strokeWidth: 1.5),
                const SizedBox(width: 8),
                Flexible(child: Text(pending.target ? 'Activando…' : 'Apagando…', style: subStyle)),
              ],
            )
          : Text(subtitle, style: subStyle),
      // Mientras cambia, el interruptor muestra el valor pedido (bloqueado);
      // al terminar vuelve a mandar lo que responda el escritorio.
      value: mine ? pending.target : value,
      onChanged: pending != null ? null : (bool v) => unawaited(_toggle(which, v)),
    );
  }

  Widget _urlRow(DesktopPalette pal, String label, String url) {
    final bool copied = _copiedLabel == label;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Material(
        color: pal.panel2,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: BorderSide(color: copied ? pal.done : pal.line),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    // La confirmación de copiado va en la propia fila: no
                    // inserta ninguna franja ni mueve el contenido.
                    Text(
                      copied ? 'Copiado: $label' : label,
                      style: TextStyle(fontFamily: Orbita.mono, fontSize: 10, color: copied ? pal.done : pal.faint),
                    ),
                    const SizedBox(height: 4),
                    SelectableText(url, style: TextStyle(fontFamily: Orbita.mono, fontSize: 11, color: pal.text)),
                  ],
                ),
              ),
              IconButton(
                tooltip: copied ? 'Copiado' : 'Copiar $label',
                visualDensity: VisualDensity.compact,
                onPressed: () => _copy(label, url),
                icon: Icon(
                  copied ? Icons.check_rounded : Icons.copy_rounded,
                  size: 16,
                  color: copied ? pal.done : pal.brand,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Skeleton con la forma del cuerpo: dos interruptores, el hueco exacto del QR
/// y dos filas de URL. Se recorta si la ventana es más baja (sin desbordar).
class _RemoteSkeleton extends StatelessWidget {
  const _RemoteSkeleton();

  @override
  Widget build(BuildContext context) {
    return const SingleChildScrollView(
      physics: NeverScrollableScrollPhysics(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          SkeletonListRow(leading: false, trailing: true, height: 56),
          SkeletonListRow(leading: false, trailing: true, height: 56),
          SizedBox(height: 12),
          Center(
            child: SkeletonBox(width: _kQrSide + _kQrPad * 2, height: _kQrSide + _kQrPad * 2, radius: 12),
          ),
          SizedBox(height: 16),
          SkeletonBox(height: 48),
          SizedBox(height: 8),
          SkeletonBox(height: 48),
        ],
      ),
    );
  }
}
