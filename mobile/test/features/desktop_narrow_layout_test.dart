import 'package:comandos_mobile/core/models/session_feed.dart';
import 'package:comandos_mobile/features/chat/pane_rows.dart';
import 'package:comandos_mobile/features/chat/queue_bar.dart';
import 'package:comandos_mobile/features/desktop/context_guard_banner.dart';
import 'package:comandos_mobile/features/desktop/pane_header_bar.dart';
import 'package:comandos_mobile/features/notifications/pane_guard.dart';
import 'package:comandos_mobile/ui/palettes.dart';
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
