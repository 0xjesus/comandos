import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/locator.dart';
import '../core/polling/app_visibility.dart';

/// Shared low-CPU stepped animation clock for desktop and mobile working indicators.
///
/// Replaces dozens of independent 60 FPS `AnimationController.repeat()` tickers
/// (which drove ~19.6% idle CPU when even 1-2 sessions were working) with ONE
/// shared stepped timer running at ~4.5 FPS (220 ms step, matching the web CSS
/// `2.4s steps(6)` halo animation) **only while**:
/// 1. At least one animated widget is actively listening, AND
/// 2. The app window is visible (`AppVisibility`).
///
/// When idle (zero listeners) or hidden/paused, zero timers run -> 0 FPS.
class SteppedPulseClock extends ChangeNotifier {
  SteppedPulseClock({this.stepInterval = const Duration(milliseconds: 220)});

  static final SteppedPulseClock instance = SteppedPulseClock();

  final Duration stepInterval;

  Timer? _timer;
  int _tick = 0;
  bool _visBound = false;
  AppVisibility? _boundVis;

  /// Current monotonically increasing step counter.
  int get tick => _tick;

  /// Whether the shared timer is currently active (for diagnostics & tests).
  bool get isTicking => _timer != null;

  /// 6-step breathing halo (0.0 -> 0.33 -> 0.67 -> 1.0 -> 0.67 -> 0.33),
  /// matching `2.4s steps(6)` (~10 ticks = 2.2s full cycle).
  double get haloBreath {
    const List<double> wave = <double>[0.12, 0.38, 0.70, 1.0, 0.70, 0.38];
    // Advance every 2 ticks (~440ms per step -> ~2.6s full breath).
    return wave[(_tick ~/ 2) % wave.length];
  }

  /// 8-step crisp rotation for working rings (0..7 / 8.0, ~1.7s full turn).
  double get ringTurn => (_tick % 8) / 8.0;

  /// 6-step phase for typing dots (0..5 / 6.0, ~1.3s cycle).
  double get typingPhase => (_tick % 6) / 6.0;

  /// 6-step pulse for chat skeleton loading bars (0.35..0.80).
  double get skeletonPhase {
    const List<double> wave = <double>[0.0, 0.4, 0.85, 1.0, 0.65, 0.25];
    return wave[_tick % wave.length];
  }

  void _bindVisibility() {
    final AppVisibility? vis = sl.maybe<AppVisibility>();
    if (identical(vis, _boundVis) && _visBound) return;
    _boundVis?.removeListener(_syncTimer);
    _boundVis = vis;
    _visBound = true;
    vis?.addListener(_syncTimer);
  }

  bool get _isVisible {
    _bindVisibility();
    return _boundVis?.value ?? true;
  }

  void _syncTimer() {
    if (!hasListeners) {
      _stopTimer();
      _boundVis?.removeListener(_syncTimer);
      _boundVis = null;
      _visBound = false;
      return;
    }
    final bool want = _isVisible;
    if (want && _timer == null) {
      _timer = Timer.periodic(stepInterval, (_) {
        if (!hasListeners || !_isVisible) {
          _stopTimer();
          return;
        }
        _tick++;
        notifyListeners();
      });
    } else if (!want && _timer != null) {
      _stopTimer();
    }
  }

  void _stopTimer() {
    _timer?.cancel();
    _timer = null;
  }

  @override
  void addListener(VoidCallback listener) {
    super.addListener(listener);
    _syncTimer();
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    _syncTimer();
  }

  /// Test helper: stops any active timer and clears visibility binding.
  @visibleForTesting
  void resetForTest() {
    _stopTimer();
    _boundVis?.removeListener(_syncTimer);
    _boundVis = null;
    _visBound = false;
    _tick = 0;
  }
}
