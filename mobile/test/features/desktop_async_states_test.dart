import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:comandos_mobile/core/api/api_client.dart';
import 'package:comandos_mobile/core/api/api_errors.dart';
import 'package:comandos_mobile/core/config/credential_store.dart';
import 'package:comandos_mobile/core/config/paired_server.dart';
import 'package:comandos_mobile/core/connection.dart';
import 'package:comandos_mobile/core/locator.dart';
import 'package:comandos_mobile/core/models/session_feed.dart';
import 'package:comandos_mobile/core/polling/app_visibility.dart';
import 'package:comandos_mobile/features/desktop/modals/extensions_shelf.dart';
import 'package:comandos_mobile/features/desktop/modals/new_session_wizard.dart';
import 'package:comandos_mobile/features/desktop/modals/news_reader_pane.dart';
import 'package:comandos_mobile/features/desktop/modals/remote_qr_dialog.dart';
import 'package:comandos_mobile/features/desktop/modals/servers_manager_dialog.dart';
import 'package:comandos_mobile/features/desktop/modals/settings_dialog.dart';
import 'package:comandos_mobile/features/desktop/quick_switcher_dialog.dart';
import 'package:comandos_mobile/features/desktop/snippets_dialog.dart';
import 'package:comandos_mobile/ui/palettes.dart';
import 'package:comandos_mobile/ui/stepped_ticker.dart';
import 'package:comandos_mobile/ui/widgets/async_view.dart';
import 'package:comandos_mobile/ui/widgets/busy_button.dart';
import 'package:comandos_mobile/ui/widgets/skeletons.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

// ============================================================================
// Arnés compartido: escritorio falso con rutas inyectables.
// ============================================================================

/// Respuesta de una ruta falsa. Devuelve:
/// * `null` → respuesta por defecto `{"ok": true}`;
/// * un `http.Response` → tal cual (usa [_fail] para errores);
/// * cualquier otro objeto → se codifica como JSON con 200.
/// Puede ser un `Future` (p. ej. un `Completer` para respuestas tardías).
typedef _Route = FutureOr<Object?> Function(http.Request req, Map<String, Object?> body);

/// Error HTTP con el cuerpo `{"error": message}` que devuelve el escritorio.
http.Response _fail(int status, String message) => http.Response(
      jsonEncode(<String, Object?>{'ok': false, 'error': message}),
      status,
      headers: const <String, String>{'content-type': 'application/json; charset=utf-8'},
    );

class _Env {
  _Env(this.tmpDir);

  final Directory tmpDir;
  final List<String> calls = <String>[];
  final List<Map<String, Object?>> bodies = <Map<String, Object?>>[];

  int count(String call) => calls.where((String c) => c == call).length;
}

/// Registra `Connection` + `AppVisibility` con un cliente HTTP falso y deja
/// preparado el `tearDown`. [route] decide cada respuesta.
Future<_Env> _setupEnv(WidgetTester tester, {required _Route route}) async {
  sl.reset();
  DesktopPaletteController.instance.resetForTest();
  final _Env env = _Env(Directory.systemTemp.createTempSync('comandos-async-'));

  final MockClient client = MockClient((http.Request req) async {
    final String path = req.url.path;
    env.calls.add('${req.method} $path');
    Map<String, Object?> body = const <String, Object?>{};
    if (req.body.isNotEmpty) {
      try {
        final Object? dec = jsonDecode(req.body);
        if (dec is Map) body = dec.cast<String, Object?>();
      } catch (_) {}
    }
    if (req.method == 'POST') env.bodies.add(<String, Object?>{'path': path, ...body});
    final Object? out = await route(req, body);
    if (out is http.Response) return out;
    return http.Response(
      jsonEncode(out ?? const <String, Object?>{'ok': true}),
      200,
      headers: const <String, String>{'content-type': 'application/json; charset=utf-8'},
    );
  });

  final MemoryCredentialStore cred = MemoryCredentialStore()
    ..value = const PairedServer(host: '127.0.0.1', port: 4777, scheme: 'http', token: 'tok');
  final Connection conn = Connection(cred, apiFactory: (PairedServer s) => ComandosApi(s, client: client));
  await tester.runAsync(conn.load);
  sl
    ..register<AppVisibility>(AppVisibility())
    ..register<Connection>(conn);

  addTearDown(() {
    sl.reset();
    DesktopPaletteController.instance.resetForTest();
    SteppedPulseClock.instance.resetForTest();
    if (env.tmpDir.existsSync()) env.tmpDir.deleteSync(recursive: true);
  });
  await tester.binding.setSurfaceSize(const Size(1280, 840));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  return env;
}

/// Monta [child] con el tema de escritorio.
Widget _host(Widget child) => MaterialApp(
      theme: DesktopPalette.noche.toThemeData(),
      home: Scaffold(body: child),
    );

/// Vacía las microtareas pendientes (respuesta → `setState`) y pinta el frame.
Future<void> _flush(WidgetTester tester) async {
  await tester.pump();
  await tester.pump();
}

void main() {
  tearDown(() => SteppedPulseClock.instance.resetForTest());

  // ==========================================================================
  // AsyncView
  // ==========================================================================
  group('AsyncView', () {
    testWidgets('cargando → listo: skeleton con contexto y luego el dato', (WidgetTester tester) async {
      final Completer<List<String>> c = Completer<List<String>>();
      int calls = 0;
      await tester.pumpWidget(_host(AsyncView<List<String>>(
        loader: () {
          calls++;
          return c.future;
        },
        loadingLabel: 'Leyendo servidores…',
        skeletonBuilder: (_) => const SkeletonList(key: ValueKey<String>('sk'), rows: 3),
        isEmpty: (List<String> d) => d.isEmpty,
        builder: (_, List<String> d) => Text('filas: ${d.join(',')}'),
      )));
      expect(find.byKey(const ValueKey<String>('sk')), findsOneWidget);
      expect(find.text('Leyendo servidores…'), findsOneWidget);

      // Un rebuild del padre no vuelve a llamar al cargador.
      await _flush(tester);
      expect(calls, 1);

      c.complete(<String>['a', 'b']);
      await _flush(tester);
      expect(find.text('filas: a,b'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('sk')), findsNothing);
      expect(calls, 1);
    });

    testWidgets('vacío solo tras una respuesta correcta', (WidgetTester tester) async {
      final Completer<List<String>> c = Completer<List<String>>();
      await tester.pumpWidget(_host(AsyncView<List<String>>(
        loader: () => c.future,
        isEmpty: (List<String> d) => d.isEmpty,
        emptyMessage: 'Aún no hay servidores.',
        builder: (_, List<String> d) => Text('filas: ${d.length}'),
      )));
      expect(find.text('Aún no hay servidores.'), findsNothing);
      c.complete(<String>[]);
      await _flush(tester);
      expect(find.text('Aún no hay servidores.'), findsOneWidget);
    });

    testWidgets('error con motivo completo y Reintentar; el fallo no se pinta como vacío',
        (WidgetTester tester) async {
      int calls = 0;
      await tester.pumpWidget(_host(AsyncView<List<String>>(
        loader: () async {
          calls++;
          if (calls == 1) throw const ServerException(status: 503, message: 'tmux no responde en este equipo');
          return <String>['ok'];
        },
        isEmpty: (List<String> d) => d.isEmpty,
        emptyMessage: 'Aún no hay servidores.',
        errorTitle: 'No se pudieron leer los servidores',
        builder: (_, List<String> d) => Text('filas: ${d.join(',')}'),
      )));
      await _flush(tester);
      expect(find.text('No se pudieron leer los servidores'), findsOneWidget);
      expect(find.text('tmux no responde en este equipo'), findsOneWidget);
      expect(find.text('Aún no hay servidores.'), findsNothing);
      expect(find.text('Reintentar'), findsOneWidget);

      await tester.tap(find.text('Reintentar'));
      await _flush(tester);
      expect(calls, 2);
      expect(find.text('filas: ok'), findsOneWidget);
      expect(find.text('Reintentar'), findsNothing);
    });

    testWidgets('refrescar no borra el contenido y un refresco fallido lo conserva',
        (WidgetTester tester) async {
      final AsyncViewController<String> ctl = AsyncViewController<String>();
      addTearDown(ctl.dispose);
      final List<Completer<String>> pending = <Completer<String>>[];
      await tester.pumpWidget(_host(AsyncView<String>(
        controller: ctl,
        loader: () {
          final Completer<String> c = Completer<String>();
          pending.add(c);
          return c.future;
        },
        skeletonBuilder: (_) => const SkeletonParagraph(key: ValueKey<String>('sk')),
        builder: (_, String d) => Text('dato $d'),
      )));
      pending[0].complete('uno');
      await _flush(tester);
      expect(find.text('dato uno'), findsOneWidget);
      final Size before = tester.getSize(find.text('dato uno'));
      final Offset beforePos = tester.getTopLeft(find.text('dato uno'));

      // Refresco silencioso: el dato sigue, no vuelve el skeleton, sin salto.
      unawaited(ctl.reload());
      await _flush(tester);
      expect(ctl.isLoading, isTrue);
      expect(find.text('dato uno'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('sk')), findsNothing);
      expect(find.byType(SkeletonProgressLine), findsOneWidget);
      expect(tester.getSize(find.text('dato uno')), before);
      expect(tester.getTopLeft(find.text('dato uno')), beforePos);

      pending[1].complete('dos');
      await _flush(tester);
      expect(find.text('dato dos'), findsOneWidget);
      expect(find.byType(SkeletonProgressLine), findsNothing);

      // Refresco que falla: se conserva «dos» y aparece el motivo con Reintentar.
      unawaited(ctl.reload());
      await _flush(tester);
      pending[2].completeError(const ServerException(status: 500, message: 'disco lleno'));
      await _flush(tester);
      expect(find.text('dato dos'), findsOneWidget);
      expect(find.textContaining('disco lleno'), findsOneWidget);
      expect(find.text('Reintentar'), findsOneWidget);
      expect(ctl.phase, AsyncPhase.ready);
    });

    testWidgets('ignora la respuesta tardía de una petición anterior', (WidgetTester tester) async {
      final AsyncViewController<String> ctl = AsyncViewController<String>();
      addTearDown(ctl.dispose);
      final List<Completer<String>> pending = <Completer<String>>[];
      await tester.pumpWidget(_host(AsyncView<String>(
        controller: ctl,
        loader: () {
          final Completer<String> c = Completer<String>();
          pending.add(c);
          return c.future;
        },
        builder: (_, String d) => Text('dato $d'),
      )));
      unawaited(ctl.reload());
      await _flush(tester);
      expect(pending, hasLength(2));

      pending[1].complete('nuevo');
      await _flush(tester);
      expect(find.text('dato nuevo'), findsOneWidget);

      // La primera petición contesta después: no debe pisar «nuevo».
      pending[0].complete('viejo');
      await _flush(tester);
      expect(find.text('dato nuevo'), findsOneWidget);
      expect(find.text('dato viejo'), findsNothing);

      // Tampoco un error tardío.
      unawaited(ctl.reload());
      await _flush(tester);
      unawaited(ctl.reload());
      await _flush(tester);
      pending[3].complete('final');
      await _flush(tester);
      pending[2].completeError(StateError('tarde'));
      await _flush(tester);
      expect(find.text('dato final'), findsOneWidget);
      expect(ctl.error, isNull);
    });

    testWidgets('sin setState tras dispose y sin timers vivos al desmontar', (WidgetTester tester) async {
      final Completer<String> c = Completer<String>();
      await tester.pumpWidget(_host(AsyncView<String>(
        loader: () => c.future,
        skeletonBuilder: (_) => const SkeletonList(rows: 2),
        builder: (_, String d) => Text(d),
      )));
      await tester.pump(const Duration(milliseconds: 300));
      expect(SteppedPulseClock.instance.isTicking, isTrue);

      await tester.pumpWidget(_host(const SizedBox.shrink()));
      expect(SteppedPulseClock.instance.isTicking, isFalse);

      // La respuesta llega con el widget ya desmontado: no debe lanzar nada.
      c.complete('tarde');
      await _flush(tester);
      expect(tester.takeException(), isNull);
      // Si quedara vivo el timer de «tarda» o el de timeout, el arnés fallaría
      // al terminar el test («A Timer is still pending»).
    });

    testWidgets('avisa de que tarda a los ~5 s y corta con un mensaje claro en el timeout',
        (WidgetTester tester) async {
      final Completer<String> c = Completer<String>();
      await tester.pumpWidget(_host(AsyncView<String>(
        loader: () => c.future,
        loadingLabel: 'Leyendo edición…',
        timeout: const Duration(seconds: 12),
        builder: (_, String d) => Text('dato $d'),
      )));
      await tester.pump(const Duration(seconds: 4));
      expect(find.textContaining('tardando'), findsNothing);
      await tester.pump(const Duration(seconds: 2));
      expect(find.textContaining('Está tardando más de lo normal'), findsOneWidget);
      expect(find.text('Reintentar'), findsOneWidget);

      await tester.pump(const Duration(seconds: 7));
      expect(find.text('El servidor no respondió en 12 s.'), findsOneWidget);

      // La respuesta que llega después del timeout se descarta.
      c.complete('tarde');
      await _flush(tester);
      expect(find.text('dato tarde'), findsNothing);
      expect(find.text('El servidor no respondió en 12 s.'), findsOneWidget);
    });

    testWidgets('skeletonDelay: una respuesta rápida no llega a mostrar el skeleton', (WidgetTester tester) async {
      final List<Completer<String>> pending = <Completer<String>>[];
      final AsyncViewController<String> ctl = AsyncViewController<String>();
      addTearDown(ctl.dispose);
      await tester.pumpWidget(_host(AsyncView<String>(
        controller: ctl,
        loader: () {
          final Completer<String> c = Completer<String>();
          pending.add(c);
          return c.future;
        },
        skeletonDelay: const Duration(milliseconds: 150),
        skeletonBuilder: (_) => const SkeletonParagraph(key: ValueKey<String>('sk')),
        builder: (_, String d) => Text('dato $d'),
      )));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byKey(const ValueKey<String>('sk')), findsNothing);
      pending[0].complete('rápido');
      await _flush(tester);
      expect(find.text('dato rápido'), findsOneWidget);

      // Una carga lenta sí lo muestra pasado el plazo.
      final Future<void> first = ctl.reload(silent: false);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byKey(const ValueKey<String>('sk')), findsNothing);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byKey(const ValueKey<String>('sk')), findsOneWidget);

      // Un reload sustituido libera a quien lo esperaba aunque nunca conteste.
      bool firstDone = false;
      unawaited(first.then((_) => firstDone = true));
      unawaited(ctl.reload());
      await _flush(tester);
      expect(firstDone, isTrue);
      pending.last.complete('lento');
      await _flush(tester);
      expect(find.text('dato lento'), findsOneWidget);
    });

    testWidgets('reloadKey distinto descarta el dato anterior y vuelve a cargar', (WidgetTester tester) async {
      final Map<String, Completer<String>> pending = <String, Completer<String>>{};
      Widget build(String id) => _host(AsyncView<String>(
            reloadKey: id,
            loader: () => (pending[id] = Completer<String>()).future,
            loadingLabel: 'Leyendo $id…',
            builder: (_, String d) => Text('dato $d'),
          ));
      await tester.pumpWidget(build('a'));
      pending['a']!.complete('A');
      await _flush(tester);
      expect(find.text('dato A'), findsOneWidget);

      await tester.pumpWidget(build('b'));
      expect(find.text('dato A'), findsNothing);
      expect(find.text('Leyendo b…'), findsOneWidget);
      pending['b']!.complete('B');
      await _flush(tester);
      expect(find.text('dato B'), findsOneWidget);
    });
  });

  // ==========================================================================
  // BusyButton
  // ==========================================================================
  group('BusyButton', () {
    testWidgets('doble toque = una sola ejecución y ancho estable mientras corre',
        (WidgetTester tester) async {
      final Completer<void> c = Completer<void>();
      int runs = 0;
      await tester.pumpWidget(_host(Center(
        child: BusyButton(
          key: const ValueKey<String>('btn'),
          label: 'Guardar cambios',
          icon: Icons.check_rounded,
          onPressed: () {
            runs++;
            return c.future;
          },
        ),
      )));
      final Finder btn = find.byKey(const ValueKey<String>('btn'));
      final Size idle = tester.getSize(btn);

      await tester.tap(btn);
      // Segundo toque en el mismo frame, antes de cualquier rebuild.
      await tester.tap(btn);
      await tester.pump();
      await tester.tap(btn, warnIfMissed: false);
      await tester.pump();
      expect(runs, 1);
      expect(find.byType(SteppedSpinner), findsOneWidget);
      expect(tester.getSize(btn), idle);

      c.complete();
      await tester.pump();
      expect(find.byType(SteppedSpinner), findsNothing);
      expect(tester.getSize(btn), idle);

      // Al terminar vuelve a aceptar toques.
      await tester.tap(btn);
      await tester.pump();
      expect(runs, 2);
    });

    testWidgets('entrega el error a onError y se desbloquea', (WidgetTester tester) async {
      Object? seen;
      await tester.pumpWidget(_host(Center(
        child: BusyButton(
          label: 'Borrar',
          variant: BusyButtonVariant.danger,
          onPressed: () async => throw StateError('no se pudo'),
          onError: (Object e, StackTrace _) => seen = e,
        ),
      )));
      await tester.tap(find.text('Borrar'));
      await tester.pump();
      await tester.pump();
      expect(seen, isA<StateError>());
      expect(find.byType(SteppedSpinner), findsNothing);
    });

    testWidgets('desmontar con la acción en curso no hace setState tras dispose',
        (WidgetTester tester) async {
      final Completer<void> c = Completer<void>();
      await tester.pumpWidget(_host(Center(
        child: BusyButton(label: 'Aplicar', variant: BusyButtonVariant.neutral, onPressed: () => c.future),
      )));
      await tester.tap(find.text('Aplicar'));
      await tester.pump();
      expect(SteppedPulseClock.instance.isTicking, isTrue);
      await tester.pumpWidget(_host(const SizedBox.shrink()));
      c.complete();
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(SteppedPulseClock.instance.isTicking, isFalse);
    });

    testWidgets('deshabilitado u ocupado desde fuera no dispara', (WidgetTester tester) async {
      int runs = 0;
      Future<void> run() async => runs++;
      await tester.pumpWidget(_host(Column(
        children: <Widget>[
          BusyButton(key: const ValueKey<String>('off'), label: 'Uno', onPressed: run, enabled: false),
          BusyButton(key: const ValueKey<String>('ext'), label: 'Dos', onPressed: run, busy: true),
          const BusyButton(key: ValueKey<String>('nil'), label: 'Tres', onPressed: null),
        ],
      )));
      for (final String k in <String>['off', 'ext', 'nil']) {
        await tester.tap(find.byKey(ValueKey<String>(k)), warnIfMissed: false);
      }
      await tester.pump();
      expect(runs, 0);
    });
  });

  // ==========================================================================
  // Skeletons
  // ==========================================================================
  group('Skeletons', () {
    testWidgets('un solo pulso compartido que se apaga al desmontar', (WidgetTester tester) async {
      expect(SteppedPulseClock.instance.isTicking, isFalse);
      await tester.pumpWidget(_host(const SingleChildScrollView(
        child: Column(
          children: <Widget>[
            SkeletonLine(widthFactor: 0.5),
            SkeletonParagraph(lines: 4),
            SkeletonListRow(trailing: true),
            SkeletonList(rows: 4),
            SkeletonCard(lines: 3),
            SkeletonReading(paragraphs: 2),
            SkeletonBox(width: 40, height: 40),
            SteppedSpinner(),
            SkeletonProgressLine(),
          ],
        ),
      )));
      expect(tester.takeException(), isNull);
      expect(SteppedPulseClock.instance.isTicking, isTrue);
      final int tick = SteppedPulseClock.instance.tick;
      await tester.pump(const Duration(milliseconds: 500));
      expect(SteppedPulseClock.instance.tick, greaterThan(tick));

      await tester.pumpWidget(_host(const SizedBox.shrink()));
      expect(SteppedPulseClock.instance.isTicking, isFalse);
    });

    testWidgets('con animaciones desactivadas no arranca ningún timer', (WidgetTester tester) async {
      await tester.pumpWidget(MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: _host(Builder(
          builder: (BuildContext context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: true),
            child: const Column(
              children: <Widget>[SkeletonList(rows: 3), SkeletonCard(), SteppedSpinner(), SkeletonProgressLine()],
            ),
          ),
        )),
      ));
      await tester.pump(const Duration(seconds: 1));
      expect(SteppedPulseClock.instance.isTicking, isFalse);
    });

    testWidgets('no desborda en un hueco más bajo que su forma', (WidgetTester tester) async {
      await tester.pumpWidget(_host(const Center(
        child: SizedBox(
          width: 320,
          height: 60,
          child: AsyncLoadingView(
            label: '',
            padding: EdgeInsets.zero,
            skeleton: SkeletonList(rows: 8),
          ),
        ),
      )));
      expect(tester.takeException(), isNull);
    });
  });

  // ==========================================================================
  // Noticias / Resúmenes (news_reader_pane.dart)
  // ==========================================================================
  group('Noticias / Resúmenes', () {
    const String edId = '2026-12-23@09:00';

    Map<String, Object?> edition(String id, String headline) => <String, Object?>{
          'id': id,
          'stories': <Object?>[
            <String, Object?>{
              'id': 42,
              'topic': 'IA',
              'headline': headline,
              'summary': 'Resumen corto de la historia.',
              'sources': const <Object?>[],
            },
          ],
        };

    /// Rutas mínimas del lector: una edición con una historia y todo vacío.
    Object? newsDefaults(http.Request req) {
      switch (req.url.path) {
        case '/news/editions':
          return const <String, Object?>{
            'latest': edId,
            'editions': <Object?>[
              <String, Object?>{'id': edId},
              <String, Object?>{'id': '2026-12-23@15:00'},
            ],
          };
        case '/news/edition':
          return edition(req.url.queryParameters['id'] ?? edId, 'Escritorio nativo sin WebKit');
        case '/news/chat':
          return const <String, Object?>{'messages': <Object?>[]};
        case '/news/notes':
          return const <String, Object?>{'notes': <Object?>[]};
        case '/news/saved':
          return const <String, Object?>{'stories': <Object?>[]};
      }
      return null;
    }

    Widget pane() => _host(NewsReaderPane(showTerminalSplit: false, onToggleTerminalSplit: () {}, onClose: () {}));

    const ValueKey<String> chatInput = ValueKey<String>('news-chat-input');
    const ValueKey<String> chatSend = ValueKey<String>('news-chat-send');
    String chatText(WidgetTester tester) => tester.widget<TextField>(find.byKey(chatInput)).controller!.text;

    Future<void> openChat(WidgetTester tester) async {
      await tester.pumpWidget(pane());
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey<String>('news-open-story-42')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey<String>('news-story-tab-2')));
      await tester.pumpAndSettle();
    }

    testWidgets('conserva el borrador del chat si el envío falla y deja reenviarlo', (WidgetTester tester) async {
      bool failChat = true;
      final _Env env = await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path == '/news/chat' && req.method == 'POST') {
          if (failChat) return _fail(500, 'boom');
          return <String, Object?>{
            'messages': <Object?>[
              <String, Object?>{'id': 101, 'role': 'user', 'content': body['message']},
              <String, Object?>{'id': 102, 'role': 'assistant', 'content': 'Respuesta lista.'},
            ],
          };
        }
        return newsDefaults(req);
      });
      await openChat(tester);

      const String draft = 'Qué impacto tiene esto en mi equipo?';
      await tester.enterText(find.byKey(chatInput), draft);
      await tester.tap(find.byKey(chatSend));
      await tester.pumpAndSettle();

      expect(env.count('POST /news/chat'), 1);
      // El texto escrito sigue en el campo y el motivo se lee completo.
      expect(chatText(tester), draft);
      expect(find.byKey(const ValueKey<String>('news-chat-error')), findsOneWidget);
      expect(
        find.text('No se envió el mensaje: Tu equipo tuvo un error (500). Reintento en un momento. '
            'Tu texto sigue en el campo: pulsa Enviar para reintentar.'),
        findsOneWidget,
      );
      expect(find.byType(SteppedSpinner), findsNothing);

      // Reenviar con el mismo botón funciona y entonces sí se limpia el campo.
      failChat = false;
      await tester.tap(find.byKey(chatSend));
      await tester.pumpAndSettle();
      expect(env.count('POST /news/chat'), 2);
      expect(env.bodies.last['message'], draft);
      expect(find.text('Respuesta lista.'), findsOneWidget);
      expect(chatText(tester), isEmpty);
      expect(find.byKey(const ValueKey<String>('news-chat-error')), findsNothing);
    });

    testWidgets('un envío fallido no pisa lo que se escribió mientras tanto: queda como «no enviado»',
        (WidgetTester tester) async {
      final Completer<Object?> gate = Completer<Object?>();
      await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path == '/news/chat' && req.method == 'POST') return gate.future;
        return newsDefaults(req);
      });
      await openChat(tester);

      await tester.enterText(find.byKey(chatInput), 'Primera pregunta');
      await tester.tap(find.byKey(chatSend));
      await tester.pump();
      // Feedback inmediato: burbuja en vuelo y campo libre para seguir escribiendo.
      expect(find.text('Tú · enviando…'), findsOneWidget);
      expect(chatText(tester), isEmpty);

      await tester.enterText(find.byKey(chatInput), 'Segunda pregunta');
      // Enter mientras hay un envío en curso no dispara otro ni borra el texto.
      await tester.testTextInput.receiveAction(TextInputAction.send);
      await tester.pump();
      expect(chatText(tester), 'Segunda pregunta');

      gate.complete(_fail(503, 'ocupado'));
      await _flush(tester);
      expect(chatText(tester), 'Segunda pregunta');
      expect(find.text('Tú · no enviado'), findsOneWidget);
      expect(find.text('Primera pregunta'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('news-chat-resend')), findsOneWidget);
      expect(find.textContaining('No se envió el mensaje: Tu equipo tuvo un error (503)'), findsOneWidget);
    });

    testWidgets('el fallo al cargar la edición muestra el motivo y Reintentar vuelve a cargarla',
        (WidgetTester tester) async {
      int editionCalls = 0;
      final _Env env = await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path == '/news/edition' && editionCalls++ == 0) return _fail(500, 'boom');
        return newsDefaults(req);
      });
      await tester.pumpWidget(pane());
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey<String>('news-edition-error')), findsOneWidget);
      expect(find.text('No se pudo cargar la edición $edId'), findsOneWidget);
      expect(find.text('Tu equipo tuvo un error (500). Reintento en un momento.'), findsOneWidget);
      // Un fallo nunca se pinta como «edición vacía».
      expect(find.text('No hay historias en esta edición.'), findsNothing);

      await tester.tap(find.text('Reintentar'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('news-edition-error')), findsNothing);
      expect(find.text('Escritorio nativo sin WebKit'), findsOneWidget);
      // Solo se repite lo que falló: la lista de ediciones no se vuelve a pedir.
      expect(env.count('GET /news/editions'), 1);
      expect(env.count('GET /news/edition'), 2);
    });

    testWidgets('skeleton de tarjetas al cargar y respuesta tardía de otra edición ignorada',
        (WidgetTester tester) async {
      final Completer<Object?> slow = Completer<Object?>();
      await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path == '/news/edition') {
          final String id = req.url.queryParameters['id'] ?? '';
          return id == edId ? slow.future : edition(id, 'Historia de las 15');
        }
        return newsDefaults(req);
      });
      await tester.pumpWidget(pane());
      await _flush(tester);
      expect(find.byKey(const ValueKey<String>('news-edition-loading')), findsOneWidget);
      expect(find.byType(SkeletonCard), findsWidgets);
      expect(find.text('Leyendo la edición $edId…'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('news-slot-15:00')));
      await _flush(tester);
      expect(find.text('Historia de las 15'), findsOneWidget);
      expect(find.byType(SkeletonCard), findsNothing);

      // La edición de las 09:00 contesta tarde: no pisa la de las 15:00.
      slow.complete(edition(edId, 'Historia de las 9'));
      await _flush(tester);
      expect(find.text('Historia de las 15'), findsOneWidget);
      expect(find.text('Historia de las 9'), findsNothing);
      expect(SteppedPulseClock.instance.isTicking, isFalse);
    });

    testWidgets('un fallo de guardados o de notas no se pinta como vacío', (WidgetTester tester) async {
      bool fail = true;
      await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        final String path = req.url.path;
        if (fail && req.method == 'GET' && (path == '/news/saved' || path == '/news/notes')) {
          return _fail(500, 'boom');
        }
        return newsDefaults(req);
      });
      await tester.pumpWidget(pane());
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey<String>('news-view-saved')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('news-saved-error')), findsOneWidget);
      expect(find.text('No se pudieron cargar tus historias guardadas'), findsOneWidget);
      expect(find.text('Todavía no tienes historias guardadas.'), findsNothing);

      await tester.tap(find.byKey(const ValueKey<String>('news-view-notes')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('news-notes-error')), findsOneWidget);
      expect(find.text('No se pudieron cargar tus notas'), findsOneWidget);
      expect(find.text('Todavía no tienes notas.'), findsNothing);

      // Con el servidor de vuelta, Reintentar llega al vacío de verdad.
      fail = false;
      await tester.tap(find.text('Reintentar'));
      await tester.pumpAndSettle();
      expect(find.text('Todavía no tienes notas.'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey<String>('news-view-saved')));
      await tester.pumpAndSettle();
      expect(find.text('Todavía no tienes historias guardadas.'), findsOneWidget);
    });

    testWidgets('desmontar con sondeo de chat y aviso activos no deja timers ni lanza',
        (WidgetTester tester) async {
      await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path == '/news/chat') {
          return const <String, Object?>{
            'messages': <Object?>[
              <String, Object?>{'id': 1, 'role': 'user', 'content': 'Hola'},
              <String, Object?>{'id': 2, 'role': 'assistant', 'state': 'pending', 'content': ''},
            ],
          };
        }
        if (req.url.path == '/news/saved' && req.method == 'POST') {
          return const <String, Object?>{'saved': true};
        }
        return newsDefaults(req);
      });
      await tester.pumpWidget(pane());
      await tester.pumpAndSettle();
      // Aviso de éxito (se retira solo a los 4 s) + sondeo de chat cada 2 s.
      await tester.tap(find.byKey(const ValueKey<String>('news-save-story-42')));
      await tester.pumpAndSettle();
      expect(find.text('Historia guardada.'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey<String>('news-open-story-42')));
      await tester.pumpAndSettle();

      await tester.pumpWidget(_host(const SizedBox.shrink()));
      await tester.pump(const Duration(seconds: 5));
      expect(tester.takeException(), isNull);
      // Un timer vivo haría fallar el test al terminar («A Timer is still pending»).
    });
  });

  // ==========================================================================
  // Ajustes (settings_dialog.dart y pestañas)
  // ==========================================================================
  group('Ajustes', () {
    const SessionSummary demoSession = SessionSummary(
      session: 'local',
      label: 'ComandOS',
      state: SessionState.idle,
      unread: false,
      ts: 1700000090,
      pane: '%1',
    );

    /// Varios frames cortos: deja terminar la cadena petición → `setState`
    /// aunque haya un skeleton latiendo (ahí `pumpAndSettle` no acabaría).
    Future<void> settle(WidgetTester tester) async {
      for (int i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
    }

    /// Respuestas correctas de las cuatro lecturas iniciales del diálogo.
    Object? baseRoute(http.Request req) {
      switch (req.url.path) {
        case '/prefs':
          return const <String, Object?>{'theme': 'noche', 'tabs_layout': 'row'};
        case '/conf':
          return const <String, Object?>{'AUTO_WORKTREE': '1', 'POLL_SECONDS': '3', 'CC_LANG': 'es'};
        case '/notices/prefs':
          return const <String, Object?>{'muted': false};
        case '/tmux-mouse':
          return const <String, Object?>{'on': true};
        case '/project-icon-candidates':
          return const <String, Object?>{'project': 'ComandOS', 'candidates': <Object?>[]};
      }
      return null;
    }

    testWidgets('General no enseña controles con valores por defecto hasta que /conf responde',
        (WidgetTester tester) async {
      final Completer<Object?> conf = Completer<Object?>();
      await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path == '/conf') return conf.future;
        return baseRoute(req);
      });
      await tester.pumpWidget(_host(const SettingsDialog(initialTab: 5)));
      await settle(tester);

      // /prefs ya respondió, /conf todavía no: skeleton con contexto y ningún
      // interruptor/deslizador/chip que se pueda tocar.
      expect(find.byKey(const ValueKey<String>('settings-general-loading')), findsOneWidget);
      expect(find.textContaining('Leyendo los ajustes generales'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('general-worktree-switch')), findsNothing);
      expect(find.byKey(const ValueKey<String>('general-poll-slider')), findsNothing);
      expect(find.byKey(const ValueKey<String>('general-lang-en')), findsNothing);
      expect(find.byType(Switch), findsNothing);

      // Avisos depende de las mismas lecturas: tampoco enseña defaults.
      await tester.tap(find.byKey(const ValueKey<String>('settings-nav-notices')));
      await settle(tester);
      expect(find.byKey(const ValueKey<String>('settings-notices-loading')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('notices-mute-switch')), findsNothing);
      await tester.tap(find.byKey(const ValueKey<String>('settings-nav-general')));
      await settle(tester);

      conf.complete(const <String, Object?>{'AUTO_WORKTREE': '0', 'POLL_SECONDS': '7', 'CC_LANG': 'en'});
      await settle(tester);
      expect(find.byKey(const ValueKey<String>('settings-general-loading')), findsNothing);
      // Lo que aparece es el valor real del servidor, no el de relleno.
      final SwitchListTile worktree =
          tester.widget<SwitchListTile>(find.byKey(const ValueKey<String>('general-worktree-switch')));
      expect(worktree.value, isFalse);
      expect(find.text('7s'), findsOneWidget);
      expect(
        tester.widget<ChoiceChip>(find.byKey(const ValueKey<String>('general-lang-en'))).selected,
        isTrue,
      );
    });

    testWidgets('carga fallida: motivo completo y Reintentar que recarga (sin defaults tocables)',
        (WidgetTester tester) async {
      int confCalls = 0;
      final _Env env = await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path == '/conf') {
          confCalls++;
          if (confCalls == 1) return _fail(500, 'conf ilegible');
          return const <String, Object?>{'AUTO_WORKTREE': '0', 'POLL_SECONDS': '5'};
        }
        return baseRoute(req);
      });
      await tester.pumpWidget(_host(const SettingsDialog(initialTab: 5)));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey<String>('settings-general-error')), findsOneWidget);
      expect(find.text('No se pudieron leer los ajustes generales'), findsOneWidget);
      expect(find.textContaining('Configuración: Tu equipo tuvo un error (500)'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('general-worktree-switch')), findsNothing);
      expect(find.byType(Switch), findsNothing);

      await tester.tap(find.text('Reintentar'));
      await tester.pumpAndSettle();
      expect(env.count('GET /conf'), 2);
      // Solo se reintenta lo que falló.
      expect(env.count('GET /prefs'), 1);
      expect(find.byKey(const ValueKey<String>('settings-general-error')), findsNothing);
      expect(
        tester.widget<SwitchListTile>(find.byKey(const ValueKey<String>('general-worktree-switch'))).value,
        isFalse,
      );
      expect(find.text('5s'), findsOneWidget);
    });

    testWidgets('Terminal: «Mouse en tmux» sin leer no se pinta como interruptor apagado',
        (WidgetTester tester) async {
      int tmuxCalls = 0;
      await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path == '/tmux-mouse' && req.method == 'GET') {
          tmuxCalls++;
          if (tmuxCalls == 1) return _fail(500, 'tmux caído');
          return const <String, Object?>{'on': true};
        }
        return baseRoute(req);
      });
      await tester.pumpWidget(_host(const SettingsDialog(initialTab: 2)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('term-tmux-mouse-switch')), findsNothing);
      expect(find.byKey(const ValueKey<String>('term-tmux-mouse-error')), findsOneWidget);
      expect(find.textContaining('No se pudo leer el estado: Tu equipo tuvo un error (500)'), findsOneWidget);

      await tester.ensureVisible(find.text('Reintentar'));
      await tester.tap(find.text('Reintentar'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<SwitchListTile>(find.byKey(const ValueKey<String>('term-tmux-mouse-switch'))).value,
        isTrue,
      );
    });

    testWidgets('un guardado que falla no se anuncia como hecho: revierte el control y da el motivo',
        (WidgetTester tester) async {
      bool failSet = true;
      final _Env env = await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path == '/prefs-set' && failSet) return _fail(500, 'prefs de solo lectura');
        return baseRoute(req);
      });
      // Avisos: la posición de notificaciones es un chip que guarda en /prefs.
      await tester.pumpWidget(_host(const SettingsDialog(initialTab: 3)));
      await tester.pumpAndSettle();
      bool selected(String id) =>
          tester.widget<ChoiceChip>(find.byKey(ValueKey<String>('notices-pos-$id'))).selected;
      expect(selected('tr'), isTrue);

      await tester.ensureVisible(find.byKey(const ValueKey<String>('notices-pos-tc')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey<String>('notices-pos-tc')));
      await tester.pumpAndSettle();
      expect(env.count('POST /prefs-set'), 1);
      expect(selected('tr'), isTrue, reason: 'el cambio no guardado se deshace');
      expect(selected('tc'), isFalse);
      expect(
        find.text('No se guardó la posición de notificaciones: Tu equipo tuvo un error (500). Reintento en un momento.'),
        findsOneWidget,
      );
      expect(find.textContaining('Posición de notificaciones: Arriba centro.'), findsNothing);

      failSet = false;
      await tester.tap(find.byKey(const ValueKey<String>('notices-pos-tc')));
      await tester.pumpAndSettle();
      expect(selected('tc'), isTrue);
      expect(find.text('Posición de notificaciones: Arriba centro.'), findsOneWidget);
      expect(find.textContaining('No se guardó'), findsNothing);
    });

    testWidgets('General ya no ofrece el diseño de pestañas: la barra es siempre una fila',
        (WidgetTester tester) async {
      await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) => baseRoute(req));
      await tester.pumpWidget(_host(const SettingsDialog(initialTab: 5)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('general-poll-slider')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('general-tabs-row')), findsNothing);
      expect(find.byKey(const ValueKey<String>('general-tabs-rows')), findsNothing);
      expect(find.text('Diseño de pestañas superiores'), findsNothing);
    });

    testWidgets('Temas no dice «guardado» si la petición falla; conserva lo editado y permite reintentar',
        (WidgetTester tester) async {
      int saveCalls = 0;
      final _Env env = await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path == '/prefs-set' && body.containsKey('user_theme')) {
          saveCalls++;
          // 1.º: 200 con rechazo explícito; 2.º: error HTTP; 3.º: correcto.
          if (saveCalls == 1) {
            return const <String, Object?>{'ok': false, 'error': 'Sin espacio en disco: no se pudo escribir prefs.json'};
          }
          if (saveCalls == 2) return _fail(500, 'interno');
          return const <String, Object?>{'ok': true};
        }
        return baseRoute(req);
      });
      await tester.pumpWidget(_host(
        const SettingsDialog(initialTab: 1, sessions: <SessionSummary>[demoSession], activeSession: 'local'),
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey<String>('theme-editor-toggle')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey<String>('custom-theme-name')), 'Mi tema');
      final Finder save = find.byKey(const ValueKey<String>('theme-save-new-btn'));

      // 1. El servidor rechaza: ni «guardado» ni tema nuevo en la galería.
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(env.count('POST /prefs-set'), 1);
      expect(find.textContaining('guardado'), findsNothing);
      expect(
        find.textContaining('No se guardó el tema «Mi tema»: Sin espacio en disco: no se pudo escribir prefs.json'),
        findsOneWidget,
      );
      expect(DesktopPaletteController.instance.customThemes, isEmpty);
      // Lo editado sigue ahí: editor abierto y nombre intacto.
      expect(find.byKey(const ValueKey<String>('custom-theme-editor')), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byKey(const ValueKey<String>('custom-theme-name'))).controller!.text,
        'Mi tema',
      );

      // 2. Error HTTP: mismo trato, con el mensaje completo del fallo.
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(find.textContaining('guardado'), findsNothing);
      expect(
        find.textContaining('No se guardó el tema «Mi tema»: Tu equipo tuvo un error (500). Reintento en un momento.'),
        findsOneWidget,
      );
      expect(DesktopPaletteController.instance.customThemes, isEmpty);

      // 3. Responde bien: ahora sí se confirma y el tema existe.
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(find.text('Tema guardado como «Mi tema».'), findsOneWidget);
      expect(find.textContaining('No se guardó'), findsNothing);
      expect(DesktopPaletteController.instance.customThemes.length, 1);
      expect(DesktopPaletteController.instance.customThemes.values.single.label, 'Mi tema');
    });

    testWidgets('Temas: doble toque en Guardar nuevo = una sola petición', (WidgetTester tester) async {
      final Completer<Object?> pending = Completer<Object?>();
      final _Env env = await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path == '/prefs-set' && body.containsKey('user_theme')) return pending.future;
        return baseRoute(req);
      });
      await tester.pumpWidget(_host(const SettingsDialog(initialTab: 1)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey<String>('theme-editor-toggle')));
      await tester.pumpAndSettle();

      final Finder save = find.byKey(const ValueKey<String>('theme-save-new-btn'));
      final Size idle = tester.getSize(save);
      await tester.tap(save);
      await tester.tap(save);
      await settle(tester);
      await tester.tap(save, warnIfMissed: false);
      await settle(tester);
      expect(env.count('POST /prefs-set'), 1);
      expect(tester.getSize(save), idle, reason: 'el botón no cambia de ancho mientras guarda');
      expect(find.textContaining('guardado'), findsNothing);

      pending.complete(const <String, Object?>{'ok': true});
      await tester.pumpAndSettle();
      expect(find.textContaining('Tema guardado como'), findsOneWidget);
      expect(DesktopPaletteController.instance.customThemes.length, 1);
    });

    testWidgets('Ícono de proyecto: el fallo se ve completo y los candidatos fallidos tienen Reintentar',
        (WidgetTester tester) async {
      int candidateCalls = 0;
      bool failIcon = true;
      final _Env env = await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path == '/project-icon-candidates') {
          candidateCalls++;
          if (candidateCalls == 1) return _fail(500, 'git no disponible');
          return const <String, Object?>{
            'candidates': <Object?>[
              <String, Object?>{'rel': 'public/favicon.svg', 'path': '/home/u/ComandOS/public/favicon.svg'},
            ],
          };
        }
        if (req.url.path == '/project-icon-set' && failIcon) return _fail(500, 'no se pudo escribir');
        return baseRoute(req);
      });
      await tester.pumpWidget(_host(
        const SettingsDialog(initialTab: 1, sessions: <SessionSummary>[demoSession], activeSession: 'local'),
      ));
      await tester.pumpAndSettle();
      final Finder scroll = find
          .descendant(of: find.byKey(const ValueKey<String>('settings-tab-themes')), matching: find.byType(Scrollable))
          .first;
      await tester.scrollUntilVisible(find.byKey(const ValueKey<String>('icon-apply-btn')), 200, scrollable: scroll);

      // Candidatos: el fallo no se presenta como «no se encontraron».
      await tester.ensureVisible(find.byKey(const ValueKey<String>('icon-kind-file')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey<String>('icon-kind-file')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('icon-candidates-error')), findsOneWidget);
      expect(find.text('No se encontraron favicons o logos en el proyecto.'), findsNothing);
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey<String>('icon-candidates-error')),
          matching: find.text('Reintentar'),
        ),
      );
      await tester.pumpAndSettle();
      expect(candidateCalls, 2);
      expect(find.byKey(const ValueKey<String>('icon-candidates-error')), findsNothing);
      expect(find.text('public/favicon.svg'), findsOneWidget);

      // Aplicar con error: sin «aplicado», motivo completo y texto conservado.
      await tester.tap(find.byKey(const ValueKey<String>('icon-kind-letters')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey<String>('icon-text-input')), 'CO');
      await tester.ensureVisible(find.byKey(const ValueKey<String>('icon-apply-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey<String>('icon-apply-btn')));
      await tester.pumpAndSettle();
      expect(env.count('POST /project-icon-set'), 1);
      expect(find.textContaining('Ícono aplicado'), findsNothing);
      expect(
        find.textContaining('No se aplicó el ícono a «local»: Tu equipo tuvo un error (500)'),
        findsOneWidget,
      );
      expect(
        tester.widget<TextField>(find.byKey(const ValueKey<String>('icon-text-input'))).controller!.text,
        'CO',
      );

      failIcon = false;
      await tester.ensureVisible(find.byKey(const ValueKey<String>('icon-apply-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey<String>('icon-apply-btn')));
      await tester.pumpAndSettle();
      expect(find.text('Ícono aplicado a «local».'), findsOneWidget);
    });

    testWidgets('Consumos: skeleton al cargar y un refresco fallido conserva el tablero con Reintentar',
        (WidgetTester tester) async {
      final Completer<Object?> first = Completer<Object?>();
      int boardCalls = 0;
      await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path == '/usage/board') {
          boardCalls++;
          if (boardCalls == 1) return first.future;
          if (boardCalls == 2) return _fail(500, 'sqlite bloqueada');
          return const <String, Object?>{
            'insights': <Object?>[
              <String, Object?>{'title': 'Ritmo nuevo', 'value': '50% usado', 'detail': 'Sigue holgado', 'tone': 'ok'},
            ],
          };
        }
        return baseRoute(req);
      });
      await tester.pumpWidget(_host(const SettingsDialog()));
      await settle(tester);
      expect(find.byKey(const ValueKey<String>('settings-usage-loading')), findsOneWidget);
      expect(find.byType(SkeletonCard), findsWidgets);

      first.complete(const <String, Object?>{
        'insights': <Object?>[
          <String, Object?>{'title': 'Ritmo semanal', 'value': '42% usado', 'detail': 'Margen holgado', 'tone': 'ok'},
        ],
      });
      await tester.pumpAndSettle();
      expect(find.text('Ritmo semanal'), findsOneWidget);
      final Size refreshSize = tester.getSize(find.byKey(const ValueKey<String>('usage-refresh-btn')));

      await tester.tap(find.byKey(const ValueKey<String>('usage-refresh-btn')));
      await tester.pumpAndSettle();
      expect(boardCalls, 2);
      expect(find.text('Ritmo semanal'), findsOneWidget, reason: 'el tablero anterior no se borra');
      expect(find.byKey(const ValueKey<String>('settings-usage-refresh-error')), findsOneWidget);
      expect(find.textContaining('Tu equipo tuvo un error (500)'), findsOneWidget);
      expect(tester.getSize(find.byKey(const ValueKey<String>('usage-refresh-btn'))), refreshSize);

      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey<String>('settings-usage-refresh-error')),
          matching: find.text('Reintentar'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('settings-usage-refresh-error')), findsNothing);
      expect(find.text('Ritmo nuevo'), findsOneWidget);
    });

    testWidgets('Salud: error inicial con Reintentar y refresco fallido sin borrar las tarjetas',
        (WidgetTester tester) async {
      int healthCalls = 0;
      await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path == '/api/system-health') {
          healthCalls++;
          if (healthCalls == 1 || healthCalls == 3) return _fail(500, 'doctor caído');
          return const <String, Object?>{
            'doctor': <String, Object?>{'issues': <Object?>[]},
            'guards': <String, Object?>{},
          };
        }
        // «Correr doctor» sin cuerpo completo obliga a releer /api/system-health.
        if (req.url.path == '/api/system-health/run-doctor') return const <String, Object?>{'ok': true};
        return baseRoute(req);
      });
      await tester.pumpWidget(_host(const SettingsDialog(initialTab: 4)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('settings-health-error')), findsOneWidget);
      expect(find.text('No se pudo consultar la salud del sistema'), findsOneWidget);

      await tester.tap(find.text('Reintentar'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('health-card-efficiency')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('health-run-doctor-btn')));
      await tester.pumpAndSettle();
      expect(healthCalls, 3);
      expect(find.byKey(const ValueKey<String>('health-card-efficiency')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('settings-health-refresh-error')), findsOneWidget);
      expect(find.textContaining('se muestran los últimos datos'), findsOneWidget);
    });

    testWidgets('cabe sin desbordes en la ventana mínima (900×600): cargando, error y las 6 pestañas',
        (WidgetTester tester) async {
      // Tamaño real del diálogo con la ventana en 900×600 (84 % con mínimos).
      Widget dialog(int tab) => _host(Center(
            child: SizedBox(
              width: 756,
              height: 504,
              child: SettingsDialog(
                key: ValueKey<int>(tab),
                initialTab: tab,
                sessions: const <SessionSummary>[demoSession],
                activeSession: 'local',
              ),
            ),
          ));

      // 1. Todo pendiente: skeletons de cada pestaña.
      final Completer<Object?> never = Completer<Object?>();
      await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) => never.future);
      await tester.binding.setSurfaceSize(const Size(900, 600));
      for (int tab = 0; tab < 6; tab++) {
        await tester.pumpWidget(dialog(tab));
        await settle(tester);
        expect(tester.takeException(), isNull, reason: 'pestaña $tab cargando');
      }
      await tester.pumpWidget(_host(const SizedBox.shrink()));
      never.complete(null);
      await settle(tester);

      // 2. Todo falla: bloques de error con el motivo completo.
      await _setupEnv(
        tester,
        route: (http.Request req, Map<String, Object?> body) => _fail(500, 'caído'),
      );
      await tester.binding.setSurfaceSize(const Size(900, 600));
      for (int tab = 0; tab < 6; tab++) {
        await tester.pumpWidget(dialog(tab));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: 'pestaña $tab con error');
      }

      // 3. Todo responde.
      await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) => baseRoute(req));
      await tester.binding.setSurfaceSize(const Size(900, 600));
      for (int tab = 0; tab < 6; tab++) {
        await tester.pumpWidget(dialog(tab));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: 'pestaña $tab con datos');
      }
    });
  });

  // ==========================================================================
  // Modales de configuración (servidores, asistente, extensiones, remoto…)
  // ==========================================================================
  group('Repisa de extensiones', () {
    Map<String, Object?> inventory({int revision = 3}) => <String, Object?>{
          'ok': true,
          'revision': revision,
          'conversationId': 'conv-1',
          'templates': const <Object?>[
            <String, Object?>{'id': 'tpl-1', 'name': 'Mínimo'},
          ],
          'inventory': const <String, Object?>{
            'mcps': <Object?>[
              <String, Object?>{'id': 'mcp-used', 'name': 'comandos', 'origin': 'global', 'enabled': true},
              <String, Object?>{'id': 'mcp-zero', 'name': 'unused-mcp', 'origin': 'project', 'enabled': true},
            ],
            'skills': <Object?>[
              <String, Object?>{'id': 'sk-off', 'name': 'idle-skill', 'origin': 'global', 'enabled': false},
            ],
          },
          'desired': const <String, Object?>{
            'mcps': <String, Object?>{'mcp-used': true, 'mcp-zero': true},
            'skills': <String, Object?>{'sk-off': false},
          },
        };
    const Widget shelf = ExtensionsShelfDialog(session: 'local', pane: '%1', initialHarness: 'claude');
    const ValueKey<String> rowUsed = ValueKey<String>('ext-row-mcps-mcp-used');

    testWidgets('guardar no hace parpadear el cajón: refresco silencioso y el aviso se queda',
        (WidgetTester tester) async {
      Completer<Object?>? refresh;
      int gets = 0;
      final _Env env = await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path == '/pane-extensions' && req.method == 'GET') {
          gets++;
          if (gets == 1) return inventory();
          return (refresh = Completer<Object?>()).future;
        }
        if (req.url.path == '/pane-extensions' && req.method == 'POST') {
          return const <String, Object?>{'ok': true, 'revision': 4, 'conversationId': 'conv-1'};
        }
        return null;
      });
      await tester.pumpWidget(_host(shelf));
      expect(find.byType(SkeletonList), findsWidgets);
      expect(find.textContaining('Leyendo el inventario de extensiones de claude'), findsOneWidget);
      await tester.pumpAndSettle();
      expect(find.byKey(rowUsed), findsOneWidget);
      expect(find.byType(SkeletonList), findsNothing);
      final Offset rowPos = tester.getTopLeft(find.byKey(rowUsed));

      await tester.tap(find.byKey(const ValueKey<String>('ext-save-btn')));
      await _flush(tester);
      await _flush(tester);
      // El refresco sigue en vuelo: el inventario NO vuelve a «cargando».
      expect(refresh, isNotNull);
      expect(refresh!.isCompleted, isFalse);
      expect(find.byKey(rowUsed), findsOneWidget);
      expect(find.byType(SkeletonList), findsNothing);
      expect(find.text('Selección guardada.'), findsOneWidget);
      expect(find.byType(SkeletonProgressLine), findsOneWidget);

      refresh!.complete(inventory(revision: 4));
      await _flush(tester);
      await tester.pumpAndSettle();
      expect(find.byKey(rowUsed), findsOneWidget);
      expect(find.text('Selección guardada.'), findsOneWidget);
      expect(find.byType(SkeletonProgressLine), findsNothing);
      // La franja del aviso es lo único que entra: la fila no se va ni se recrea arriba.
      expect(tester.getTopLeft(find.byKey(rowUsed)).dx, rowPos.dx);
      expect(env.count('POST /pane-extensions'), 1);
    });

    testWidgets('carga fallida: motivo completo y Reintentar que recarga', (WidgetTester tester) async {
      bool fail = true;
      final _Env env = await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path == '/pane-extensions') {
          return fail ? _fail(500, 'no pude leer ~/.claude/settings.json: permiso denegado') : inventory();
        }
        return null;
      });
      await tester.pumpWidget(_host(shelf));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('ext-load-error')), findsOneWidget);
      expect(find.text('No se pudieron cargar las extensiones de claude'), findsOneWidget);
      expect(find.byKey(rowUsed), findsNothing);
      // Sin inventario no se puede guardar ni aplicar a ciegas.
      await tester.tap(find.byKey(const ValueKey<String>('ext-apply-btn')), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(env.count('POST /pane-extensions'), 0);

      fail = false;
      await tester.tap(find.text('Reintentar'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('ext-load-error')), findsNothing);
      expect(find.byKey(rowUsed), findsOneWidget);
    });

    testWidgets('guardar fallido no dice «guardada», explica el motivo y conserva lo marcado',
        (WidgetTester tester) async {
      await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path == '/pane-extensions' && req.method == 'GET') return inventory();
        if (req.url.path == '/pane-extensions' && req.method == 'POST') {
          return _fail(409, 'la revisión cambió en otra ventana');
        }
        return null;
      });
      await tester.pumpWidget(_host(shelf));
      await tester.pumpAndSettle();
      // Desmarca una fila (pasa a «Sin seleccionar») y guarda.
      await tester.tap(find.byKey(rowUsed));
      await tester.pump();
      final Finder unselectedZone = find.byKey(const ValueKey<String>('ext-zone-unselected'));
      expect(find.descendant(of: unselectedZone, matching: find.byKey(rowUsed)), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('ext-save-btn')));
      await tester.pumpAndSettle();
      expect(find.text('Selección guardada.'), findsNothing);
      expect(find.textContaining('No se guardó la selección'), findsOneWidget);
      expect(find.descendant(of: unselectedZone, matching: find.byKey(rowUsed)), findsOneWidget);
    });

    testWidgets('doble toque en Aplicar = una sola aplicación', (WidgetTester tester) async {
      final Completer<Object?> apply = Completer<Object?>();
      final _Env env = await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path == '/pane-extensions' && req.method == 'GET') return inventory();
        if (req.url.path == '/pane-extensions/apply') return apply.future;
        return null;
      });
      await tester.pumpWidget(_host(shelf));
      await tester.pumpAndSettle();
      final Finder btn = find.byKey(const ValueKey<String>('ext-apply-btn'));
      final Size idle = tester.getSize(btn);
      await tester.tap(btn);
      await tester.tap(btn, warnIfMissed: false);
      await _flush(tester);
      await tester.tap(btn, warnIfMissed: false);
      await tester.tap(find.byKey(const ValueKey<String>('ext-save-btn')), warnIfMissed: false);
      await _flush(tester);
      expect(tester.getSize(btn), idle);
      apply.complete(const <String, Object?>{'ok': true});
      await tester.pumpAndSettle();
      expect(env.count('POST /pane-extensions/apply'), 1);
      expect(env.count('POST /pane-extensions'), 1);
      expect(find.text('Extensiones aplicadas al pane.'), findsOneWidget);
    });
  });

  group('Asistente de nueva sesión', () {
    const Map<String, Object?> providers = <String, Object?>{
      'version': 2,
      'harnesses': <String, Object?>{
        'claude': <String, Object?>{
          'label': 'Claude Code',
          'capabilities': <String, Object?>{'accounts': true},
          'accounts': <Object?>[
            <String, Object?>{'alias': 'main', 'selectable': true, 'motorSelectable': true, 'state': 'ready'},
          ],
        },
        'shell': <String, Object?>{'label': 'Terminal'},
      },
      'motors': <String, Object?>{
        'claude': <String, Object?>{
          'label': 'Anthropic',
          'models': <Object?>[
            <String, Object?>{'id': 'claude-sonnet-4', 'name': 'Sonnet 4', 'efforts': <String>['low', 'high'], 'defaultEffort': 'high'},
          ],
        },
      },
      'matrix': <Object?>[
        <String, Object?>{'id': 'claude:claude', 'harness': 'claude', 'motor': 'claude', 'selectable': true},
      ],
      'presets': <Object?>[],
    };

    /// Respuestas correctas del arranque del asistente (salvo `/providers`).
    Object? base(http.Request req) => switch (req.url.path) {
          '/model-tiers' => const <String, Object?>{'rules': <Object?>[]},
          '/session-profiles' => const <String, Object?>{'profiles': <Object?>[]},
          '/fs/dirs' => const <String, Object?>{
              'home': '/home/tester',
              'path': '/home/tester',
              'exists': true,
              'dirs': <String>['ComandOS'],
            },
          '/session-new' => const <String, Object?>{'ok': true, 'session': 'nueva-ses'},
          _ => null,
        };
    const ValueKey<String> submit = ValueKey<String>('wizard-submit-btn');
    const ValueKey<String> harnessChip = ValueKey<String>('wizard-harness-claude');

    testWidgets('mientras carga no hay opciones por defecto ni se puede crear', (WidgetTester tester) async {
      final Completer<Object?> prov = Completer<Object?>();
      final _Env env = await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path == '/providers') return prov.future;
        return base(req);
      });
      await tester.pumpWidget(_host(const DesktopNewSessionWizard()));
      await _flush(tester);
      expect(find.text('Leyendo proveedores, perfiles y carpetas…'), findsOneWidget);
      expect(find.byKey(harnessChip), findsNothing);
      await tester.tap(find.byKey(submit), warnIfMissed: false);
      await _flush(tester);
      expect(env.count('POST /session-new'), 0);

      prov.complete(providers);
      await tester.pumpAndSettle();
      expect(find.byKey(harnessChip), findsOneWidget);
      expect(find.text('Leyendo proveedores, perfiles y carpetas…'), findsNothing);
    });

    testWidgets('proveedores caídos: error con Reintentar, sin formulario falso', (WidgetTester tester) async {
      bool fail = true;
      final _Env env = await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path == '/providers') {
          return fail ? _fail(503, 'el registro de proveedores está reiniciando') : providers;
        }
        return base(req);
      });
      await tester.pumpWidget(_host(const DesktopNewSessionWizard()));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('wizard-load-error')), findsOneWidget);
      expect(find.text('No se pudieron leer los proveedores'), findsOneWidget);
      expect(find.byKey(harnessChip), findsNothing);
      await tester.tap(find.byKey(submit), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(env.count('POST /session-new'), 0);

      fail = false;
      await tester.tap(find.text('Reintentar'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('wizard-load-error')), findsNothing);
      expect(find.byKey(harnessChip), findsOneWidget);
      await tester.tap(find.byKey(submit));
      await tester.pumpAndSettle();
      expect(env.count('POST /session-new'), 1);
    });

    testWidgets('doble toque en Crear = una sesión; si falla dice el motivo y conserva lo elegido',
        (WidgetTester tester) async {
      final List<Completer<Object?>> creates = <Completer<Object?>>[];
      final _Env env = await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path == '/providers') return providers;
        if (req.url.path == '/session-new') {
          final Completer<Object?> c = Completer<Object?>();
          creates.add(c);
          return c.future;
        }
        return base(req);
      });
      await tester.pumpWidget(_host(const DesktopNewSessionWizard()));
      await tester.pumpAndSettle();
      final Finder btn = find.byKey(submit);
      final Size idle = tester.getSize(btn);
      await tester.tap(btn);
      await tester.tap(btn, warnIfMissed: false);
      await _flush(tester);
      await tester.tap(btn, warnIfMissed: false);
      await tester.tap(find.byKey(const ValueKey<String>('wizard-shell-only-btn')), warnIfMissed: false);
      await _flush(tester);
      expect(creates, hasLength(1));
      expect(tester.getSize(btn), idle);

      creates.single.complete(_fail(500, 'tmux no pudo crear la ventana'));
      await tester.pumpAndSettle();
      expect(env.count('POST /session-new'), 1);
      expect(find.textContaining('No se pudo iniciar la sesión'), findsOneWidget);
      // (`exceptionFor` en core/api no propaga el `error` del cuerpo: se ve el texto tipado.)
      expect(find.textContaining('Tu equipo tuvo un error (500)'), findsOneWidget);
      // El formulario sigue con lo elegido y se puede reintentar.
      expect(find.byKey(harnessChip), findsOneWidget);
      expect(find.text('Seleccionada: ~'), findsOneWidget);
      await tester.tap(btn);
      await _flush(tester);
      expect(creates, hasLength(2));
      creates.last.complete(const <String, Object?>{'ok': true, 'session': 'nueva-ses'});
      await tester.pumpAndSettle();
      expect(find.textContaining('No se pudo iniciar la sesión'), findsNothing);
    });

    testWidgets('lo opcional que falla se avisa con Reintentar en vez de tragarse', (WidgetTester tester) async {
      bool failProfiles = true;
      await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path == '/providers') return providers;
        if (req.url.path == '/session-profiles' && failProfiles) return _fail(500, 'perfiles ilegibles');
        if (req.url.path == '/session-profiles') {
          return const <String, Object?>{
            'profiles': <Object?>[<String, Object?>{'id': 'p1', 'name': 'Perfil Base'}],
          };
        }
        return base(req);
      });
      await tester.pumpWidget(_host(const DesktopNewSessionWizard()));
      await tester.pumpAndSettle();
      expect(find.byKey(harnessChip), findsOneWidget);
      expect(find.textContaining('No se pudieron leer: perfiles.'), findsOneWidget);
      expect(find.text('Aún no hay perfiles guardados.'), findsNothing);

      failProfiles = false;
      await tester.tap(find.text('Reintentar'));
      await tester.pumpAndSettle();
      expect(find.textContaining('No se pudieron leer'), findsNothing);
      expect(find.text('Perfil Base'), findsOneWidget);
    });
  });

  // ==========================================================================
  // Snippets y selector rápido
  // ==========================================================================
  group('Servidores, Remoto/QR, Snippets y selector rápido', () {
    const String serverError = 'Tu equipo tuvo un error (500). Reintento en un momento.';

    testWidgets('Servidores: la carga fallida muestra el motivo y «Reintentar» recarga',
        (WidgetTester tester) async {
      bool failing = true;
      final _Env env = await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path != '/ssh') return null;
        if (failing) return _fail(500, 'ssh config ilegible');
        return const <Object?>[
          <String, Object?>{'host': 'eacc', 'hostname': '10.0.0.5', 'user': 'root', 'port': '22', 'live': true},
        ];
      });
      await tester.pumpWidget(_host(const ServersManagerDialog()));
      // Antes de la respuesta: contexto de carga, no «Sin servidores».
      expect(find.text('Leyendo servidores de ~/.ssh/config…'), findsOneWidget);
      expect(find.textContaining('Sin servidores'), findsNothing);
      await tester.pumpAndSettle();

      expect(find.text('No se pudieron leer los servidores'), findsOneWidget);
      expect(find.text(serverError), findsOneWidget);
      // Un fallo no es una lista vacía.
      expect(find.textContaining('Sin servidores'), findsNothing);

      failing = false;
      await tester.tap(find.text('Reintentar'));
      await tester.pumpAndSettle();
      expect(env.count('GET /ssh'), 2);
      expect(find.byKey(const ValueKey<String>('server-row-eacc')), findsOneWidget);
      expect(find.text('Reintentar'), findsNothing);
    });

    testWidgets('Servidores: doble toque en guardar = un solo POST; si falla conserva el formulario',
        (WidgetTester tester) async {
      final List<Map<String, Object?>> hosts = <Map<String, Object?>>[];
      Completer<Object?> add = Completer<Object?>();
      final _Env env = await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        switch (req.url.path) {
          case '/ssh':
            return List<Map<String, Object?>>.of(hosts);
          case '/ssh-add':
            return add.future;
        }
        return null;
      });
      await tester.pumpWidget(_host(const ServersManagerDialog()));
      await tester.pumpAndSettle();
      expect(find.textContaining('Sin servidores en ~/.ssh/config.'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('servers-add-btn')));
      await tester.pump();
      await tester.enterText(find.byKey(const ValueKey<String>('server-host-input')), 'prod');
      await tester.enterText(find.byKey(const ValueKey<String>('server-hostname-input')), '10.0.0.9');

      final Finder save = find.byKey(const ValueKey<String>('server-save-btn'));
      final Size idle = tester.getSize(save);
      await tester.tap(save);
      await tester.tap(save, warnIfMissed: false); // mismo frame
      await tester.pump();
      await tester.tap(save, warnIfMissed: false); // ya ocupado
      await tester.pump();
      expect(env.count('POST /ssh-add'), 1);
      expect(tester.getSize(save), idle);

      // Primer intento: el escritorio falla → se queda el formulario con lo escrito.
      add.complete(_fail(500, 'disco lleno'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey<String>('servers-form')), findsOneWidget);
      expect(find.text('prod'), findsOneWidget);
      expect(find.text('10.0.0.9'), findsOneWidget);
      expect(find.text('No se pudo guardar «prod»: $serverError'), findsOneWidget);
      expect(find.textContaining('guardado'), findsNothing);

      // Reenvío: ahora sí guarda, cierra el formulario y refresca la lista.
      add = Completer<Object?>();
      await tester.tap(save);
      await tester.pump();
      hosts.add(<String, Object?>{'host': 'prod', 'hostname': '10.0.0.9', 'live': false});
      add.complete(const <String, Object?>{'ok': true});
      await tester.pumpAndSettle();
      expect(env.count('POST /ssh-add'), 2);
      expect(find.byKey(const ValueKey<String>('servers-form')), findsNothing);
      expect(find.byKey(const ValueKey<String>('server-row-prod')), findsOneWidget);
      expect(find.text('Servidor «prod» guardado.'), findsOneWidget);
    });

    testWidgets('Servidores: conectar marca SU fila como ocupada y no admite otra acción a la vez',
        (WidgetTester tester) async {
      final Completer<Object?> connect = Completer<Object?>();
      final List<String> opened = <String>[];
      final _Env env = await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        switch (req.url.path) {
          case '/ssh':
            return const <Object?>[
              <String, Object?>{'host': 'eacc', 'hostname': '10.0.0.5', 'user': 'root'},
              <String, Object?>{'host': 'mia', 'hostname': '10.0.0.6', 'user': 'root'},
            ];
          case '/ssh-connect':
            return connect.future;
        }
        return null;
      });
      await tester.pumpWidget(_host(ServersManagerDialog(
        onOpenSession: (String session, {String? note}) => opened.add(session),
      )));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey<String>('server-connect-eacc')));
      await tester.pump();
      expect(find.byKey(const ValueKey<String>('server-busy-eacc')), findsOneWidget);
      expect(find.text('Conectando…'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('server-busy-mia')), findsNothing);

      // Otra fila y el mismo botón quedan bloqueados mientras tanto.
      await tester.tap(find.byKey(const ValueKey<String>('server-connect-mia')), warnIfMissed: false);
      await tester.tap(find.byKey(const ValueKey<String>('server-connect-eacc')), warnIfMissed: false);
      await tester.pump();
      expect(env.count('POST /ssh-connect'), 1);

      connect.complete(const <String, Object?>{'ok': true, 'session': 'ssh-eacc'});
      await tester.pumpAndSettle();
      expect(opened, <String>['ssh-eacc']);
      expect(find.byKey(const ValueKey<String>('server-busy-eacc')), findsNothing);
    });

    testWidgets('Remoto/QR: si /remote-state falla no pinta interruptores «apagados» y ofrece Reintentar',
        (WidgetTester tester) async {
      bool failing = true;
      final _Env env = await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path != '/remote-state') return null;
        if (failing) return _fail(500, 'tailscale caído');
        return const <String, Object?>{
          'remoteOn': true,
          'webtermOn': false,
          'qrAvailable': false,
          'urls': <String, Object?>{'dashboard': 'https://box.ts.net/?token=abc'},
        };
      });
      await tester.pumpWidget(_host(const RemoteQrDialog()));
      expect(find.text('CONSULTANDO'), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('remote-toggle-switch')), findsNothing);
      await tester.pumpAndSettle();

      expect(find.text('No se pudo consultar el acceso remoto'), findsOneWidget);
      expect(find.text(serverError), findsOneWidget);
      expect(find.text('SIN DATOS'), findsOneWidget);
      expect(find.text('APAGADO'), findsNothing);
      expect(find.byKey(const ValueKey<String>('remote-toggle-switch')), findsNothing);
      expect(find.byType(Switch), findsNothing);

      failing = false;
      await tester.tap(find.text('Reintentar'));
      await tester.pumpAndSettle();
      expect(env.count('GET /remote-state'), 2);
      expect(find.text('ACTIVO'), findsOneWidget);
      expect(
        tester.widget<SwitchListTile>(find.byKey(const ValueKey<String>('remote-toggle-switch'))).value,
        isTrue,
      );
      expect(find.text('https://box.ts.net/?token=abc'), findsOneWidget);
    });

    testWidgets('Remoto/QR: «Apagando…» mientras cambia, un solo POST y el fallo se explica completo',
        (WidgetTester tester) async {
      final Completer<Object?> off = Completer<Object?>();
      final _Env env = await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        switch (req.url.path) {
          case '/remote-state':
            return const <String, Object?>{'remoteOn': true, 'webtermOn': true, 'qrAvailable': false};
          case '/remote-off':
            return off.future;
        }
        return null;
      });
      await tester.pumpWidget(_host(const RemoteQrDialog()));
      await tester.pumpAndSettle();
      final Finder remote = find.byKey(const ValueKey<String>('remote-toggle-switch'));
      final Finder webterm = find.byKey(const ValueKey<String>('remote-webterm-switch'));

      await tester.tap(remote);
      await tester.pump();
      expect(find.text('Apagando…'), findsOneWidget);
      expect(tester.widget<SwitchListTile>(remote).onChanged, isNull);
      expect(tester.widget<SwitchListTile>(webterm).onChanged, isNull);
      await tester.tap(remote, warnIfMissed: false);
      await tester.tap(webterm, warnIfMissed: false);
      await tester.pump();
      expect(env.count('POST /remote-off'), 1);
      expect(env.count('POST /remote-webterm-off'), 0);

      off.complete(_fail(500, 'no se pudo'));
      await tester.pumpAndSettle();
      expect(find.text('No se pudo apagar el acceso remoto: $serverError'), findsOneWidget);
      expect(find.text('Apagando…'), findsNothing);
      // El interruptor vuelve a lo que dice el escritorio (sigue encendido).
      expect(tester.widget<SwitchListTile>(remote).value, isTrue);
      expect(tester.widget<SwitchListTile>(remote).onChanged, isNotNull);
    });

    testWidgets('Snippets: la carga fallida ofrece «Reintentar» y no dice «Sin snippets»',
        (WidgetTester tester) async {
      bool failing = true;
      final _Env env = await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path != '/snippets' || req.method != 'GET') return null;
        if (failing) return _fail(500, 'snippets.json corrupto');
        return const <Object?>[
          <String, Object?>{'id': 's1', 'name': 'Deploy', 'body': 'make deploy', 'tags': <String>['ops']},
        ];
      });
      await tester.pumpWidget(_host(const SnippetsDialog(activeSession: 'local', activePane: '%1')));
      expect(find.text('Leyendo snippets…'), findsOneWidget);
      await tester.pumpAndSettle();

      expect(find.text('No se pudieron leer los snippets'), findsOneWidget);
      expect(find.text(serverError), findsOneWidget);
      expect(find.textContaining('Sin snippets'), findsNothing);

      failing = false;
      await tester.tap(find.text('Reintentar'));
      await tester.pumpAndSettle();
      expect(env.count('GET /snippets'), 2);
      expect(find.text('Deploy'), findsOneWidget);

      // Buscar algo que no existe: vacío de búsqueda, distinto del vacío real.
      await tester.enterText(find.byKey(const ValueKey<String>('snippets-search-input')), 'zzz');
      await tester.pump();
      expect(find.text('Sin snippets para «zzz».'), findsOneWidget);
      expect(find.text('Deploy'), findsNothing);
    });

    testWidgets('Snippets: guardar que falla conserva lo escrito y no anuncia «guardado»',
        (WidgetTester tester) async {
      final _Env env = await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        if (req.url.path == '/snippets' && req.method == 'GET') return const <Object?>[];
        if (req.url.path == '/snippets' && req.method == 'POST') return _fail(500, 'sin espacio');
        return null;
      });
      await tester.pumpWidget(_host(const SnippetsDialog(activeSession: null, activePane: null)));
      await tester.pumpAndSettle();
      expect(find.text('Sin snippets todavía. Crea uno con «Nuevo».'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey<String>('snippets-new-btn')));
      await tester.pump();
      await tester.enterText(find.byKey(const ValueKey<String>('snippet-name-input')), 'Deploy');
      await tester.enterText(find.byKey(const ValueKey<String>('snippet-body-input')), 'make deploy');
      final Finder save = find.byKey(const ValueKey<String>('snippet-save-btn'));
      await tester.tap(save);
      await tester.tap(save, warnIfMissed: false);
      await tester.pumpAndSettle();

      expect(env.count('POST /snippets'), 1);
      expect(find.byKey(const ValueKey<String>('snippets-form')), findsOneWidget);
      expect(find.text('make deploy'), findsOneWidget);
      expect(find.text('No se pudo guardar «Deploy»: $serverError'), findsOneWidget);
      expect(find.textContaining('guardado.'), findsNothing);
    });

    testWidgets('a 900×600 (mínimo de ventana) ninguno de los tres modales desborda', (WidgetTester tester) async {
      await _setupEnv(tester, route: (http.Request req, Map<String, Object?> body) {
        switch (req.url.path) {
          case '/ssh':
            return <Object?>[
              for (int i = 0; i < 9; i++)
                <String, Object?>{
                  'host': 'servidor-con-alias-bastante-largo-$i',
                  'hostname': 'host-$i.interno.ejemplo.red',
                  'user': 'administrador',
                  'port': '2222',
                },
            ];
          case '/remote-state':
            return const <String, Object?>{
              'remoteOn': true,
              'webtermOn': true,
              'webtermDegraded': true,
              'host': 'equipo.red-privada.ts.net',
              'qrAvailable': false,
              'urls': <String, Object?>{
                'dashboard': 'https://equipo.red-privada.ts.net/?token=abcdefghijklmnopqrstuvwxyz0123456789',
                'terminal': 'https://equipo.red-privada.ts.net/term/?auth=abcdefghijklmnopqrstuvwxyz0123456789',
                'terminalFallback': 'https://equipo.red-privada.ts.net:8443/?arg=abcdefghijklmnopqrstuvwxyz',
              },
            };
          case '/snippets':
            return <Object?>[
              for (int i = 0; i < 9; i++)
                <String, Object?>{
                  'id': 's$i',
                  'name': 'Snippet con un nombre deliberadamente largo para probar el recorte número $i',
                  'body': 'git fetch --all --prune && git rebase origin/main && flutter test --reporter expanded',
                  'tags': <String>['ops', 'git', 'flutter', 'deploy', 'largo'],
                },
            ];
        }
        return null;
      });
      await tester.binding.setSurfaceSize(const Size(900, 600));
      // Mismo hueco que deja `showDialog` (inset 24) con los máximos de cada modal.
      Widget framed(Widget child, double maxWidth, double maxHeight) => _host(Padding(
            padding: const EdgeInsets.all(24),
            child: Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: maxWidth, maxHeight: maxHeight),
                child: child,
              ),
            ),
          ));

      await tester.pumpWidget(framed(const ServersManagerDialog(), 740, 620));
      expect(tester.takeException(), isNull); // skeleton
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.tap(find.byKey(const ValueKey<String>('servers-add-btn')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey<String>('server-save-btn')));
      await tester.pump();
      expect(find.text('Alias y Hostname/IP son obligatorios.'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(framed(const RemoteQrDialog(), 560, 620));
      expect(tester.takeException(), isNull); // skeleton recortado al alto disponible
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(framed(const SnippetsDialog(activeSession: 'local', activePane: '%1'), 640, 560));
      expect(tester.takeException(), isNull);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.tap(find.byKey(const ValueKey<String>('snippets-new-btn')));
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets('Selector rápido: sin feed muestra carga, no «Sin coincidencias»', (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(900, 600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const SessionSummary local = SessionSummary(
        session: 'local',
        label: 'ComandOS',
        state: SessionState.idle,
        unread: false,
        ts: 1700000090,
        pane: '%1',
      );
      final ValueNotifier<List<SessionSummary>?> live = ValueNotifier<List<SessionSummary>?>(null);
      addTearDown(live.dispose);
      final List<String> picked = <String>[];
      await tester.pumpWidget(_host(Center(
        child: SizedBox(
          width: 520,
          height: 420,
          child: QuickSwitcherDialog(
            sessions: const <SessionSummary>[],
            activeSession: null,
            liveSessions: live,
            onSelect: (SessionSummary s) => picked.add(s.session),
            onCloseSession: (_) {},
          ),
        ),
      )));
      expect(find.text('Cargando sesiones…'), findsOneWidget);
      expect(find.textContaining('Sin coincidencias'), findsNothing);
      expect(SteppedPulseClock.instance.isTicking, isTrue);

      // Llega el feed: la lista aparece sola y el pulso del skeleton se apaga.
      live.value = const <SessionSummary>[local];
      await tester.pump();
      expect(find.byKey(const ValueKey<String>('qs-item-local')), findsOneWidget);
      expect(find.text('Cargando sesiones…'), findsNothing);
      expect(SteppedPulseClock.instance.isTicking, isFalse);

      await tester.enterText(find.byKey(const ValueKey<String>('quick-switcher-input')), 'zzz');
      await tester.pump();
      expect(find.text('Sin coincidencias para «zzz».'), findsOneWidget);

      await tester.enterText(find.byKey(const ValueKey<String>('quick-switcher-input')), 'coman');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey<String>('qs-item-local')));
      expect(picked, <String>['local']);

      // Feed vacío de verdad (sin búsqueda): mensaje propio.
      await tester.enterText(find.byKey(const ValueKey<String>('quick-switcher-input')), '');
      live.value = const <SessionSummary>[];
      await tester.pump();
      expect(find.text('No hay sesiones abiertas todavía.'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
