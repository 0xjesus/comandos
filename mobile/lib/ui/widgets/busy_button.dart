import 'package:flutter/material.dart';

import '../palettes.dart';
import '../theme.dart';
import 'skeletons.dart';

/// Aspecto de un [BusyButton].
enum BusyButtonVariant {
  /// Acción principal: fondo `brand`, texto `onBrand`.
  primary,

  /// Acción secundaria: fondo `panel2`, borde `line2`, texto `text`.
  neutral,

  /// Acción destructiva: tinte y texto `err`.
  danger,
}

/// Botón que ejecuta una acción asíncrona y se bloquea solo mientras corre.
///
/// * **Sin doble disparo:** el segundo toque (o Enter/Espacio) mientras la
///   acción sigue en curso se descarta; el bloqueo se toma de forma síncrona
///   al pulsar, antes del primer `await`.
/// * **Ancho estable:** la etiqueta sigue ocupando su sitio (invisible) y el
///   indicador se dibuja encima; el botón no cambia de tamaño al pasar a
///   «ocupado» ni al volver.
/// * **Errores:** si [onPressed] lanza, se llama a [onError]. Sin [onError], la
///   excepción se entrega a `FlutterError.reportError` (el llamador debería
///   capturar sus propios errores dentro de [onPressed]).
/// * No hace `setState` después de `dispose`.
///
/// ```dart
/// BusyButton(
///   label: 'Guardar',
///   icon: Icons.check_rounded,
///   onPressed: () async => api.save(draft),
///   onError: (Object e, StackTrace _) => setState(() => _error = asyncErrorText(e)),
/// )
/// ```
class BusyButton extends StatefulWidget {
  const BusyButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.variant = BusyButtonVariant.primary,
    this.onError,
    this.busy = false,
    this.enabled = true,
    this.dense = false,
    this.expand = false,
    this.autofocus = false,
    this.focusNode,
    this.tooltip,
  });

  /// Texto del botón (siempre completo, sin recortar).
  final String label;

  /// Acción. `null` deshabilita el botón.
  final Future<void> Function()? onPressed;

  final IconData? icon;
  final BusyButtonVariant variant;

  /// Recibe lo que lance [onPressed].
  final void Function(Object error, StackTrace stackTrace)? onError;

  /// Fuerza el estado «ocupado» desde fuera (p. ej. otra acción del mismo
  /// formulario está en curso y esta debe mostrar el progreso).
  final bool busy;

  /// `false` deshabilita sin indicador (otra acción bloquea el formulario).
  final bool enabled;

  /// Alto 28 en vez de 32.
  final bool dense;

  /// Ocupa todo el ancho disponible.
  final bool expand;

  final bool autofocus;
  final FocusNode? focusNode;
  final String? tooltip;

  @override
  State<BusyButton> createState() => BusyButtonState();
}

/// Estado público de [BusyButton] (`GlobalKey<BusyButtonState>`).
class BusyButtonState extends State<BusyButton> {
  bool _running = false;

  /// `true` mientras la acción propia o el `busy` externo siguen activos.
  bool get isBusy => _running || widget.busy;

  /// Dispara la acción como si se hubiera pulsado (respeta el bloqueo).
  Future<void> trigger() => _run();

  Future<void> _run() async {
    final Future<void> Function()? action = widget.onPressed;
    if (action == null || !widget.enabled || isBusy) return;
    // Bloqueo síncrono: un segundo toque en el mismo frame ya ve `_running`.
    _running = true;
    if (mounted) setState(() {});
    try {
      await action();
    } catch (error, stackTrace) {
      final void Function(Object, StackTrace)? onError = widget.onError;
      if (onError != null) {
        if (mounted) onError(error, stackTrace);
      } else {
        FlutterError.reportError(FlutterErrorDetails(
          exception: error,
          stack: stackTrace,
          library: 'BusyButton',
          context: ErrorDescription('al ejecutar «${widget.label}»'),
        ));
      }
    } finally {
      _running = false;
      if (mounted) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final DesktopPalette p = DesktopPalette.of(context);
    final bool busy = isBusy;
    final bool active = widget.onPressed != null && widget.enabled;

    final Color bg;
    final Color fg;
    final Color border;
    switch (widget.variant) {
      case BusyButtonVariant.primary:
        bg = p.brand;
        fg = p.onBrand;
        border = p.brand;
      case BusyButtonVariant.neutral:
        bg = p.panel2;
        fg = p.text;
        border = p.line2;
      case BusyButtonVariant.danger:
        bg = p.err.withValues(alpha: 0.14);
        fg = p.err;
        border = p.err.withValues(alpha: 0.55);
    }

    final double height = widget.dense ? 28 : 32;
    final TextStyle style = TextStyle(
      color: fg,
      fontFamily: Orbita.sans,
      fontSize: 12,
      fontWeight: FontWeight.w600,
      height: 1.2,
    );

    final Widget label = Row(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      children: <Widget>[
        if (widget.icon != null) ...<Widget>[
          Icon(widget.icon, size: 14, color: fg),
          const SizedBox(width: 8),
        ],
        Flexible(child: Text(widget.label, style: style, textAlign: TextAlign.center)),
      ],
    );

    Widget button = Opacity(
      opacity: active || busy ? 1 : 0.5,
      child: Material(
        color: bg,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: BorderSide(color: border),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: active && !busy ? _run : null,
          autofocus: widget.autofocus,
          focusNode: widget.focusNode,
          canRequestFocus: active,
          mouseCursor: active && !busy ? SystemMouseCursors.click : SystemMouseCursors.basic,
          hoverColor: fg.withValues(alpha: 0.10),
          focusColor: fg.withValues(alpha: 0.18),
          highlightColor: fg.withValues(alpha: 0.14),
          splashColor: fg.withValues(alpha: 0.12),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: height, minWidth: 64),
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: widget.dense ? 8 : 12, vertical: 4),
              child: Stack(
                alignment: Alignment.center,
                children: <Widget>[
                  // La etiqueta conserva su hueco aunque no se vea: ancho estable.
                  Visibility(
                    visible: !busy,
                    maintainSize: true,
                    maintainAnimation: true,
                    maintainState: true,
                    child: label,
                  ),
                  if (busy) SteppedSpinner(size: 14, color: fg),
                ],
              ),
            ),
          ),
        ),
      ),
    );

    button = Semantics(
      button: true,
      enabled: active && !busy,
      label: busy ? '${widget.label}, en curso' : widget.label,
      excludeSemantics: true,
      child: button,
    );
    if (widget.expand) button = SizedBox(width: double.infinity, child: button);
    final String? tip = widget.tooltip;
    if (tip != null && tip.isNotEmpty) {
      button = Tooltip(message: tip, waitDuration: const Duration(milliseconds: 500), child: button);
    }
    return button;
  }
}

/// Ejecuta [action] una sola vez aunque se llame varias veces seguidas: mientras
/// la llamada anterior sigue en curso, las nuevas se descartan.
///
/// Para acciones asíncronas que no son un [BusyButton] (un `Switch`, una fila,
/// un atajo de teclado). Guarda la instancia en el `State` y consulta [busy]
/// para pintar el estado ocupado.
///
/// ```dart
/// final SingleFlight _toggle = SingleFlight();
/// onChanged: (bool v) => _toggle.run(() async { await api.set(v); });
/// ```
class SingleFlight {
  bool _busy = false;

  /// `true` mientras hay una ejecución en curso.
  bool get busy => _busy;

  /// Devuelve `false` si se descartó por haber otra ejecución en curso.
  /// Las excepciones de [action] se propagan al llamador.
  Future<bool> run(Future<void> Function() action) async {
    if (_busy) return false;
    _busy = true;
    try {
      await action();
    } finally {
      _busy = false;
    }
    return true;
  }
}
