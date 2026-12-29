import 'dart:math' show max, min;
import 'dart:ui';
import 'package:flutter/painting.dart';
import 'package:quiver/collection.dart';

import 'package:xterm/src/ui/box_drawing.dart';
import 'package:xterm/src/ui/palette_builder.dart';
import 'package:xterm/src/ui/paragraph_cache.dart';
import 'package:xterm/xterm.dart';

/// Encapsulates the logic for painting various terminal elements.
class TerminalPainter {
  // Reused paints (zero per-cell Paint allocations during hot frame painting).
  static final Paint _linePaint = Paint()..isAntiAlias = false;
  static final Paint _bgPaint = Paint()..isAntiAlias = false;
  static final Paint _cursorPaint = Paint();
  static final Paint _highlightPaint = Paint()..strokeWidth = 1;

  /// Max contiguous printable-ASCII cells batched into one shaped Paragraph run.
  static const int _maxRunLen = 28;

  TerminalPainter({
    required TerminalTheme theme,
    required TerminalStyle textStyle,
    required TextScaler textScaler,
    double devicePixelRatio = 1.0,
  })  : _textStyle = textStyle,
        _theme = theme,
        _textScaler = textScaler,
        _devicePixelRatio = devicePixelRatio;

  /// A lookup table from terminal colors to Flutter colors.
  late var _colorPalette = PaletteBuilder(_theme).build();

  /// Un-snapped raw glyph advance width (used to keep batched runs aligned to
  /// snapped device-pixel columns).
  double _rawCharWidth = 0;

  /// Size of each character in the terminal.
  late var _cellSize = _measureCharSize();

  /// Single-glyph cache (24k capacity prevents thrashing on 24-bit truecolor TUIs).
  final _paragraphCache = ParagraphCache(24576);

  /// Contiguous ASCII text-run cache (enables 5-10× fewer drawParagraph calls
  /// and real OpenType ligatures).
  final LruMap<String, Paragraph> _runCache = LruMap<String, Paragraph>(maximumSize: 4096);

  /// Reusable scratch CellData to avoid allocating inside hot paintLine loops.
  final CellData _scratchCell = CellData.empty();

  TerminalStyle get textStyle => _textStyle;
  TerminalStyle _textStyle;
  set textStyle(TerminalStyle value) {
    if (value == _textStyle) return;
    _textStyle = value;
    _cellSize = _measureCharSize();
    _paragraphCache.clear();
    _runCache.clear();
  }

  TextScaler get textScaler => _textScaler;
  TextScaler _textScaler = TextScaler.linear(1.0);
  set textScaler(TextScaler value) {
    if (value == _textScaler) return;
    _textScaler = value;
    _cellSize = _measureCharSize();
    _paragraphCache.clear();
    _runCache.clear();
  }

  /// Device pixels per logical pixel of the view this painter draws into.
  /// The cell is snapped to this grid.
  double get devicePixelRatio => _devicePixelRatio;
  double _devicePixelRatio;
  set devicePixelRatio(double value) {
    if (value == _devicePixelRatio) return;
    _devicePixelRatio = value;
    _cellSize = _measureCharSize();
    _runCache.clear();
  }

  TerminalTheme get theme => _theme;
  TerminalTheme _theme;
  set theme(TerminalTheme value) {
    if (value == _theme) return;
    final sameGlyphColors = _sameGlyphColors(value, _theme);
    _theme = value;
    // Cursor, selection and search colors are read at paint time. Only the
    // colors baked into cached glyphs invalidate the cache, so a host that
    // blinks the cursor by swapping themes does not re-lay-out every glyph.
    if (sameGlyphColors) return;
    _colorPalette = PaletteBuilder(value).build();
    _paragraphCache.clear();
    _runCache.clear();
  }

  static bool _sameGlyphColors(TerminalTheme a, TerminalTheme b) {
    return a.foreground == b.foreground &&
        a.background == b.background &&
        a.black == b.black &&
        a.red == b.red &&
        a.green == b.green &&
        a.yellow == b.yellow &&
        a.blue == b.blue &&
        a.magenta == b.magenta &&
        a.cyan == b.cyan &&
        a.white == b.white &&
        a.brightBlack == b.brightBlack &&
        a.brightRed == b.brightRed &&
        a.brightGreen == b.brightGreen &&
        a.brightYellow == b.brightYellow &&
        a.brightBlue == b.brightBlue &&
        a.brightMagenta == b.brightMagenta &&
        a.brightCyan == b.brightCyan &&
        a.brightWhite == b.brightWhite;
  }

  Size _measureCharSize() {
    const test = 'mmmmmmmmmm';

    final textStyle = _textStyle.toTextStyle();
    final builder = ParagraphBuilder(textStyle.getParagraphStyle());
    builder.pushStyle(
      textStyle.getTextStyle(textScaler: _textScaler),
    );
    builder.addText(test);

    final paragraph = builder.build();
    paragraph.layout(ParagraphConstraints(width: double.infinity));

    final result = Size(
      paragraph.maxIntrinsicWidth / test.length,
      paragraph.height,
    );
    _rawCharWidth = result.width;

    paragraph.dispose();
    // Whole device pixels: columns land on the same sub-pixel and every row
    // has the same height.
    return snapCellSizeToDevicePixels(result, _devicePixelRatio);
  }

  /// The size of each character in the terminal, in logical pixels. Always a
  /// whole number of device pixels.
  Size get cellSize => _cellSize;

  /// When the set of font available to the system changes, call this method to
  /// clear cached state related to font rendering.
  void clearFontCache() {
    _cellSize = _measureCharSize();
    _paragraphCache.clear();
    _runCache.clear();
  }

  /// Paints the cursor based on the current cursor type.
  void paintCursor(
    Canvas canvas,
    Offset offset, {
    required TerminalCursorType cursorType,
    bool hasFocus = true,
  }) {
    final paint = _cursorPaint
      ..color = _theme.cursor
      ..strokeWidth = 1;

    if (!hasFocus) {
      paint.style = PaintingStyle.stroke;
      // Inset by half the stroke so the 1 px outline lands on whole pixels
      // instead of straddling the cell edge (a blurred 2 px line).
      canvas.drawRect((offset & _cellSize).deflate(0.5), paint);
      return;
    }

    switch (cursorType) {
      case TerminalCursorType.block:
        paint.style = PaintingStyle.fill;
        canvas.drawRect(offset & _cellSize, paint);
        return;
      case TerminalCursorType.underline:
        paint
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2;
        return canvas.drawLine(
          Offset(offset.dx, offset.dy + _cellSize.height - 1),
          Offset(offset.dx + _cellSize.width, offset.dy + _cellSize.height - 1),
          paint,
        );
      case TerminalCursorType.verticalBar:
        paint
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2;
        return canvas.drawLine(
          Offset(offset.dx + 1, offset.dy),
          Offset(offset.dx + 1, offset.dy + _cellSize.height),
          paint,
        );
    }
  }

  @pragma('vm:prefer-inline')
  void paintHighlight(Canvas canvas, Offset offset, int length, Color color) {
    final endOffset =
        offset.translate(length * _cellSize.width, _cellSize.height);

    _highlightPaint.color = color;

    canvas.drawRect(
      Rect.fromPoints(offset, endOffset),
      _highlightPaint,
    );
  }

  /// True for ASCII punctuation/operator chars that can form programming
  /// ligatures (`=>`, `->`, `!==`, `===`, `<=`, `>=`, `::`, `&&`, `||`, etc.).
  @pragma('vm:prefer-inline')
  static bool _isLigatureOp(int c) =>
      c == 0x21 || // !
      c == 0x26 || // &
      c == 0x2A || // *
      c == 0x2B || // +
      c == 0x2D || // -
      c == 0x2E || // .
      c == 0x2F || // /
      c == 0x3A || // :
      c == 0x3C || // <
      c == 0x3D || // =
      c == 0x3E || // >
      c == 0x3F || // ?
      c == 0x7C || // |
      c == 0x7E; // ~

  @pragma('vm:prefer-inline')
  Color? _backgroundColorOf(CellData cellData) {
    if (cellData.flags & CellFlags.inverse != 0) {
      return resolveForegroundColor(cellData.foreground);
    }
    if ((cellData.background & CellColor.typeMask) == CellColor.normal) {
      return null;
    }
    return resolveBackgroundColor(cellData.background);
  }

  /// Paints [line] to [canvas] at [offset] in two batched passes:
  /// 1. Horizontal background runs (one `drawRect` per contiguous bg color).
  /// 2. Contiguous printable-ASCII foreground runs (5–10× fewer `drawParagraph`
  ///    calls + real OpenType ligatures), falling back to exact per-cell
  ///    painting for wide/CJK/emoji/box-drawing/non-ASCII glyphs.
  void paintLine(
    Canvas canvas,
    Offset offset,
    BufferLine line,
  ) {
    final cellData = _scratchCell;
    final double cellWidth = _cellSize.width;
    final double cellHeight = _cellSize.height;
    final int len = line.length;

    // Pass 1: Batched horizontal background fills.
    Color? bgColor;
    int bgStart = -1;
    int bgCols = 0;

    void flushBg() {
      if (bgColor != null && bgCols > 0) {
        _bgPaint.color = bgColor!;
        canvas.drawRect(
          Rect.fromLTWH(offset.dx + bgStart * cellWidth, offset.dy, bgCols * cellWidth, cellHeight),
          _bgPaint,
        );
      }
      bgColor = null;
      bgStart = -1;
      bgCols = 0;
    }

    for (var i = 0; i < len; i++) {
      line.getCellData(i, cellData);
      final int charWidth = (cellData.content >> CellContent.widthShift) == 2 ? 2 : 1;
      final Color? c = _backgroundColorOf(cellData);
      if (c == null) {
        flushBg();
      } else if (bgColor == c && bgStart + bgCols == i) {
        bgCols += charWidth;
      } else {
        flushBg();
        bgColor = c;
        bgStart = i;
        bgCols = charWidth;
      }
      if (charWidth == 2) i++;
    }
    flushBg();

    // Pass 2: Batched printable-ASCII foreground runs + exact single-cell fallback.
    final bool ligaturesOn = _textStyle.hasLigatures;
    final double rawDelta = cellWidth - _rawCharWidth;
    final bool needLetterSpacing = rawDelta.abs() > 0.01;
    final StringBuffer runBuf = StringBuffer();
    int runStart = -1;
    Color? runFg;
    int runStyleBits = 0;
    bool runHasUnderline = false;
    bool runHasLigatureCandidate = false;
    bool prevWasOp = false;

    void flushRun() {
      if (runBuf.isEmpty) return;
      final String text = runBuf.toString();
      final int cols = text.length;
      final Offset runOffset = offset.translate(runStart * cellWidth, 0);
      final Color fg = runFg!;
      final bool bold = (runStyleBits & CellFlags.bold) != 0;
      final bool italic = (runStyleBits & CellFlags.italic) != 0;

      // Single character: reuse the fast single-glyph cache directly.
      if (cols == 1) {
        final int code = text.codeUnitAt(0);
        final int singleKey = Object.hash(code, fg.toARGB32(), runStyleBits, _textScaler);
        var paragraph = _paragraphCache.getLayoutFromCache(singleKey);
        if (paragraph == null) {
          final style = _textStyle.toTextStyle(color: fg, bold: bold, italic: italic);
          paragraph = _paragraphCache.performAndCacheLayout(text, style, _textScaler, singleKey);
        }
        if (runHasUnderline) {
          _paintUnderlineSpan(canvas, runOffset, 1, fg, paragraph.alphabeticBaseline);
        }
        canvas.drawParagraph(paragraph, runOffset);
      } else {
        // When ligatures are enabled and the run contains adjacent operator
        // punctuation (e.g. `=>`, `!==`, `<=`), omit letterSpacing so HarfBuzz
        // shapes the OpenType ligature natively.
        final bool shapeLigature = ligaturesOn && runHasLigatureCandidate;
        final double? spacing = (!shapeLigature && needLetterSpacing) ? rawDelta : null;
        final String runKey = '${fg.toARGB32()}|$runStyleBits|${shapeLigature ? 1 : 0}|${_textScaler.hashCode}|$text';
        var paragraph = _runCache[runKey];
        if (paragraph == null) {
          final style = _textStyle.toTextStyle(
            color: fg,
            bold: bold,
            italic: italic,
            letterSpacing: spacing,
          );
          final builder = ParagraphBuilder(style.getParagraphStyle());
          builder.pushStyle(style.getTextStyle(textScaler: _textScaler));
          builder.addText(text);
          paragraph = builder.build();
          paragraph.layout(const ParagraphConstraints(width: double.infinity));
          _runCache[runKey] = paragraph;
        }
        if (runHasUnderline) {
          _paintUnderlineSpan(canvas, runOffset, cols, fg, paragraph.alphabeticBaseline);
        }
        canvas.drawParagraph(paragraph, runOffset);
      }

      runBuf.clear();
      runStart = -1;
      runFg = null;
      runStyleBits = 0;
      runHasUnderline = false;
      runHasLigatureCandidate = false;
      prevWasOp = false;
    }

    for (var i = 0; i < len; i++) {
      line.getCellData(i, cellData);
      final int charCode = cellData.content & CellContent.codepointMask;
      final int charWidth = cellData.content >> CellContent.widthShift;

      // Blank or NUL cell: flush current run (unless it's a space with underline).
      if (charCode == 0 || (charCode == 0x20 && (cellData.flags & CellFlags.underline) == 0)) {
        flushRun();
        if (charWidth == 2) i++;
        continue;
      }

      final bool canBatch = charWidth != 2 && charCode >= 0x20 && charCode <= 0x7E;
      if (!canBatch) {
        flushRun();
        paintCellForeground(canvas, offset.translate(i * cellWidth, 0), cellData);
        if (charWidth == 2) i++;
        continue;
      }

      final Color fg = _foregroundColorOf(cellData);
      final int styleBits = cellData.flags & (CellFlags.bold | CellFlags.italic);
      final bool ul = (cellData.flags & CellFlags.underline) != 0;
      final bool sameRun = runBuf.isNotEmpty &&
          runBuf.length < _maxRunLen &&
          runStart + runBuf.length == i &&
          runFg == fg &&
          runStyleBits == styleBits &&
          runHasUnderline == ul;

      if (!sameRun) {
        flushRun();
        runStart = i;
        runFg = fg;
        runStyleBits = styleBits;
        runHasUnderline = ul;
      }
      final bool isOp = _isLigatureOp(charCode);
      if (isOp && prevWasOp) runHasLigatureCandidate = true;
      prevWasOp = isOp;
      runBuf.writeCharCode(charCode);
    }
    flushRun();
  }

  void _paintUnderlineSpan(
    Canvas canvas,
    Offset offset,
    int cols,
    Color color,
    double baseline,
  ) {
    final dpr = _devicePixelRatio;
    final thickness = max(1, (_cellSize.height * dpr / 16).round()) / dpr;
    final top = min(
      ((baseline + thickness) * dpr).roundToDouble() / dpr,
      _cellSize.height - thickness,
    );
    canvas.drawRect(
      Rect.fromLTWH(offset.dx, offset.dy + top, _cellSize.width * cols, thickness),
      _linePaint..color = color,
    );
  }

  @pragma('vm:prefer-inline')
  void paintCell(Canvas canvas, Offset offset, CellData cellData) {
    paintCellBackground(canvas, offset, cellData);
    paintCellForeground(canvas, offset, cellData);
  }

  /// Paints the character in the cell represented by [cellData] to [canvas] at
  /// [offset].
  @pragma('vm:prefer-inline')
  void paintCellForeground(Canvas canvas, Offset offset, CellData cellData) {
    final charCode = cellData.content & CellContent.codepointMask;
    if (charCode == 0) return;

    if (charCode >= BoxDrawing.first &&
        charCode <= BoxDrawing.last &&
        cellData.content >> CellContent.widthShift != 2 &&
        BoxDrawing.paint(
          canvas,
          offset,
          _cellSize,
          charCode,
          _foregroundColorOf(cellData),
          _devicePixelRatio,
        )) {
      return;
    }

    final cacheKey = cellData.getHash() ^ _textScaler.hashCode;
    var paragraph = _paragraphCache.getLayoutFromCache(cacheKey);

    if (paragraph == null) {
      final cellFlags = cellData.flags;

      final color = _foregroundColorOf(cellData);

      final style = _textStyle.toTextStyle(
        color: color,
        bold: cellFlags & CellFlags.bold != 0,
        italic: cellFlags & CellFlags.italic != 0,
      );

      paragraph = _paragraphCache.performAndCacheLayout(
        String.fromCharCode(charCode),
        style,
        _textScaler,
        cacheKey,
      );
    }

    if (cellData.flags & CellFlags.underline != 0) {
      _paintUnderline(canvas, offset, cellData, paragraph.alphabeticBaseline);
    }

    canvas.drawParagraph(paragraph, offset);
  }

  /// Underlines a cell edge to edge.
  ///
  /// The font's own underline is only as wide as the glyph's advance (and is
  /// missing under a lone space), so with the cell snapped to whole pixels it
  /// came out as a dashed line. A rectangle across the cell is continuous.
  void _paintUnderline(
    Canvas canvas,
    Offset offset,
    CellData cellData,
    double baseline,
  ) {
    final dpr = _devicePixelRatio;
    final thickness = max(1, (_cellSize.height * dpr / 16).round()) / dpr;
    final top = min(
      ((baseline + thickness) * dpr).roundToDouble() / dpr,
      _cellSize.height - thickness,
    );
    final widthScale = cellData.content >> CellContent.widthShift == 2 ? 2 : 1;
    canvas.drawRect(
      Rect.fromLTWH(
        offset.dx,
        offset.dy + top,
        _cellSize.width * widthScale,
        thickness,
      ),
      _linePaint..color = _foregroundColorOf(cellData),
    );
  }

  /// The color the glyph of [cellData] is drawn with.
  @pragma('vm:prefer-inline')
  Color _foregroundColorOf(CellData cellData) {
    var color = cellData.flags & CellFlags.inverse == 0
        ? resolveForegroundColor(cellData.foreground)
        : resolveBackgroundColor(cellData.background);

    if (cellData.flags & CellFlags.faint != 0) {
      color = color.withValues(alpha: 0.5);
    }

    return color;
  }

  /// Paints the background of a cell represented by [cellData] to [canvas] at
  /// [offset].
  @pragma('vm:prefer-inline')
  void paintCellBackground(Canvas canvas, Offset offset, CellData cellData) {
    late Color color;
    final colorType = cellData.background & CellColor.typeMask;

    if (cellData.flags & CellFlags.inverse != 0) {
      color = resolveForegroundColor(cellData.foreground);
    } else if (colorType == CellColor.normal) {
      return;
    } else {
      color = resolveBackgroundColor(cellData.background);
    }

    // Cells sit on whole device pixels, so neighbours tile without the 1 px
    // overdraw (which bled into the next cell) and without soft AA edges.
    _bgPaint.color = color;
    final doubleWidth = cellData.content >> CellContent.widthShift == 2;
    final widthScale = doubleWidth ? 2 : 1;
    final size = Size(_cellSize.width * widthScale, _cellSize.height);
    canvas.drawRect(offset & size, _bgPaint);
  }

  /// Get the effective foreground color for a cell from information encoded in
  /// [cellColor].
  @pragma('vm:prefer-inline')
  Color resolveForegroundColor(int cellColor) {
    final colorType = cellColor & CellColor.typeMask;
    final colorValue = cellColor & CellColor.valueMask;

    switch (colorType) {
      case CellColor.normal:
        return _theme.foreground;
      case CellColor.named:
      case CellColor.palette:
        return _colorPalette[colorValue];
      case CellColor.rgb:
      default:
        return Color(colorValue | 0xFF000000);
    }
  }

  /// Get the effective background color for a cell from information encoded in
  /// [cellColor].
  @pragma('vm:prefer-inline')
  Color resolveBackgroundColor(int cellColor) {
    final colorType = cellColor & CellColor.typeMask;
    final colorValue = cellColor & CellColor.valueMask;

    switch (colorType) {
      case CellColor.normal:
        return _theme.background;
      case CellColor.named:
      case CellColor.palette:
        return _colorPalette[colorValue];
      case CellColor.rgb:
      default:
        return Color(colorValue | 0xFF000000);
    }
  }
}
