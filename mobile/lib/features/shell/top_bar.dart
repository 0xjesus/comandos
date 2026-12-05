import 'dart:async';

import 'package:flutter/material.dart';

import '../../ui/theme.dart';

/// `#clock`: HH:MM (24 h), mono 600 12 px, `--dim`. Rebuilds once a minute.
class WebClock extends StatefulWidget {
  const WebClock({super.key});

  static const TextStyle style = TextStyle(
    fontFamily: Orbita.mono,
    fontSize: 12,
    height: 1,
    fontWeight: FontWeight.w600,
    letterSpacing: .3,
    color: Orbita.dim,
    fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
  );

  /// Width the clock takes on screen («00:00» in [style] plus its padding),
  /// measured with the real font so it never wraps.
  static double width(BuildContext context) {
    final TextPainter p = TextPainter(
      text: const TextSpan(text: '00:00', style: style),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    final double w = p.width.ceilToDouble() + 4;
    p.dispose();
    return w;
  }

  @override
  State<WebClock> createState() => _WebClockState();
}

class _WebClockState extends State<WebClock> {
  Timer? _timer;
  String _text = _now();

  static String _now() {
    final DateTime t = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(t.hour)}:${two(t.minute)}';
  }

  @override
  void initState() {
    super.initState();
    _schedule();
  }

  void _schedule() {
    final DateTime t = DateTime.now();
    final Duration wait = Duration(seconds: 60 - t.second, milliseconds: -t.millisecond + 20);
    _timer = Timer(wait, () {
      if (!mounted) return;
      final String next = _now();
      if (next != _text) setState(() => _text = next);
      _schedule();
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: Text(
        _text,
        maxLines: 1,
        softWrap: false,
        style: WebClock.style,
      ),
    );
  }
}
