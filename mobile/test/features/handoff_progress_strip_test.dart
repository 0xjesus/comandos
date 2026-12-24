import 'dart:async';

import 'package:comandos_mobile/features/notifications/handoff_job.dart';
import 'package:comandos_mobile/features/notifications/handoff_progress_strip.dart';
import 'package:comandos_mobile/ui/palettes.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const List<String> _full = <String>['preparing', 'saving', 'closing', 'cleaning', 'starting', 'sending', 'done'];

HandoffJob _job({
  String phase = 'closing',
  List<String> phases = _full,
  String detail = '',
  List<String> survivors = const <String>[],
  String? delivery,
  Object? error,
  List<String> actions = const <String>[],
  String kind = 'handoff',
}) =>
    HandoffJob.tryParse(<String, Object?>{
      'id': 'j1',
      'kind': kind,
      'session': 's1',
      'pane': '%1',
      'phase': phase,
      'phases': phases,
      'seq': 3,
      'startedAtMs': 1000,
      'phaseAtMs': 24000,
      'detail': detail,
      'survivors': survivors,
      'delivery': delivery,
      'error': error,
      'actions': actions,
    })!
        .seen(atMs: 50000, elapsedMs: 23000);

Widget _host(Widget child, {double width = 360, DesktopPalette? theme}) => MaterialApp(
      theme: (theme ?? DesktopPalette.noche).toThemeData(),
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(width: width, child: child),
        ),
      ),
    );

Color _step(WidgetTester tester, int i) =>
    ((tester.widget<Container>(find.byKey(ValueKey<String>('handoff-step-$i'))).decoration!) as BoxDecoration).color!;

void main() {
  testWidgets('draws the steps the server listed, the phase in words, its note and the seconds',
      (WidgetTester tester) async {
    int now = 50000;
    await tester.pumpWidget(_host(
      HandoffProgressStrip(
        job: _job(
          detail: 'esperando a que agy salga',
          survivors: <String>['pnpm dev (12345)', 'vite (777)'],
          delivery: 'unconfirmed',
        ),
        now: () => now,
      ),
    ));
    expect(find.text('Handoff · Cerrando sesión anterior'), findsOneWidget);
    for (int i = 1; i <= 7; i++) {
      expect(find.byKey(ValueKey<String>('handoff-step-$i')), findsOneWidget);
    }
    expect(find.byKey(const ValueKey<String>('handoff-step-8')), findsNothing);
    // Done, current, pending: three different inks.
    expect(_step(tester, 2), isNot(_step(tester, 3)));
    expect(_step(tester, 3), isNot(_step(tester, 4)));
    expect(_step(tester, 1), _step(tester, 2));
    expect(find.text('3/7 · 23 s'), findsOneWidget);
    expect(find.text('esperando a que agy salga'), findsOneWidget);
    expect(find.text('Siguen vivos: pnpm dev (12345), vite (777)'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('handoff-strip-delivery')), findsOneWidget);
    // Running: no error, no keys.
    expect(find.text('Reintentar'), findsNothing);
    expect(find.text('Cerrar aviso'), findsNothing);
    expect(
      tester.getSemantics(find.byKey(const ValueKey<String>('handoff-strip')).first).label,
      contains('paso 3 de 7'),
    );

    // The clock ticks by itself, once a second, while the job runs.
    now += 2000;
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('3/7 · 25 s'), findsOneWidget);

    // A shorter job (no relaunch) draws its own steps, not seven.
    await tester.pumpWidget(_host(
      HandoffProgressStrip(
        job: _job(kind: 'exit', phase: 'cleaning', phases: <String>['preparing', 'closing', 'cleaning', 'done']),
        now: () => now,
      ),
    ));
    expect(find.text('Cierre · Limpiando procesos'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('handoff-step-4')), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('handoff-step-5')), findsNothing);

    // Done: the clock stops (no timer may outlive the test) and time is frozen.
    await tester.pumpWidget(_host(HandoffProgressStrip(job: _job(phase: 'done'), now: () => now)));
    expect(find.text('Handoff · Listo'), findsOneWidget);
    expect(find.text('23 s'), findsOneWidget);
    now += 60000;
    await tester.pump(const Duration(seconds: 5));
    expect(find.text('23 s'), findsOneWidget);
    for (final String emoji in <String>['⚡', '⚠', '🔴', '✅']) {
      expect(find.textContaining(emoji), findsNothing);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('on error: the cause as written, and only the keys the job allows', (WidgetTester tester) async {
    final List<String> acted = <String>[];
    String? answer;
    Widget strip(List<String> actions) => _host(
          HandoffProgressStrip(
            job: _job(
              phase: 'error',
              error: <String, Object?>{
                'code': 'agent_stuck',
                'message': 'El agente no cerró tras /exit, SIGTERM y SIGKILL (pid 4242).',
                'phase': 'cleaning',
              },
              actions: actions,
            ),
            onAction: (String a) async {
              acted.add(a);
              return answer;
            },
          ),
        );

    await tester.pumpWidget(strip(<String>['retry', 'dismiss']));
    expect(find.text('Handoff · Error'), findsOneWidget);
    expect(find.text('El agente no cerró tras /exit, SIGTERM y SIGKILL (pid 4242).'), findsOneWidget);
    expect(find.text('Reintentar'), findsOneWidget);
    expect(find.text('Forzar cierre'), findsNothing, reason: 'only when the job lists force_close');
    expect(find.text('Cerrar aviso'), findsOneWidget);
    // The step that failed is the fourth; the three before it were done.
    expect(_step(tester, 4), isNot(_step(tester, 3)));
    expect(_step(tester, 4), isNot(_step(tester, 5)));

    await tester.pumpWidget(strip(<String>['retry', 'force_close', 'dismiss']));
    expect(find.text('Forzar cierre'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('handoff-strip-force-close')));
    await tester.pump();
    expect(acted, <String>['force_close']);
    // What the desktop refused is said, not swallowed.
    answer = 'Ese aviso ya cambió.';
    await tester.tap(find.byKey(const ValueKey<String>('handoff-strip-retry')));
    await tester.pump();
    expect(acted, <String>['force_close', 'retry']);
    expect(find.text('Ese aviso ya cambió.'), findsOneWidget);

    // A refusal that left no job: nothing to retry there, only to close.
    await tester.pumpWidget(_host(
      HandoffProgressStrip(
        job: HandoffJob.localError(
          session: 's1',
          pane: '%1',
          kind: 'handoff',
          nowMs: 1,
          code: 'busy_children',
          message: 'Hay tareas activas en el pane',
          forceOffered: true,
          activeChildren: const <String>['cargo build (9)'],
        ),
        forceHint: true,
        onAction: (String a) async => null,
      ),
    ));
    expect(find.text('Hay tareas activas en el pane'), findsOneWidget);
    expect(find.text('Tareas activas: cargo build (9)'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('handoff-strip-force-hint')), findsOneWidget);
    expect(find.text('Reintentar'), findsNothing);
    expect(find.text('Forzar cierre'), findsNothing);
    expect(find.text('Cerrar aviso'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('no overflow at 360 px (phone) nor in a narrow desktop split, with the longest texts',
      (WidgetTester tester) async {
    final String long = List<String>.filled(12, 'un proceso con nombre muy largo (123456)').join(', ');
    final HandoffJob running = _job(
      phase: 'starting',
      detail: 'esperando a que el agente termine de escribir el handoff en disco y libere la terminal ' * 3,
      survivors: <String>[long],
      delivery: 'unconfirmed',
    );
    final HandoffJob failed = _job(
      phase: 'error',
      error: <String, Object?>{'code': 'launch_failed', 'message': 'No se pudo iniciar la sesión nueva: $long', 'phase': 'starting'},
      actions: <String>['retry', 'force_close', 'dismiss'],
    );
    for (final double width in <double>[360, 200, 800]) {
      for (final HandoffJob job in <HandoffJob>[running, failed]) {
        for (final bool dense in <bool>[false, true]) {
          await tester.pumpWidget(_host(
            HandoffProgressStrip(
              job: job,
              dense: dense,
              palette: dense ? DesktopPalette.dia : null,
              onAction: (String a) async => null,
              // A job left running for hours still fits.
              now: () => 50000 + 7 * 3600 * 1000,
            ),
            width: width,
            theme: dense ? DesktopPalette.dia : null,
          ));
          expect(tester.takeException(), isNull, reason: 'overflow at $width px (dense: $dense, ${job.phase})');
          final Size size = tester.getSize(find.byKey(const ValueKey<String>('handoff-strip')));
          expect(size.width, width);
          expect(size.height, lessThanOrEqualTo(240), reason: 'a long cause scrolls inside, it does not push the pane');
        }
      }
    }
    // The cause is never cut short.
    final Text cause = tester.widget<Text>(find.byKey(const ValueKey<String>('handoff-strip-error')));
    expect(cause.maxLines, isNull);
    expect(cause.overflow, isNull);
  });

  testWidgets('with a long cause the keys stay in view: only the text scrolls', (WidgetTester tester) async {
    final String long = List<String>.filled(40, 'el agente no soltó la terminal (pid 4242)').join('. ');
    for (final bool dense in <bool>[false, true]) {
      final List<String> acted = <String>[];
      await tester.pumpWidget(_host(
        HandoffProgressStrip(
          job: _job(
            phase: 'error',
            error: <String, Object?>{'code': 'agent_stuck', 'message': long, 'phase': 'cleaning'},
            actions: <String>['retry', 'force_close', 'dismiss'],
          ),
          dense: dense,
          palette: dense ? DesktopPalette.noche : null,
          onAction: (String a) async {
            acted.add(a);
            return null;
          },
        ),
      ));
      expect(tester.takeException(), isNull);
      final Rect strip = tester.getRect(find.byKey(const ValueKey<String>('handoff-strip')));
      expect(strip.height, lessThanOrEqualTo(240));
      for (final String k in <String>['handoff-strip-retry', 'handoff-strip-force-close', 'handoff-strip-dismiss']) {
        final Finder key = find.byKey(ValueKey<String>(k));
        expect(
          find.ancestor(of: key, matching: find.byType(SingleChildScrollView)),
          findsNothing,
          reason: '$k must not scroll away with the cause (dense: $dense)',
        );
        final Rect at = tester.getRect(key);
        expect(at.top, greaterThanOrEqualTo(strip.top));
        expect(at.bottom, lessThanOrEqualTo(strip.bottom), reason: '$k is inside the strip, in view');
      }
      // The cause itself does scroll, whole.
      expect(
        find.ancestor(
          of: find.byKey(const ValueKey<String>('handoff-strip-error')),
          matching: find.byType(SingleChildScrollView),
        ),
        findsOneWidget,
      );
      // Reachable with no scrolling at all.
      await tester.tap(find.byKey(const ValueKey<String>('handoff-strip-retry')));
      await tester.pump();
      expect(acted, <String>['retry']);
    }
  });

  testWidgets('the title reads in the text ink on every theme; the tone stays in icon, steps and rule',
      (WidgetTester tester) async {
    Color rule(WidgetTester t) =>
        ((t.widget<Container>(find.byKey(const ValueKey<String>('handoff-strip'))).decoration! as BoxDecoration).border!
                as Border)
            .bottom
            .color;
    Color icon(WidgetTester t) => t.widget<Icon>(find.byKey(const ValueKey<String>('handoff-strip-icon'))).color!;
    Color title(WidgetTester t) =>
        t.widget<Text>(find.byKey(const ValueKey<String>('handoff-strip-phase'))).style!.color!;

    for (final DesktopPalette pal in <DesktopPalette>[DesktopPalette.noche, DesktopPalette.dia]) {
      final Map<String, Color> tones = <String, Color>{'closing': pal.brand, 'done': pal.done, 'error': pal.err};
      for (final MapEntry<String, Color> e in tones.entries) {
        await tester.pumpWidget(_host(
          HandoffProgressStrip(
            job: _job(phase: e.key, error: e.key == 'error' ? 'falló' : null),
            palette: pal,
            dense: true,
          ),
          theme: pal,
        ));
        expect(title(tester), pal.text, reason: '${e.key}: the title is never in the state colour');
        expect(icon(tester), e.value);
        expect(rule(tester).withValues(alpha: 1), e.value.withValues(alpha: 1));
      }

      // Delivered but not confirmed is a warning, not a green «Listo».
      await tester.pumpWidget(_host(
        HandoffProgressStrip(job: _job(phase: 'done', delivery: 'unconfirmed'), palette: pal, dense: true),
        theme: pal,
      ));
      expect(find.text('Handoff · Listo'), findsOneWidget);
      expect(icon(tester), pal.waiting);
      expect(icon(tester), isNot(pal.done));
      expect(tester.widget<Icon>(find.byKey(const ValueKey<String>('handoff-strip-icon'))).icon,
          Icons.warning_amber_rounded);
      expect(rule(tester).withValues(alpha: 1), pal.waiting.withValues(alpha: 1));
      expect(_step(tester, 7), pal.waiting);
      final Finder note = find.byKey(const ValueKey<String>('handoff-strip-delivery'));
      expect(note, findsOneWidget);
      expect(tester.widget<Icon>(find.descendant(of: note, matching: find.byType(Icon))).color, pal.waiting);
      expect(tester.widget<Text>(find.descendant(of: note, matching: find.byType(Text))).style!.color, pal.text);
      expect(
        tester.getSemantics(find.byKey(const ValueKey<String>('handoff-strip')).first).label,
        contains('entrega sin confirmar'),
      );

      // Confirmed: plain success, no note.
      await tester.pumpWidget(_host(
        HandoffProgressStrip(job: _job(phase: 'done', delivery: 'argv'), palette: pal, dense: true),
        theme: pal,
      ));
      expect(icon(tester), pal.done);
      expect(note, findsNothing);
    }
  });

  testWidgets('no jumps: a fixed note line while running, keys that keep their width, 40 px targets on a phone',
      (WidgetTester tester) async {
    // The note keeps its line with or without text.
    await tester.pumpWidget(_host(HandoffProgressStrip(job: _job(detail: ''))));
    final double bare = tester.getSize(find.byKey(const ValueKey<String>('handoff-strip'))).height;
    await tester.pumpWidget(_host(HandoffProgressStrip(job: _job(detail: 'esperando a que agy salga'))));
    expect(tester.getSize(find.byKey(const ValueKey<String>('handoff-strip'))).height, bare);
    await tester.pumpWidget(_host(HandoffProgressStrip(job: _job(detail: 'una nota muy larga ' * 30))));
    expect(tester.getSize(find.byKey(const ValueKey<String>('handoff-strip'))).height, bare);

    // A key in flight keeps its label and its width.
    final Completer<String?> gate = Completer<String?>();
    await tester.pumpWidget(_host(
      HandoffProgressStrip(
        job: _job(phase: 'error', error: 'no cerró', actions: <String>['retry', 'dismiss']),
        onAction: (String a) => gate.future,
      ),
    ));
    final Finder retry = find.byKey(const ValueKey<String>('handoff-strip-retry'));
    final Finder dismiss = find.byKey(const ValueKey<String>('handoff-strip-dismiss'));
    final Size before = tester.getSize(retry);
    final Offset dismissAt = tester.getTopLeft(dismiss);
    expect(before.height, greaterThanOrEqualTo(40));
    expect(tester.getSize(dismiss).height, greaterThanOrEqualTo(40));
    await tester.tap(retry);
    await tester.pump();
    expect(find.text('Reintentar'), findsOneWidget, reason: 'no «…» in its place');
    expect(tester.getSize(retry), before);
    expect(tester.getTopLeft(dismiss), dismissAt, reason: 'its neighbour did not move');
    gate.complete(null);
    await tester.pump();

    // One wording for the same act, and a 40 px target for the ×.
    await tester.pumpWidget(_host(HandoffProgressStrip(job: _job(phase: 'done'), onAction: (String a) async => null)));
    expect(find.byTooltip('Cerrar aviso'), findsOneWidget);
    expect(find.byTooltip('Ocultar'), findsNothing);
    final Size close = tester.getSize(find.byKey(const ValueKey<String>('handoff-strip-close')));
    expect(close.width, greaterThanOrEqualTo(40));
    expect(close.height, greaterThanOrEqualTo(40));

    // «Pulsa Handoff de nuevo…» only where that key exists.
    final HandoffJob offered = HandoffJob.localError(
      session: 's1',
      pane: '%1',
      kind: 'handoff',
      nowMs: 1,
      code: 'busy_children',
      message: 'Hay tareas activas en el pane',
      forceOffered: true,
    );
    await tester.pumpWidget(_host(HandoffProgressStrip(job: offered)));
    expect(find.byKey(const ValueKey<String>('handoff-strip-force-hint')), findsNothing);
    await tester.pumpWidget(_host(HandoffProgressStrip(job: offered, forceHint: true)));
    expect(find.byKey(const ValueKey<String>('handoff-strip-force-hint')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the seconds clock exists only while mounted, visible and with a job running',
      (WidgetTester tester) async {
    final ValueNotifier<bool> visible = ValueNotifier<bool>(true);
    addTearDown(visible.dispose);
    bool running(WidgetTester t) =>
        (t.state(find.byType(HandoffProgressStrip)) as dynamic).clockRunning as bool;

    await tester.pumpWidget(_host(HandoffProgressStrip(job: _job(), visibility: visible)));
    expect(running(tester), isTrue);
    // It sits in its own repaint boundary: a second passing repaints only it.
    expect(
      find.ancestor(of: find.byKey(const ValueKey<String>('handoff-strip')), matching: find.byType(RepaintBoundary)),
      findsWidgets,
    );
    visible.value = false;
    expect(running(tester), isFalse, reason: 'paused in the background');
    visible.value = true;
    expect(running(tester), isTrue);

    await tester.pumpWidget(_host(HandoffProgressStrip(job: _job(phase: 'done'), visibility: visible)));
    expect(running(tester), isFalse, reason: 'a finished job needs no clock');

    // A surface kept alive off screen (tickers off) runs no clock either.
    await tester.pumpWidget(_host(TickerMode(enabled: false, child: HandoffProgressStrip(job: _job(), visibility: visible))));
    expect(running(tester), isFalse);
    await tester.pumpWidget(_host(TickerMode(enabled: true, child: HandoffProgressStrip(job: _job(), visibility: visible))));
    expect(running(tester), isTrue);

    await tester.pumpWidget(_host(HandoffProgressStrip(job: _job(phase: 'saving'), visibility: visible)));
    expect(running(tester), isTrue);
    // Unmounted with the job still running: the framework fails the test if a
    // timer is left behind.
    await tester.pumpWidget(const SizedBox());
    // ignore: invalid_use_of_protected_member
    expect(visible.hasListeners, isFalse);
  });
}
