import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/api/api_errors.dart';
import '../palettes.dart';
import '../theme.dart';
import 'skeletons.dart';

/// Fase visible de un [AsyncView].
enum AsyncPhase {
  /// Primera carga (o reintento tras un fallo sin datos): skeleton.
  loading,

  /// Hay datos en pantalla (quizá refrescándose o con un error de refresco).
  ready,

  /// La respuesta llegó bien y no trae nada.
  empty,

  /// La carga falló y no hay ningún dato anterior que mostrar.
  failed,
}

/// Convierte cualquier error en un texto completo y legible en español.
///
/// * [ApiException] → su `userMessage`.
/// * [TimeoutException] → «El servidor no respondió a tiempo».
/// * Resto → `toString()` sin el prefijo `Exception: `.
String asyncErrorText(Object error) {
  if (error is ApiException) return error.userMessage;
  if (error is TimeoutException) {
    final Duration? d = error.duration;
    return d == null
        ? 'El servidor no respondió a tiempo.'
        : 'El servidor no respondió en ${d.inSeconds} s.';
  }
  final String raw = '$error'.trim();
  const String prefix = 'Exception: ';
  final String text = raw.startsWith(prefix) ? raw.substring(prefix.length) : raw;
  return text.isEmpty ? 'Error desconocido.' : text;
}

/// Mando externo de un [AsyncView]: recarga, lectura del estado y edición en
/// sitio del dato ya cargado.
///
/// Es un [ChangeNotifier]: avisa en cada cambio de fase/dato, de modo que una
/// cabecera puede escucharlo (`ListenableBuilder`) sin reconstruir el cuerpo.
/// Quien lo crea lo libera con [dispose].
class AsyncViewController<T> extends ChangeNotifier {
  AsyncViewState<T>? _state;

  /// Fase actual ([AsyncPhase.loading] si aún no está montado).
  AsyncPhase get phase => _state?.phase ?? AsyncPhase.loading;

  /// Último dato correcto, o `null` si todavía no hay ninguno.
  T? get data => _state?._data;

  /// `true` cuando ya llegó al menos una respuesta correcta.
  bool get hasData => _state?._hasData ?? false;

  /// `true` mientras hay una petición en curso (carga o refresco).
  bool get isLoading => _state?._loading ?? false;

  /// Texto del último error, o `null`.
  String? get error => _state?._error;

  /// Vuelve a llamar al cargador.
  ///
  /// Con datos en pantalla el refresco es silencioso: el contenido se queda y
  /// solo aparece una línea discreta. `silent: false` fuerza el skeleton.
  /// El `Future` termina cuando esa petición acaba (bien, mal o descartada).
  Future<void> reload({bool silent = true}) => _state?.reload(silent: silent) ?? Future<void>.value();

  /// Sustituye el dato en sitio (actualización optimista tras guardar), sin
  /// pasar por «cargando». Cualquier respuesta en vuelo queda descartada.
  void setData(T value) => _state?.setData(value);

  void _changed() {
    if (hasListeners) notifyListeners();
  }
}

/// Vista de un dato asíncrono con sus cuatro estados: cargando, listo, vacío y
/// error con «Reintentar».
///
/// Contrato:
/// * Recibe un **cargador** ([loader]), nunca un `Future` creado en `build`: la
///   petición se lanza una vez en `initState` y después solo con `reload()` o
///   al cambiar [reloadKey]. Un rebuild del padre no reinicia la carga.
/// * **Refrescar no borra:** con datos en pantalla, `reload()` deja el
///   contenido y muestra una línea de 2 px superpuesta (sin salto de layout).
///   Si ese refresco falla, el contenido sigue y aparece una franja con el
///   motivo completo y «Reintentar».
/// * **Respuestas tardías ignoradas:** cada petición lleva un número de
///   generación; solo la última puede escribir el estado.
/// * **Sin `setState` tras `dispose`**, y sin timers vivos al desmontar.
/// * **Timeout** ([timeout]) con mensaje claro; `null` lo desactiva.
/// * **«Vacío» solo tras una respuesta correcta** ([isEmpty]); un fallo nunca
///   se presenta como «no hay nada».
/// * Pasados [slowAfter] (~5 s) sin respuesta se añade «Está tardando más de lo
///   normal…» con «Reintentar».
///
/// ```dart
/// final AsyncViewController<List<Host>> _hosts = AsyncViewController<List<Host>>();
///
/// AsyncView<List<Host>>(
///   controller: _hosts,
///   loader: api.getSshHosts,
///   loadingLabel: 'Leyendo servidores…',
///   skeletonBuilder: (_) => const SkeletonList(rows: 4, trailing: true),
///   isEmpty: (List<Host> h) => h.isEmpty,
///   emptyMessage: 'Aún no hay servidores.',
///   builder: (BuildContext context, List<Host> hosts) => HostList(hosts),
/// )
/// // …después de guardar:
/// await _hosts.reload(); // refresco silencioso
/// ```
///
/// También se puede recargar con `GlobalKey<AsyncViewState<T>>().currentState?.reload()`.
class AsyncView<T> extends StatefulWidget {
  const AsyncView({
    super.key,
    required this.loader,
    required this.builder,
    this.controller,
    this.reloadKey,
    this.initialData,
    this.isEmpty,
    this.emptyBuilder,
    this.emptyMessage = 'No hay nada que mostrar todavía.',
    this.skeletonBuilder,
    this.loadingLabel = 'Cargando…',
    this.errorTitle = 'No se pudo cargar',
    this.errorBuilder,
    this.errorText = asyncErrorText,
    this.timeout = const Duration(seconds: 20),
    this.slowAfter = const Duration(seconds: 5),
    this.skeletonDelay = Duration.zero,
    this.padding = const EdgeInsets.all(16),
    this.onData,
  });

  /// Función que pide el dato. Se llama en `initState`, en cada `reload()` y
  /// cuando cambia [reloadKey].
  final Future<T> Function() loader;

  /// Contenido con el dato listo.
  final Widget Function(BuildContext context, T data) builder;

  final AsyncViewController<T>? controller;

  /// Al cambiar (`!=`), se recarga. Si el dato anterior ya no aplica (otra
  /// entidad), el contenido previo se descarta y vuelve el skeleton.
  final Object? reloadKey;

  /// Dato ya conocido (caché en memoria): se pinta de inmediato y la primera
  /// petición pasa a ser un refresco silencioso.
  final T? initialData;

  /// Decide si una respuesta correcta está vacía. Sin él nunca hay «vacío».
  final bool Function(T data)? isEmpty;

  /// Sustituye al mensaje de vacío por defecto.
  final WidgetBuilder? emptyBuilder;
  final String emptyMessage;

  /// Skeleton con la forma del contenido. Sin él se muestra solo el texto.
  final WidgetBuilder? skeletonBuilder;

  /// Contexto de la carga («Leyendo historial…»). Vacío para no mostrar texto.
  final String loadingLabel;

  final String errorTitle;

  /// Sustituye al bloque de error por defecto ([AsyncErrorView]).
  final Widget Function(BuildContext context, String message, VoidCallback retry)? errorBuilder;

  /// Traduce la excepción a texto. Por defecto [asyncErrorText].
  final String Function(Object error) errorText;

  /// Plazo máximo de una petición; `null` = sin plazo propio.
  final Duration? timeout;

  /// Cuándo avisar de que la carga va lenta.
  final Duration slowAfter;

  /// Espera antes de pintar el skeleton de la primera carga (p. ej. 150 ms):
  /// una respuesta más rápida que eso no llega a mostrarlo y no hay destello.
  /// Mientras tanto se pinta un hueco vacío. Por defecto, sin espera.
  final Duration skeletonDelay;

  /// Margen de los estados cargando / vacío / error (no del contenido).
  final EdgeInsetsGeometry padding;

  /// Aviso con cada respuesta correcta (para sincronizar estado del padre).
  final ValueChanged<T>? onData;

  @override
  State<AsyncView<T>> createState() => AsyncViewState<T>();
}

/// Estado público de [AsyncView], accesible con `GlobalKey<AsyncViewState<T>>`.
class AsyncViewState<T> extends State<AsyncView<T>> {
  T? _data;
  bool _hasData = false;
  bool _loading = false;
  bool _slow = false;
  bool _skeletonHeld = false;
  String? _error;

  /// Generación de la petición vigente: una respuesta con otro número llega
  /// tarde y se descarta.
  int _generation = 0;
  Timer? _slowTimer;
  Timer? _timeoutTimer;
  Timer? _skeletonTimer;
  Completer<void>? _inFlight;
  bool _disposed = false;

  /// Fase visible ahora mismo.
  AsyncPhase get phase {
    if (_hasData) {
      final bool Function(T)? isEmpty = widget.isEmpty;
      if (isEmpty != null && isEmpty(_data as T)) {
        // Vacío es un estado de datos: se conserva durante un refresco.
        return AsyncPhase.empty;
      }
      return AsyncPhase.ready;
    }
    if (_error != null && !_loading) return AsyncPhase.failed;
    return AsyncPhase.loading;
  }

  /// Último dato correcto.
  T? get data => _data;

  @override
  void initState() {
    super.initState();
    widget.controller?._state = this;
    final T? initial = widget.initialData;
    if (initial != null) {
      _data = initial;
      _hasData = true;
    }
    _start(silent: true);
  }

  @override
  void didUpdateWidget(AsyncView<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      if (identical(oldWidget.controller?._state, this)) oldWidget.controller?._state = null;
      widget.controller?._state = this;
    }
    if (oldWidget.reloadKey != widget.reloadKey) {
      // Otra entidad: el dato anterior no aplica.
      _data = widget.initialData;
      _hasData = _data != null;
      _error = null;
      _start(silent: true);
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _cancelTimers();
    _settleInFlight();
    if (identical(widget.controller?._state, this)) widget.controller?._state = null;
    super.dispose();
  }

  void _cancelTimers() {
    _slowTimer?.cancel();
    _slowTimer = null;
    _timeoutTimer?.cancel();
    _timeoutTimer = null;
    _skeletonTimer?.cancel();
    _skeletonTimer = null;
  }

  /// Libera a quien espera un `reload()` que ya no va a escribir nada
  /// (sustituido por otro, o el widget se desmontó).
  void _settleInFlight() {
    final Completer<void>? pending = _inFlight;
    _inFlight = null;
    if (pending != null && !pending.isCompleted) pending.complete();
  }

  void _apply(VoidCallback change) {
    if (_disposed || !mounted) return;
    setState(change);
    // El aviso al controlador va fuera del frame en curso si hace falta.
    widget.controller?._changed();
  }

  /// Vuelve a pedir el dato. Ver [AsyncViewController.reload].
  Future<void> reload({bool silent = true}) {
    if (_disposed) return Future<void>.value();
    return _start(silent: silent, notify: true);
  }

  /// Sustituye el dato en sitio. Ver [AsyncViewController.setData].
  void setData(T value) {
    if (_disposed) return;
    _generation++;
    _cancelTimers();
    _apply(() {
      _data = value;
      _hasData = true;
      _loading = false;
      _slow = false;
      _error = null;
    });
  }

  Future<void> _start({required bool silent, bool notify = false}) {
    final int generation = ++_generation;
    _cancelTimers();
    _settleInFlight();
    if (!silent) {
      _data = null;
      _hasData = false;
    }
    _loading = true;
    _slow = false;
    if (!_hasData) _error = null;
    _skeletonHeld = !_hasData && widget.skeletonDelay > Duration.zero;
    if (notify) {
      _apply(() {});
    }

    final Completer<void> done = Completer<void>();
    _inFlight = done;
    if (_skeletonHeld) {
      _skeletonTimer = Timer(widget.skeletonDelay, () {
        if (generation != _generation || _disposed) return;
        _apply(() => _skeletonHeld = false);
      });
    }
    void finish(VoidCallback change) {
      if (generation != _generation || _disposed) {
        if (!done.isCompleted) done.complete();
        return;
      }
      _cancelTimers();
      _apply(change);
      if (!done.isCompleted) done.complete();
    }

    _slowTimer = Timer(widget.slowAfter, () {
      if (generation != _generation || _disposed) return;
      _apply(() => _slow = true);
    });
    final Duration? limit = widget.timeout;
    if (limit != null) {
      _timeoutTimer = Timer(limit, () {
        finish(() {
          // Subir la generación descarta la respuesta si llega después.
          _generation++;
          _loading = false;
          _slow = false;
          _error = widget.errorText(TimeoutException('timeout', limit));
        });
      });
    }

    Future<T> future;
    try {
      future = widget.loader();
    } catch (error) {
      future = Future<T>.error(error);
    }
    future.then<void>(
      (T value) {
        finish(() {
          _data = value;
          _hasData = true;
          _loading = false;
          _slow = false;
          _error = null;
        });
        if (generation == _generation && !_disposed) widget.onData?.call(value);
      },
      onError: (Object error, StackTrace _) {
        finish(() {
          _loading = false;
          _slow = false;
          _error = widget.errorText(error);
        });
      },
    );
    return done.future;
  }

  void _retry() => unawaited(reload());

  @override
  Widget build(BuildContext context) {
    switch (phase) {
      case AsyncPhase.loading:
        if (_skeletonHeld) return const SizedBox.shrink();
        return AsyncLoadingView(
          label: widget.loadingLabel,
          skeleton: widget.skeletonBuilder?.call(context),
          slow: _slow,
          onRetry: _slow ? _retry : null,
          padding: widget.padding,
        );
      case AsyncPhase.failed:
        final String message = _error ?? 'Error desconocido.';
        final Widget Function(BuildContext, String, VoidCallback)? custom = widget.errorBuilder;
        if (custom != null) return custom(context, message, _retry);
        return AsyncErrorView(
          title: widget.errorTitle,
          message: message,
          onRetry: _retry,
          padding: widget.padding,
        );
      case AsyncPhase.empty:
        return _withRefreshChrome(
          Padding(
            padding: widget.padding,
            child: widget.emptyBuilder?.call(context) ?? AsyncEmptyView(message: widget.emptyMessage),
          ),
        );
      case AsyncPhase.ready:
        return _withRefreshChrome(widget.builder(context, _data as T));
    }
  }

  /// Clave estable del contenido: al aparecer o quitarse la franja de error el
  /// subárbol se reubica sin perder su estado (scroll, campos, selección).
  final GlobalKey _bodyKey = GlobalKey(debugLabel: 'AsyncView.body');

  /// Contenido + línea de refresco superpuesta + franja de error de refresco.
  Widget _withRefreshChrome(Widget content) {
    final String? error = _error;
    // La línea se superpone (StackFit.passthrough): el contenido conserva
    // exactamente su caja, sin salto de layout al empezar o acabar el refresco.
    final Widget body = Stack(
      key: _bodyKey,
      fit: StackFit.passthrough,
      children: <Widget>[
        content,
        if (_loading) const Positioned(left: 0, right: 0, top: 0, child: SkeletonProgressLine()),
      ],
    );
    if (error == null) return body;
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints c) {
        final Widget strip = AsyncErrorStrip(
          message: '${widget.errorTitle}: $error',
          onRetry: _loading ? null : _retry,
          margin: const EdgeInsets.fromLTRB(8, 8, 8, 0),
        );
        if (!c.hasBoundedHeight) {
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[strip, body],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[strip, Expanded(child: body)],
        );
      },
    );
  }
}

/// Estado «cargando»: skeleton opcional, texto de contexto y, si [slow], el
/// aviso de que tarda más de lo normal con «Reintentar».
///
/// Se puede usar suelto en pantallas que llevan su propia máquina de estados.
class AsyncLoadingView extends StatelessWidget {
  const AsyncLoadingView({
    super.key,
    this.label = 'Cargando…',
    this.skeleton,
    this.slow = false,
    this.onRetry,
    this.padding = const EdgeInsets.all(16),
  });

  final String label;
  final Widget? skeleton;
  final bool slow;
  final VoidCallback? onRetry;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette p = DesktopPalette.of(context);
    final Widget? bones = skeleton;
    final Widget caption = Row(
      mainAxisSize: bones == null ? MainAxisSize.min : MainAxisSize.max,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: <Widget>[
        if (bones == null && label.isNotEmpty) ...<Widget>[
          const SteppedSpinner(size: 12),
          const SizedBox(width: 8),
        ],
        Flexible(
          child: Text(
            slow
                ? (label.isEmpty
                    ? 'Está tardando más de lo normal…'
                    : '$label Está tardando más de lo normal…')
                : label,
            style: TextStyle(
              color: slow ? p.waiting : p.faint,
              fontFamily: Orbita.sans,
              fontSize: 12,
              height: 1.4,
            ),
          ),
        ),
        if (slow && onRetry != null) ...<Widget>[
          const SizedBox(width: 12),
          AsyncRetryButton(onPressed: onRetry!),
        ],
      ],
    );
    final bool showCaption = label.isNotEmpty || slow;
    return Semantics(
      liveRegion: true,
      label: label.isEmpty ? 'Cargando' : label,
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints c) {
          if (bones == null) {
            final Widget only = Padding(padding: padding, child: showCaption ? caption : const SizedBox.shrink());
            return c.hasBoundedHeight ? Center(child: only) : only;
          }
          if (!c.hasBoundedHeight) {
            return Padding(
              padding: padding,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  if (showCaption) ...<Widget>[caption, const SizedBox(height: 12)],
                  bones,
                ],
              ),
            );
          }
          return Padding(
            padding: padding,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                if (showCaption) ...<Widget>[caption, const SizedBox(height: 12)],
                // Un skeleton más alto que el hueco se recorta, no desborda.
                Expanded(child: SkeletonClip(child: bones)),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// Estado «falló y no hay datos»: título, motivo completo (seleccionable, sin
/// recortar) y «Reintentar».
class AsyncErrorView extends StatelessWidget {
  const AsyncErrorView({
    super.key,
    required this.message,
    required this.onRetry,
    this.title = 'No se pudo cargar',
    this.retryLabel = 'Reintentar',
    this.padding = const EdgeInsets.all(16),
  });

  final String title;
  final String message;
  final VoidCallback? onRetry;
  final String retryLabel;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette p = DesktopPalette.of(context);
    final Widget card = Container(
      constraints: const BoxConstraints(maxWidth: 520),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: p.err.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: p.err.withValues(alpha: 0.4)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Icon(Icons.error_outline_rounded, size: 16, color: p.err),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    color: p.text,
                    fontFamily: Orbita.sans,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    height: 1.4,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          SelectableText(
            message,
            style: TextStyle(color: p.dim, fontFamily: Orbita.sans, fontSize: 12, height: 1.5),
          ),
          if (onRetry != null) ...<Widget>[
            const SizedBox(height: 12),
            AsyncRetryButton(onPressed: onRetry!, label: retryLabel),
          ],
        ],
      ),
    );
    return Semantics(
      liveRegion: true,
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints c) {
          final Widget padded = Padding(padding: padding, child: card);
          if (!c.hasBoundedHeight) return Align(alignment: Alignment.topCenter, child: padded);
          // Un mensaje largo en un panel bajo hace scroll en vez de desbordar.
          return Center(child: SingleChildScrollView(child: padded));
        },
      ),
    );
  }
}

/// Franja de error en línea (el contenido sigue visible debajo): motivo
/// completo en varias líneas si hace falta y «Reintentar» opcional.
///
/// [tone] permite reutilizarla como aviso (`waiting`) o confirmación (`done`).
class AsyncErrorStrip extends StatelessWidget {
  const AsyncErrorStrip({
    super.key,
    required this.message,
    this.onRetry,
    this.retryLabel = 'Reintentar',
    this.tone,
    this.icon,
    this.margin = EdgeInsets.zero,
  });

  final String message;
  final VoidCallback? onRetry;
  final String retryLabel;

  /// Color del aviso; por defecto `err` de la paleta.
  final Color? tone;
  final IconData? icon;
  final EdgeInsetsGeometry margin;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette p = DesktopPalette.of(context);
    final Color c = tone ?? p.err;
    return Semantics(
      liveRegion: true,
      child: Container(
        margin: margin,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: c.withValues(alpha: 0.10),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: c.withValues(alpha: 0.4)),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(icon ?? Icons.error_outline_rounded, size: 14, color: c),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: SelectableText(
                message,
                style: TextStyle(color: p.text, fontFamily: Orbita.sans, fontSize: 12, height: 1.4),
              ),
            ),
            if (onRetry != null) ...<Widget>[
              const SizedBox(width: 12),
              AsyncRetryButton(onPressed: onRetry!, label: retryLabel),
            ],
          ],
        ),
      ),
    );
  }
}

/// Estado «vacío de verdad»: una línea tranquila en `dim`.
class AsyncEmptyView extends StatelessWidget {
  const AsyncEmptyView({super.key, required this.message, this.icon});

  final String message;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette p = DesktopPalette.of(context);
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints c) {
        final Widget body = Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (icon != null) ...<Widget>[
              Icon(icon, size: 20, color: p.faint),
              const SizedBox(height: 8),
            ],
            Text(
              message,
              textAlign: TextAlign.center,
              style: TextStyle(color: p.dim, fontFamily: Orbita.sans, fontSize: 12, height: 1.5),
            ),
          ],
        );
        return c.hasBoundedHeight ? Center(child: body) : body;
      },
    );
  }
}

/// Botón compacto «Reintentar» (neutro, con hover y foco visibles).
class AsyncRetryButton extends StatelessWidget {
  const AsyncRetryButton({super.key, required this.onPressed, this.label = 'Reintentar'});

  final VoidCallback onPressed;
  final String label;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette p = DesktopPalette.of(context);
    return Material(
      color: p.panel2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
        side: BorderSide(color: p.line2),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onPressed,
        hoverColor: p.text.withValues(alpha: 0.08),
        focusColor: p.brand.withValues(alpha: 0.22),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(Icons.refresh_rounded, size: 14, color: p.text),
              const SizedBox(width: 8),
              Text(
                label,
                style: TextStyle(
                  color: p.text,
                  fontFamily: Orbita.sans,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  height: 1.2,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
