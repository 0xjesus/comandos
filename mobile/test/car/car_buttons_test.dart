import 'dart:async';

import 'package:comandos_mobile/features/car/car_buttons.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('native button names become actions; unknown ones are dropped', () async {
    final StreamController<String> raw = StreamController<String>.broadcast();
    final CarButtons buttons = CarButtons(raw: raw.stream, claim: () async => true);
    final List<CarButtonAction> got = <CarButtonAction>[];
    final StreamSubscription<CarButtonAction> sub = buttons.actions.listen(got.add);
    for (final String b in <String>['talk', 'next', 'bogus', 'previous', 'cancel', 'hangup']) {
      raw.add(b);
    }
    await pumpEventQueue();
    expect(got, <CarButtonAction>[
      CarButtonAction.talk,
      CarButtonAction.next,
      CarButtonAction.previous,
      CarButtonAction.cancel,
      CarButtonAction.hangUp,
    ]);
    expect(await buttons.claim(), isTrue);
    await sub.cancel();
    await raw.close();
  });

  test('without the native side the stream is quiet and claim says no', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final CarButtons buttons = CarButtons();
    expect(await buttons.claim(), isFalse);
  });
}
