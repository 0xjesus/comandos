import 'package:flutter/foundation.dart';

/// Global error boundary sink. Uncaught errors land here and the app shows
/// a small dismissible banner instead of a red screen. Never stores the
/// error text itself in the banner (it could contain request details).
class ErrorReporter {
  final ValueNotifier<String?> banner = ValueNotifier<String?>(null);

  String? _lastSig;
  DateTime? _lastLogAt;

  void report(Object error, [StackTrace? stack]) {
    final String top = _topFrames(stack);
    final String sig = '${error.runtimeType}|$top';
    final DateTime now = DateTime.now();
    if (_lastSig != sig || _lastLogAt == null || now.difference(_lastLogAt!) > const Duration(seconds: 5)) {
      _lastSig = sig;
      _lastLogAt = now;
      debugPrint(top.isEmpty ? 'uncaught: ${error.runtimeType}' : 'uncaught: ${error.runtimeType} @ $top');
    }
    banner.value = 'Algo falló en la app, pero sigue funcionando. '
        'Si se repite, ciérrala y ábrela de nuevo.';
  }

  /// Extracts up to 4 sanitized code locations (`package:.../file.dart:line`)
  /// with zero request payloads or user strings.
  static String _topFrames(StackTrace? stack) {
    if (stack == null) return '';
    final List<String> out = <String>[];
    for (final String raw in stack.toString().split('\n')) {
      final String line = raw.trim();
      if (line.isEmpty) continue;
      final RegExpMatch? m = RegExp(r'\((?:package|dart):([^)]+)\)').firstMatch(line);
      if (m != null) {
        out.add(m.group(1)!);
        if (out.length >= 4) break;
      }
    }
    return out.join(' <- ');
  }

  void dismiss() => banner.value = null;
}
