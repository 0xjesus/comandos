import 'dart:ui';

import 'package:flutter/painting.dart';
import 'package:xterm/src/ui/terminal_text_style.dart';

Size calcCharSize(TerminalStyle style, TextScaler textScaler) {
  const test = 'mmmmmmmmmm';

  final textStyle = style.toTextStyle();
  final builder = ParagraphBuilder(textStyle.getParagraphStyle());
  builder.pushStyle(textStyle.getTextStyle(textScaler: textScaler));
  builder.addText(test);

  final paragraph = builder.build();
  paragraph.layout(ParagraphConstraints(width: double.infinity));

  final result = Size(
    paragraph.maxIntrinsicWidth / test.length,
    paragraph.height,
  );
  paragraph.dispose();
  return result;
}

/// Rounds a measured terminal cell to whole device pixels.
///
/// A fractional cell (7.56 x 18.63 px) puts every column on a different
/// sub-pixel and makes rows alternate between two heights, which reads as
/// soft text and broken box-drawing. Everything that turns pixels into cells
/// (painter, layout, hit testing, overlays drawn by the host app) must go
/// through this one function so they all agree.
Size snapCellSizeToDevicePixels(Size cell, double devicePixelRatio) {
  final dpr = devicePixelRatio.isFinite && devicePixelRatio > 0
      ? devicePixelRatio
      : 1.0;
  double snap(double logical) {
    final px = (logical * dpr).round();
    return (px < 1 ? 1 : px) / dpr;
  }

  return Size(snap(cell.width), snap(cell.height));
}
