import 'package:comandos_mobile/features/chat/markdown.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'active search match gets high-contrast key and ensureVisible centers it inside a long scrollable message',
    (WidgetTester tester) async {
      final GlobalKey activeKey = GlobalKey(debugLabel: 'test-active-match');
      final ScrollController scroll = ScrollController();

      // Build a tall message (~30 paragraphs) with 3 occurrences of "TARGET_WORD"
      // at top, middle, and bottom so occurrence #1 (middle) starts off-screen.
      final String longMd = <String>[
        'Paragraph 0 has TARGET_WORD near the top.',
        for (int i = 1; i <= 18; i++)
          'Filler paragraph $i with plenty of text to push the next occurrence well below the initial viewport fold so scrolling is truly required.',
        'Paragraph 19 has TARGET_WORD right in the deep middle of the message.',
        for (int i = 20; i <= 36; i++)
          'More filler paragraph $i to ensure there is scrollable room below the middle match so alignment 0.45 can center it cleanly.',
        'Paragraph 37 has TARGET_WORD near the bottom.',
      ].join('\n\n');

      final List<MdBlock> blocks = parseMarkdown(longMd);

      Widget harness(int activeOccurrence) {
        return MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 400,
              width: 500,
              child: MarkdownSearchScope(
                query: 'TARGET_WORD',
                activeMessageId: 'm1',
                activeOccurrence: activeOccurrence,
                activeMatchKey: activeKey,
                generation: activeOccurrence,
                child: SingleChildScrollView(
                  controller: scroll,
                  child: SearchMessageScope(
                    messageId: 'm1',
                    tracker: SearchMatchTracker(),
                    child: MarkdownView(blocks),
                  ),
                ),
              ),
            ),
          ),
        );
      }

      // Mount targeting occurrence #1 (deep middle)
      await tester.pumpWidget(harness(1));
      await tester.pump();

      expect(activeKey.currentContext, isNotNull);

      await Scrollable.ensureVisible(
        activeKey.currentContext!,
        alignment: 0.45,
        duration: Duration.zero,
      );
      await tester.pump();

      final RenderBox box =
          activeKey.currentContext!.findRenderObject()! as RenderBox;
      final Offset topLeft = box.localToGlobal(Offset.zero);

      // Viewport is 400px tall -> 45% is ~180px. Verify active match sits cleanly
      // in the middle band (120px..260px), never hidden at top or bottom edge!
      expect(topLeft.dy, greaterThan(110));
      expect(topLeft.dy, lessThan(260));

      // Now jump to occurrence #2 (near bottom) and verify it also becomes visible!
      await tester.pumpWidget(harness(2));
      await tester.pump();
      expect(activeKey.currentContext, isNotNull);
      await Scrollable.ensureVisible(
        activeKey.currentContext!,
        alignment: 0.45,
        duration: Duration.zero,
      );
      await tester.pump();

      final RenderBox box2 =
          activeKey.currentContext!.findRenderObject()! as RenderBox;
      final Offset topLeft2 = box2.localToGlobal(Offset.zero);
      expect(topLeft2.dy, greaterThan(40));
      expect(topLeft2.dy, lessThan(380));

      scroll.dispose();
    },
  );
}
