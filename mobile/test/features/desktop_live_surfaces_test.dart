import 'package:comandos_mobile/features/desktop/live_surfaces.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('LiveSurfaces', () {
    final String aT = LiveSurfaces.idOf('a', chat: false);
    final String aC = LiveSurfaces.idOf('a', chat: true);
    final String bT = LiveSurfaces.idOf('b', chat: false);
    final String cT = LiveSurfaces.idOf('c', chat: false);
    final String dT = LiveSurfaces.idOf('term-d', chat: false);

    test('ids keep session and mode apart', () {
      expect(aT, isNot(aC));
      expect(LiveSurfaces.sessionOf(aT), 'a');
      expect(LiveSurfaces.sessionOf(dT), 'term-d');
      expect(LiveSurfaces.isChat(aC), isTrue);
      expect(LiveSurfaces.isChat(aT), isFalse);
    });

    test('touch moves a surface to most recent without growing', () {
      final LiveSurfaces live = LiveSurfaces();
      expect(live.touch(aT), isEmpty);
      expect(live.touch(bT), isEmpty);
      expect(live.touch(aT), isEmpty);
      expect(live.ids, <String>[bT, aT]);
    });

    test('never holds more than the cap and evicts the least recent', () {
      final LiveSurfaces live = LiveSurfaces(cap: 3);
      live
        ..touch(aT)
        ..touch(aC)
        ..touch(bT);
      expect(live.touch(cT), <String>[aT]);
      expect(live.ids, <String>[aC, bT, cT]);
      // Touching keeps a surface from being the next one out.
      live.touch(aC);
      expect(live.touch(dT), <String>[bT]);
      expect(live.length, 3);
      for (int i = 0; i < 50; i++) {
        live.touch(LiveSurfaces.idOf('s$i', chat: i.isEven));
        expect(live.length, lessThanOrEqualTo(3));
      }
    });

    test('a cap of one keeps only what is on screen', () {
      final LiveSurfaces live = LiveSurfaces(cap: 1)..touch(aT);
      expect(live.touch(aC), <String>[aT]);
      expect(live.ids, <String>[aC]);
    });

    test('drops surfaces of sessions that no longer exist, never the active one', () {
      final LiveSurfaces live = LiveSurfaces()
        ..touch(aT)
        ..touch(aC)
        ..touch(bT);
      final List<String> dropped = live.touch(cT, exists: (String s) => s == 'b');
      expect(dropped, unorderedEquals(<String>[aT, aC]));
      // `c` is not known to exist either, but it is the one on screen.
      expect(live.ids, <String>[bT, cT]);
    });

    test('forget drops both surfaces of a closed tab and nothing else', () {
      final LiveSurfaces live = LiveSurfaces()
        ..touch(aT)
        ..touch(bT)
        ..touch(aC);
      expect(live.forget('a'), unorderedEquals(<String>[aT, aC]));
      expect(live.ids, <String>[bT]);
      expect(live.forget('a'), isEmpty);
      expect(live.forget('missing'), isEmpty);
    });

    test('clear forgets everything', () {
      final LiveSurfaces live = LiveSurfaces()
        ..touch(aT)
        ..touch(bT)
        ..clear();
      expect(live.ids, isEmpty);
    });
  });
}
