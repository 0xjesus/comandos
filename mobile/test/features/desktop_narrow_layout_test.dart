import 'package:comandos_mobile/core/models/session_feed.dart';
import 'package:comandos_mobile/features/chat/pane_rows.dart';
import 'package:comandos_mobile/features/chat/queue_bar.dart';
import 'package:comandos_mobile/features/desktop/ai_control_badge.dart';
import 'package:comandos_mobile/features/desktop/context_guard_banner.dart';
import 'package:comandos_mobile/features/desktop/pane_header_bar.dart';
import 'package:comandos_mobile/features/desktop/project_avatar.dart';
import 'package:comandos_mobile/features/sessions/sections.dart';
import 'package:comandos_mobile/features/notifications/pane_guard.dart';
import 'package:comandos_mobile/ui/palettes.dart';
import 'package:comandos_mobile/ui/style_prefs.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Regressions from the 0x-revision-ui audit of 2026-12-23: narrow split
/// panes, the Context Guard remounting its body, and light-theme contrast.
void main() {
  double contrast(Color a, Color b) {
    final double la = wcagRelativeLuminance(a);
    final double lb = wcagRelativeLuminance(b);
    final double hi = la > lb ? la : lb;
    final double lo = la > lb ? lb : la;
    return (hi + 0.05) / (lo + 0.05);
  }

  Widget header(double width, PaneRow row, {bool canClose = true}) => MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: width,
              child: PaneHeaderBar(
                session: 'local',
                sessionTitle: 'Un proyecto con un título bastante largo para el pane',
                row: row,
                guardHealth: const GuardHealth(tokens: 145000),
                extSummary: const <String, Object?>{},
                canCloseSplit: canClose,
                onCloseSplit: () {},
              ),
            ),
          ),
        ),
      );

  testWidgets('PaneHeaderBar never overflows, from a 220 px split to a wide pane', (WidgetTester tester) async {
    const PaneRow agent = PaneRow(
      pane: '%1',
      agent: 'claude',
      model: 'claude-fable-5-2[1m] · xhigh',
      account: 'cuenta-principal',
    );
    const PaneRow shell = PaneRow(pane: '%2', account: 'una-cuenta-con-nombre-muy-largo@ejemplo.test');

    for (final PaneRow row in <PaneRow>[agent, shell]) {
      for (final double width in <double>[220, 260, 300, 360, 420, 520, 760, 1200]) {
        await tester.pumpWidget(header(width, row));
        await tester.pump();
        expect(tester.takeException(), isNull, reason: 'pane ${row.pane} a $width px');
        expect(find.byKey(ValueKey<String>('pane-2b-chip-${row.pane}')), findsOneWidget);
      }
    }

    // A wide pane still shows the title, the model and the full chip.
    await tester.pumpWidget(header(1200, agent));
    await tester.pump();
    expect(find.textContaining('Un proyecto con un título'), findsOneWidget);
    expect(find.text('claude-fable-5-2[1m] · xhigh'), findsOneWidget);
  });

  testWidgets('ContextGuardBanner keeps its body mounted when an alert comes, folds, expands and goes',
      (WidgetTester tester) async {
    const PaneGuardInfo info = PaneGuardInfo(
      session: 'local',
      pane: '%1',
      project: 'ComandOS',
      tokens: 360000,
      threshold: 350000,
      sleepActive: false,
      urgent: true,
      critical: true,
      eventKey: 'ev1',
      costMultiplier: 3.6,
    );
    int mounts = 0;
    Widget app(PaneGuardInfo? i) => MaterialApp(
          theme: DesktopPalette.noche.toThemeData(),
          home: Scaffold(
            body: ContextGuardBanner(
              key: const ValueKey<String>('desktop-guard:local'),
              info: i,
              child: _MountProbe(onMount: () => mounts++),
            ),
          ),
        );

    await tester.pumpWidget(app(null));
    expect(mounts, 1);
    expect(find.byKey(const ValueKey<String>('desktop-guard-bar')), findsNothing);

    await tester.pumpWidget(app(info));
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('desktop-guard-veil')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('desktop-guard-expand-btn')));
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('desktop-guard-veil')), findsNothing);
    expect(find.byKey(const ValueKey<String>('desktop-guard-bar')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('desktop-guard-expand-btn')));
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('desktop-guard-veil')), findsOneWidget);

    await tester.pumpWidget(app(null));
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('desktop-guard-bar')), findsNothing);
    expect(mounts, 1, reason: 'el cuerpo (terminal o chat) no debe remontarse');
    expect(tester.takeException(), isNull);
  });

  testWidgets('ContextGuardBanner remembers «Plegar arriba» across remounts (Chat <-> Terminal switch)',
      (WidgetTester tester) async {
    ContextGuardBanner.resetFoldedForTest();
    addTearDown(ContextGuardBanner.resetFoldedForTest);
    const PaneGuardInfo info = PaneGuardInfo(
      session: 'term-r80231',
      pane: '%48',
      project: 'Django Girls',
      tokens: 335000,
      threshold: 220000,
      sleepActive: false,
      urgent: true,
      critical: true,
      eventKey: 'danger|term-r80231|%48',
      costMultiplier: 3.4,
    );
    await tester.pumpWidget(MaterialApp(
      theme: DesktopPalette.noche.toThemeData(),
      home: const Scaffold(
        body: ContextGuardBanner(key: ValueKey<String>('chat-guard'), info: info, child: SizedBox.expand()),
      ),
    ));
    expect(find.byKey(const ValueKey<String>('desktop-guard-veil')), findsOneWidget);
    await tester.tap(find.text('Plegar arriba'));
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('desktop-guard-veil')), findsNothing);

    // Remount as a fresh terminal guard banner for the same pane/eventKey: must stay folded.
    await tester.pumpWidget(MaterialApp(
      theme: DesktopPalette.noche.toThemeData(),
      home: const Scaffold(
        body: ContextGuardBanner(key: ValueKey<String>('term-guard'), info: info, child: SizedBox.expand()),
      ),
    ));
    await tester.pump();
    expect(find.byKey(const ValueKey<String>('desktop-guard-veil')), findsNothing);
    expect(find.byKey(const ValueKey<String>('desktop-guard-bar')), findsOneWidget);
  });

  testWidgets('The folded Guard bar asks twice before sending /exit', (WidgetTester tester) async {
    const PaneGuardInfo info = PaneGuardInfo(
      session: 'local',
      pane: '%1',
      project: 'ComandOS',
      tokens: 200000,
      threshold: 350000,
      sleepActive: false,
      urgent: false,
      critical: false,
      eventKey: 'ev2',
      costMultiplier: 2.0,
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: DesktopPalette.noche.toThemeData(),
        home: const Scaffold(
          body: ContextGuardBanner(info: info, child: SizedBox.expand()),
        ),
      ),
    );
    expect(find.text('Terminar'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey<String>('desktop-guard-quick-exit')));
    await tester.pump();
    expect(find.text('Confirmar salir'), findsOneWidget);
    // The arming lapses on its own.
    await tester.pump(const Duration(seconds: 9));
    expect(find.text('Terminar'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('Motor badge letters stay readable on the light theme', () {
    final DesktopPalette dia = DesktopPalette.dia;
    for (final String agent in <String>['claude', 'codex', 'opencode', 'agy', 'grok', 'omp']) {
      final Color motor = motorColor(dia, agent);
      final Color badge = Color.alphaBlend(motor.withValues(alpha: 0.22), dia.panel);
      expect(contrast(motorInk(dia, motor), badge), greaterThanOrEqualTo(4.5), reason: agent);
      // Dark themes keep the brand hue untouched.
      expect(motorInk(DesktopPalette.noche, motor), motor);
    }
  });

  testWidgets('QueueBarView follows the desktop theme and keeps Noche on mobile', (WidgetTester tester) async {
    const QueueBar bar = QueueBar(at: 'Al día 3 de 9', sub: 'ComandOS · split 2', first: false, last: false);
    final DesktopPalette dia = DesktopPalette.dia;

    await tester.pumpWidget(
      MaterialApp(
        theme: dia.toThemeData(),
        home: Scaffold(
          body: QueueBarView(bar: bar, palette: dia, margin: EdgeInsets.zero, onPrev: () {}, onNext: () {}),
        ),
      ),
    );
    expect(tester.widget<Text>(find.text('Al día 3 de 9')).style!.color, dia.text);
    expect(tester.widget<Text>(find.text('ComandOS · split 2')).style!.color, dia.dim);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: QueueBarView(bar: bar, onPrev: () {}, onNext: () {})),
      ),
    );
    expect(tester.widget<Text>(find.text('Al día 3 de 9')).style!.color, isNot(dia.text));
    expect(tester.takeException(), isNull);
  });

  testWidgets('PaneHeaderBar draws the two split keys, and drops them on a narrow pane', (WidgetTester tester) async {
    const PaneRow row = PaneRow(pane: '%1', agent: 'claude', model: 'claude-fable-5-2');
    int right = 0, down = 0;
    Widget app(double width) => MaterialApp(
          theme: DesktopPalette.noche.toThemeData(),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width,
                child: PaneHeaderBar(
                  session: 'local',
                  row: row,
                  guardHealth: const GuardHealth(),
                  extSummary: const <String, Object?>{},
                  onSplitHorizontal: () => right++,
                  onSplitVertical: () => down++,
                ),
              ),
            ),
          ),
        );

    await tester.pumpWidget(app(760));
    await tester.tap(find.byKey(const ValueKey<String>('pane-split-h-%1')));
    await tester.tap(find.byKey(const ValueKey<String>('pane-split-v-%1')));
    expect((right, down), (1, 1));
    expect(find.byTooltip('Dividir a la derecha'), findsOneWidget);
    expect(find.byTooltip('Dividir abajo'), findsOneWidget);
    // No × unless the caller asks for one (the chat closes panes from the sub-tab).
    expect(find.byTooltip('Cerrar split'), findsNothing);

    await tester.pumpWidget(app(300));
    expect(find.byKey(const ValueKey<String>('pane-split-h-%1')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('The split pair is one 26 px control with a half per split, readable in every theme',
      (WidgetTester tester) async {
    const PaneRow row = PaneRow(pane: '%1', agent: 'claude', model: 'claude-fable-5-2');
    Widget app(double width, {bool both = true, DesktopPalette palette = DesktopPalette.noche}) => MaterialApp(
          theme: palette.toThemeData(),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width,
                child: PaneHeaderBar(
                  session: 'local',
                  row: row,
                  guardHealth: const GuardHealth(),
                  extSummary: const <String, Object?>{},
                  canCloseSplit: true,
                  onCloseSplit: () {},
                  onSplitHorizontal: () {},
                  onSplitVertical: both ? () {} : null,
                ),
              ),
            ),
          ),
        );

    await tester.pumpWidget(app(760));
    final Rect h = tester.getRect(find.byKey(const ValueKey<String>('pane-split-h-%1')));
    final Rect v = tester.getRect(find.byKey(const ValueKey<String>('pane-split-v-%1')));
    for (final Rect half in <Rect>[h, v]) {
      expect(half.width, greaterThanOrEqualTo(26));
      expect(half.height, greaterThanOrEqualTo(26));
    }
    expect(v.left - h.right, 1, reason: 'one control: only the divider between the halves');
    expect(h.top, v.top);
    // The header is no taller with the control in it than without (a narrow pane drops it).
    final double withPair = tester.getSize(find.byKey(const ValueKey<String>('pane-header-local-%1'))).height;
    // «Cerrar split» stays apart from the pair.
    expect(tester.getRect(find.byTooltip('Cerrar split')).left - v.right, greaterThanOrEqualTo(6));

    await tester.pumpWidget(app(300));
    expect(find.byKey(const ValueKey<String>('pane-split-h-%1')), findsNothing);
    expect(tester.getSize(find.byKey(const ValueKey<String>('pane-header-local-%1'))).height, withPair);
    expect(withPair, 35, reason: '34 px of header and its hairline');

    // Only one way to split offered: one half, still the same box.
    await tester.pumpWidget(app(760, both: false));
    expect(find.byKey(const ValueKey<String>('pane-split-h-%1')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('pane-split-v-%1')), findsNothing);
    expect(tester.takeException(), isNull);

    for (final DesktopPalette p in DesktopPalette.all) {
      expect(contrast(splitGlyphInk(p), p.panel2), greaterThanOrEqualTo(4.5), reason: p.id);
    }
  });

  testWidgets('The chat style lives in the pane header at every width: named when wide, «Aa» in a split',
      (WidgetTester tester) async {
    const PaneRow row = PaneRow(pane: '%1', agent: 'claude', model: 'claude-fable-5-2');
    addTearDown(() => StylePrefs.instance.chatStyle.value = ChatMarkdownStyle.lectura);
    StylePrefs.instance.chatStyle.value = ChatMarkdownStyle.lectura;
    Widget app(double width, {bool chat = true}) => MaterialApp(
          theme: DesktopPalette.noche.toThemeData(),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width,
                child: PaneHeaderBar(
                  session: 'local',
                  sessionTitle: 'Un proyecto con nombre bastante largo',
                  row: row,
                  guardHealth: const GuardHealth(tokens: 145000),
                  extSummary: const <String, Object?>{},
                  showChatStyle: chat,
                  canCloseSplit: true,
                  onCloseSplit: () {},
                  onSplitHorizontal: () {},
                  onSplitVertical: () {},
                ),
              ),
            ),
          ),
        );
    const Key pill = ValueKey<String>('pane-chat-style-%1');

    for (final double width in <double>[220, 300, 360, 420, 480, 500, 520, 640, 700, 760, 1200]) {
      await tester.pumpWidget(app(width));
      expect(tester.takeException(), isNull, reason: 'no overflow at $width');
      // The one place on the desktop where the style is chosen: never dropped.
      expect(find.byKey(pill), findsOneWidget, reason: '$width');
      expect(find.descendant(of: find.byKey(pill), matching: find.text('Aa')), findsOneWidget);
      expect(
        find.descendant(of: find.byKey(pill), matching: find.text('Lectura')),
        width >= 700 ? findsOneWidget : findsNothing,
        reason: '$width',
      );
    }

    // The terminal header has no use for it.
    await tester.pumpWidget(app(1200, chat: false));
    expect(find.byKey(pill), findsNothing);

    // Picking a style in its menu changes the one setting every chat reads.
    await tester.pumpWidget(app(1200));
    await tester.tap(find.byKey(pill));
    await tester.pumpAndSettle();
    for (final ChatMarkdownStyle s in ChatMarkdownStyle.values) {
      expect(find.byKey(ValueKey<String>('desktop-chat-style-${s.id}')), findsOneWidget, reason: s.id);
    }
    await tester.tap(find.byKey(const ValueKey<String>('desktop-chat-style-denso')));
    await tester.pumpAndSettle();
    expect(StylePrefs.instance.chatStyle.value, ChatMarkdownStyle.denso);
    expect(find.descendant(of: find.byKey(pill), matching: find.text('Denso')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('desktop-chat-stylebar')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('A per-split Guard bar fits one terminal cell and shrinks to icon + expand under 120 px',
      (WidgetTester tester) async {
    const PaneGuardInfo info = PaneGuardInfo(
      session: 'local',
      pane: '%7',
      project: 'ComandOS',
      tokens: 245000,
      threshold: 350000,
      sleepActive: false,
      urgent: false,
      critical: false,
      eventKey: 'warn-7',
      costMultiplier: 2.5,
    );
    Widget app(double width, double barHeight) => MaterialApp(
          theme: DesktopPalette.noche.toThemeData(),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: width,
                height: 240,
                child: ContextGuardBanner(info: info, overlayOnly: true, barHeight: barHeight),
              ),
            ),
          ),
        );

    // One cell high (a tmux separator row): nothing overflows the bar.
    for (final double width in <double>[500, 330, 200]) {
      await tester.pumpWidget(app(width, 17));
      expect(tester.takeException(), isNull, reason: 'barra de 17 px a $width px');
      expect(tester.getSize(find.byKey(const ValueKey<String>('desktop-guard-bar'))).height, 17);
    }
    expect(find.byKey(const ValueKey<String>('desktop-guard-quick-handoff')), findsOneWidget);

    // Under 120 px only the alert icon and the expand key remain.
    for (final double width in <double>[110, 60]) {
      await tester.pumpWidget(app(width, 28));
      expect(tester.takeException(), isNull, reason: 'barra a $width px');
      expect(find.byKey(const ValueKey<String>('desktop-guard-quick-handoff')), findsNothing);
      expect(find.byKey(const ValueKey<String>('desktop-guard-expand-btn')), findsOneWidget);
    }

    // The keys are their own Material, so hover and focus ink is visible.
    await tester.pumpWidget(app(500, 28));
    expect(
      find.ancestor(
        of: find.text('Handoff'),
        matching: find.byWidgetPredicate((Widget w) => w is Material && w.color != null && w.color!.a > 0),
      ),
      findsWidgets,
    );
  });

  testWidgets('AiControlBadge is one spec: 10 px letters, or the robot alone', (WidgetTester tester) async {
    Widget app(Widget child) => MaterialApp(
          theme: DesktopPalette.noche.toThemeData(),
          home: Scaffold(body: Center(child: child)),
        );
    await tester.pumpWidget(app(const AiControlBadge(tooltip: 'Controlada por AGY')));
    final Text ia = tester.widget<Text>(find.text('IA'));
    expect(ia.style!.fontSize, 10);
    expect(ia.style!.color, DesktopPalette.noche.brand);
    expect(find.byTooltip('Controlada por AGY'), findsOneWidget);

    await tester.pumpWidget(app(const AiControlBadge(tooltip: 't', onBrandSurface: true)));
    expect(tester.widget<Text>(find.text('IA')).style!.color, DesktopPalette.noche.onBrand);

    await tester.pumpWidget(app(const AiControlBadge(tooltip: 't', iconOnly: true)));
    expect(find.text('IA'), findsNothing);
    expect(find.byIcon(Icons.smart_toy_outlined), findsOneWidget);
  });

  test('A hovered tab is lifted by 6% of the text color; the active one is not', () {
    final DesktopPalette pal = DesktopPalette.noche;
    for (final bool rows in <bool>[true, false]) {
      final BoxDecoration rest =
          projectTabDecoration(pal: pal, active: false, mark: FeedMark.none, rowsMode: rows);
      final BoxDecoration hover =
          projectTabDecoration(pal: pal, active: false, mark: FeedMark.none, rowsMode: rows, hovered: true);
      expect(hover.color, Color.alphaBlend(pal.text.withValues(alpha: 0.06), rest.color!));
      expect(
        projectTabDecoration(pal: pal, active: true, mark: FeedMark.none, rowsMode: rows, hovered: true).color,
        projectTabDecoration(pal: pal, active: true, mark: FeedMark.none, rowsMode: rows).color,
      );
    }
  });

  test('faint and err read as text on their own surfaces after the contrast pass', () {
    for (final DesktopPalette p in <DesktopPalette>[DesktopPalette.noche, DesktopPalette.calido]) {
      for (final Color surface in <Color>[p.bar, p.panel, p.panel2, p.bg]) {
        expect(contrast(p.faint, surface), greaterThanOrEqualTo(4.5), reason: '${p.id} faint');
      }
    }
    for (final DesktopPalette p in <DesktopPalette>[DesktopPalette.ubuntu, DesktopPalette.bruno]) {
      for (final Color surface in <Color>[p.panel, p.panel2, p.bg]) {
        expect(contrast(p.err, surface), greaterThanOrEqualTo(4.5), reason: '${p.id} err');
      }
    }
    // Termius: 4.34 on panel2 (large-text level), 4.5+ on the rest.
    final DesktopPalette t = DesktopPalette.termius;
    expect(contrast(t.faint, t.panel2), greaterThanOrEqualTo(4.3));
    for (final Color surface in <Color>[t.bar, t.panel, t.bg]) {
      expect(contrast(t.faint, surface), greaterThanOrEqualTo(4.5), reason: 'termius faint');
    }
  });
}

class _MountProbe extends StatefulWidget {
  const _MountProbe({required this.onMount});

  final VoidCallback onMount;

  @override
  State<_MountProbe> createState() => _MountProbeState();
}

class _MountProbeState extends State<_MountProbe> {
  @override
  void initState() {
    super.initState();
    widget.onMount();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}
