import 'dart:async';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../core/util/atomic_json_file.dart';
import 'theme.dart';

/// The 5 user-selectable Markdown chat reading styles (persisted).
/// Default: [lectura] (1D · editorial serif — preserved untouched).
enum ChatMarkdownStyle {
  lectura(
    id: 'lectura',
    label: 'Lectura',
    subtitle: 'Serif editorial amplia, pasos al pie',
    fontSize: 16.5,
    lineHeight: 1.7,
    blockGap: 12,
    proseMaxWidth: 730,
    wideMaxWidth: 730,
    turnGap: 26,
  ),
  documento(
    id: 'documento',
    label: 'Documento',
    subtitle: 'Especificación limpia con índice y ancho uniforme',
    fontSize: 15.0,
    lineHeight: 1.56,
    blockGap: 9,
    proseMaxWidth: 860,
    wideMaxWidth: 860,
    turnGap: 14,
  ),
  terminal(
    id: 'terminal',
    label: 'Terminal',
    subtitle: 'Consola Ops: comandos, logs y errores primero',
    fontSize: 13.5,
    lineHeight: 1.46,
    blockGap: 6,
    proseMaxWidth: 1080,
    wideMaxWidth: 1080,
    turnGap: 6,
  ),
  tarjetas(
    id: 'tarjetas',
    label: 'Tarjetas',
    subtitle: 'Entregables en tarjetas con tabs Código/Tablas',
    fontSize: 14.5,
    lineHeight: 1.52,
    blockGap: 8,
    proseMaxWidth: 840,
    wideMaxWidth: 840,
    turnGap: 10,
  ),
  denso(
    id: 'denso',
    label: 'Denso',
    subtitle: 'Bitácora compacta de máxima señal',
    fontSize: 13.5,
    lineHeight: 1.42,
    blockGap: 5,
    proseMaxWidth: 1080,
    wideMaxWidth: 1080,
    turnGap: 2,
  );

  const ChatMarkdownStyle({
    required this.id,
    required this.label,
    required this.subtitle,
    required this.fontSize,
    required this.lineHeight,
    required this.blockGap,
    required this.proseMaxWidth,
    required this.wideMaxWidth,
    required this.turnGap,
  });

  final String id;
  final String label;
  final String subtitle;
  final double fontSize;
  final double lineHeight;
  final double blockGap;
  final double proseMaxWidth;
  final double wideMaxWidth;
  final double turnGap;

  String get fontFamily => switch (this) {
        ChatMarkdownStyle.lectura => Orbita.serif,
        // Terminal Ops uses crisp sans for AI narrative prose while commands,
        // tool logs, headings, code, and tables stay in UbuntuSansMono.
        ChatMarkdownStyle.terminal || ChatMarkdownStyle.documento || ChatMarkdownStyle.tarjetas || ChatMarkdownStyle.denso => Orbita.sans,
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

  /// Ephemeral per-pane view overrides (keyed by `"$session:$pane"`). Lets a
  /// secondary split use `Terminal` or `Denso` while keeping `Lectura` global.
  final ValueNotifier<Map<String, ChatMarkdownStyle>> paneChatOverrides =
      ValueNotifier<Map<String, ChatMarkdownStyle>>(const <String, ChatMarkdownStyle>{});

  ChatMarkdownStyle chatStyleForPane(String? paneKey) {
    if (paneKey == null || paneKey.isEmpty) return chatStyle.value;
    return paneChatOverrides.value[paneKey] ?? chatStyle.value;
  }

  bool hasPaneOverride(String? paneKey) =>
      paneKey != null && paneKey.isNotEmpty && paneChatOverrides.value.containsKey(paneKey);

  void setPaneChatStyle(String paneKey, ChatMarkdownStyle? style) {
    if (paneKey.isEmpty) return;
    final Map<String, ChatMarkdownStyle> cur = paneChatOverrides.value;
    if (style == null) {
      if (!cur.containsKey(paneKey)) return;
      final Map<String, ChatMarkdownStyle> next = Map<String, ChatMarkdownStyle>.of(cur)..remove(paneKey);
      paneChatOverrides.value = Map<String, ChatMarkdownStyle>.unmodifiable(next);
      return;
    }
    if (cur[paneKey] == style) return;
    paneChatOverrides.value = Map<String, ChatMarkdownStyle>.unmodifiable(<String, ChatMarkdownStyle>{
      ...cur,
      paneKey: style,
    });
  }

  final ValueNotifier<TerminalVisualStyle> terminalStyle =
      ValueNotifier<TerminalVisualStyle>(TerminalVisualStyle.linear);

  /// Global 4-step accessible font zoom for mobile WebView terminal (`0..4`,
  /// `+2 px` per click; 5th click wraps back to default `0`).
  final ValueNotifier<int> terminalFontStep = ValueNotifier<int>(0);

  /// Global 4-step accessible text scale for Chat (`0..4`, applied via
  /// `TextScaler` without re-tokenizing Markdown spans).
  final ValueNotifier<int> chatFontStep = ValueNotifier<int>(0);

  static const int maxZoomSteps = 4;
  static const List<double> chatScaleFactors = <double>[1.0, 1.12, 1.24, 1.36, 1.50];

  double get chatScaleFactor => chatScaleFactors[chatFontStep.value.clamp(0, maxZoomSteps)];

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    final Map<String, Object?>? m = await _store.read();
    if (m == null) return;
    chatStyle.value = ChatMarkdownStyle.parse(m['chatStyle']);
    terminalStyle.value = TerminalVisualStyle.parse(m['terminalStyle']);
    if (m['terminalFontStep'] is num) {
      terminalFontStep.value = (m['terminalFontStep']! as num).toInt().clamp(0, maxZoomSteps);
    }
    if (m['chatFontStep'] is num) {
      chatFontStep.value = (m['chatFontStep']! as num).toInt().clamp(0, maxZoomSteps);
    }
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

  void setTerminalFontStep(int step) {
    final int clamped = step.clamp(0, maxZoomSteps);
    if (terminalFontStep.value == clamped) return;
    terminalFontStep.value = clamped;
    unawaited(_save());
  }

  void stepTerminalFontUp({bool wrapToDefault = true}) {
    final int cur = terminalFontStep.value;
    setTerminalFontStep(cur >= maxZoomSteps ? (wrapToDefault ? 0 : maxZoomSteps) : cur + 1);
  }

  void stepTerminalFontDown() => setTerminalFontStep(terminalFontStep.value - 1);

  void resetTerminalFontStep() => setTerminalFontStep(0);

  void setChatFontStep(int step) {
    final int clamped = step.clamp(0, maxZoomSteps);
    if (chatFontStep.value == clamped) return;
    chatFontStep.value = clamped;
    unawaited(_save());
  }

  void stepChatFontUp({bool wrapToDefault = true}) {
    final int cur = chatFontStep.value;
    setChatFontStep(cur >= maxZoomSteps ? (wrapToDefault ? 0 : maxZoomSteps) : cur + 1);
  }

  void stepChatFontDown() => setChatFontStep(chatFontStep.value - 1);

  void resetChatFontStep() => setChatFontStep(0);

  Future<void> _save() => _store.write(<String, Object?>{
        'chatStyle': chatStyle.value.id,
        'terminalStyle': terminalStyle.value.id,
        'terminalFontStep': terminalFontStep.value,
        'chatFontStep': chatFontStep.value,
      });

  @visibleForTesting
  static void resetForTest({StylePrefsStore? store}) {
    instance = StylePrefs(store: store);
  }
}
