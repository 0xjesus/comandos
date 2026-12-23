import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show OverflowBoxFit;

import '../palettes.dart';
import '../stepped_ticker.dart';
import '../theme.dart';

/// Bloques de «skeleton» con la forma del contenido que está por llegar.
///
/// Presupuesto de recursos (regla `0x-performance-intenso`):
/// * UN pulso compartido: todos los bloques se repintan con
///   [SteppedPulseClock.instance] (~4,5 pasos por segundo, un solo `Timer` para
///   toda la app). No hay `AnimationController` por bloque ni shimmer a 60 fps.
/// * Cero rebuilds por paso: el pulso entra por `CustomPainter(repaint:)`, así
///   que cada paso solo repinta la capa del skeleton ([RepaintBoundary]).
/// * Con `MediaQuery.disableAnimations` no se escucha el reloj: bloque fijo.
/// * Al desmontar el último bloque el reloj se queda sin oyentes y apaga su
///   `Timer` (reposo = 0 timers).
///
/// Todos los colores salen de [DesktopPalette.of].
///
/// Uso típico:
/// ```dart
/// AsyncView<List<Item>>(
///   loader: api.items,
///   skeletonBuilder: (_) => const SkeletonList(rows: 6),
///   builder: (_, items) => ItemList(items),
/// )
/// ```

/// Opacidad mínima y máxima del pulso de un hueso.
const double _kPulseMin = 0.45;
const double _kPulseMax = 0.95;

/// Opacidad fija cuando las animaciones están desactivadas.
const double _kPulseStill = 0.7;

bool _stillOf(BuildContext context) => MediaQuery.maybeDisableAnimationsOf(context) ?? false;

/// Pinta un rectángulo redondeado cuyo alfa sigue el pulso compartido.
class _BonePainter extends CustomPainter {
  _BonePainter({
    required this.color,
    required this.radius,
    required this.delay,
    required this.still,
  }) : super(repaint: still ? null : SteppedPulseClock.instance);

  final Color color;
  final double radius;
  final double delay;
  final bool still;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final double phase = still ? -1 : (SteppedPulseClock.instance.skeletonPhase + delay) % 1.0;
    final double alpha = still ? _kPulseStill : _kPulseMin + (_kPulseMax - _kPulseMin) * phase;
    final Paint paint = Paint()..color = color.withValues(alpha: color.a * alpha);
    canvas.drawRRect(RRect.fromRectAndRadius(Offset.zero & size, Radius.circular(radius)), paint);
  }

  @override
  bool shouldRepaint(_BonePainter old) =>
      old.color != color || old.radius != radius || old.delay != delay || old.still != still;
}

/// Un hueso sin [RepaintBoundary] propio: lo usan los compuestos, que ya traen
/// una sola frontera para todo el grupo.
class _Bone extends StatelessWidget {
  const _Bone({this.width, this.height = 12, this.radius = 4, this.delay = 0});

  final double? width;
  final double height;
  final double radius;
  final double delay;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette p = DesktopPalette.of(context);
    return SizedBox(
      width: width,
      height: height,
      child: CustomPaint(
        painter: _BonePainter(color: p.line, radius: radius, delay: delay, still: _stillOf(context)),
      ),
    );
  }
}

/// Envoltura común: una frontera de repintado y una etiqueta accesible.
class _SkeletonScope extends StatelessWidget {
  const _SkeletonScope({required this.child, this.label = 'Cargando'});

  final Widget child;
  final String label;

  @override
  Widget build(BuildContext context) => RepaintBoundary(
        child: Semantics(label: label, container: true, child: ExcludeSemantics(child: child)),
      );
}

/// Bloque rectangular libre (avatar, miniatura, botón, celda).
///
/// Sin [width] ocupa el ancho disponible.
class SkeletonBox extends StatelessWidget {
  const SkeletonBox({super.key, this.width, this.height = 32, this.radius = 8});

  final double? width;
  final double height;
  final double radius;

  @override
  Widget build(BuildContext context) =>
      _SkeletonScope(child: _Bone(width: width, height: height, radius: radius));
}

/// Una línea de texto. [widthFactor] (0–1) la acorta respecto al ancho
/// disponible; [width] fija un ancho exacto y tiene prioridad.
class SkeletonLine extends StatelessWidget {
  const SkeletonLine({super.key, this.width, this.widthFactor = 1, this.height = 12});

  final double? width;
  final double widthFactor;
  final double height;

  @override
  Widget build(BuildContext context) => _SkeletonScope(child: _line(width, widthFactor, height, 0));
}

Widget _line(double? width, double widthFactor, double height, double delay) {
  if (width != null) {
    return Align(
      alignment: Alignment.centerLeft,
      child: _Bone(width: width, height: height, delay: delay),
    );
  }
  return FractionallySizedBox(
    alignment: Alignment.centerLeft,
    widthFactor: widthFactor.clamp(0.05, 1.0),
    child: _Bone(height: height, delay: delay),
  );
}

/// Anchos relativos con aspecto de párrafo real (la última línea, corta).
const List<double> _kParagraphFactors = <double>[1, 0.96, 0.99, 0.91, 0.97, 0.88];

Widget _paragraph({required int lines, required double lineHeight, required double spacing, double delay = 0}) {
  return Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: <Widget>[
      for (int i = 0; i < lines; i++) ...<Widget>[
        if (i > 0) SizedBox(height: spacing),
        _line(
          null,
          i == lines - 1 && lines > 1 ? 0.58 : _kParagraphFactors[i % _kParagraphFactors.length],
          lineHeight,
          delay,
        ),
      ],
    ],
  );
}

/// Un párrafo de [lines] líneas.
class SkeletonParagraph extends StatelessWidget {
  const SkeletonParagraph({super.key, this.lines = 3, this.lineHeight = 12, this.spacing = 8});

  final int lines;
  final double lineHeight;
  final double spacing;

  @override
  Widget build(BuildContext context) =>
      _SkeletonScope(child: _paragraph(lines: lines, lineHeight: lineHeight, spacing: spacing));
}

Widget _listRow({required bool leading, required bool trailing, required double height, required int index}) {
  // Anchos distintos por fila para que no parezca una rejilla.
  const List<double> titles = <double>[0.46, 0.62, 0.38, 0.55, 0.5];
  const List<double> subs = <double>[0.72, 0.5, 0.64, 0.42, 0.58];
  final double delay = (index % 4) * 0.12;
  return SizedBox(
    height: height,
    child: Row(
      children: <Widget>[
        if (leading) ...<Widget>[
          _Bone(width: 24, height: 24, radius: 6, delay: delay),
          const SizedBox(width: 12),
        ],
        Expanded(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              _line(null, titles[index % titles.length], 11, delay),
              const SizedBox(height: 8),
              _line(null, subs[index % subs.length], 9, delay),
            ],
          ),
        ),
        if (trailing) ...<Widget>[
          const SizedBox(width: 12),
          _Bone(width: 56, height: 20, radius: 6, delay: delay),
        ],
      ],
    ),
  );
}

/// Una fila de lista: icono opcional, título, subtítulo y acción opcional.
class SkeletonListRow extends StatelessWidget {
  const SkeletonListRow({super.key, this.leading = true, this.trailing = false, this.height = 44});

  final bool leading;
  final bool trailing;
  final double height;

  @override
  Widget build(BuildContext context) =>
      _SkeletonScope(child: _listRow(leading: leading, trailing: trailing, height: height, index: 0));
}

/// [rows] filas de lista apiladas (una sola capa de repintado para todas).
///
/// No hace scroll: si no caben, las filas que sobran se recortan, de modo que
/// puede vivir dentro de un panel de alto fijo sin desbordar.
class SkeletonList extends StatelessWidget {
  const SkeletonList({
    super.key,
    this.rows = 5,
    this.leading = true,
    this.trailing = false,
    this.rowHeight = 44,
    this.spacing = 8,
    this.padding = EdgeInsets.zero,
  });

  final int rows;
  final bool leading;
  final bool trailing;
  final double rowHeight;
  final double spacing;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) => _SkeletonScope(
        child: SkeletonClip(
          child: Padding(
            padding: padding,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                for (int i = 0; i < rows; i++) ...<Widget>[
                  if (i > 0) SizedBox(height: spacing),
                  _listRow(leading: leading, trailing: trailing, height: rowHeight, index: i),
                ],
              ],
            ),
          ),
        ),
      );
}

/// Una tarjeta con borde: título y [lines] líneas de cuerpo.
class SkeletonCard extends StatelessWidget {
  const SkeletonCard({super.key, this.lines = 2, this.height, this.padding = const EdgeInsets.all(12)});

  final int lines;

  /// Alto fijo opcional (para igualar el de la tarjeta real y evitar saltos).
  final double? height;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final DesktopPalette p = DesktopPalette.of(context);
    return _SkeletonScope(
      child: Container(
        height: height,
        padding: padding,
        clipBehavior: Clip.hardEdge,
        decoration: BoxDecoration(
          color: p.panel,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: p.line),
        ),
        child: SkeletonClip(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              _line(null, 0.42, 12, 0),
              if (lines > 0) ...<Widget>[
                const SizedBox(height: 12),
                _paragraph(lines: lines, lineHeight: 10, spacing: 8, delay: 0.15),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Forma de lectura: etiqueta, titular de dos líneas, metadatos y párrafos, con
/// el mismo ancho máximo de línea que el texto real ([maxWidth]).
class SkeletonReading extends StatelessWidget {
  const SkeletonReading({
    super.key,
    this.paragraphs = 3,
    this.maxWidth = 680,
    this.padding = EdgeInsets.zero,
    this.showHeadline = true,
  });

  final int paragraphs;
  final double maxWidth;
  final EdgeInsetsGeometry padding;
  final bool showHeadline;

  @override
  Widget build(BuildContext context) => _SkeletonScope(
        label: 'Cargando lectura',
        child: SkeletonClip(
          child: Padding(
            padding: padding,
            child: Align(
              alignment: Alignment.topLeft,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: maxWidth),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    if (showHeadline) ...<Widget>[
                      _line(72, 1, 10, 0),
                      const SizedBox(height: 12),
                      _line(null, 0.92, 20, 0),
                      const SizedBox(height: 8),
                      _line(null, 0.6, 20, 0),
                      const SizedBox(height: 16),
                    ],
                    for (int i = 0; i < paragraphs; i++) ...<Widget>[
                      if (i > 0) const SizedBox(height: 16),
                      _paragraph(lines: i.isEven ? 4 : 3, lineHeight: 12, spacing: 10, delay: 0.12 * (i + 1)),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      );
}

/// Recorta su contenido al alto disponible en vez de desbordar (franjas
/// amarillas) cuando el contenedor es más bajo que la forma completa.
///
/// Los compuestos de este archivo ya lo traen; úsalo para un skeleton propio
/// hecho con varios [SkeletonBox]/[SkeletonLine] dentro de un panel de alto fijo.
class SkeletonClip extends StatelessWidget {
  const SkeletonClip({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => ClipRect(
        child: OverflowBox(
          alignment: Alignment.topLeft,
          minHeight: 0,
          maxHeight: double.infinity,
          fit: OverflowBoxFit.deferToChild,
          child: child,
        ),
      );
}

/// Indicador circular de «trabajando» por pasos (8 posiciones, ~4,5 pasos/s)
/// sobre el reloj compartido: sustituye a `CircularProgressIndicator` (60 fps)
/// dentro de botones y filas.
class SteppedSpinner extends StatelessWidget {
  const SteppedSpinner({super.key, this.size = 14, this.color, this.strokeWidth = 2});

  final double size;

  /// Por defecto, `brand` de la paleta.
  final Color? color;
  final double strokeWidth;

  @override
  Widget build(BuildContext context) {
    final Color c = color ?? DesktopPalette.of(context).brand;
    return RepaintBoundary(
      child: SizedBox(
        width: size,
        height: size,
        child: CustomPaint(
          painter: _SpinnerPainter(color: c, strokeWidth: strokeWidth, still: _stillOf(context)),
        ),
      ),
    );
  }
}

class _SpinnerPainter extends CustomPainter {
  _SpinnerPainter({required this.color, required this.strokeWidth, required this.still})
      : super(repaint: still ? null : SteppedPulseClock.instance);

  final Color color;
  final double strokeWidth;
  final bool still;

  @override
  void paint(Canvas canvas, Size size) {
    final Rect rect = (Offset.zero & size).deflate(strokeWidth / 2);
    final Paint track = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..color = color.withValues(alpha: color.a * 0.25);
    canvas.drawArc(rect, 0, math.pi * 2, false, track);
    final Paint arc = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..color = color;
    final double turn = still ? 0 : SteppedPulseClock.instance.ringTurn;
    canvas.drawArc(rect, -math.pi / 2 + turn * math.pi * 2, math.pi * 0.6, false, arc);
  }

  @override
  bool shouldRepaint(_SpinnerPainter old) =>
      old.color != color || old.strokeWidth != strokeWidth || old.still != still;
}

/// Línea de 2 px de «refrescando» (un tramo `brand` que avanza por pasos).
///
/// Pensada para superponerse al borde superior de un contenido que ya está en
/// pantalla: no ocupa alto adicional si se coloca con `Positioned`.
class SkeletonProgressLine extends StatelessWidget {
  const SkeletonProgressLine({super.key, this.color});

  final Color? color;

  @override
  Widget build(BuildContext context) {
    final Color c = color ?? DesktopPalette.of(context).brand;
    return RepaintBoundary(
      child: SizedBox(
        height: 2,
        width: double.infinity,
        child: CustomPaint(painter: _ProgressLinePainter(color: c, still: _stillOf(context))),
      ),
    );
  }
}

class _ProgressLinePainter extends CustomPainter {
  _ProgressLinePainter({required this.color, required this.still})
      : super(repaint: still ? null : SteppedPulseClock.instance);

  final Color color;
  final bool still;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    if (still) {
      canvas.drawRect(Offset.zero & size, Paint()..color = color.withValues(alpha: color.a * 0.6));
      return;
    }
    // 6 posiciones: el tramo (30 % del ancho) recorre la línea de lado a lado.
    final double t = (SteppedPulseClock.instance.tick % 6) / 5.0;
    final double w = size.width * 0.3;
    final double x = (size.width - w) * t;
    canvas.drawRRect(
      RRect.fromRectAndRadius(Rect.fromLTWH(x, 0, w, size.height), const Radius.circular(1)),
      Paint()..color = color,
    );
  }

  @override
  bool shouldRepaint(_ProgressLinePainter old) => old.color != color || old.still != still;
}

/// Texto de contexto bajo un skeleton («Leyendo edición…»), en `faint` 12.
class SkeletonCaption extends StatelessWidget {
  const SkeletonCaption(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => Text(
        text,
        style: TextStyle(
          color: DesktopPalette.of(context).faint,
          fontFamily: Orbita.sans,
          fontSize: 12,
          height: 1.4,
        ),
      );
}
