import 'package:flutter/foundation.dart';

/// True while the app is in the foreground (resumed). Pollers listen to it
/// and stop when it turns false. Set by the lifecycle listener in `app.dart`.
class AppVisibility extends ValueNotifier<bool> {
  AppVisibility() : super(true);

  /// On desktop, true while the window actively has OS focus (`resumed`) and
  /// false when unfocused (`inactive`, e.g. behind another app or on a side
  /// monitor). Pollers stay alive while visible, back off 3× while unfocused,
  /// and poke immediately when focus returns.
  final ValueNotifier<bool> focused = ValueNotifier<bool>(true);
}
