import 'package:comandos_mobile/core/models/transcript.dart';
import 'package:comandos_mobile/features/chat/markdown.dart';
import 'package:comandos_mobile/features/chat/message_view.dart';
import 'package:comandos_mobile/ui/palettes.dart';
import 'package:comandos_mobile/ui/style_prefs.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('formatMessageTime formats human-readable relative and calendar dates', () {
    final DateTime now = DateTime(2026, 12, 30, 15, 30, 0);
    int ago(Duration d) => now.subtract(d).millisecondsSinceEpoch;

    expect(formatMessageTime(ago(const Duration(seconds: 12)), now: now), 'ahora');
    expect(formatMessageTime(ago(const Duration(minutes: 4)), now: now), 'hace 4 min');
    expect(formatMessageTime(ago(const Duration(hours: 2)), now: now), 'hace 2 h');
    expect(formatMessageTime(DateTime(2026, 12, 30, 8, 5).millisecondsSinceEpoch, now: now), 'hoy · 08:05');
    expect(formatMessageTime(DateTime(2026, 12, 29, 21, 14).millisecondsSinceEpoch, now: now), 'ayer · 21:14');
    expect(formatMessageTime(DateTime(2026, 11, 18, 9, 30).millisecondsSinceEpoch, now: now), '18 nov · 09:30');
    expect(formatMessageTime(DateTime(2025, 4, 2, 16, 45).millisecondsSinceEpoch, now: now), '2 abr 2025 · 16:45');
  });

  test('ChatMessage.tryParse preserves ts milliseconds and ignores invalid values', () {
    final ChatMessage? withTs = ChatMessage.tryParse(<String, Object?>{
      'r': 'a',
      't': 'Listo.',
      'id': 'k:1.0',
      'ts': 1798610728182,
    });
    expect(withTs, isNotNull);
    expect(withTs!.tsMs, 1798610728182);

    final ChatMessage? noTs = ChatMessage.tryParse(<String, Object?>{'r': 'u', 't': 'hola', 'id': 'k:0.0'});
    expect(noTs!.tsMs, isNull);
  });

  testWidgets('discreet timestamps render cleanly without overflow across all 5 views on narrow mobile', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final int tsUser = DateTime.now().subtract(const Duration(minutes: 5)).millisecondsSinceEpoch;
    final int tsAi = DateTime.now().subtract(const Duration(minutes: 4)).millisecondsSinceEpoch;
    final BubbleEdits edits = BubbleEdits();
    addTearDown(edits.dispose);

    final ChatMessage userMsg = ChatMessage(ChatRole.user, 'Revisa los logs del servidor', id: 'm1', tsMs: tsUser);
    final ChatMessage aiMsg = ChatMessage(ChatRole.assistant, 'Todo sano en producción.', id: 'm2', tsMs: tsAi);
    final ChatMessage toolMsg = ChatMessage(ChatRole.tool, 'bash · systemctl status', id: 'm3', tsMs: tsAi);

    for (final ChatMarkdownStyle style in ChatMarkdownStyle.values) {
      await tester.pumpWidget(
        MaterialApp(
          theme: DesktopPalette.noche.toThemeData(),
          home: Scaffold(
            body: ChatStyleScope(
              style: style,
              child: ListView(
                padding: const EdgeInsets.all(12),
                children: <Widget>[
                  MessageView(userMsg, edits: edits, desktop: false),
                  const SizedBox(height: 8),
                  MessageView(toolMsg, edits: edits, desktop: false),
                  const SizedBox(height: 8),
                  MessageView(aiMsg, edits: edits, desktop: false),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('hace 5 min'), findsOneWidget, reason: 'user ts in ${style.id}');
      expect(find.text('hace 4 min'), findsNWidgets(2), reason: 'tool + ai ts in ${style.id}');
      expect(tester.takeException(), isNull, reason: 'no overflow in ${style.id}');
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
