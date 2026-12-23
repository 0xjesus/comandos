import 'dart:async';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../core/util/atomic_json_file.dart';
import 'theme.dart';

/// The 5 user-selectable Markdown chat reading styles (persisted).
/// Default: [lectura] (1D · editorial serif).
enum ChatMarkdownStyle {
  lectura(
    id: 'lectura',
    label: 'Lectura',
    subtitle: 'Serif editorial amplia, pasos al pie',
    fontSize: 16.5,
    lineHeight: 1.7,
    blockGap: 12,
  ),
  documento(
    id: 'documento',
    label: 'Documento',
    subtitle: 'Sans amplio estilo documento limpio',
    fontSize: 15.5,
    lineHeight: 1.65,
    blockGap: 12,
  ),
  terminal(
    id: 'terminal',
    label: 'Terminal',
    subtitle: 'Monoespaciado estilo CLI',
    fontSize: 13.5,
    lineHeight: 1.52,
    blockGap: 8,
  ),
  tarjetas(
    id: 'tarjetas',
    label: 'Tarjetas',
    subtitle: 'Tarjeta elevada por respuesta',
    fontSize: 15.0,
    lineHeight: 1.58,
    blockGap: 10,
  ),
  denso(
    id: 'denso',
    label: 'Denso',
    subtitle: 'Chat de trabajo compacto',
    fontSize: 13.5,
    lineHeight: 1.42,
    blockGap: 6,
  );

  const ChatMarkdownStyle({
    required this.id,
    required this.label,
    required this.subtitle,
    required this.fontSize,
    required this.lineHeight,
    required this.blockGap,
  });

  final String id;
  final String label;
  final String subtitle;
  final double fontSize;
  final double lineHeight;
  final double blockGap;

  String get fontFamily => switch (this) {
        ChatMarkdownStyle.lectura => Orbita.serif,
        ChatMarkdownStyle.terminal => Orbita.mono,
        ChatMarkdownStyle.documento || ChatMarkdownStyle.tarjetas || ChatMarkdownStyle.denso => Orbita.sans,
      };

  List<String>? get fontFamilyFallback => this == ChatMarkdownStyle.lectura ? Orbita.serifFallback : null;

  static ChatMarkdownStyle parse(Object? raw) {
    if (raw is String) {
      for (final ChatMarkdownStyle s in values) {
        if (s.id == raw) return s;
      }
    }
    return ChatMarkdownStyle.lectura;
  }
}

/// The 5 user-selectable visual presets for the mobile live terminal view (persisted).
/// Default: [linear] (4E).
enum TerminalVisualStyle {
  linear(
    id: 'linear',
    label: 'Linear',
    subtitle: 'Limpio y preciso con acento fino',
    surface: Color(0xFF0A0D13),
    frameBg: Color(0xFF0D1119),
    border: Color(0xFF222A3A),
    accent: Orbita.brand,
    padding: EdgeInsets.all(4),
    radius: 6,
    leftAccent: 0,
    fontSizePx: 13,
    lineHeight: 1.38,
    nativeLineHeight: 1.2,
    cssPaddingPx: 6,
  ),
  studio(
    id: 'studio',
    label: 'Studio',
    subtitle: 'Marco oscuro elevado de alto contraste',
    surface: Color(0xFF080A0F),
    frameBg: Color(0xFF121722),
    border: Color(0xFF2E3852),
    accent: Orbita.working,
    padding: EdgeInsets.all(8),
    radius: 10,
    leftAccent: 0,
    fontSizePx: 13.5,
    lineHeight: 1.42,
    nativeLineHeight: 1.2,
    cssPaddingPx: 10,
  ),
  editorial(
    id: 'editorial',
    label: 'Editorial',
    subtitle: 'Espaciado amplio para lectura cómoda',
    surface: Color(0xFF0E131D),
    frameBg: Color(0xFF161C29),
    border: Color(0xFF222A3A),
    accent: Orbita.done,
    padding: EdgeInsets.symmetric(horizontal: 10, vertical: 8),
    radius: 12,
    leftAccent: 0,
    fontSizePx: 14.5,
    lineHeight: 1.55,
    nativeLineHeight: 1.28,
    cssPaddingPx: 12,
  ),
  bloques(
    id: 'bloques',
    label: 'Bloques',
    subtitle: 'Panel enmarcado con borde de acento',
    surface: Color(0xFF0D1119),
    frameBg: Color(0xFF121722),
    border: Color(0xFF47417D),
    accent: Orbita.brand,
    padding: EdgeInsets.all(8),
    radius: 8,
    leftAccent: 3,
    fontSizePx: 13,
    lineHeight: 1.45,
    nativeLineHeight: 1.2,
    cssPaddingPx: 8,
  ),
  zen(
    id: 'zen',
    label: 'Zen',
    subtitle: 'Sin marcos, foco total en el texto',
    surface: Color(0xFF07090D),
    frameBg: Color(0xFF07090D),
    border: Colors.transparent,
    accent: Orbita.dim,
    padding: EdgeInsets.zero,
    radius: 0,
    leftAccent: 0,
    fontSizePx: 13,
    lineHeight: 1.35,
    nativeLineHeight: 1.2,
    cssPaddingPx: 2,
  );

  const TerminalVisualStyle({
    required this.id,
    required this.label,
    required this.subtitle,
    required this.surface,
    required this.frameBg,
    required this.border,
    required this.accent,
    required this.padding,
    required this.radius,
    required this.leftAccent,
    required this.fontSizePx,
    required this.lineHeight,
    required this.nativeLineHeight,
    required this.cssPaddingPx,
  });

  final String id;
  final String label;
  final String subtitle;
  final Color surface;
  final Color frameBg;
  final Color border;
  final Color accent;
  final EdgeInsets padding;
  final double radius;
  final double leftAccent;
  final double fontSizePx;
  final double lineHeight;

  /// Line height of the native desktop terminal (`NativeTerminalPane`).
  ///
  /// Kept near the 1.2 em the font's box-drawing glyphs are designed for:
  /// the looser [lineHeight] (the CSS value of the mobile WebView terminal)
  /// left a gap between rows that broke frames into dashes and cost about
  /// one row in seven. Presets still differ by padding, radius and border.
  final double nativeLineHeight;
  final int cssPaddingPx;

  String get surfaceHex {
    final int r = (surface.r * 255.0).round().clamp(0, 255);
    final int g = (surface.g * 255.0).round().clamp(0, 255);
    final int b = (surface.b * 255.0).round().clamp(0, 255);
    return '#${r.toRadixString(16).padLeft(2, '0')}${g.toRadixString(16).padLeft(2, '0')}${b.toRadixString(16).padLeft(2, '0')}';
  }

  static TerminalVisualStyle parse(Object? raw) {
    if (raw is String) {
      for (final TerminalVisualStyle s in values) {
        if (s.id == raw) return s;
      }
    }
    return TerminalVisualStyle.linear;
  }
}

/// Persisted store interface for [StylePrefs] (testable in-memory or atomic file).
abstract class StylePrefsStore {
  Future<Map<String, Object?>?> read();
  Future<void> write(Map<String, Object?> value);
}

class FileStylePrefsStore implements StylePrefsStore {
  AtomicJsonFile? _file;

  Future<AtomicJsonFile> _open() async =>
      _file ??= AtomicJsonFile('${(await getApplicationSupportDirectory()).path}/style_prefs.json');

  @override
  Future<Map<String, Object?>?> read() async {
    try {
      final Object? v = await (await _open()).read();
      return v is Map<String, Object?> ? v : null;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> write(Map<String, Object?> value) async {
    try {
      await (await _open()).write(value);
    } catch (_) {
      // Best effort: keeping in-memory style when disk is unavailable (e.g. unit tests).
    }
  }
}

/// Holds the active Markdown chat style and terminal visual preset across screens.
class StylePrefs {
  StylePrefs({StylePrefsStore? store}) : _store = store ?? FileStylePrefsStore();

  static StylePrefs instance = StylePrefs();

  final StylePrefsStore _store;
  bool _loaded = false;

  final ValueNotifier<ChatMarkdownStyle> chatStyle = ValueNotifier<ChatMarkdownStyle>(ChatMarkdownStyle.lectura);
  final ValueNotifier<TerminalVisualStyle> terminalStyle =
      ValueNotifier<TerminalVisualStyle>(TerminalVisualStyle.linear);

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final Map<String, Object?>? m = await _store.read();
    if (m == null) return;
    chatStyle.value = ChatMarkdownStyle.parse(m['chatStyle']);
    terminalStyle.value = TerminalVisualStyle.parse(m['terminalStyle']);
  }

  void setChatStyle(ChatMarkdownStyle style) {
    if (chatStyle.value == style) return;
    chatStyle.value = style;
    unawaited(_save());
  }

  void setTerminalStyle(TerminalVisualStyle style) {
    if (terminalStyle.value == style) return;
    terminalStyle.value = style;
    unawaited(_save());
  }

  Future<void> _save() => _store.write(<String, Object?>{
        'chatStyle': chatStyle.value.id,
        'terminalStyle': terminalStyle.value.id,
      });

  @visibleForTesting
  static void resetForTest({StylePrefsStore? store}) {
    instance = StylePrefs(store: store);
  }
}
