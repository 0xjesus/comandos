import 'dart:math' show max, min;
import 'dart:ui';

/// Procedural drawing of the box-drawing (U+2500-U+257F) and block element
/// (U+2580-U+259F) glyphs.
///
/// Font glyphs for these characters are designed for the font's own advance
/// and line height. Once the cell is snapped to whole pixels they no longer
/// reach the cell edges, so frames (tmux borders, TUI boxes) come out dashed.
/// Drawing them as rectangles that span the whole cell keeps lines continuous
/// at any cell size.
///
/// Dashed, double and diagonal glyphs are left to the font.
abstract final class BoxDrawing {
  // One fill and one stroke paint for every glyph: a screen of borders is
  // hundreds of cells per frame, and a canvas copies the paint on each draw.
  static final Paint _fill = Paint()..isAntiAlias = false;
  static final Paint _stroke = Paint()..style = PaintingStyle.stroke;

  static const int first = 0x2500;
  static const int last = 0x259F;

  /// Arm weights (left, up, right, down; 0 none, 1 light, 2 heavy) of
  /// U+2500..U+254B, four digits per glyph. `0000` means "use the font".
  static const String _lines =
      '1010' '2020' '0101' '0202' '0000' '0000' '0000' '0000' // 2500
      '0000' '0000' '0000' '0000' '0011' '0021' '0012' '0022' // 2508
      '1001' '2001' '1002' '2002' '0110' '0120' '0210' '0220' // 2510
      '1100' '2100' '1200' '2200' '0111' '0121' '0211' '0112' // 2518
      '0212' '0221' '0122' '0222' '1101' '2101' '1201' '1102' // 2520
      '1202' '2201' '2102' '2202' '1011' '2011' '1021' '2021' // 2528
      '1012' '2012' '1022' '2022' '1110' '2110' '1120' '2120' // 2530
      '1210' '2210' '1220' '2220' '1111' '2111' '1121' '2121' // 2538
      '1211' '1112' '1212' '2211' '1221' '2112' '1122' '2221' // 2540
      '2122' '2212' '1222' '2222'; // 2548

  /// Same encoding for the half lines U+2574..U+257F.
  static const String _halfLines =
      '1000' '0100' '0010' '0001' '2000' '0200' '0020' '0002' // 2574
      '1020' '0102' '2010' '0201'; // 257C

  static const int _zero = 0x30;

  /// Paints [codePoint] into the cell at [offset]. Returns false when the
  /// glyph is not one this class draws, so the caller falls back to the font.
  static bool paint(
    Canvas canvas,
    Offset offset,
    Size cell,
    int codePoint,
    Color color,
    double devicePixelRatio,
  ) {
    if (codePoint < first || codePoint > last) return false;

    if (codePoint >= 0x2580) {
      return _paintBlock(canvas, offset, cell, codePoint, color);
    }

    if (codePoint >= 0x256D && codePoint <= 0x2570) {
      _paintArc(canvas, offset, cell, codePoint, color, devicePixelRatio);
      return true;
    }

    final String table;
    final int index;
    if (codePoint <= 0x254B) {
      table = _lines;
      index = (codePoint - first) * 4;
    } else if (codePoint >= 0x2574) {
      table = _halfLines;
      index = (codePoint - 0x2574) * 4;
    } else {
      return false;
    }

    final left = table.codeUnitAt(index) - _zero;
    final up = table.codeUnitAt(index + 1) - _zero;
    final right = table.codeUnitAt(index + 2) - _zero;
    final down = table.codeUnitAt(index + 3) - _zero;
    if (left + up + right + down == 0) return false;

    _paintLines(canvas, offset, cell, color, devicePixelRatio, left, up, right,
        down);
    return true;
  }

  /// Thickness of a light line in logical pixels: one device pixel per 8
  /// device pixels of cell width, at least one.
  static double _lightThickness(Size cell, double dpr) {
    return max(1, (cell.width * dpr / 8).round()) / dpr;
  }

  /// Leading edge of a centred stroke of [thickness] across [extent], on the
  /// device pixel grid.
  static double _centred(double extent, double thickness, double dpr) {
    return ((extent - thickness) * dpr / 2).floorToDouble() / dpr;
  }

  static void _paintLines(
    Canvas canvas,
    Offset offset,
    Size cell,
    Color color,
    double dpr,
    int left,
    int up,
    int right,
    int down,
  ) {
    final light = _lightThickness(cell, dpr);
    double thickness(int weight) => weight == 2 ? light * 2 : light;

    // The centre box every arm reaches into, as wide as the thickest vertical
    // arm and as tall as the thickest horizontal one, so corners are filled.
    final columnT = thickness(max(up, down));
    final rowT = thickness(max(left, right));
    final columnX = _centred(cell.width, columnT, dpr);
    final rowY = _centred(cell.height, rowT, dpr);

    final paint = _fill..color = color;

    void rect(double l, double t, double r, double b) {
      canvas.drawRect(
        Rect.fromLTRB(
            offset.dx + l, offset.dy + t, offset.dx + r, offset.dy + b),
        paint,
      );
    }

    if (left != 0) {
      final t = thickness(left);
      final y = _centred(cell.height, t, dpr);
      rect(0, y, columnX + columnT, y + t);
    }
    if (right != 0) {
      final t = thickness(right);
      final y = _centred(cell.height, t, dpr);
      rect(columnX, y, cell.width, y + t);
    }
    if (up != 0) {
      final t = thickness(up);
      final x = _centred(cell.width, t, dpr);
      rect(x, 0, x + t, rowY + rowT);
    }
    if (down != 0) {
      final t = thickness(down);
      final x = _centred(cell.width, t, dpr);
      rect(x, rowY, x + t, cell.height);
    }
  }

  /// Rounded corners U+256D..U+2570.
  static void _paintArc(
    Canvas canvas,
    Offset offset,
    Size cell,
    int codePoint,
    Color color,
    double dpr,
  ) {
    final t = _lightThickness(cell, dpr);
    // Stroke centre lines, matching where _paintLines puts a light line.
    final cx = _centred(cell.width, t, dpr) + t / 2;
    final cy = _centred(cell.height, t, dpr) + t / 2;
    final r = min(min(cx, cell.width - cx), min(cy, cell.height - cy));

    final goesDown = codePoint == 0x256D || codePoint == 0x256E;
    final goesRight = codePoint == 0x256D || codePoint == 0x2570;

    final yEdge = goesDown ? cell.height : 0.0;
    final yTurn = goesDown ? cy + r : cy - r;
    final xTurn = goesRight ? cx + r : cx - r;
    final xEdge = goesRight ? cell.width : 0.0;

    final path = Path()
      ..moveTo(offset.dx + cx, offset.dy + yEdge)
      ..lineTo(offset.dx + cx, offset.dy + yTurn)
      ..arcToPoint(
        Offset(offset.dx + xTurn, offset.dy + cy),
        radius: Radius.circular(r),
        clockwise: goesDown == goesRight,
      )
      ..lineTo(offset.dx + xEdge, offset.dy + cy);

    canvas.drawPath(
      path,
      _stroke
        ..color = color
        ..strokeWidth = t,
    );
  }

  static bool _paintBlock(
    Canvas canvas,
    Offset offset,
    Size cell,
    int codePoint,
    Color color,
  ) {
    final w = cell.width;
    final h = cell.height;
    final paint = _fill..color = color;

    void rect(double l, double t, double r, double b) {
      canvas.drawRect(
        Rect.fromLTRB(
            offset.dx + l, offset.dy + t, offset.dx + r, offset.dy + b),
        paint,
      );
    }

    // Lower one eighth .. full block.
    if (codePoint >= 0x2581 && codePoint <= 0x2588) {
      rect(0, h - h * (codePoint - 0x2580) / 8, w, h);
      return true;
    }
    // Left seven eighths .. left one eighth.
    if (codePoint >= 0x2589 && codePoint <= 0x258F) {
      rect(0, 0, w * (0x2590 - codePoint) / 8, h);
      return true;
    }
    // Shades, as a flat tint of the foreground.
    if (codePoint >= 0x2591 && codePoint <= 0x2593) {
      paint.color = color.withValues(
        alpha: color.a * (codePoint - 0x2590) / 4,
      );
      rect(0, 0, w, h);
      return true;
    }

    switch (codePoint) {
      case 0x2580: // upper half
        rect(0, 0, w, h / 2);
        return true;
      case 0x2590: // right half
        rect(w / 2, 0, w, h);
        return true;
      case 0x2594: // upper one eighth
        rect(0, 0, w, h / 8);
        return true;
      case 0x2595: // right one eighth
        rect(w - w / 8, 0, w, h);
        return true;
    }

    // Quadrants: bit 0 upper left, 1 upper right, 2 lower left, 3 lower right.
    const quadrants = <int>[
      0x4, 0x8, 0x1, 0xD, 0x9, 0x7, 0xB, 0x2, 0x6, 0xE, // 2596..259F
    ];
    final mask = quadrants[codePoint - 0x2596];
    if (mask & 0x1 != 0) rect(0, 0, w / 2, h / 2);
    if (mask & 0x2 != 0) rect(w / 2, 0, w, h / 2);
    if (mask & 0x4 != 0) rect(0, h / 2, w / 2, h);
    if (mask & 0x8 != 0) rect(w / 2, h / 2, w, h);
    return true;
  }
}
