import 'dart:async';

import '../../core/platform/native_channel.dart';

/// What a steering-wheel / headset button asks Modo auto for.
///
/// - [talk]: ⏯ / play / pause / headset hook. Speaking: cut the reading.
///   Listening: end the turn now. Otherwise: start listening.
/// - [next]: ⏭, «siguiente» (skip what is being announced).
/// - [previous]: ⏮, «repite».
/// - [cancel]: ⏭ or ⏮ held (phones keep the long ⏯ for the Assistant), or a
///   head unit's stop: drop the turn being recorded, or stop the reading.
/// - [hangUp]: «Colgar» on the call notice.
enum CarButtonAction {
  talk,
  next,
  previous,
  cancel,
  hangUp;

  static CarButtonAction? named(String name) => switch (name) {
        'talk' => CarButtonAction.talk,
        'next' => CarButtonAction.next,
        'previous' => CarButtonAction.previous,
        'cancel' => CarButtonAction.cancel,
        'hangup' => CarButtonAction.hangUp,
        _ => null,
      };
}

/// The steering wheel and headset buttons while Modo auto's call service
/// runs (`CarService.kt`: a media session that says it is playing; the
/// press / hold logic is `ButtonPresses.kt`).
///
/// Wiring (in `orchestrator_screen.dart`, instead of `native.onCarButton`):
///
/// ```dart
/// _buttons = CarButtons().actions.listen((CarButtonAction a) { ... });
/// // dispose: _buttons?.cancel();
/// ```
///
/// and, after the phone's own voice (flutter_tts) spoke, `CarButtons().claim()`
/// so the buttons come back to ComandOS (Edge's voice plays from the app
/// itself and keeps them).
class CarButtons {
  CarButtons({Stream<String>? raw, Future<bool> Function()? claim})
      : _raw = raw ?? NativeChannel.instance.carButtons,
        _claim = claim ?? NativeChannel.instance.claimCarButtons;

  final Stream<String> _raw;
  final Future<bool> Function() _claim;

  /// One event per press; unknown names are dropped.
  Stream<CarButtonAction> get actions =>
      _raw.map(CarButtonAction.named).where((CarButtonAction? a) => a != null).cast<CarButtonAction>();

  /// Takes the buttons back (Android gives them to the app that played audio
  /// last). False when the call service is not running.
  Future<bool> claim() => _claim();
}
