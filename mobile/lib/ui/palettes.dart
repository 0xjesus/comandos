import 'dart:async';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:xterm/xterm.dart';

import '../core/util/atomic_json_file.dart';
import 'theme.dart';

/// Visual treatment matching `crates/comandos-web-view/src/theme_meta.json`.
enum PaletteTreatment { solid, glass, neon, contrast }

/// One of the 8 ComandOS Desktop palettes ("paletitas"):
/// Noche, Día Mineral, Cálido, Termius, Bruno, Superglass, Neon, Contraste.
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
    faint: Color(0xFF5E6980),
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
    bg: Color(0xFFBCC7D4),
    bar: Color(0xFFDDE4EB),
    panel: Color(0xFFF1F4F7),
    panel2: Color(0xFFDDE4EB),
    line: Color(0xFF98A6B6),
    line2: Color(0xFF687A90),
    text: Color(0xFF17202B),
    dim: Color(0xFF3E4D61),
    faint: Color(0xFF5E7087),
    brand: Color(0xFF1D55C7),
    onBrand: Color(0xFFFFFFFF),
    waiting: Color(0xFF774A00),
    done: Color(0xFF126642),
    working: Color(0xFF1D55C7),
    err: Color(0xFFA81E32),
    glow: Color(0xFF96A8BC),
    code: Color(0xFF1749AD),
    swatches: <Color>[Color(0xFFBCC7D4), Color(0xFFF1F4F7), Color(0xFF1D55C7)],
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
    faint: Color(0xFF8A7A5F),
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
    faint: Color(0xFF5C6B80),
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
    err: Color(0xFFBF616A),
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

  static const List<DesktopPalette> all = <DesktopPalette>[
    noche,
    dia,
    calido,
    termius,
    bruno,
    superglass,
    neon,
    contraste,
  ];

  static DesktopPalette byId(String? id) {
    for (final DesktopPalette p in all) {
      if (p.id == id) return p;
    }
    return noche;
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
    if (isLight) {
      return TerminalTheme(
        cursor: brand,
        selection: brand.withValues(alpha: 0.24),
        foreground: text,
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
      cursor: brand,
      selection: brand.withValues(alpha: 0.30),
      foreground: text,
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
      );

  @override
  DesktopPalette lerp(ThemeExtension<DesktopPalette>? other, double t) {
    if (other is! DesktopPalette) return this;
    return t < 0.5 ? this : other;
  }
}

/// Persisted active desktop palette.
class DesktopPaletteController extends ValueNotifier<DesktopPalette> {
  DesktopPaletteController() : super(DesktopPalette.noche);

  static final DesktopPaletteController instance = DesktopPaletteController();

  bool _loaded = false;
  AtomicJsonFile? _file;

  Future<AtomicJsonFile> _open() async =>
      _file ??= AtomicJsonFile('${(await getApplicationSupportDirectory()).path}/desktop_palette.json');

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final Object? raw = await (await _open()).read();
      if (raw is Map && raw['palette'] is String) {
        value = DesktopPalette.byId(raw['palette'] as String);
      }
    } catch (_) {
      // Best-effort persistence (unit tests without path_provider).
    }
  }

  void select(DesktopPalette palette) {
    if (value.id == palette.id) return;
    value = palette;
    unawaited(_save(palette.id));
  }

  Future<void> _save(String id) async {
    try {
      await (await _open()).write(<String, Object?>{'palette': id});
    } catch (_) {
      // Best-effort persistence.
    }
  }

  @visibleForTesting
  void resetForTest() {
    _loaded = false;
    value = DesktopPalette.noche;
  }
}
