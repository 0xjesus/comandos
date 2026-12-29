import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:xterm/xterm.dart';

import '../core/util/atomic_json_file.dart';
import 'theme.dart';

/// Visual treatment matching `crates/comandos-web-view/src/theme_meta.json`.
enum PaletteTreatment {
  solid('solid', 'Sólido'),
  glass('glass', 'Cristal'),
  neon('neon', 'Neón'),
  contrast('contrast', 'Contraste');

  const PaletteTreatment(this.id, this.label);
  final String id;
  final String label;

  static PaletteTreatment parse(Object? raw) {
    if (raw is String) {
      for (final PaletteTreatment t in values) {
        if (t.id == raw) return t;
      }
    }
    return PaletteTreatment.solid;
  }
}

/// Interactive button styling matching ComandOS web preferences.
enum DesktopButtonStyle {
  sutil('sutil', 'Sutil'),
  arcade('arcade', 'Arcade'),
  tecla('tecla', 'Tecla'),
  pixel('pixel', 'Pixel'),
  consola('consola', 'Consola');

  const DesktopButtonStyle(this.id, this.label);
  final String id;
  final String label;

  static DesktopButtonStyle parse(Object? raw) {
    if (raw is String) {
      for (final DesktopButtonStyle s in values) {
        if (s.id == raw) return s;
      }
    }
    return DesktopButtonStyle.sutil;
  }
}

/// Terminal cursor shape matching `prefs.termCursor` / Settings Tab 3.
enum DesktopCursorStyle {
  block('block', 'Bloque'),
  ibeam('ibeam', 'Barra'),
  underline('underline', 'Subrayado');

  const DesktopCursorStyle(this.id, this.label);
  final String id;
  final String label;

  static DesktopCursorStyle parse(Object? raw) {
    if (raw is String) {
      for (final DesktopCursorStyle c in values) {
        if (c.id == raw) return c;
      }
    }
    return DesktopCursorStyle.block;
  }
}

/// Persisted terminal typography & chrome preferences shared between Settings Tab 3
/// and [NativeTerminalPane].
@immutable
class DesktopTerminalPrefs {
  const DesktopTerminalPrefs({
    this.fontFamily = Orbita.mono,
    this.fontSize = defaultFontSize,
    this.cursorStyle = DesktopCursorStyle.block,
    this.cursorBlink = false,
    this.ligatures = true,
    this.padding = 8,
    this.opacity = 1.0,
  });

  static const double defaultFontSize = 13.5;
  static const double zoomStep = 2.0;
  static const int maxZoomSteps = 4;
  static const List<double> zoomScale = <double>[13.5, 15.5, 17.5, 19.5, 21.5];

  /// Accessibility zoom level (`0` = default 13.5 px, `1..4` = up to 21.5 px).
  int get zoomLevel {
    if (fontSize <= defaultFontSize + 0.25) return 0;
    return ((fontSize - defaultFontSize) / zoomStep).round().clamp(1, maxZoomSteps);
  }

  /// Next larger accessible font size (4 clicks from default, 5th click wraps to default).
  double nextZoomUp({bool wrapToDefault = true}) {
    final int cur = zoomLevel;
    if (cur >= maxZoomSteps) {
      return wrapToDefault ? defaultFontSize : zoomScale.last;
    }
    return zoomScale[cur + 1];
  }

  /// Previous smaller accessible font size.
  double nextZoomDown() {
    final int cur = zoomLevel;
    if (cur > 0) return zoomScale[cur - 1];
    return (fontSize - 1.0).clamp(8.0, 28.0);
  }

  final String fontFamily;
  final double fontSize;
  final DesktopCursorStyle cursorStyle;
  final bool cursorBlink;
  final bool ligatures;
  final double padding;
  final double opacity;

  DesktopTerminalPrefs copyWith({
    String? fontFamily,
    double? fontSize,
    DesktopCursorStyle? cursorStyle,
    bool? cursorBlink,
    bool? ligatures,
    double? padding,
    double? opacity,
  }) =>
      DesktopTerminalPrefs(
        fontFamily: fontFamily ?? this.fontFamily,
        fontSize: (fontSize ?? this.fontSize).clamp(8.0, 28.0),
        cursorStyle: cursorStyle ?? this.cursorStyle,
        cursorBlink: cursorBlink ?? this.cursorBlink,
        ligatures: ligatures ?? this.ligatures,
        padding: (padding ?? this.padding).clamp(0.0, 40.0),
        opacity: (opacity ?? this.opacity).clamp(0.3, 1.0),
      );

  factory DesktopTerminalPrefs.fromJson(Map<String, Object?> m) {
    double numOr(Object? v, double fallback) => v is num && v.isFinite ? v.toDouble() : fallback;
    final Object? rawFont = m['font_family'] ?? m['termFont'] ?? m['fontFamily'];
    final double rawOpacity = numOr(m['terminal_opacity'] ?? m['termOpacity'] ?? m['opacity'], 100);
    final Object? rawBlink = m['cursor_blink'] ?? m['termBlink'] ?? m['cursorBlink'];
    final Object? rawLig = m['ligatures'] ?? m['termLigatures'];
    return DesktopTerminalPrefs(
      fontFamily: rawFont is String && rawFont.trim().isNotEmpty ? rawFont.trim() : Orbita.mono,
      fontSize: numOr(m['font_size'] ?? m['termSize'] ?? m['fontSize'], 13.5).clamp(8.0, 28.0),
      cursorStyle: DesktopCursorStyle.parse(m['cursor_shape'] ?? m['termCursor'] ?? m['cursorStyle']),
      cursorBlink: rawBlink == true,
      ligatures: rawLig != false,
      padding: numOr(m['terminal_padding'] ?? m['termPadding'] ?? m['padding'], 8).clamp(0.0, 40.0),
      opacity: (rawOpacity > 1.0 ? rawOpacity / 100.0 : rawOpacity).clamp(0.3, 1.0),
    );
  }

  /// Serializes using exact live `cc-dash` `/prefs-set` snake_case keys.
  Map<String, Object?> toJson() {
    final double snapped = (fontSize.clamp(8.0, 28.0) * 2).round() / 2.0;
    return <String, Object?>{
      'font_family': fontFamily,
      'font_size': snapped == snapped.roundToDouble() ? snapped.round() : snapped,
      'cursor_shape': cursorStyle.id,
      'cursor_blink': cursorBlink,
      'ligatures': ligatures,
      'terminal_padding': padding.round().clamp(0, 40),
      'terminal_opacity': (opacity * 100).round().clamp(30, 100),
    };
  }

  @override
  bool operator ==(Object other) =>
      other is DesktopTerminalPrefs &&
      other.fontFamily == fontFamily &&
      other.fontSize == fontSize &&
      other.cursorStyle == cursorStyle &&
      other.cursorBlink == cursorBlink &&
      other.ligatures == ligatures &&
      other.padding == padding &&
      other.opacity == opacity;

  @override
  int get hashCode => Object.hash(fontFamily, fontSize, cursorStyle, cursorBlink, ligatures, padding, opacity);
}

// ============================================================================
// WCAG CONTRAST HELPERS (used by Wave 2 Theme Editor & palette validation)
// ============================================================================

double _linearizeChannel(double c) => c <= 0.03928 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4).toDouble();

/// WCAG 2.1 relative luminance in `[0.0, 1.0]`.
double wcagRelativeLuminance(Color color) {
  final double r = _linearizeChannel(color.r);
  final double g = _linearizeChannel(color.g);
  final double b = _linearizeChannel(color.b);
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

/// WCAG 2.1 contrast ratio in `[1.0, 21.0]`.
double wcagContrastRatio(Color a, Color b) {
  final double l1 = wcagRelativeLuminance(a);
  final double l2 = wcagRelativeLuminance(b);
  final double hi = math.max(l1, l2);
  final double lo = math.min(l1, l2);
  return (hi + 0.05) / (lo + 0.05);
}

/// Human badge for a WCAG contrast ratio: `AAA` (>=7.0), `AA` (>=4.5),
/// `AA Grande` (>=3.0), or `Bajo` (<3.0).
String wcagBadge(double ratio) {
  if (ratio >= 7.0) return 'AAA';
  if (ratio >= 4.5) return 'AA';
  if (ratio >= 3.0) return 'AA Grande';
  return 'Bajo';
}

/// Formats a [Color] as `#RRGGBB` uppercase.
String colorToHex(Color c) {
  final int r = (c.r * 255.0).round().clamp(0, 255);
  final int g = (c.g * 255.0).round().clamp(0, 255);
  final int b = (c.b * 255.0).round().clamp(0, 255);
  return '#${r.toRadixString(16).padLeft(2, '0')}${g.toRadixString(16).padLeft(2, '0')}${b.toRadixString(16).padLeft(2, '0')}'
      .toUpperCase();
}

/// Parses `#RGB` or `#RRGGBB` or `#AARRGGBB` into [Color], or returns null.
Color? tryParseHexColor(Object? raw) {
  if (raw is! String) return null;
  final String s = raw.trim();
  if (!s.startsWith('#')) return null;
  final String hex = s.substring(1);
  if (hex.length == 3) {
    final String expanded = '${hex[0]}${hex[0]}${hex[1]}${hex[1]}${hex[2]}${hex[2]}';
    final int? v = int.tryParse(expanded, radix: 16);
    return v == null ? null : Color(0xFF000000 | v);
  }
  if (hex.length == 6) {
    final int? v = int.tryParse(hex, radix: 16);
    return v == null ? null : Color(0xFF000000 | v);
  }
  if (hex.length == 8) {
    final int? v = int.tryParse(hex, radix: 16);
    return v == null ? null : Color(v);
  }
  return null;
}

/// One of the 9 built-in ComandOS Desktop palettes ("paletitas"):
/// Noche Órbita, Día Mineral, Cálido Ámbar, Termius, Bruno Grafito,
/// Super Glass, Neón, Contraste, Ubuntu Terminal — plus custom user themes (`u-*`).
@immutable
class DesktopPalette extends ThemeExtension<DesktopPalette> {
  const DesktopPalette({
    required this.id,
    required this.label,
    required this.desc,
    required this.brightness,
    required this.treatment,
    required this.bg,
    required this.bar,
    required this.panel,
    required this.panel2,
    required this.line,
    required this.line2,
    required this.text,
    required this.dim,
    required this.faint,
    required this.brand,
    required this.onBrand,
    required this.waiting,
    required this.done,
    required this.working,
    required this.err,
    required this.glow,
    required this.code,
    required this.swatches,
    this.termFg,
    this.termCursor,
    this.ansiPalette,
    this.baseId,
    this.isCustom = false,
  });

  final String id;
  final String label;
  final String desc;
  final Brightness brightness;
  final PaletteTreatment treatment;

  final Color bg;
  final Color bar;
  final Color panel;
  final Color panel2;
  final Color line;
  final Color line2;
  final Color text;
  final Color dim;
  final Color faint;
  final Color brand;
  final Color onBrand;
  final Color waiting;
  final Color done;
  final Color working;
  final Color err;
  final Color glow;
  final Color code;
  final List<Color> swatches;

  /// Optional overrides for custom user themes (`u-*`) and Ubuntu Tango terminal ANSI.
  final Color? termFg;
  final Color? termCursor;
  final List<Color>? ansiPalette;
  final String? baseId;
  final bool isCustom;

  bool get isLight => brightness == Brightness.light;
  bool get isGlass => treatment == PaletteTreatment.glass;
  bool get isNeon => treatment == PaletteTreatment.neon;
  bool get isContrast => treatment == PaletteTreatment.contrast;

  static const DesktopPalette noche = DesktopPalette(
    id: 'noche',
    label: 'Noche',
    desc: 'navy profundo · foco',
    brightness: Brightness.dark,
    treatment: PaletteTreatment.solid,
    bg: Color(0xFF0A0D13),
    bar: Color(0xFF0D1119),
    panel: Color(0xFF121722),
    panel2: Color(0xFF161C29),
    line: Color(0xFF222A3A),
    line2: Color(0xFF2E3852),
    text: Color(0xFFEAF0FB),
    dim: Color(0xFF9AA6BF),
    faint: Color(0xFF7A86A0),
    brand: Color(0xFF8B7CFF),
    onBrand: Color(0xFF080B11),
    waiting: Color(0xFFFFAE1A),
    done: Color(0xFF2EE59D),
    working: Color(0xFF7AA5FF),
    err: Color(0xFFFF7580),
    glow: Color(0xFF141B2E),
    code: Color(0xFFA3C0FF),
    swatches: <Color>[Color(0xFF0A0D13), Color(0xFF121722), Color(0xFF8B7CFF)],
  );

  static const DesktopPalette dia = DesktopPalette(
    id: 'dia',
    label: 'Día Mineral',
    desc: 'slate descansado · contraste',
    brightness: Brightness.light,
    treatment: PaletteTreatment.solid,
    bg: Color(0xFFDCE4EC),
    bar: Color(0xFFE6ECF2),
    panel: Color(0xFFF1F4F7),
    panel2: Color(0xFFE2E9F0),
    line: Color(0xFF98A6B6),
    line2: Color(0xFF56687D),
    text: Color(0xFF17202B),
    dim: Color(0xFF3E4D61),
    faint: Color(0xFF4E6078),
    brand: Color(0xFF1D55C7),
    onBrand: Color(0xFFFFFFFF),
    waiting: Color(0xFF774A00),
    done: Color(0xFF126642),
    working: Color(0xFF1D55C7),
    err: Color(0xFFA81E32),
    glow: Color(0xFF96A8BC),
    code: Color(0xFF1749AD),
    swatches: <Color>[Color(0xFFDCE4EC), Color(0xFFF1F4F7), Color(0xFF1D55C7)],
  );

  static const DesktopPalette calido = DesktopPalette(
    id: 'calido',
    label: 'Cálido',
    desc: 'baja luz azul · sesiones largas',
    brightness: Brightness.dark,
    treatment: PaletteTreatment.solid,
    bg: Color(0xFF161009),
    bar: Color(0xFF1B140C),
    panel: Color(0xFF1F1811),
    panel2: Color(0xFF261D14),
    line: Color(0xFF36291A),
    line2: Color(0xFF4A3823),
    text: Color(0xFFF2E5D0),
    dim: Color(0xFFBCA98C),
    faint: Color(0xFF968668),
    brand: Color(0xFFE0A458),
    onBrand: Color(0xFF201308),
    waiting: Color(0xFFFFB454),
    done: Color(0xFF8FD48A),
    working: Color(0xFF89A7E0),
    err: Color(0xFFFF7F78),
    glow: Color(0xFF241A0F),
    code: Color(0xFFE5C68F),
    swatches: <Color>[Color(0xFF161009), Color(0xFF261D14), Color(0xFFE0A458)],
  );

  static const DesktopPalette termius = DesktopPalette(
    id: 'termius',
    label: 'Termius',
    desc: 'teal profundo · terminal',
    brightness: Brightness.dark,
    treatment: PaletteTreatment.solid,
    bg: Color(0xFF0E1620),
    bar: Color(0xFF0B131C),
    panel: Color(0xFF141E2A),
    panel2: Color(0xFF182432),
    line: Color(0xFF1C2733),
    line2: Color(0xFF25384F),
    text: Color(0xFFD6E0EA),
    dim: Color(0xFF8FA0B4),
    faint: Color(0xFF7688A0),
    brand: Color(0xFF4CE07A),
    onBrand: Color(0xFF07160E),
    waiting: Color(0xFFFFAE1A),
    done: Color(0xFF4CE07A),
    working: Color(0xFF7DB4E6),
    err: Color(0xFFFF7580),
    glow: Color(0xFF0B131C),
    code: Color(0xFF7DB4E6),
    swatches: <Color>[Color(0xFF0E1620), Color(0xFF182432), Color(0xFF4CE07A)],
  );

  static const DesktopPalette bruno = DesktopPalette(
    id: 'bruno',
    label: 'Bruno',
    desc: 'carbón · oro',
    brightness: Brightness.dark,
    treatment: PaletteTreatment.solid,
    bg: Color(0xFF1A1A1A),
    bar: Color(0xFF161616),
    panel: Color(0xFF222224),
    panel2: Color(0xFF26292B),
    line: Color(0xFF333333),
    line2: Color(0xFF444444),
    text: Color(0xFFCCCCCC),
    dim: Color(0xFFAAAAAA),
    faint: Color(0xFF999999),
    brand: Color(0xFFE4AE49),
    onBrand: Color(0xFF17120A),
    waiting: Color(0xFFD08770),
    done: Color(0xFFA3BE8C),
    working: Color(0xFF81A1C1),
    err: Color(0xFFD9828A),
    glow: Color(0xFF1A1A1A),
    code: Color(0xFF8BC2F9),
    swatches: <Color>[Color(0xFF1A1A1A), Color(0xFF26292B), Color(0xFFE4AE49)],
  );

  static const DesktopPalette superglass = DesktopPalette(
    id: 'superglass',
    label: 'Superglass',
    desc: 'aurora · chrome esmerilado',
    brightness: Brightness.dark,
    treatment: PaletteTreatment.glass,
    bg: Color(0xFF080B19),
    bar: Color(0xCC12162E),
    panel: Color(0xFF171B36),
    panel2: Color(0xFF202749),
    line: Color(0xFF34416C),
    line2: Color(0xFF53679A),
    text: Color(0xFFF2F5FF),
    dim: Color(0xFFB7C3E8),
    faint: Color(0xFF8291BD),
    brand: Color(0xFF72E6FF),
    onBrand: Color(0xFF061119),
    waiting: Color(0xFFFFC66D),
    done: Color(0xFF70F0B4),
    working: Color(0xFF8EA7FF),
    err: Color(0xFFFF7FAD),
    glow: Color(0xFF352C78),
    code: Color(0xFF9EDFFF),
    swatches: <Color>[Color(0xFF080B19), Color(0xFF202749), Color(0xFF72E6FF)],
  );

  static const DesktopPalette neon = DesktopPalette(
    id: 'neon',
    label: 'Neon',
    desc: 'carbono · cyan · magenta',
    brightness: Brightness.dark,
    treatment: PaletteTreatment.neon,
    bg: Color(0xFF07080D),
    bar: Color(0xFF0B0D14),
    panel: Color(0xFF11131B),
    panel2: Color(0xFF181B27),
    line: Color(0xFF33384B),
    line2: Color(0xFF596079),
    text: Color(0xFFF7F7FC),
    dim: Color(0xFFB7B8CA),
    faint: Color(0xFF85879F),
    brand: Color(0xFF28E7F2),
    onBrand: Color(0xFF041214),
    waiting: Color(0xFFFFD166),
    done: Color(0xFF53F2A7),
    working: Color(0xFFBC7CFF),
    err: Color(0xFFFF5FA2),
    glow: Color(0xFF2B103F),
    code: Color(0xFF7BF6FF),
    swatches: <Color>[Color(0xFF07080D), Color(0xFF181B27), Color(0xFF28E7F2)],
  );

  static const DesktopPalette contraste = DesktopPalette(
    id: 'contraste',
    label: 'Contraste',
    desc: 'límites fuertes · cero blur',
    brightness: Brightness.dark,
    treatment: PaletteTreatment.contrast,
    bg: Color(0xFF000000),
    bar: Color(0xFF000000),
    panel: Color(0xFF0B0B0B),
    panel2: Color(0xFF171717),
    line: Color(0xFF8A8A8A),
    line2: Color(0xFFFFFFFF),
    text: Color(0xFFFFFFFF),
    dim: Color(0xFFE0E0E0),
    faint: Color(0xFFB8B8B8),
    brand: Color(0xFF59B0FF),
    onBrand: Color(0xFF000000),
    waiting: Color(0xFFFFD43B),
    done: Color(0xFF5CFF9A),
    working: Color(0xFF79B8FF),
    err: Color(0xFFFF7B85),
    glow: Color(0xFF000000),
    code: Color(0xFF8CC8FF),
    swatches: <Color>[Color(0xFF000000), Color(0xFF171717), Color(0xFF59B0FF)],
  );

  /// 9th built-in theme: Ubuntu Terminal (`index_page.css` + `theme_meta.json`).
  static const DesktopPalette ubuntu = DesktopPalette(
    id: 'ubuntu',
    label: 'Ubuntu Terminal',
    desc: 'berenjena Ptyxis · Tango · naranja',
    brightness: Brightness.dark,
    treatment: PaletteTreatment.solid,
    bg: Color(0xFF300A24),
    bar: Color(0xFF28081E),
    panel: Color(0xFF3C1531),
    panel2: Color(0xFF48193C),
    line: Color(0xFF5C2A4F),
    line2: Color(0xFF7A4069),
    text: Color(0xFFFFFFFF),
    dim: Color(0xFFE8DCE4),
    faint: Color(0xFFBBA5B5),
    brand: Color(0xFFF36430),
    onBrand: Color(0xFF1E0D08),
    waiting: Color(0xFFFCE94F),
    done: Color(0xFF8AE234),
    working: Color(0xFF729FCF),
    err: Color(0xFFFF6B6B),
    glow: Color(0xFF4A1240),
    code: Color(0xFF34E2E2),
    swatches: <Color>[Color(0xFF300A24), Color(0xFF48193C), Color(0xFFE95420)],
    ansiPalette: <Color>[
      Color(0xFF2E3436),
      Color(0xFFCC0000),
      Color(0xFF4E9A06),
      Color(0xFFC4A000),
      Color(0xFF3465A4),
      Color(0xFF75507B),
      Color(0xFF06989A),
      Color(0xFFD3D7CF),
      Color(0xFF555753),
      Color(0xFFEF2929),
      Color(0xFF8AE234),
      Color(0xFFFCE94F),
      Color(0xFF729FCF),
      Color(0xFFAD7FA8),
      Color(0xFF34E2E2),
      Color(0xFFEEEEEC),
    ],
  );

  static const List<DesktopPalette> all = <DesktopPalette>[
    noche,
    dia,
    calido,
    termius,
    bruno,
    superglass,
    neon,
    contraste,
    ubuntu,
  ];

  static DesktopPalette byId(String? id, {Map<String, DesktopPalette>? custom}) {
    if (id != null && custom != null && custom.containsKey(id)) {
      return custom[id]!;
    }
    for (final DesktopPalette p in all) {
      if (p.id == id) return p;
    }
    return noche;
  }

  /// Builds a custom user theme (`u-*`) from server `/prefs` JSON
  /// (supports both canonical nested `colors: {...}` from `user_themes.rs` and flat keys).
  static DesktopPalette? fromUserJson(String id, Map<String, Object?> raw) {
    final Map<String, Object?> c =
        raw['colors'] is Map ? (raw['colors']! as Map).cast<String, Object?>() : raw;
    final DesktopPalette basePal = byId(raw['base'] is String ? raw['base']! as String : null);
    final Color bg = tryParseHexColor(c['bg']) ?? basePal.bg;
    final Color panel = tryParseHexColor(c['panel']) ?? Color.lerp(bg, Colors.white, 0.06)!;
    final Color panel2 = tryParseHexColor(c['panel2']) ?? Color.lerp(panel, Colors.white, 0.05)!;
    final Color line = tryParseHexColor(c['line']) ?? Color.lerp(panel2, Colors.white, 0.12)!;
    final Color line2 = tryParseHexColor(c['line2']) ?? Color.lerp(line, Colors.white, 0.14)!;
    final bool isLight = raw['scheme'] == 'light' || wcagRelativeLuminance(bg) > 0.45;
    final Color text = tryParseHexColor(c['text']) ?? (isLight ? dia.text : basePal.text);
    final Color dim = tryParseHexColor(c['dim']) ?? Color.lerp(text, bg, 0.32)!;
    final Color faint = tryParseHexColor(c['faint']) ?? Color.lerp(text, bg, 0.55)!;
    final Color brand = tryParseHexColor(c['brand']) ?? basePal.brand;
    final Color onBrand = tryParseHexColor(c['onBrand'] ?? c['on_brand'] ?? raw['onBrand']) ??
        (wcagRelativeLuminance(brand) > 0.4 ? const Color(0xFF080B11) : Colors.white);
    final Color waiting = tryParseHexColor(c['waiting'] ?? raw['waiting']) ?? basePal.waiting;
    final Color done = tryParseHexColor(c['done'] ?? raw['done']) ?? basePal.done;
    final Color working = tryParseHexColor(c['working'] ?? raw['working']) ?? basePal.working;
    final Color err = tryParseHexColor(c['err'] ?? raw['err']) ?? basePal.err;
    final Color glow = tryParseHexColor(c['glow'] ?? raw['glow']) ?? panel;
    final Color code = tryParseHexColor(c['code'] ?? raw['code']) ?? working;
    final Color? fg = tryParseHexColor(c['fg']);
    final Color? cursor = tryParseHexColor(c['cursor']);
    List<Color>? ansi;
    if (c['pal'] is List && (c['pal'] as List<Object?>).length >= 16) {
      final List<Color> parsed = <Color>[];
      for (final Object? item in (c['pal'] as List<Object?>).take(16)) {
        final Color? col = tryParseHexColor(item);
        if (col != null) parsed.add(col);
      }
      if (parsed.length == 16) ansi = parsed;
    } else if (c.containsKey('pal0')) {
      final List<Color> parsed = <Color>[];
      for (int i = 0; i < 16; i++) {
        final Color? col = tryParseHexColor(c['pal$i']);
        if (col != null) parsed.add(col);
      }
      if (parsed.length == 16) ansi = parsed;
    }
    return DesktopPalette(
      id: id,
      label: (raw['label'] ?? raw['name']) is String && ((raw['label'] ?? raw['name']) as String).trim().isNotEmpty
          ? ((raw['label'] ?? raw['name']) as String).trim()
          : id,
      desc: raw['desc'] is String ? raw['desc'] as String : 'tema personalizado',
      brightness: isLight ? Brightness.light : Brightness.dark,
      treatment: PaletteTreatment.parse(raw['treatment']),
      bg: bg,
      bar: tryParseHexColor(c['bar']) ?? Color.lerp(bg, panel, 0.45)!,
      panel: panel,
      panel2: panel2,
      line: line,
      line2: line2,
      text: text,
      dim: dim,
      faint: faint,
      brand: brand,
      onBrand: onBrand,
      waiting: waiting,
      done: done,
      working: working,
      err: err,
      glow: glow,
      code: code,
      swatches: <Color>[bg, panel2, brand],
      termFg: fg,
      termCursor: cursor,
      ansiPalette: ansi,
      baseId: basePal.id,
      isCustom: true,
    );
  }

  /// Serializes this palette in the canonical `crates/comandos-web-view/src/user_themes.rs`
  /// `user_theme` schema accepted by `POST /prefs-set`.
  Map<String, Object?> toUserJson({
    DesktopButtonStyle buttonStyle = DesktopButtonStyle.sutil,
    String? base,
  }) {
    final String resolvedBase = base ?? baseId ?? (isCustom ? 'noche' : id);
    final TerminalTheme tt = toTerminalTheme();
    final List<Color> pal16 = (ansiPalette != null && ansiPalette!.length == 16)
        ? ansiPalette!
        : <Color>[
            tt.black,
            tt.red,
            tt.green,
            tt.yellow,
            tt.blue,
            tt.magenta,
            tt.cyan,
            tt.white,
            tt.brightBlack,
            tt.brightRed,
            tt.brightGreen,
            tt.brightYellow,
            tt.brightBlue,
            tt.brightMagenta,
            tt.brightCyan,
            tt.brightWhite,
          ];
    return <String, Object?>{
      'id': id,
      'label': label,
      'base': resolvedBase,
      'treatment': treatment.id,
      'button_style': buttonStyle.id,
      'colors': <String, Object?>{
        'bg': colorToHex(bg),
        'bar': colorToHex(bar),
        'panel': colorToHex(panel),
        'panel2': colorToHex(panel2),
        'line': colorToHex(line),
        'line2': colorToHex(line2),
        'text': colorToHex(text),
        'dim': colorToHex(dim),
        'faint': colorToHex(faint),
        'brand': colorToHex(brand),
        'fg': colorToHex(termFg ?? text),
        'cursor': colorToHex(termCursor ?? brand),
        'pal': <String>[for (final Color c in pal16) colorToHex(c)],
      },
    };
  }

  static DesktopPalette of(BuildContext context) =>
      Theme.of(context).extension<DesktopPalette>() ?? DesktopPaletteController.instance.value;

  ThemeData toThemeData() {
    final ColorScheme scheme = ColorScheme(
      brightness: brightness,
      primary: brand,
      onPrimary: onBrand,
      secondary: working,
      onSecondary: onBrand,
      error: err,
      onError: onBrand,
      surface: bg,
      onSurface: text,
      surfaceContainerLowest: bg,
      surfaceContainerLow: bar,
      surfaceContainer: panel,
      surfaceContainerHigh: panel2,
      surfaceContainerHighest: line,
      onSurfaceVariant: dim,
      outline: line2,
      outlineVariant: line,
    );
    final ThemeData base = ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      brightness: brightness,
      fontFamily: Orbita.sans,
      scaffoldBackgroundColor: bg,
      canvasColor: bg,
      splashFactory: InkRipple.splashFactory,
      visualDensity: VisualDensity.compact,
      extensions: <ThemeExtension<dynamic>>[this],
    );
    return base.copyWith(
      appBarTheme: AppBarTheme(
        backgroundColor: bar,
        foregroundColor: text,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
      ),
      dividerTheme: DividerThemeData(color: line, thickness: isContrast ? 1.5 : 1, space: 1),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: panel,
        hintStyle: TextStyle(color: faint),
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: line),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: line),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: brand, width: 1.5),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: panel2,
        contentTextStyle: TextStyle(color: text),
        behavior: SnackBarBehavior.floating,
      ),
      chipTheme: ChipThemeData(
        backgroundColor: panel,
        selectedColor: brand.withValues(alpha: isLight ? 0.18 : 0.24),
        disabledColor: panel.withValues(alpha: 0.45),
        checkmarkColor: brand,
        side: BorderSide(color: line),
        labelStyle: TextStyle(color: text, fontSize: 12),
        secondaryLabelStyle: TextStyle(color: isLight ? brand : text, fontWeight: FontWeight.w600, fontSize: 12),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith<Color>(
          (Set<WidgetState> states) => states.contains(WidgetState.selected) ? onBrand : dim,
        ),
        trackColor: WidgetStateProperty.resolveWith<Color>(
          (Set<WidgetState> states) => states.contains(WidgetState.selected) ? brand : line,
        ),
        trackOutlineColor: WidgetStateProperty.all(line2),
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(color: brand),
      scrollbarTheme: ScrollbarThemeData(
        thumbColor: WidgetStateProperty.all(line2.withValues(alpha: 0.65)),
        radius: const Radius.circular(6),
        thickness: WidgetStateProperty.all(5),
      ),
    );
  }

  /// Harmonized 16-color xterm theme for the native GPU terminal.
  TerminalTheme toTerminalTheme() {
    final List<Color>? p = ansiPalette;
    if (p != null && p.length == 16) {
      return TerminalTheme(
        cursor: termCursor ?? brand,
        selection: brand.withValues(alpha: isLight ? 0.24 : 0.30),
        foreground: termFg ?? text,
        background: isLight ? panel : bg,
        black: p[0],
        red: p[1],
        green: p[2],
        yellow: p[3],
        blue: p[4],
        magenta: p[5],
        cyan: p[6],
        white: p[7],
        brightBlack: p[8],
        brightRed: p[9],
        brightGreen: p[10],
        brightYellow: p[11],
        brightBlue: p[12],
        brightMagenta: p[13],
        brightCyan: p[14],
        brightWhite: p[15],
        searchHitBackground: waiting.withValues(alpha: 0.35),
        searchHitBackgroundCurrent: brand.withValues(alpha: 0.55),
        searchHitForeground: onBrand,
      );
    }
    if (isLight) {
      return TerminalTheme(
        cursor: termCursor ?? brand,
        selection: brand.withValues(alpha: 0.24),
        foreground: termFg ?? text,
        background: panel,
        black: const Color(0xFF17202B),
        red: const Color(0xFFA81E32),
        green: const Color(0xFF126642),
        yellow: const Color(0xFF8A5600),
        blue: const Color(0xFF1D55C7),
        magenta: const Color(0xFF7B32A8),
        cyan: const Color(0xFF0E6D7A),
        white: const Color(0xFFCBD5E1),
        brightBlack: const Color(0xFF5E7087),
        brightRed: const Color(0xFFC8283E),
        brightGreen: const Color(0xFF168254),
        brightYellow: const Color(0xFFA66B00),
        brightBlue: const Color(0xFF2869EB),
        brightMagenta: const Color(0xFF9444C7),
        brightCyan: const Color(0xFF128796),
        brightWhite: const Color(0xFF0F172A),
        searchHitBackground: const Color(0x66FFAE1A),
        searchHitBackgroundCurrent: const Color(0xAAFFAE1A),
        searchHitForeground: text,
      );
    }
    return TerminalTheme(
      cursor: termCursor ?? brand,
      selection: brand.withValues(alpha: 0.30),
      foreground: termFg ?? text,
      background: bg,
      black: panel,
      red: err,
      green: done,
      yellow: waiting,
      blue: working,
      magenta: isNeon ? const Color(0xFFFF5FA2) : brand,
      cyan: code,
      white: dim,
      brightBlack: faint,
      brightRed: Color.lerp(err, Colors.white, 0.2)!,
      brightGreen: Color.lerp(done, Colors.white, 0.2)!,
      brightYellow: Color.lerp(waiting, Colors.white, 0.2)!,
      brightBlue: Color.lerp(working, Colors.white, 0.2)!,
      brightMagenta: Color.lerp(brand, Colors.white, 0.2)!,
      brightCyan: Color.lerp(code, Colors.white, 0.2)!,
      brightWhite: text,
      searchHitBackground: waiting.withValues(alpha: 0.35),
      searchHitBackgroundCurrent: brand.withValues(alpha: 0.55),
      searchHitForeground: onBrand,
    );
  }

  @override
  DesktopPalette copyWith({
    String? id,
    String? label,
    String? desc,
    Brightness? brightness,
    PaletteTreatment? treatment,
    Color? bg,
    Color? bar,
    Color? panel,
    Color? panel2,
    Color? line,
    Color? line2,
    Color? text,
    Color? dim,
    Color? faint,
    Color? brand,
    Color? onBrand,
    Color? waiting,
    Color? done,
    Color? working,
    Color? err,
    Color? glow,
    Color? code,
    List<Color>? swatches,
    Color? termFg,
    Color? termCursor,
    List<Color>? ansiPalette,
    String? baseId,
    bool? isCustom,
  }) =>
      DesktopPalette(
        id: id ?? this.id,
        label: label ?? this.label,
        desc: desc ?? this.desc,
        brightness: brightness ?? this.brightness,
        treatment: treatment ?? this.treatment,
        bg: bg ?? this.bg,
        bar: bar ?? this.bar,
        panel: panel ?? this.panel,
        panel2: panel2 ?? this.panel2,
        line: line ?? this.line,
        line2: line2 ?? this.line2,
        text: text ?? this.text,
        dim: dim ?? this.dim,
        faint: faint ?? this.faint,
        brand: brand ?? this.brand,
        onBrand: onBrand ?? this.onBrand,
        waiting: waiting ?? this.waiting,
        done: done ?? this.done,
        working: working ?? this.working,
        err: err ?? this.err,
        glow: glow ?? this.glow,
        code: code ?? this.code,
        swatches: swatches ?? this.swatches,
        termFg: termFg ?? this.termFg,
        termCursor: termCursor ?? this.termCursor,
        ansiPalette: ansiPalette ?? this.ansiPalette,
        baseId: baseId ?? this.baseId,
        isCustom: isCustom ?? this.isCustom,
      );

  @override
  DesktopPalette lerp(ThemeExtension<DesktopPalette>? other, double t) {
    if (other is! DesktopPalette) return this;
    return t < 0.5 ? this : other;
  }
}

/// Persisted active desktop palette, custom user themes (`u-*`), `project_tint`,
/// button style, finish treatment override, and terminal visual preferences.
class DesktopPaletteController extends ValueNotifier<DesktopPalette> {
  DesktopPaletteController() : super(DesktopPalette.noche);

  static final DesktopPaletteController instance = DesktopPaletteController();

  bool _loaded = false;
  AtomicJsonFile? _file;

  final Map<String, DesktopPalette> _customThemes = <String, DesktopPalette>{};
  final ValueNotifier<bool> projectTint = ValueNotifier<bool>(false);
  final ValueNotifier<DesktopButtonStyle> buttonStyle =
      ValueNotifier<DesktopButtonStyle>(DesktopButtonStyle.sutil);
  final ValueNotifier<DesktopTerminalPrefs> terminalPrefs =
      ValueNotifier<DesktopTerminalPrefs>(const DesktopTerminalPrefs());

  /// All available palettes: the 9 built-in themes + up to 40 user themes (`u-*`).
  List<DesktopPalette> get allAvailable => <DesktopPalette>[
        ...DesktopPalette.all,
        ..._customThemes.values,
      ];

  Map<String, DesktopPalette> get customThemes => Map<String, DesktopPalette>.unmodifiable(_customThemes);

  Future<AtomicJsonFile> _open() async =>
      _file ??= AtomicJsonFile('${(await getApplicationSupportDirectory()).path}/desktop_palette.json');

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final Object? raw = await (await _open()).read();
      if (raw is Map) {
        _applyStoredMap(raw.cast<String, Object?>());
      }
    } catch (_) {
      // Best-effort persistence (unit tests without path_provider).
    }
  }

  /// Syncs theme & UI prefs fetched from `GET /prefs` on the backend.
  void applyServerPrefs(Map<String, Object?> prefs) {
    final Object? rawUserThemes = prefs['user_themes'] ?? prefs['userThemes'];
    if (rawUserThemes is List) {
      _customThemes.clear();
      for (final Object? item in rawUserThemes) {
        if (item is Map) {
          final Map<String, Object?> m = item.cast<String, Object?>();
          final Object? id = m['id'];
          if (id is String && id.isNotEmpty) {
            final DesktopPalette? parsed = DesktopPalette.fromUserJson(id, m);
            if (parsed != null) _customThemes[parsed.id] = parsed;
          }
        }
      }
    } else if (rawUserThemes is Map) {
      _customThemes.clear();
      for (final MapEntry<Object?, Object?> e in rawUserThemes.entries) {
        if (e.key is String && e.value is Map) {
          final DesktopPalette? parsed =
              DesktopPalette.fromUserJson(e.key! as String, (e.value! as Map).cast<String, Object?>());
          if (parsed != null) _customThemes[parsed.id] = parsed;
        }
      }
    }
    if (prefs.containsKey('project_tint') || prefs.containsKey('projectTint')) {
      projectTint.value = prefs['project_tint'] == true || prefs['projectTint'] == true;
    }
    if (prefs.containsKey('buttonStyle') || prefs.containsKey('button_style')) {
      buttonStyle.value = DesktopButtonStyle.parse(prefs['buttonStyle'] ?? prefs['button_style']);
    }
    final DesktopTerminalPrefs nextTerm = DesktopTerminalPrefs.fromJson(prefs);
    if (nextTerm != terminalPrefs.value) {
      terminalPrefs.value = nextTerm;
    }
    final Object? themeId = prefs['theme'] ?? prefs['palette'];
    if (themeId is String && themeId.isNotEmpty) {
      final DesktopPalette base = DesktopPalette.byId(themeId, custom: _customThemes);
      final Object? tr = prefs['treatment'];
      final DesktopPalette next =
          tr is String && tr.isNotEmpty ? base.copyWith(treatment: PaletteTreatment.parse(tr)) : base;
      if (!_samePalette(value, next)) {
        value = next;
      }
    }
  }

  static bool _samePalette(DesktopPalette a, DesktopPalette b) {
    if (a.id != b.id ||
        a.label != b.label ||
        a.brightness != b.brightness ||
        a.treatment != b.treatment ||
        a.bg != b.bg ||
        a.bar != b.bar ||
        a.panel != b.panel ||
        a.panel2 != b.panel2 ||
        a.line != b.line ||
        a.line2 != b.line2 ||
        a.text != b.text ||
        a.dim != b.dim ||
        a.faint != b.faint ||
        a.brand != b.brand ||
        a.onBrand != b.onBrand ||
        a.termFg != b.termFg ||
        a.termCursor != b.termCursor ||
        a.isCustom != b.isCustom) {
      return false;
    }
    final List<Color>? pa = a.ansiPalette;
    final List<Color>? pb = b.ansiPalette;
    if (pa == null && pb == null) return true;
    if (pa == null || pb == null || pa.length != pb.length) return false;
    for (int i = 0; i < pa.length; i++) {
      if (pa[i] != pb[i]) return false;
    }
    return true;
  }

  void _applyStoredMap(Map<String, Object?> raw) {
    if (raw['customThemes'] is Map) {
      _customThemes.clear();
      for (final MapEntry<Object?, Object?> e in (raw['customThemes']! as Map).entries) {
        if (e.key is String && e.value is Map) {
          final DesktopPalette? p =
              DesktopPalette.fromUserJson(e.key! as String, (e.value! as Map).cast<String, Object?>());
          if (p != null) _customThemes[p.id] = p;
        }
      }
    }
    if (raw['projectTint'] is bool) projectTint.value = raw['projectTint']! as bool;
    if (raw['buttonStyle'] is String) buttonStyle.value = DesktopButtonStyle.parse(raw['buttonStyle']);
    if (raw['terminalPrefs'] is Map) {
      terminalPrefs.value = DesktopTerminalPrefs.fromJson((raw['terminalPrefs']! as Map).cast<String, Object?>());
    }
    if (raw['palette'] is String) {
      value = DesktopPalette.byId(raw['palette'] as String, custom: _customThemes);
    }
  }

  void select(DesktopPalette palette) {
    if (_samePalette(value, palette)) return;
    value = palette;
    unawaited(_save());
  }

  void setProjectTint(bool enabled) {
    if (projectTint.value == enabled) return;
    projectTint.value = enabled;
    unawaited(_save());
  }

  void setButtonStyle(DesktopButtonStyle style) {
    if (buttonStyle.value == style) return;
    buttonStyle.value = style;
    unawaited(_save());
  }

  void setTreatment(PaletteTreatment treatment) {
    if (value.treatment == treatment) return;
    value = value.copyWith(treatment: treatment);
    unawaited(_save());
  }

  void setTerminalPrefs(DesktopTerminalPrefs prefs) {
    if (terminalPrefs.value == prefs) return;
    terminalPrefs.value = prefs;
    unawaited(_save());
  }

  /// Steps global terminal font size up (4 clicks from default `13.5` to `21.5`;
  /// 5th click wraps back to default when [wrapToDefault] is true).
  void stepTerminalFontUp({bool wrapToDefault = true}) {
    final DesktopTerminalPrefs cur = terminalPrefs.value;
    setTerminalPrefs(cur.copyWith(fontSize: cur.nextZoomUp(wrapToDefault: wrapToDefault)));
  }

  /// Steps global terminal font size down by one accessible step.
  void stepTerminalFontDown() {
    final DesktopTerminalPrefs cur = terminalPrefs.value;
    setTerminalPrefs(cur.copyWith(fontSize: cur.nextZoomDown()));
  }

  /// Resets global terminal font size to the default (`13.5 px`).
  void resetTerminalFontSize() {
    final DesktopTerminalPrefs cur = terminalPrefs.value;
    setTerminalPrefs(cur.copyWith(fontSize: DesktopTerminalPrefs.defaultFontSize));
  }

  /// Registers or updates a custom user theme (`u-*`, max 40).
  void upsertCustomTheme(DesktopPalette theme, {bool activate = true}) {
    if (!_customThemes.containsKey(theme.id) && _customThemes.length >= 40) return;
    final DesktopPalette custom = theme.copyWith(isCustom: true);
    _customThemes[custom.id] = custom;
    if (activate || value.id == custom.id) {
      value = custom;
    } else {
      notifyListeners();
    }
    unawaited(_save());
  }

  void removeCustomTheme(String id) {
    if (_customThemes.remove(id) == null) return;
    if (value.id == id) {
      value = DesktopPalette.noche;
    } else {
      notifyListeners();
    }
    unawaited(_save());
  }

  Future<void> _save() async {
    try {
      await (await _open()).write(<String, Object?>{
        'palette': value.id,
        'projectTint': projectTint.value,
        'buttonStyle': buttonStyle.value.id,
        'terminalPrefs': terminalPrefs.value.toJson(),
        'customThemes': <String, Object?>{
          for (final MapEntry<String, DesktopPalette> e in _customThemes.entries) e.key: e.value.toUserJson(),
        },
      });
    } catch (_) {
      // Best-effort persistence.
    }
  }

  @visibleForTesting
  void resetForTest() {
    _loaded = false;
    _customThemes.clear();
    projectTint.value = false;
    buttonStyle.value = DesktopButtonStyle.sutil;
    terminalPrefs.value = const DesktopTerminalPrefs();
    value = DesktopPalette.noche;
  }
}
