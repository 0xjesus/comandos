import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

const _kDefaultFontSize = 13.0;

const _kDefaultHeight = 1.2;

const _kDefaultFontFamily = 'monospace';

const _kDefaultFontFamilyFallback = [
  'Menlo',
  'Monaco',
  'Consolas',
  'Liberation Mono',
  'Courier New',
  'Noto Sans Mono CJK SC',
  'Noto Sans Mono CJK TC',
  'Noto Sans Mono CJK KR',
  'Noto Sans Mono CJK JP',
  'Noto Sans Mono CJK HK',
  'Noto Color Emoji',
  'Noto Sans Symbols',
  'monospace',
  'sans-serif',
];

class TerminalStyle {
  const TerminalStyle({
    this.fontSize = _kDefaultFontSize,
    this.height = _kDefaultHeight,
    this.fontFamily = _kDefaultFontFamily,
    this.fontFamilyFallback = _kDefaultFontFamilyFallback,
    this.fontFeatures,
  });

  factory TerminalStyle.fromTextStyle(TextStyle textStyle) {
    return TerminalStyle(
      fontSize: textStyle.fontSize ?? _kDefaultFontSize,
      height: textStyle.height ?? _kDefaultHeight,
      fontFamily: textStyle.fontFamily ??
          textStyle.fontFamilyFallback?.first ??
          _kDefaultFontFamily,
      fontFamilyFallback:
          textStyle.fontFamilyFallback ?? _kDefaultFontFamilyFallback,
      fontFeatures: textStyle.fontFeatures,
    );
  }

  final double fontSize;

  final double height;

  final String fontFamily;

  final List<String> fontFamilyFallback;

  final List<FontFeature>? fontFeatures;

  /// True when OpenType ligatures (`liga` / `calt`) are explicitly enabled.
  bool get hasLigatures {
    final features = fontFeatures;
    if (features == null || features.isEmpty) return false;
    for (final f in features) {
      if ((f.feature == 'liga' || f.feature == 'calt') && f.value > 0) {
        return true;
      }
    }
    return false;
  }

  TextStyle toTextStyle({
    Color? color,
    Color? backgroundColor,
    bool bold = false,
    bool italic = false,
    bool underline = false,
    double? letterSpacing,
  }) {
    return TextStyle(
      fontSize: fontSize,
      height: height,
      fontFamily: fontFamily,
      fontFamilyFallback: fontFamilyFallback,
      fontFeatures: fontFeatures,
      letterSpacing: letterSpacing,
      color: color,
      backgroundColor: backgroundColor,
      fontWeight: bold ? FontWeight.bold : FontWeight.normal,
      fontStyle: italic ? FontStyle.italic : FontStyle.normal,
      decoration: underline ? TextDecoration.underline : TextDecoration.none,
    );
  }

  TerminalStyle copyWith({
    double? fontSize,
    double? height,
    String? fontFamily,
    List<String>? fontFamilyFallback,
    List<FontFeature>? fontFeatures,
  }) {
    return TerminalStyle(
      fontSize: fontSize ?? this.fontSize,
      height: height ?? this.height,
      fontFamily: fontFamily ?? this.fontFamily,
      fontFamilyFallback: fontFamilyFallback ?? this.fontFamilyFallback,
      fontFeatures: fontFeatures ?? this.fontFeatures,
    );
  }

  // Value equality: the view compares styles to decide whether to re-measure
  // the cell and drop its glyph cache, and callers build a new instance on
  // every rebuild.
  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        other is TerminalStyle &&
            other.fontSize == fontSize &&
            other.height == height &&
            other.fontFamily == fontFamily &&
            listEquals(other.fontFamilyFallback, fontFamilyFallback) &&
            listEquals(other.fontFeatures, fontFeatures);
  }

  @override
  int get hashCode => Object.hash(
        fontSize,
        height,
        fontFamily,
        Object.hashAll(fontFamilyFallback),
        fontFeatures == null ? null : Object.hashAll(fontFeatures!),
      );
}
