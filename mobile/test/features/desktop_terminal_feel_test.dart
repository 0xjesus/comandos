// What makes the native terminal feel native: no «�» from split UTF-8, a PTY
// born at the real size, coalesced resizes, keys that reach tmux/readline,
// a whole-pixel cell with continuous box lines, one wheel report per notch,
// and an honest connection state.

import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;

import 'package:comandos_mobile/core/locator.dart';
import 'package:comandos_mobile/features/chat/pane_rows.dart';
import 'package:comandos_mobile/features/desktop/native_terminal_pane.dart';
import 'package:comandos_mobile/features/notifications/pane_guard.dart';
import 'package:comandos_mobile/ui/palettes.dart';
import 'package:comandos_mobile/ui/style_prefs.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: implementation_imports
import 'package:xterm/src/ui/box_drawing.dart';
// ignore: implementation_imports
import 'package:xterm/src/ui/keyboard_listener.dart';
// ignore: implementation_imports
import 'package:xterm/src/ui/painter.dart';
// ignore: implementation_imports
import 'package:xterm/src/ui/render.dart';
import 'package:xterm/xterm.dart';

class _MemStyleStore implements StylePrefsStore {
  Map<String, Object?>? saved;

  @override
  Future<Map<String, Object?>?> read() async => saved;

  @override
  Future<void> write(Map<String, Object?> value) async => saved = value;
}

class _FakePty implements DesktopPtyHandle {
  _FakePty({required this.rows, required this.cols});

  final int rows;
  final int cols;
  final StreamController<Uint8List> _out = StreamController<Uint8List>.broadcast(sync: true);
  final Completer<int> exit = Completer<int>();
  final List<String> written = <String>[];
  final List<(int rows, int cols)> resizes = <(int, int)>[];
  bool killed = false;

  void emitBytes(List<int> bytes) => _out.add(Uint8List.fromList(bytes));

  void emit(String text) => emitBytes(utf8.encode(text));

  Future<void> close() => _out.close();

  @override
  Stream<Uint8List> get output => _out.stream;

  @override
  Future<int> get exitCode => exit.future;

  @override
  void write(Uint8List data) => written.add(utf8.decode(data));

  @override
  void resize(int rows, int cols) => resizes.add((rows, cols));

  @override
  void kill() => killed = true;
}

void main() {
  final List<_FakePty> ptys = <_FakePty>[];

  DesktopPtyHandle starter({required String session, required int rows, required int cols}) {
    final _FakePty pty = _FakePty(rows: rows, cols: cols);
    ptys.add(pty);
    return pty;
  }

  setUp(() {
    ptys.clear();
    sl.reset();
    DesktopPaletteController.instance.resetForTest();
    StylePrefs.resetForTest(store: _MemStyleStore());
  });

  tearDown(() async {
    for (final _FakePty pty in ptys) {
      await pty.close();
    }
    sl.reset();
    DesktopPaletteController.instance.resetForTest();
    StylePrefs.resetForTest(store: _MemStyleStore());
  });

  Widget host({Size size = const Size(1000, 500), PaneRow? paneRow}) {
    return MaterialApp(
      theme: DesktopPalette.noche.toThemeData(),
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: size.width,
            height: size.height,
            child: NativeTerminalPane(
              session: 'local',
              label: 'local',
              ptyStarter: starter,
              paneRow: paneRow,
            ),
          ),
        ),
      ),
    );
  }

  Terminal terminalOf(WidgetTester tester) => tester.widget<TerminalView>(find.byType(TerminalView)).terminal;

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  }

  group('UTF-8 del PTY', () {
    testWidgets('a 3-byte and a 4-byte character cut at every position decode whole, never as U+FFFD',
        (WidgetTester tester) async {
      await tester.pumpWidget(host());
      await tester.pump();
      final _FakePty pty = ptys.single;

      for (final String ch in <String>['€', '😀']) {
        final List<int> bytes = utf8.encode(ch);
        expect(bytes.length, ch == '€' ? 3 : 4);
        for (int cut = 1; cut < bytes.length; cut++) {
          pty.emit('A');
          pty.emitBytes(bytes.sublist(0, cut));
          pty.emitBytes(bytes.sublist(cut));
          pty.emit('Z\r\n');
        }
        // And one byte per chunk.
        pty.emit('B');
        for (final int b in bytes) {
          pty.emitBytes(<int>[b]);
        }
        pty.emit('Y\r\n');
      }
      await tester.pump();

      final String text = terminalOf(tester).buffer.getText();
      expect(text, isNot(contains('\uFFFD')));
      expect('A€Z'.allMatches(text).length, 2);
      expect('B€Y'.allMatches(text).length, 1);
      expect(RegExp('A😀 ?Z').allMatches(text).length, 3);
      expect(RegExp('B😀 ?Y').allMatches(text).length, 1);

      await unmount(tester);
    });

    testWidgets('a reconnect starts a clean decoder: bytes pending from the old client do not leak',
        (WidgetTester tester) async {
      await tester.pumpWidget(host());
      await tester.pump();
      ptys.single.emit('x');
      // The old client dies holding the first two bytes of «€».
      ptys.single.emitBytes(utf8.encode('€').sublist(0, 2));
      ptys.single.exit.complete(1);
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey<String>('desktop-term-reconnect')));
      await tester.pump();
      expect(ptys, hasLength(2));
      ptys.last.emit('ok\r\n');
      await tester.pump();

      final String text = terminalOf(tester).buffer.getText();
      expect(text, contains('xok'));
      expect(text, isNot(contains('\uFFFD')));

      await unmount(tester);
    });
  });

  group('PTY size', () {
    testWidgets('the PTY is born with the laid-out cols/rows, once, and is not resized afterwards',
        (WidgetTester tester) async {
      await tester.pumpWidget(host());
      await tester.pump();
      expect(ptys, hasLength(1));
      final Terminal term = terminalOf(tester);
      expect(ptys.single.cols, term.viewWidth);
      expect(ptys.single.rows, term.viewHeight);
      // Not the 80x24 the terminal object starts with.
      expect((ptys.single.cols, ptys.single.rows), isNot((80, 24)));

      await tester.pump(const Duration(milliseconds: 300));
      expect(ptys, hasLength(1));
      expect(ptys.single.resizes, isEmpty);

      await unmount(tester);
    });

    testWidgets('a view narrower than the spawn bounds gets its true size right after the start',
        (WidgetTester tester) async {
      await tester.pumpWidget(host(size: const Size(200, 200)));
      await tester.pump();
      final Terminal term = terminalOf(tester);
      expect(term.viewWidth, lessThan(kPtyMinCols));
      // The real tmux starter clamps to the bounds, so the pane follows up
      // with the size the view really has instead of leaving them apart.
      expect(ptys.single.resizes, <(int, int)>[(term.viewHeight, term.viewWidth)]);
      expect(tester.takeException(), isNull);

      await unmount(tester);
    });

    testWidgets('a burst of layout changes sends one resize, with the last size', (WidgetTester tester) async {
      await tester.pumpWidget(host());
      await tester.pump();
      final _FakePty pty = ptys.single;

      for (final double w in <double>[900, 820, 760, 700]) {
        await tester.pumpWidget(host(size: Size(w, 400)));
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(pty.resizes, isEmpty, reason: 'no SIGWINCH per frame');

      await tester.pump(const Duration(milliseconds: 120));
      final Terminal term = terminalOf(tester);
      expect(pty.resizes, <(int, int)>[(term.viewHeight, term.viewWidth)]);
      expect(ptys, hasLength(1));

      await unmount(tester);
    });
  });

  group('Connection state', () {
    testWidgets('connected only after the first byte; a silent attach offers Reconectar; nothing moves',
        (WidgetTester tester) async {
      await tester.pumpWidget(host());
      await tester.pump();
      final Rect before = tester.getRect(find.byType(TerminalView));

      expect(find.text('Conectando a «local»…'), findsOneWidget);
      expect(find.text('Reconectar'), findsNothing);

      await tester.pump(const Duration(seconds: 5));
      expect(find.text('Reconectar'), findsNothing);
      await tester.pump(const Duration(seconds: 2));
      expect(find.text('Sin respuesta de «local» tras 6 s.'), findsOneWidget);
      expect(find.text('Reconectar'), findsOneWidget);
      expect(tester.getRect(find.byType(TerminalView)), before);

      await tester.tap(find.byKey(const ValueKey<String>('desktop-term-reconnect')));
      await tester.pump();
      expect(ptys, hasLength(2));
      expect(ptys.first.killed, isTrue);
      expect(find.text('Conectando a «local»…'), findsOneWidget);
      expect(find.text('Reconectar'), findsNothing);

      ptys.last.emit('hola\r\n');
      await tester.pump();
      expect(find.byKey(const ValueKey<String>('desktop-term-status')), findsNothing);
      expect(tester.getRect(find.byType(TerminalView)), before);

      // No watchdog left behind once connected.
      await tester.pump(const Duration(seconds: 10));
      expect(find.byKey(const ValueKey<String>('desktop-term-status')), findsNothing);

      ptys.last.exit.complete(1);
      await tester.pump();
      await tester.pump();
      expect(find.text('tmux terminó con código 1'), findsOneWidget);
      expect(find.text('Reconectar'), findsOneWidget);
      expect(tester.getRect(find.byType(TerminalView)), before);
      expect(tester.takeException(), isNull);

      await unmount(tester);
    });
  });

  group('VISTA', () {
    testWidgets('one compact control inside the pane header row instead of a bar of its own',
        (WidgetTester tester) async {
      await tester.pumpWidget(host(paneRow: const PaneRow(pane: '%1')));
      await tester.pump();

      final Finder vista = find.byKey(const ValueKey<String>('desktop-term-vista'));
      expect(vista, findsOneWidget);
      final Rect header = tester.getRect(find.byKey(const ValueKey<String>('pane-header-local-%1')));
      final Rect button = tester.getRect(vista);
      expect(button.top, greaterThanOrEqualTo(header.top));
      expect(button.bottom, lessThanOrEqualTo(header.bottom));
      expect(button.left, greaterThanOrEqualTo(header.right));
      // Nothing between the header and the terminal surface.
      final Rect surface = tester.getRect(find.byKey(const ValueKey<String>('desktop-guard:local')));
      expect(surface.top, header.bottom);

      await tester.tap(vista);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      for (final TerminalVisualStyle s in TerminalVisualStyle.values) {
        expect(find.byKey(ValueKey<String>('desktop-vista-${s.id}')), findsOneWidget);
      }
      await tester.tap(find.byKey(const ValueKey<String>('desktop-vista-studio')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(StylePrefs.instance.terminalStyle.value, TerminalVisualStyle.studio);
      expect(find.byKey(const ValueKey<String>('desktop-vista-studio')), findsNothing);
      expect(tester.takeException(), isNull);

      await unmount(tester);
    });

    test('native line heights stay near 1.2 and leave the mobile CSS values alone', () {
      for (final TerminalVisualStyle s in TerminalVisualStyle.values) {
        expect(s.nativeLineHeight, inInclusiveRange(1.15, 1.3), reason: s.id);
        expect(s.nativeLineHeight, lessThan(s.lineHeight), reason: s.id);
      }
    });
  });

  group('Keys', () {
    testWidgets('Shift+Enter, Alt+letter, Ctrl+A and Ctrl+V reach the program', (WidgetTester tester) async {
      final List<String> clipboardCalls = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (MethodCall call) async {
        if (call.method.startsWith('Clipboard.')) clipboardCalls.add(call.method);
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));

      await tester.pumpWidget(host());
      await tester.pump();
      await tester.pump();
      final _FakePty pty = ptys.single;

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      expect(pty.written.join(), '\r');
      pty.written.clear();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      expect(pty.written.join(), '\x1b\r', reason: 'Shift+Enter is ESC CR, not Enter');
      pty.written.clear();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
      await tester.sendKeyEvent(LogicalKeyboardKey.period);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      expect(pty.written.join(), '\x1bb\x1b.', reason: 'Alt is Meta: ESC + lower-case key');
      pty.written.clear();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(pty.written.join(), '\x01\x16', reason: 'Ctrl+A / Ctrl+V are ^A / ^V, not select-all / paste');
      expect(clipboardCalls, isEmpty);
      pty.written.clear();

      // Ctrl+Shift+letter with no binding is a shortcut, never text.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyX);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(pty.written, isEmpty);

      await unmount(tester);
    });

    testWidgets('Ctrl+Shift+V still pastes and Ctrl+Shift+C still copies', (WidgetTester tester) async {
      final List<String> clipboardCalls = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (MethodCall call) async {
        if (call.method == 'Clipboard.getData') {
          clipboardCalls.add(call.method);
          return <String, Object?>{'text': 'pegado'};
        }
        if (call.method == 'Clipboard.setData') clipboardCalls.add(call.method);
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));

      await tester.pumpWidget(host());
      await tester.pump();
      await tester.pump();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(clipboardCalls, <String>['Clipboard.getData']);
      expect(ptys.single.written.join(), 'pegado');

      await unmount(tester);
    });

    test('xterm defaults keep Ctrl+Shift+C / Ctrl+Shift+V and no longer take Ctrl+A or Ctrl+V', () {
      final Map<ShortcutActivator, Intent> shortcuts = defaultTerminalShortcuts;
      bool has(LogicalKeyboardKey key, {required bool shift}) => shortcuts.keys.any(
            (ShortcutActivator a) => a is SingleActivator && a.trigger == key && a.control && a.shift == shift,
          );
      expect(has(LogicalKeyboardKey.keyC, shift: true), isTrue);
      expect(has(LogicalKeyboardKey.keyV, shift: true), isTrue);
      expect(has(LogicalKeyboardKey.keyV, shift: false), isFalse);
      expect(has(LogicalKeyboardKey.keyA, shift: false), isFalse);
    });

    test('input handler: Enter variants and Alt+letter case', () {
      final List<String> out = <String>[];
      final Terminal term = Terminal(platform: TerminalTargetPlatform.linux, onOutput: out.add);
      term.keyInput(TerminalKey.enter);
      term.keyInput(TerminalKey.enter, shift: true);
      term.keyInput(TerminalKey.enter, alt: true);
      term.keyInput(TerminalKey.numpadEnter, shift: true);
      term.keyInput(TerminalKey.enter, ctrl: true);
      term.keyInput(TerminalKey.keyF, alt: true);
      term.keyInput(TerminalKey.keyF, alt: true, shift: true);
      expect(out, <String>['\r', '\x1b\r', '\x1b\r', '\x1b\r', '\r', '\x1bf', '\x1bF']);
    });

    test('dead keys compose like the latam layout expects', () {
      String c(String accent, String ch) => CustomKeyboardListener.composeDeadKey(accent, ch);
      expect(c('\u00b4', 'a'), 'á');
      expect(c('\u00b4', 'E'), 'É');
      expect(c('\u00a8', 'u'), 'ü');
      expect(c('~', 'n'), 'ñ');
      expect(c('^', 'o'), 'ô');
      expect(c('`', 'e'), 'è');
      // Space: the ASCII character a programmer wants from the key.
      expect(c('^', ' '), '^');
      expect(c('`', ' '), '`');
      expect(c('\u00b4', ' '), "'");
      // No composition: nothing typed is lost.
      expect(c('\u00b4', 'x'), "'x");
      expect(CustomKeyboardListener.deadKeyAccent(const LogicalKeyboardKey(0x01500000000 | 0xfe51)), '\u00b4');
      expect(CustomKeyboardListener.deadKeyAccent(const LogicalKeyboardKey(0x01500000000 | 0xfe52)), '^');
      expect(CustomKeyboardListener.deadKeyAccent(LogicalKeyboardKey.keyA), isNull);
    });

    testWidgets('a dead key followed by a vowel types the accented vowel', (WidgetTester tester) async {
      await tester.pumpWidget(host());
      await tester.pump();
      await tester.pump();
      final _FakePty pty = ptys.single;
      final Focus focus = tester.widget<Focus>(
        find.descendant(of: find.byType(CustomKeyboardListener), matching: find.byType(Focus)).first,
      );
      KeyEventResult down(LogicalKeyboardKey logical, PhysicalKeyboardKey physical, [String? character]) {
        return focus.onKeyEvent!(
          focus.focusNode!,
          KeyDownEvent(physicalKey: physical, logicalKey: logical, character: character, timeStamp: Duration.zero),
        );
      }

      const LogicalKeyboardKey deadAcute = LogicalKeyboardKey(0x01500000000 | 0xfe51);
      expect(down(deadAcute, PhysicalKeyboardKey.bracketLeft), KeyEventResult.handled);
      expect(pty.written, isEmpty);
      expect(down(LogicalKeyboardKey.keyA, PhysicalKeyboardKey.keyA, 'a'), KeyEventResult.handled);
      expect(pty.written.join(), 'á');
      pty.written.clear();

      // The accent does not stick to the next key.
      expect(down(LogicalKeyboardKey.keyA, PhysicalKeyboardKey.keyA, 'a'), KeyEventResult.handled);
      expect(pty.written.join(), 'a');

      await unmount(tester);
    });
  });

  group('OSC 52', () {
    testWidgets('writes the clipboard, never reads it, and ignores oversized payloads', (WidgetTester tester) async {
      final List<MethodCall> calls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (MethodCall call) async {
        if (call.method.startsWith('Clipboard.')) calls.add(call);
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));

      await tester.pumpWidget(host());
      await tester.pump();
      final _FakePty pty = ptys.single;

      // tmux form (empty selection, BEL) cut in two chunks.
      final String osc = '\x1b]52;;${base64.encode(utf8.encode('hola ñ'))}\x07';
      pty.emit(osc.substring(0, 9));
      pty.emit(osc.substring(9));
      await tester.pump();
      expect(calls, hasLength(1));
      expect(calls.single.method, 'Clipboard.setData');
      expect((calls.single.arguments as Map<Object?, Object?>)['text'], 'hola ñ');
      calls.clear();

      // A read request is not answered.
      pty.emit('\x1b]52;c;?\x07');
      // Too big to be honoured.
      pty.emit('\x1b]52;c;${'QUFB' * 70000}\x1b\\');
      // Not base64.
      pty.emit('\x1b]52;c;***\x07');
      await tester.pump();
      expect(calls, isEmpty);
      expect(pty.written, isEmpty, reason: 'nothing is reported back to the program');

      await unmount(tester);
    });
  });

  group('Wheel', () {
    testWidgets('one wheel report per notch in mouse mode, touchpad deltas accumulate, 3 arrows a notch otherwise',
        (WidgetTester tester) async {
      await tester.pumpWidget(host());
      await tester.pump();
      final _FakePty pty = ptys.single;
      // Alternate screen with SGR mouse reporting, as under tmux `mouse on`.
      pty.emit('\x1b[?1049h\x1b[?1000h\x1b[?1006h');
      await tester.pump();
      await tester.pump();

      final Offset at = tester.getCenter(find.byType(TerminalView));
      Future<void> scroll(double dy) async {
        await tester.sendEventToBinding(PointerScrollEvent(position: at, scrollDelta: Offset(0, dy)));
        await tester.pump();
      }

      // 64 / 65 are wheel up / down. (68 / 69 would be Shift+wheel, which tmux does not bind.)
      final RegExp wheelDown = RegExp(r'\x1b\[<65;\d+;\d+M');
      final RegExp wheelUp = RegExp(r'\x1b\[<64;\d+;\d+M');

      await scroll(53);
      expect(wheelDown.allMatches(pty.written.join()).length, 1, reason: 'one notch, one report');
      pty.written.clear();

      // Touchpad: small deltas are kept until they add up to a notch.
      await scroll(20);
      await scroll(20);
      expect(pty.written, isEmpty);
      await scroll(20);
      expect(wheelDown.allMatches(pty.written.join()).length, 1);
      pty.written.clear();

      await scroll(-53);
      await scroll(-53);
      expect(wheelUp.allMatches(pty.written.join()).length, 2);
      expect(wheelDown.hasMatch(pty.written.join()), isFalse);
      pty.written.clear();

      // No mouse mode: the wheel becomes cursor keys, three a notch.
      pty.emit('\x1b[?1000l');
      await tester.pump();
      await scroll(53);
      expect(RegExp(r'\x1b(\[|O)B').allMatches(pty.written.join()).length, 3);

      await unmount(tester);
    });
  });

  group('Cell and box drawing', () {
    test('the cell snaps to whole device pixels', () {
      expect(snapCellSizeToDevicePixels(const Size(7.56, 18.63), 1), const Size(8, 19));
      expect(snapCellSizeToDevicePixels(const Size(7.56, 16.2), 1), const Size(8, 16));
      expect(snapCellSizeToDevicePixels(const Size(7.56, 16.2), 2), const Size(7.5, 16));
      expect(snapCellSizeToDevicePixels(const Size(0.2, 0.2), 1), const Size(1, 1));
      for (final double dpr in <double>[1, 1.25, 1.5, 2, 3]) {
        final Size cell = snapCellSizeToDevicePixels(const Size(7.56, 16.2), dpr);
        expect((cell.width * dpr - (cell.width * dpr).round()).abs(), lessThan(1e-9));
        expect((cell.height * dpr - (cell.height * dpr).round()).abs(), lessThan(1e-9));
      }
    });

    testWidgets('the painted grid is the snapped cell: cols and rows follow from it', (WidgetTester tester) async {
      await tester.pumpWidget(host());
      await tester.pump();
      final Terminal term = terminalOf(tester);
      final Size view = tester.getSize(find.byType(TerminalView));
      final double dpr = tester.view.devicePixelRatio;
      final DesktopTerminalPrefs prefs = DesktopPaletteController.instance.terminalPrefs.value;
      final Size raw = calcCharSize(
        TerminalStyle(
          fontFamily: prefs.fontFamily,
          fontSize: prefs.fontSize,
          height: StylePrefs.instance.terminalStyle.value.nativeLineHeight,
        ),
        TextScaler.noScaling,
      );
      final Size cell = snapCellSizeToDevicePixels(raw, dpr);
      expect(term.viewWidth, ((view.width + 1e-3) / cell.width).floor());
      expect(term.viewHeight, ((view.height + 1e-3) / cell.height).floor());

      await unmount(tester);
    });

    testWidgets('box lines span the whole cell, so frames stay continuous', (WidgetTester tester) async {
      const Size cell = Size(8, 16);
      const Color ink = Color(0xFFFFFFFF);

      Future<List<List<bool>>> render(List<List<int>> rows) async {
        final ui.PictureRecorder recorder = ui.PictureRecorder();
        final Canvas canvas = Canvas(recorder);
        for (int r = 0; r < rows.length; r++) {
          for (int c = 0; c < rows[r].length; c++) {
            if (rows[r][c] == 0) continue;
            expect(
              BoxDrawing.paint(canvas, Offset(c * cell.width, r * cell.height), cell, rows[r][c], ink, 1),
              isTrue,
              reason: 'U+${rows[r][c].toRadixString(16)}',
            );
          }
        }
        final int w = (rows.first.length * cell.width).toInt();
        final int h = (rows.length * cell.height).toInt();
        final ui.Image image = await recorder.endRecording().toImage(w, h);
        final ByteData data = (await image.toByteData())!;
        image.dispose();
        return <List<bool>>[
          for (int y = 0; y < h; y++)
            <bool>[for (int x = 0; x < w; x++) data.getUint8((y * w + x) * 4 + 3) > 200],
        ];
      }

      await tester.runAsync(() async {
        // ┌─┐ / │ │ / └─┘ : a closed frame, three cells wide and tall.
        final List<List<bool>> px = await render(<List<int>>[
          <int>[0x250C, 0x2500, 0x2510],
          <int>[0x2502, 0, 0x2502],
          <int>[0x2514, 0x2500, 0x2518],
        ]);
        final int topY = px.indexWhere((List<bool> row) => row.any((bool v) => v));
        final int leftX = px[topY].indexOf(true);
        final int rightX = px[topY].lastIndexOf(true);
        // The top edge has no gap between cells.
        expect(px[topY].sublist(leftX, rightX + 1), everyElement(isTrue));
        expect(rightX - leftX, greaterThan(cell.width * 2 - 2));
        // The left edge runs unbroken through the three rows.
        final int bottomY = px.lastIndexWhere((List<bool> row) => row.any((bool v) => v));
        for (int y = topY; y <= bottomY; y++) {
          expect(px[y][leftX], isTrue, reason: 'left edge at y=$y');
          expect(px[y][rightX], isTrue, reason: 'right edge at y=$y');
        }
        expect(bottomY - topY, greaterThan(cell.height * 2 - 2));

        // A full block fills its cell edge to edge.
        final List<List<bool>> block = await render(<List<int>>[
          <int>[0x2588, 0x2588],
        ]);
        for (final List<bool> row in block) {
          expect(row, everyElement(isTrue));
        }
      });

      // Left to the font: dashed, double and diagonal glyphs, and plain text.
      final ui.PictureRecorder recorder = ui.PictureRecorder();
      final Canvas canvas = Canvas(recorder);
      for (final int cp in <int>[0x2504, 0x2550, 0x2571, 0x41]) {
        expect(BoxDrawing.paint(canvas, Offset.zero, cell, cp, ink, 1), isFalse);
      }
      // Rounded corners and every block element are drawn.
      for (final int cp in <int>[0x256D, 0x256E, 0x256F, 0x2570, for (int b = 0x2580; b <= 0x259F; b++) b]) {
        expect(BoxDrawing.paint(canvas, Offset.zero, cell, cp, ink, 1), isTrue);
      }
      recorder.endRecording().dispose();
    });
  });

  group('Underline', () {
    testWidgets('runs unbroken across cells, spaces included', (WidgetTester tester) async {
      final Terminal term = Terminal();
      term.write('\x1b[4mab  cd\x1b[0m');
      final TerminalPainter painter = TerminalPainter(
        theme: TerminalThemes.defaultTheme,
        textStyle: const TerminalStyle(fontSize: 13.5, height: 1.2),
        textScaler: TextScaler.noScaling,
      );
      final Size cell = painter.cellSize;
      expect(cell.width, cell.width.roundToDouble());
      expect(cell.height, cell.height.roundToDouble());

      await tester.runAsync(() async {
        final ui.PictureRecorder recorder = ui.PictureRecorder();
        painter.paintLine(Canvas(recorder), Offset.zero, term.buffer.lines[0]);
        final int w = (cell.width * 6).toInt();
        final int h = cell.height.toInt();
        final ui.Image image = await recorder.endRecording().toImage(w, h);
        final ByteData data = (await image.toByteData())!;
        image.dispose();
        bool opaque(int x, int y) => data.getUint8((y * w + x) * 4 + 3) > 200;
        // The two space cells hold nothing but the underline.
        final int from = (cell.width * 2).toInt();
        final int to = (cell.width * 4).toInt();
        final List<int> rows = <int>[
          for (int y = 0; y < h; y++)
            if (<int>[for (int x = from; x < to; x++) x].every((int x) => opaque(x, y))) y,
        ];
        expect(rows, isNotEmpty, reason: 'spaces are underlined edge to edge');
        // And that same line crosses all six cells without a gap.
        for (int x = 0; x < w; x++) {
          expect(opaque(x, rows.first), isTrue, reason: 'gap at x=$x');
        }
      });
    });
  });

  group('Synchronized output (DEC 2026)', () {
    testWidgets('repaints wait for the end of the update, with a safety timeout', (WidgetTester tester) async {
      final Terminal term = Terminal();
      int notified = 0;
      term.addListener(() => notified++);

      term.write('plain');
      expect(notified, 1);

      // A redraw split across PTY chunks.
      term.write('\x1b[?2026hhalf a fr');
      term.write('ame, still half');
      expect(notified, 1, reason: 'no repaint of a half-drawn frame');
      expect(term.synchronizedUpdate, isTrue);
      term.write(' done\x1b[?2026l');
      expect(notified, 2);
      expect(term.synchronizedUpdate, isFalse);

      // Begin and end inside one chunk: one repaint, no timer left behind.
      term.write('\x1b[?2026hwhole\x1b[?2026l');
      expect(notified, 3);

      // A program that never ends the update cannot freeze the screen.
      term.write('\x1b[?2026hstuck');
      expect(notified, 3);
      await tester.pump(Terminal.synchronizedUpdateTimeout + const Duration(milliseconds: 10));
      expect(notified, 4);
      expect(term.synchronizedUpdate, isFalse);
      term.write('after');
      expect(notified, 5);

      // dispose() releases a pending timeout.
      term.write('\x1b[?2026hpending');
      term.dispose();
      await tester.pump(const Duration(seconds: 1));
      expect(notified, 5);
    });

    test('an OSC that never terminates is dropped instead of swallowing the stream', () {
      final Terminal term = Terminal();
      term.write('\x1b]52;c;${'A' * (600 * 1024)}');
      term.write('\r\nvisible');
      expect(term.buffer.getText(), contains('visible'));
    });
  });

  group('Kept alive but hidden', () {
    Widget hostShown(bool shown) => MaterialApp(
          theme: DesktopPalette.noche.toThemeData(),
          home: Scaffold(
            body: Offstage(
              offstage: !shown,
              child: TickerMode(
                enabled: shown,
                child: NativeTerminalPane(
                  key: const ValueKey<String>('kept'),
                  session: 'local',
                  label: 'local',
                  ptyStarter: starter,
                ),
              ),
            ),
          ),
        );

    Terminal keptTerminal(WidgetTester tester) =>
        tester.widget<TerminalView>(find.byType(TerminalView, skipOffstage: false)).terminal;

    testWidgets('hidden output is gathered and written in batches, and at once when shown again',
        (WidgetTester tester) async {
      await tester.pumpWidget(hostShown(true));
      await tester.pump();
      await tester.pump();
      expect(ptys, hasLength(1));
      ptys.single.emit('first\r\n');
      await tester.pump();
      expect(keptTerminal(tester).buffer.getText(), contains('first'));

      // Hidden: the same pane and PTY, nothing torn down.
      await tester.pumpWidget(hostShown(false));
      await tester.pump();
      expect(ptys, hasLength(1));
      expect(ptys.single.killed, isFalse);

      // A burst while hidden is not written (no frame asked) until the batch
      // timer fires…
      ptys.single.emit('hidden-one\r\n');
      ptys.single.emit('hidden-two\r\n');
      await tester.pump(const Duration(milliseconds: 100));
      expect(keptTerminal(tester).buffer.getText(), isNot(contains('hidden-one')));
      await tester.pump(const Duration(milliseconds: 400));
      final String batched = keptTerminal(tester).buffer.getText();
      expect(batched, contains('hidden-one'));
      expect(batched, contains('hidden-two'));

      // …and what is pending when the pane comes back is written right away,
      // in order, before anything new.
      ptys.single.emit('late\r\n');
      await tester.pump(const Duration(milliseconds: 50));
      expect(keptTerminal(tester).buffer.getText(), isNot(contains('late')));
      await tester.pumpWidget(hostShown(true));
      await tester.pump();
      expect(keptTerminal(tester).buffer.getText(), contains('late'));
      ptys.single.emit('after\r\n');
      await tester.pump();
      final String shownText = keptTerminal(tester).buffer.getText();
      expect(shownText.indexOf('late'), lessThan(shownText.indexOf('after')));

      await unmount(tester);
      expect(ptys.single.killed, isTrue);
    });

    testWidgets('a hidden pane does not resize its PTY; it takes the size of the moment it is shown',
        (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1000, 600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(hostShown(true));
      await tester.pump();
      await tester.pump();
      ptys.single.emit('x');
      await tester.pump(const Duration(milliseconds: 200));
      final int before = ptys.single.resizes.length;

      await tester.pumpWidget(hostShown(false));
      await tester.pump();
      // The window changes size twice while the pane is hidden.
      await tester.binding.setSurfaceSize(const Size(700, 400));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.binding.setSurfaceSize(const Size(820, 460));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(ptys.single.resizes.length, before, reason: 'no SIGWINCH while hidden');

      await tester.pumpWidget(hostShown(true));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(ptys.single.resizes.length, before + 1, reason: 'one resize, with the final size');
      final Terminal term = keptTerminal(tester);
      expect(ptys.single.resizes.last, (term.viewHeight, term.viewWidth));

      await unmount(tester);
    });

    testWidgets('a hidden pane leaves no timer behind when it is disposed with output pending',
        (WidgetTester tester) async {
      await tester.pumpWidget(hostShown(true));
      await tester.pump();
      await tester.pump();
      ptys.single.emit('x');
      await tester.pump();
      await tester.pumpWidget(hostShown(false));
      await tester.pump();
      ptys.single.emit('pending');
      await tester.pump(const Duration(milliseconds: 50));
      // Unmounting with the batch timer armed: the test binding fails the
      // test if a timer is still pending afterwards.
      await unmount(tester);
      expect(ptys.single.killed, isTrue);
    });
  });

  group('Links', () {
    final List<String> opened = <String>[];

    /// What the desktop answers to «open this».
    bool canOpen = true;

    setUp(() {
      opened.clear();
      canOpen = true;
    });

    /// Two tmux panes side by side, a border column between them.
    List<TmuxPaneGeometry> sideBySide(int cols, int rows) {
      final int mid = cols ~/ 2;
      return <TmuxPaneGeometry>[
        TmuxPaneGeometry(id: '%0', left: 0, top: 1, width: mid, height: rows - 1, active: true),
        TmuxPaneGeometry(id: '%1', left: mid + 1, top: 1, width: cols - mid - 1, height: rows - 1, active: false),
      ];
    }

    Widget linkHost({
      bool shown = true,
      int panes = 1,
      Map<String, PaneGuardInfo> guards = const <String, PaneGuardInfo>{},
    }) =>
        MaterialApp(
          theme: DesktopPalette.noche.toThemeData(),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 700,
                height: 400,
                child: Offstage(
                  offstage: !shown,
                  child: TickerMode(
                    enabled: shown,
                    child: NativeTerminalPane(
                      key: const ValueKey<String>('links'),
                      session: 'local',
                      label: 'local',
                      ptyStarter: starter,
                      splitPaneCount: panes,
                      splitGuards: guards,
                      paneGeometryLoader: (String _) async =>
                          ptys.isEmpty ? const <TmuxPaneGeometry>[] : sideBySide(ptys.last.cols, ptys.last.rows),
                      openTarget: (String target) async {
                        opened.add(target);
                        return canOpen;
                      },
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

    TerminalView viewOf(WidgetTester tester) => tester.widget<TerminalView>(find.byType(TerminalView));

    TerminalController controllerOf(WidgetTester tester) => viewOf(tester).controller!;

    /// The middle of the cell at column [x] of buffer row [y], on screen.
    Offset cellAt(WidgetTester tester, int x, int y) {
      final RenderTerminal render = tester.state<TerminalViewState>(find.byType(TerminalView)).renderTerminal;
      final Size cell = render.cellSize;
      return render.localToGlobal(render.getOffset(CellOffset(x, y)) + Offset(cell.width / 2, cell.height / 2));
    }

    const Offset outside = Offset(100, 520);

    Future<TestGesture> mouseAt(WidgetTester tester) async {
      final TestGesture mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: outside);
      addTearDown(mouse.removePointer);
      return mouse;
    }

    Future<void> start(
      WidgetTester tester,
      String text, {
      int panes = 1,
      Map<String, PaneGuardInfo> guards = const <String, PaneGuardInfo>{},
    }) async {
      await tester.pumpWidget(linkHost(panes: panes, guards: guards));
      await tester.pump();
      ptys.single.emit(text);
      await tester.pump();
      await tester.pump();
    }

    Future<void> click(WidgetTester tester, TestGesture mouse, Offset at) async {
      await mouse.moveTo(at);
      await tester.pump();
      await mouse.down(at);
      await mouse.up();
      // Past the double-tap window the gesture detector keeps a timer for.
      await tester.pump(const Duration(milliseconds: 400));
    }

    testWidgets('hovering a link tints it without the punctuation after it, and leaving clears it',
        (WidgetTester tester) async {
      await start(tester, 'ver https://x.dev/a. fin');
      final TestGesture mouse = await mouseAt(tester);
      expect(controllerOf(tester).highlights, isEmpty);

      await mouse.moveTo(cellAt(tester, 6, 0));
      await tester.pump();
      final TerminalHighlight mark = controllerOf(tester).highlights.single;
      expect(mark.range!.begin, const CellOffset(4, 0));
      expect(mark.range!.end, const CellOffset(4 + 'https://x.dev/a'.length, 0), reason: 'the dot stays out');
      expect(mark.color, DesktopPalette.noche.brand.withValues(alpha: 0.22));

      // Along the same link the tint is the same object: nothing is rebuilt.
      await mouse.moveTo(cellAt(tester, 12, 0));
      await tester.pump();
      expect(identical(controllerOf(tester).highlights.single, mark), isTrue);

      // On the dot after it, on plain text and outside the pane: no tint.
      await mouse.moveTo(cellAt(tester, 4 + 'https://x.dev/a'.length, 0));
      await tester.pump();
      expect(controllerOf(tester).highlights, isEmpty);
      await mouse.moveTo(cellAt(tester, 6, 0));
      await tester.pump();
      expect(controllerOf(tester).highlights, hasLength(1));
      await mouse.moveTo(cellAt(tester, 1, 0));
      await tester.pump();
      expect(controllerOf(tester).highlights, isEmpty);
      await mouse.moveTo(cellAt(tester, 6, 0));
      await tester.pump();
      expect(controllerOf(tester).highlights, hasLength(1));
      await mouse.moveTo(outside);
      await tester.pump();
      expect(controllerOf(tester).highlights, isEmpty);

      await unmount(tester);
    });

    testWidgets('the hand cursor shows only over a link with Ctrl down, and follows the key without a move',
        (WidgetTester tester) async {
      await start(tester, 'ver https://x.dev/a. fin');
      final TestGesture mouse = await mouseAt(tester);
      expect(viewOf(tester).mouseCursor, SystemMouseCursors.text);

      // Ctrl over plain text: still the text cursor.
      await mouse.moveTo(cellAt(tester, 1, 0));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(viewOf(tester).mouseCursor, SystemMouseCursors.text);

      // Moving onto the link with Ctrl held.
      await mouse.moveTo(cellAt(tester, 6, 0));
      await tester.pump();
      expect(viewOf(tester).mouseCursor, SystemMouseCursors.click);

      // Releasing and pressing Ctrl with the mouse still.
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(viewOf(tester).mouseCursor, SystemMouseCursors.text);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(viewOf(tester).mouseCursor, SystemMouseCursors.click);

      // Leaving the pane with Ctrl held.
      await mouse.moveTo(outside);
      await tester.pump();
      expect(viewOf(tester).mouseCursor, SystemMouseCursors.text);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();

      await unmount(tester);
    });

    testWidgets('Ctrl+click opens the trimmed link; a plain click opens nothing', (WidgetTester tester) async {
      await start(tester, 'ver (https://es.wikipedia.org/wiki/A_(b)). fin\r\nen /home/u/notas.txt hay mas');
      final TestGesture mouse = await mouseAt(tester);

      await click(tester, mouse, cellAt(tester, 10, 0));
      expect(opened, isEmpty);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await click(tester, mouse, cellAt(tester, 10, 0));
      expect(opened, <String>['https://es.wikipedia.org/wiki/A_(b)']);

      // The parenthesis and the dot that close the sentence are not the
      // link, and are not read as the file path `//es.wikipedia.org/…` either.
      opened.clear();
      final int tail = 'ver (https://es.wikipedia.org/wiki/A_(b)'.length;
      await click(tester, mouse, cellAt(tester, tail, 0));
      await click(tester, mouse, cellAt(tester, tail + 1, 0));
      expect(opened, isEmpty);

      // File paths still open with Ctrl+click.
      await click(tester, mouse, cellAt(tester, 8, 1));
      expect(opened, <String>['/home/u/notas.txt']);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await mouse.moveTo(outside);
      await tester.pump();

      await unmount(tester);
    });

    testWidgets('with the program taking the mouse (tmux «mouse on») Ctrl+click still opens the link',
        (WidgetTester tester) async {
      await start(tester, '\x1b[?1000h\x1b[?1006hver https://x.dev/a, fin');
      final ptyOut = ptys.single.written;
      final TestGesture mouse = await mouseAt(tester);
      final RegExp press = RegExp(r'\x1b\[<\d+;\d+;\d+M');

      // A plain click belongs to the program.
      ptyOut.clear();
      await click(tester, mouse, cellAt(tester, 6, 0));
      expect(press.hasMatch(ptyOut.join()), isTrue);
      expect(opened, isEmpty);

      // Ctrl over the link: the click opens it and the program hears nothing.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      ptyOut.clear();
      await click(tester, mouse, cellAt(tester, 6, 0));
      expect(opened, <String>['https://x.dev/a']);
      expect(press.hasMatch(ptyOut.join()), isFalse);

      // Ctrl released: clicks reach the program again.
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      ptyOut.clear();
      await click(tester, mouse, cellAt(tester, 6, 0));
      expect(press.hasMatch(ptyOut.join()), isTrue);
      expect(opened, hasLength(1));
      await mouse.moveTo(outside);
      await tester.pump();

      await unmount(tester);
    });

    testWidgets('a link cut by the right edge is one link: wrapped by the terminal or drawn row by row (tmux)',
        (WidgetTester tester) async {
      await start(tester, '');
      final int cols = terminalOf(tester).viewWidth;
      final String url = 'https://x.dev/${'a' * cols}/fin';
      final String text = 'ir $url. listo';

      // Rows 0-1: the terminal wraps it. Rows 3-4: each row is placed with a
      // cursor move, as tmux does, so nothing flags the second as wrapped.
      ptys.single.emit(text);
      ptys.single.emit('\x1b[4;1H${text.substring(0, cols)}\x1b[5;1H${text.substring(cols)}');
      await tester.pump();
      await tester.pump();
      expect(terminalOf(tester).buffer.lines[1].isWrapped, isTrue);
      expect(terminalOf(tester).buffer.lines[4].isWrapped, isFalse);

      final TestGesture mouse = await mouseAt(tester);
      final int rest = text.length - cols - '. listo'.length;
      for (final int top in <int>[0, 3]) {
        for (final Offset at in <Offset>[cellAt(tester, 10, top), cellAt(tester, 2, top + 1)]) {
          await mouse.moveTo(at);
          await tester.pump();
          final BufferRange range = controllerOf(tester).highlights.single.range!;
          expect(range.begin, CellOffset(3, top), reason: 'row $top');
          expect(range.end, CellOffset(rest, top + 1), reason: 'row $top');
        }
      }

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await click(tester, mouse, cellAt(tester, 2, 4));
      expect(opened, <String>[url]);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await mouse.moveTo(outside);
      await tester.pump();

      await unmount(tester);
    });

    testWidgets('two tmux panes side by side: a link at the right edge is never joined to the left pane\'s text',
        (WidgetTester tester) async {
      await start(tester, '', panes: 2);
      final int cols = terminalOf(tester).viewWidth;
      final int mid = cols ~/ 2;
      String fill(String head, String ch, int width) => head + ch * (width - head.length);
      final String leftUrl = fill('https://l.dev/', 'a', mid - 3);
      final String rightUrl = fill('https://r.dev/', 'b', cols - mid - 1 - 4);
      // Row 0: both panes written up to their last column. Row 1: the left
      // pane goes on with other text; the right one with the rest of its link.
      final String row0 = 'ir $leftUrl│ver $rightUrl';
      final String row1 = '${'Done. sigue'.padRight(mid)}│ccc/fin';
      expect(row0.length, cols);
      ptys.single.emit('\x1b[1;1H$row0\x1b[2;1H$row1');
      await tester.pump();
      await tester.pump();
      expect(terminalOf(tester).buffer.lines[1].isWrapped, isFalse);

      final TestGesture mouse = await mouseAt(tester);
      // Right pane: the link stops with the row, «Done» is not glued to it.
      await mouse.moveTo(cellAt(tester, mid + 10, 0));
      await tester.pump();
      BufferRange range = controllerOf(tester).highlights.single.range!;
      expect(range.begin, CellOffset(mid + 5, 0));
      expect(range.end, CellOffset(cols, 0));
      // Left pane: the border ends the link.
      await mouse.moveTo(cellAt(tester, 6, 0));
      await tester.pump();
      range = controllerOf(tester).highlights.single.range!;
      expect(range.begin, const CellOffset(3, 0));
      expect(range.end, CellOffset(mid, 0));
      // Under them there is no link at all.
      await mouse.moveTo(cellAt(tester, 2, 1));
      await tester.pump();
      expect(controllerOf(tester).highlights, isEmpty);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await click(tester, mouse, cellAt(tester, mid + 10, 0));
      await click(tester, mouse, cellAt(tester, 6, 0));
      expect(opened, <String>[rightUrl, leftUrl]);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await mouse.moveTo(outside);
      await tester.pump();

      await unmount(tester);
    });

    testWidgets('one pane: a row that only fills the width and a quote under a link at the edge are not glued',
        (WidgetTester tester) async {
      await start(tester, '');
      final int cols = terminalOf(tester).viewWidth;
      final String prose = '${('palabras ' * cols).substring(0, cols - 1)}x';
      final String url = 'https://x.dev/${'a' * (cols - 'ir https://x.dev/'.length)}';
      ptys.single.emit('\x1b[1;1H$prose\x1b[2;1Hhttps://y.dev/b fin\x1b[4;1Hir $url\x1b[5;1H"cita" y mas');
      await tester.pump();
      await tester.pump();

      final TestGesture mouse = await mouseAt(tester);
      await mouse.moveTo(cellAt(tester, 4, 1));
      await tester.pump();
      BufferRange range = controllerOf(tester).highlights.single.range!;
      expect(range.begin, const CellOffset(0, 1));
      expect(range.end, CellOffset('https://y.dev/b'.length, 1));
      await mouse.moveTo(cellAt(tester, 8, 3));
      await tester.pump();
      range = controllerOf(tester).highlights.single.range!;
      expect(range.begin, const CellOffset(3, 3));
      expect(range.end, CellOffset(cols, 3));

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await click(tester, mouse, cellAt(tester, 4, 1));
      await click(tester, mouse, cellAt(tester, 8, 3));
      expect(opened, <String>['https://y.dev/b', url]);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await mouse.moveTo(outside);
      await tester.pump();

      await unmount(tester);
    });

    testWidgets('wide characters before a link do not shift it', (WidgetTester tester) async {
      await start(tester, '日本語 🚀 https://x.dev/a. fin');
      final TestGesture mouse = await mouseAt(tester);
      // 日本語 takes six cells, the blank one, the emoji two, the blank one.
      const int at = 10;
      await mouse.moveTo(cellAt(tester, at, 0));
      await tester.pump();
      final BufferRange range = controllerOf(tester).highlights.single.range!;
      expect(range.begin, const CellOffset(at, 0));
      expect(range.end, const CellOffset(at + 'https://x.dev/a'.length, 0));
      await mouse.moveTo(cellAt(tester, at - 1, 0));
      await tester.pump();
      expect(controllerOf(tester).highlights, isEmpty);
      await mouse.moveTo(outside);
      await tester.pump();

      await unmount(tester);
    });

    testWidgets('the screen redrawn under a still pointer drops the tint', (WidgetTester tester) async {
      await start(tester, 'ver https://x.dev/a. fin');
      final TestGesture mouse = await mouseAt(tester);
      await mouse.moveTo(cellAt(tester, 6, 0));
      await tester.pump();
      expect(controllerOf(tester).highlights, hasLength(1));

      // The row is erased and rewritten with something else.
      ptys.single.emit('\x1b[1;1H\x1b[2Kotra cosa sin enlaces');
      await tester.pump();
      await tester.pump();
      expect(controllerOf(tester).highlights, isEmpty);

      // And a link written where the pointer rests is tinted without a move.
      ptys.single.emit('\x1b[1;1H\x1b[2Kya https://y.dev/b');
      await tester.pump();
      await tester.pump();
      final TerminalHighlight mark = controllerOf(tester).highlights.single;
      expect(mark.range!.begin, const CellOffset(3, 0));
      await mouse.moveTo(outside);
      await tester.pump();

      await unmount(tester);
    });

    testWidgets('the wheel scrolling the text away under a still pointer drops the tint', (WidgetTester tester) async {
      final String filler = <String>[for (int i = 0; i < 80; i++) 'linea $i\r\n'].join();
      await start(tester, '${filler}ver https://x.dev/a. fin');
      final Terminal terminal = terminalOf(tester);
      final int row = terminal.buffer.absoluteCursorY;
      expect(row, greaterThan(terminal.viewHeight), reason: 'there is scrollback');

      final TestGesture mouse = await mouseAt(tester);
      final Offset at = cellAt(tester, 6, row);
      await mouse.moveTo(at);
      await tester.pump();
      expect(controllerOf(tester).highlights.single.range!.begin, CellOffset(4, row));

      await tester.sendEventToBinding(PointerScrollEvent(position: at, scrollDelta: const Offset(0, -120)));
      await tester.pump();
      await tester.pump();
      expect(controllerOf(tester).highlights, isEmpty, reason: 'another row is under the pointer now');
      await mouse.moveTo(outside);
      await tester.pump();

      await unmount(tester);
    });

    testWidgets('resting on a link shows how to open it; the note goes with the pointer', (WidgetTester tester) async {
      await start(tester, 'ver https://x.dev/a. fin');
      final TestGesture mouse = await mouseAt(tester);
      const ValueKey<String> hint = ValueKey<String>('desktop-term-link-hint');

      await mouse.moveTo(cellAt(tester, 6, 0));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(hint), findsNothing, reason: 'not while the pointer is passing by');
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(hint), findsOneWidget);
      expect(find.text('Ctrl+clic para abrir'), findsOneWidget);
      expect(find.text('https://x.dev/a'), findsOneWidget);
      // The pointer is on the first row: the note sits at the bottom, away from it.
      expect(tester.getTopLeft(find.byKey(hint)).dy, greaterThan(200));

      await mouse.moveTo(cellAt(tester, 1, 0));
      await tester.pump();
      expect(find.byKey(hint), findsNothing);
      await mouse.moveTo(outside);
      await tester.pump();

      await unmount(tester);
    });

    testWidgets('the note is painted over the per-split Context Guard bars, not under them',
        (WidgetTester tester) async {
      PaneGuardInfo guard(String pane) => PaneGuardInfo(
            session: 'local',
            pane: pane,
            project: 'p',
            tokens: 245000,
            threshold: 350000,
            sleepActive: false,
            urgent: false,
            critical: false,
            eventKey: 'warn-$pane',
            costMultiplier: 2.5,
          );
      await start(
        tester,
        '\r\n\r\nver https://x.dev/a. fin',
        panes: 2,
        guards: <String, PaneGuardInfo>{'%0': guard('%0'), '%1': guard('%1')},
      );
      // Past the wait the pane takes before asking tmux for its rectangles.
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump();
      final Finder bar = find.byKey(const ValueKey<String>('desktop-split-guard-pos:%0'));
      expect(bar, findsOneWidget);

      final TestGesture mouse = await mouseAt(tester);
      await mouse.moveTo(cellAt(tester, 6, 2));
      await tester.pump(const Duration(milliseconds: 600));
      final Finder hint = find.byKey(const ValueKey<String>('desktop-term-link-hint'));
      expect(hint, findsOneWidget);

      final Stack stack = tester.widget<Stack>(find.ancestor(of: bar, matching: find.byType(Stack)).first);
      final Widget hintSlot = tester.widget(find.ancestor(of: hint, matching: find.byType(Positioned)).first);
      final int hintAt = stack.children.indexOf(hintSlot);
      expect(hintAt, greaterThan(stack.children.indexOf(tester.widget(bar))), reason: 'later in the Stack is on top');
      expect(
        hintAt,
        greaterThan(stack.children.indexOf(tester.widget(find.byKey(const ValueKey<String>('desktop-split-guard-pos:%1'))))),
      );
      await mouse.moveTo(outside);
      await tester.pump();

      await unmount(tester);
    });

    testWidgets('a link or a path the desktop cannot open is copied and said whole: Ctrl+click and the menu',
        (WidgetTester tester) async {
      final List<String> copied = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (MethodCall call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map<Object?, Object?>)['text']! as String);
        }
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      // Short enough for one row of the narrow test view.
      const String url = 'https://x.dev/r?a=1&b=2#ancla';

      await start(tester, 'ver $url. fin\r\nen /home/u/notas.txt hay mas\r\ny https://ok.dev/z');
      final TestGesture mouse = await mouseAt(tester);

      // The desktop cannot: the link is on the clipboard and the notice
      // names it whole.
      canOpen = false;
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await click(tester, mouse, cellAt(tester, 6, 0));
      await tester.pump();
      expect(opened, <String>[url]);
      expect(copied, <String>[url]);
      expect(find.text('No se pudo abrir · enlace copiado: $url'), findsOneWidget);

      await click(tester, mouse, cellAt(tester, 8, 1));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(copied, <String>[url, '/home/u/notas.txt']);
      expect(find.text('No se pudo abrir · ruta copiada: /home/u/notas.txt'), findsOneWidget);
      expect(find.textContaining('enlace copiado'), findsNothing, reason: 'one notice at a time');

      // It opens: nothing else is copied and nothing new is said.
      canOpen = true;
      await click(tester, mouse, cellAt(tester, 4, 2));
      await tester.pump();
      expect(opened.last, 'https://ok.dev/z');
      expect(copied, hasLength(2));
      expect(find.textContaining('ok.dev'), findsNothing);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await mouse.moveTo(outside);
      await tester.pump();

      // The same from the context menu.
      canOpen = false;
      copied.clear();
      await tester.tapAt(cellAt(tester, 6, 0), buttons: kSecondaryButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Abrir enlace en navegador'));
      await tester.pumpAndSettle();
      expect(copied, <String>[url]);
      expect(find.text('No se pudo abrir · enlace copiado: $url'), findsOneWidget);

      await unmount(tester);
    });

    testWidgets('the context menu opens and copies the trimmed link', (WidgetTester tester) async {
      await start(tester, 'ver https://x.dev/a). fin');
      await tester.tapAt(cellAt(tester, 6, 0), buttons: kSecondaryButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Abrir enlace en navegador'));
      await tester.pumpAndSettle();
      expect(opened, <String>['https://x.dev/a']);

      await unmount(tester);
    });

    testWidgets('unmounted or hidden under the pointer, the pane leaves no tint, timer or listener behind',
        (WidgetTester tester) async {
      await start(tester, 'ver https://x.dev/a. fin');
      final TestGesture mouse = await mouseAt(tester);
      await mouse.moveTo(cellAt(tester, 6, 0));
      await tester.pump();
      final TerminalController controller = controllerOf(tester);
      expect(controller.highlights, hasLength(1));

      // Hidden (another tab on screen): the pointer is no longer over it.
      await tester.pumpWidget(linkHost(shown: false));
      await tester.pump();
      await tester.pump();
      expect(controller.highlights, isEmpty);

      // Shown again and unmounted with the note's timer armed and Ctrl down:
      // a pending timer would fail the test, and so would a key handler that
      // outlived the pane and touched its disposed controller.
      await tester.pumpWidget(linkHost());
      await tester.pump();
      await mouse.moveTo(cellAt(tester, 7, 0));
      await tester.pump();
      expect(controller.highlights, hasLength(1));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(viewOf(tester).mouseCursor, SystemMouseCursors.click);
      await unmount(tester);
      expect(controller.highlights, isEmpty);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
    });
  });
}
