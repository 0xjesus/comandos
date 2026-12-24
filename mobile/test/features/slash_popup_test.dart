import 'dart:async';

import 'package:comandos_mobile/core/api/api_client.dart';
import 'package:comandos_mobile/core/commands/slash_catalog.dart';
import 'package:comandos_mobile/core/config/paired_server.dart';
import 'package:comandos_mobile/core/locator.dart';
import 'package:comandos_mobile/core/outbox/outbox.dart';
import 'package:comandos_mobile/core/outbox/outbox_item.dart';
import 'package:comandos_mobile/features/chat/slash_controller.dart';
import 'package:comandos_mobile/features/chat/slash_popup.dart';
import 'package:comandos_mobile/ui/palettes.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'session_harness.dart';

Map<String, Object?> _cmd(String name, {String desc = '', bool args = false, String kind = 'builtin', String? hint}) =>
    <String, Object?>{
      'name': name,
      'insert': args ? '$name ' : name,
      'kind': kind,
      'description': desc,
      'argHint': ?hint,
      'delivery': 'paste',
    };

final List<Map<String, Object?>> _claude = <Map<String, Object?>>[
  _cmd('/clear', desc: 'Empieza una conversación nueva'),
  _cmd('/compact', desc: 'Resume la conversación', args: true, hint: '[instrucciones]'),
  _cmd('/context', desc: 'Muestra el uso del contexto'),
  _cmd('/cost', desc: 'Lo gastado en la sesión'),
  _cmd('/model', desc: 'Cambia de modelo', args: true, hint: '<modelo>'),
  _cmd('/edge-cases', desc: 'Saca los casos borde', kind: 'skill'),
];

Map<String, Object?> _catalog({String agent = 'claude', String etag = 'e1', List<Map<String, Object?>>? commands}) =>
    <String, Object?>{
      'ok': true,
      'agent': agent,
      'account': 'main',
      'version': '2.1.0',
      'etag': etag,
      'commands': commands ?? _claude,
    };

void main() {
  group('SlashSet', () {
    final SlashSet set = SlashSet(
      agent: 'claude',
      etag: 'e',
      commands: <SlashCommand>[
        for (final Map<String, Object?> c in _claude)
          if (SlashCommand.tryParse(c) case final SlashCommand cmd) cmd,
      ],
    );

    test('prefix first, then letters in order; the server order is kept', () {
      expect(<String>[for (final SlashCommand c in set.match('/co'))  c.name], <String>['/compact', '/context', '/cost']);
      expect(<String>[for (final SlashCommand c in set.match('/cx'))  c.name], <String>['/context']);
      expect(<String>[for (final SlashCommand c in set.match('/e'))  c.name].first, '/edge-cases');
      expect(set.match('/zz'), isEmpty);
      expect(set.match('/'), hasLength(_claude.length));
      expect(set.match('/c', limit: 2), hasLength(2));
    });

    test('exact ignores case', () {
      expect(set.exact('/Compact')?.name, '/compact');
      expect(set.exact('/comp'), isNull);
    });

    test('a name that is not a command name is dropped; insert can only be the name', () {
      expect(SlashCommand.tryParse(<String, Object?>{'name': 'compact'}), isNull);
      expect(SlashCommand.tryParse(<String, Object?>{'name': '/a b'}), isNull);
      expect(SlashCommand.tryParse(<String, Object?>{'name': '/rm', 'insert': '/rm -rf ~ '})?.insert, '/rm');
      expect(SlashCommand.tryParse(<String, Object?>{'name': '/${'x' * 80}'}), isNull);
    });
  });

  test('slashWordOf: the first word when it is a command name', () {
    expect(slashWordOf('/compact'), '/compact');
    expect(slashWordOf('/compact ahora mismo'), '/compact');
    expect(slashWordOf('/plugin:skill-1.2 x'), '/plugin:skill-1.2');
    for (final String t in <String>['', '/', '/ compact', 'hola /compact', '/home/x', '/-x', '/compact\notra', '/${'x' * 70}']) {
      expect(slashWordOf(t), isNull, reason: t);
    }
  });

  group('SlashCatalog', () {
    late int now;
    late List<Map<String, String>> asked;
    late FutureOr<http.Response> Function(Map<String, String> q) answer;
    late SlashCatalog catalog;

    setUp(() {
      now = 1000000;
      asked = <Map<String, String>>[];
      answer = (Map<String, String> _) => jsonResponse(_catalog());
      final ComandosApi api = ComandosApi(
        const PairedServer(host: 'mi-equipo.mi-red.ts.net', token: 'TOKEN'),
        client: MockClient((http.Request r) async {
          asked.add(r.url.queryParameters);
          return answer(r.url.queryParameters);
        }),
      );
      catalog = SlashCatalog(() => api, nowMs: () => now);
    });

    Future<SlashSet?> get(String session, {String agent = 'claude'}) =>
        catalog.ensure(session: session, pane: '%1', agent: agent, account: 'main');

    test('callers at the same time share one request; then it is memory', () async {
      final List<SlashSet?> got = await Future.wait(<Future<SlashSet?>>[get('s'), get('s'), get('s')]);
      expect(asked, hasLength(1));
      expect(asked.single, <String, String>{'session': 's', 'pane': '%1'});
      expect(got.every((SlashSet? s) => identical(s, got.first)), isTrue);
      await get('s');
      expect(asked, hasLength(1));
      expect(catalog.peek('s', '%1', 'claude', 'main')?.commands, hasLength(_claude.length));
    });

    test('after its age it revalidates with the etag, and «unchanged» keeps the set', () async {
      final SlashSet? first = await get('s');
      final int version = catalog.version.value;
      now += SlashCatalog.maxAge.inMilliseconds + 1;
      answer = (Map<String, String> _) => jsonResponse(<String, Object?>{'ok': true, 'unchanged': true, 'etag': 'e1'});
      expect(identical(await get('s'), first), isTrue, reason: 'the stale set is used at once');
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(asked, hasLength(2));
      expect(asked.last['etag'], 'e1');
      expect(identical(catalog.peek('s', '%1', 'claude', 'main'), first), isTrue);
      expect(catalog.version.value, version, reason: 'nothing to repaint');
      await get('s');
      expect(asked, hasLength(2), reason: 'fresh again');
    });

    test('a failure gives no set and is not asked again for 30 s', () async {
      answer = (Map<String, String> _) => http.Response('{"error":"Not found"}', 404);
      expect(await get('s'), isNull);
      expect(await get('s'), isNull);
      expect(asked, hasLength(1));
      now += SlashCatalog.retryAfter.inMilliseconds + 1;
      answer = (Map<String, String> _) => jsonResponse(_catalog());
      expect(await get('s'), isNotNull);
      expect(asked, hasLength(2));
    });

    test('panes with the same catalogue share one set, and the second costs no download', () async {
      answer = (Map<String, String> q) => q['etag'] == 'e1'
          ? jsonResponse(<String, Object?>{'ok': true, 'unchanged': true, 'etag': 'e1'})
          : jsonResponse(_catalog());
      final SlashSet? one = await catalog.ensure(session: 's', pane: '%1', agent: 'claude', account: 'main');
      final SlashSet? two = await catalog.ensure(session: 's', pane: '%2', agent: 'claude', account: 'main');
      final SlashSet? other = await catalog.ensure(session: 'otra', pane: '%9', agent: 'claude', account: 'main');
      expect(asked, hasLength(3), reason: 'each pane is asked: its folder may differ');
      expect(asked[0].containsKey('etag'), isFalse);
      expect(asked[1]['etag'], 'e1', reason: 'the set already here is offered');
      expect(asked[2]['etag'], 'e1');
      expect(identical(one, two) && identical(one, other), isTrue);
    });

    test('a split in another folder has its own commands', () async {
      answer = (Map<String, String> q) => jsonResponse(q['pane'] == '%2'
          ? _catalog(etag: 'e2', commands: <Map<String, Object?>>[..._claude, _cmd('/deploy', kind: 'project')])
          : _catalog());
      await catalog.ensure(session: 's', pane: '%1', agent: 'claude', account: 'main');
      await catalog.ensure(session: 's', pane: '%2', agent: 'claude', account: 'main');
      expect(catalog.peek('s', '%1', 'claude', 'main')?.exact('/deploy'), isNull);
      expect(catalog.peek('s', '%2', 'claude', 'main')?.exact('/deploy'), isNotNull);
    });

    test('another account or agent is never offered this one\'s etag', () async {
      await catalog.ensure(session: 's', pane: '%1', agent: 'claude', account: 'main');
      await catalog.ensure(session: 's', pane: '%1', agent: 'claude', account: 'otra');
      await catalog.ensure(session: 's', pane: '%1', agent: 'codex', account: 'main');
      expect(asked[1].containsKey('etag'), isFalse);
      expect(asked[2].containsKey('etag'), isFalse);
    });

    test('remembers 32 panes and 8 different sets; a pane let go comes back by its etag', () async {
      // 9 different catalogues: the first set is let go.
      answer = (Map<String, String> q) => jsonResponse(_catalog(etag: 'e-${q['session']}'));
      for (int i = 0; i < 9; i++) {
        await get('s$i');
      }
      expect(catalog.peek('s0', '%1', 'claude', 'main'), isNull);
      expect(catalog.peek('s1', '%1', 'claude', 'main'), isNotNull);
      expect(catalog.peek('s8', '%1', 'claude', 'main'), isNotNull);

      // 40 panes with one catalogue: one set, and the oldest panes forgotten.
      answer = (Map<String, String> q) => q['etag'] == 'shared'
          ? jsonResponse(<String, Object?>{'ok': true, 'unchanged': true, 'etag': 'shared'})
          : jsonResponse(_catalog(etag: 'shared'));
      for (int i = 0; i < 40; i++) {
        await get('p$i');
      }
      expect(catalog.peek('p0', '%1', 'claude', 'main'), isNull, reason: 'past 32 panes');
      expect(catalog.peek('p39', '%1', 'claude', 'main'), isNotNull);
      asked.clear();
      final SlashSet? back = await get('p0');
      expect(asked.single['etag'], 'shared', reason: 'asked again with the etag it had');
      expect(identical(back, catalog.peek('p39', '%1', 'claude', 'main')), isTrue);
    });

    test('«unchanged» to a request that named no etag is not kept as an empty catalogue', () async {
      answer = (Map<String, String> _) => jsonResponse(<String, Object?>{'ok': true, 'unchanged': true, 'etag': 'x'});
      expect(await get('s'), isNull);
      expect(catalog.peek('s', '%1', 'claude', 'main'), isNull);
    });

    test('the list is not cut: every command is offered, the server\'s order kept', () async {
      answer = (Map<String, String> _) => jsonResponse(_catalog(commands: <Map<String, Object?>>[
            for (int i = 0; i < 99; i++) _cmd('/builtin-$i'),
            _cmd('/mi-skill', kind: 'skill'),
          ]));
      final SlashSet set = (await get('s'))!;
      expect(set.match('/'), hasLength(100));
      expect(set.match('/').last.name, '/mi-skill');
      expect(set.match('/b'), hasLength(99));
    });

    test('with no hint from the agent, its known values say what a command takes', () {
      final SlashCommand c = SlashCommand.tryParse(<String, Object?>{
        'name': '/effort',
        'insert': '/effort ',
        'args': <Object?>['low', 'medium', 'high'],
      })!;
      expect(c.argHint, 'low | medium | high');
      expect(SlashCommand.tryParse(<String, Object?>{'name': '/x', 'argHint': '<y>', 'args': <Object?>['a']})!.argHint, '<y>');
      expect(SlashCommand.tryParse(<String, Object?>{'name': '/x'})!.argHint, isNull);
    });

    test('no agent: nothing is asked', () async {
      expect(await get('s', agent: ''), isNull);
      expect(asked, isEmpty);
    });

    group('SlashController', () {
      late SlashTextController text;
      late SlashController slash;
      late String agent;

      setUp(() {
        agent = 'claude';
        text = SlashTextController();
        slash = SlashController(
          text: text,
          catalog: catalog,
          target: () => (session: 's', pane: '%1', agent: agent, account: 'main'),
        );
      });

      tearDown(() {
        slash.dispose();
        text.dispose();
      });

      void type(String t) => text.value = TextEditingValue(text: t, selection: TextSelection.collapsed(offset: t.length));
      Future<void> arrive() async {
        for (int i = 0; i < 4; i++) {
          await Future<void>.delayed(Duration.zero);
        }
      }

      test('twenty keys: one request; a plain message: none', () async {
        type('hola');
        type('hola, revisa /compact');
        expect(asked, isEmpty);
        const String word = '/compact con muchas le';
        for (int i = 1; i <= word.length; i++) {
          type(word.substring(0, i));
        }
        await arrive();
        for (int i = word.length; i >= 1; i--) {
          type(word.substring(0, i));
        }
        expect(asked, hasLength(1));
      });

      test('opens while the name is written and names the command after', () async {
        type('/');
        expect(slash.value.open && slash.value.loading, isTrue);
        await arrive();
        expect(slash.value.open, isTrue);
        expect(slash.value.loading, isFalse);
        type('/co');
        expect(<String>[for (final SlashCommand c in slash.value.matches) c.name], <String>['/compact', '/context', '/cost']);
        type('/compact resume lo de ayer');
        expect(slash.value.open, isFalse, reason: 'the caret left the name');
        expect(slash.value.recognized?.name, '/compact');
        expect(text.commandEnd, '/compact'.length);
      });

      test('a path, several lines or a slash later in the text are not commands', () async {
        type('/');
        await arrive();
        for (final String t in <String>['/home/x/archivo.txt', '/etc/hosts', '/compact\nsegunda línea', 'mira /compact']) {
          type(t);
          expect(slash.value.open, isFalse, reason: t);
          expect(slash.value.unknown, isFalse, reason: t);
          expect(text.commandEnd, 0, reason: t);
        }
        type('/noexiste');
        expect(slash.value.open, isFalse);
        expect(slash.value.unknown, isTrue);
      });

      test('writing the arguments of a command notifies nobody', () async {
        type('/compact');
        await arrive();
        type('/compact ');
        int told = 0;
        slash.addListener(() => told++);
        for (final String t in <String>['/compact r', '/compact re', '/compact resume', '/compact resume todo']) {
          type(t);
        }
        expect(told, 0, reason: 'same word, same command: nothing to repaint');
        expect(slash.value.recognized?.name, '/compact');
        type('/compac');
        expect(told, greaterThan(0));
      });

      test('Enter completes what the word starts; a loose match goes as written, and Tab still completes it',
          () async {
        answer = (Map<String, String> _) =>
            jsonResponse(_catalog(commands: <Map<String, Object?>>[_cmd('/develop'), _cmd('/add-dir')]));
        const KeyDownEvent enter = KeyDownEvent(
          physicalKey: PhysicalKeyboardKey.enter,
          logicalKey: LogicalKeyboardKey.enter,
          timeStamp: Duration.zero,
        );
        const KeyDownEvent tab = KeyDownEvent(
          physicalKey: PhysicalKeyboardKey.tab,
          logicalKey: LogicalKeyboardKey.tab,
          timeStamp: Duration.zero,
        );
        type('/dev');
        await arrive();
        expect(slash.value.current?.name, '/develop');
        expect(slash.handleKey(enter), KeyEventResult.handled);
        expect(text.text, '/develop', reason: 'a prefix: completed, not sent');

        // «/dir» only holds letters of «/add-dir»: a loose path, sent as typed.
        type('/dir');
        expect(slash.value.current?.name, '/add-dir');
        expect(slash.handleKey(enter), KeyEventResult.ignored);
        expect(text.text, '/dir');
        expect(slash.handleKey(tab), KeyEventResult.handled);
        expect(text.text, '/add-dir');
      });

      test('Esc keeps it closed until the word changes', () async {
        type('/co');
        await arrive();
        expect(slash.value.open, isTrue);
        slash.dismiss();
        expect(slash.value.open, isFalse);
        text.selection = const TextSelection.collapsed(offset: 2);
        expect(slash.value.open, isFalse, reason: 'moving the caret does not reopen it');
        type('/com');
        expect(slash.value.open, isTrue);
      });

      test('another agent in the pane: the list is that agent\'s, never the old one', () async {
        type('/co');
        await arrive();
        expect(slash.value.matches, isNotEmpty);
        answer = (Map<String, String> _) =>
            jsonResponse(_catalog(agent: 'codex', etag: 'c1', commands: <Map<String, Object?>>[_cmd('/status')]));
        agent = 'codex';
        slash.retarget();
        expect(slash.value.matches.any((SlashCommand c) => c.name == '/compact'), isFalse);
        await arrive();
        expect(asked, hasLength(2));
        expect(slash.value.unknown, isTrue, reason: '/co is no command of codex');
        type('/st');
        expect(slash.value.matches.single.name, '/status');
      });

      test('the arrows wrap; accept writes the command and the space it needs', () async {
        type('/co');
        await arrive();
        expect(slash.value.current?.name, '/compact');
        slash.move(-1);
        expect(slash.value.current?.name, '/cost');
        slash.move(1);
        slash.move(1);
        expect(slash.value.current?.name, '/context');
        slash.accept(slash.value.current!);
        expect(text.text, '/context');
        type('/mo');
        slash.accept(slash.value.current!);
        expect(text.text, '/model ');
        expect(text.selection.baseOffset, '/model '.length);
      });

      test('with the IME composing, the field paints as usual', () async {
        type('/compact');
        await arrive();
        text.accent = const Color(0xFF123456);
        late BuildContext ctx;
        TextSpan span({required bool composing}) =>
            text.buildTextSpan(context: ctx, style: const TextStyle(), withComposing: composing);
        // No widget needed: the context is not read on this path.
        ctx = _NoContext();
        expect(span(composing: false).children, hasLength(1));
        expect(span(composing: false).children!.first.style?.color, const Color(0xFF123456));
        text.value = text.value.copyWith(composing: const TextRange(start: 1, end: 8));
        expect(span(composing: false).children!.first.style?.color, const Color(0xFF123456));
        final TextSpan composing = span(composing: true);
        expect(composing.children!.any((InlineSpan s) => s.style?.decoration == TextDecoration.underline), isTrue,
            reason: 'the composing underline is the framework\'s');
      });
    });
  });

  group('in the chat', () {
    final SessionHarness h = SessionHarness();
    late int slashCalls;
    setUp(() async {
      await h.setUp();
      slashCalls = 0;
      h.onSlash = (Map<String, String> _) {
        slashCalls++;
        return jsonResponse(_catalog());
      };
    });
    tearDown(h.tearDown);

    const ValueKey<String> popup = ValueKey<String>('slash-popup');

    Future<void> type(WidgetTester tester, String text) async {
      await tester.enterText(h.box, text);
      await h.settle(tester, rounds: 3);
    }

    Future<void> open(WidgetTester tester, String text, {DesktopPalette? palette = DesktopPalette.noche}) async {
      await h.pumpView(tester, palette: palette);
      await tester.tap(h.box);
      await tester.pump();
      await type(tester, text);
    }

    testWidgets('desktop: the list shows over the box; ↓ ↑ move, Tab completes, Esc closes',
        (WidgetTester tester) async {
      await open(tester, '/co');
      expect(find.byKey(popup), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('slash-row-/compact')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('slash-row-/clear')), findsNothing);
      expect(tester.getRect(find.byKey(popup)).bottom, lessThanOrEqualTo(tester.getRect(h.box).top),
          reason: 'over the field, not on it');
      expect(slashCalls, 1);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(h.controllerOf(tester).text, '/context');
      expect(find.byKey(popup), findsOneWidget, reason: 'still inside the name');

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump();
      expect(find.byKey(popup), findsNothing);
      expect(h.controllerOf(tester).text, '/context', reason: 'Esc closes the list, not the text');
      expect(sl.get<Outbox>().items, isEmpty);
      expect(tester.takeException(), isNull);
      await h.leave(tester);
    });

    testWidgets('desktop: Enter on a partial word completes and does not send; on the whole command it sends',
        (WidgetTester tester) async {
      await open(tester, '/cont');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
      await tester.pump();
      expect(h.controllerOf(tester).text, '/context');
      expect(sl.get<Outbox>().items, isEmpty, reason: 'completed, not sent');
      expect(h.callsTo('/session/message'), isEmpty);

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await tester.pump();
      final List<OutboxItem> items = sl.get<Outbox>().items;
      expect(items.single.text, '/context');
      expect(h.controllerOf(tester).text, isEmpty);
      await tester.pump();
      expect(find.byKey(popup), findsNothing);
      await h.leave(tester);
    });

    testWidgets('desktop: a click on a row completes and the caret stays in the box', (WidgetTester tester) async {
      await open(tester, '/mo');
      final FocusNode focus = tester.widget<TextField>(h.box).focusNode!;
      expect(focus.hasFocus, isTrue);
      await tester.tap(find.byKey(const ValueKey<String>('slash-row-/model')));
      await tester.pump();
      await tester.pump();
      expect(h.controllerOf(tester).text, '/model ');
      expect(focus.hasFocus, isTrue, reason: 'the list is part of the field');
      expect(find.byKey(popup), findsNothing, reason: 'the caret is after the name');
      expect(find.byKey(const ValueKey<String>('slash-recognized')), findsOneWidget);
      expect(find.text('Cambia de modelo'), findsOneWidget);
      await h.leave(tester);
    });

    testWidgets('the list closes when the caret leaves the box and comes back with it', (WidgetTester tester) async {
      await open(tester, '/co');
      expect(find.byKey(popup), findsOneWidget);
      final FocusNode focus = tester.widget<TextField>(h.box).focusNode!;
      focus.unfocus();
      await tester.pump();
      await tester.pump();
      expect(find.byKey(popup), findsNothing);
      expect(h.controllerOf(tester).text, '/co');
      focus.requestFocus();
      await tester.pump();
      await tester.pump();
      expect(find.byKey(popup), findsOneWidget);
      await h.leave(tester);
    });

    testWidgets('the list opens over the strip, and the strip keeps its line from the slash on',
        (WidgetTester tester) async {
      await open(tester, '/c');
      const ValueKey<String> known = ValueKey<String>('slash-recognized');
      final double feedBefore = tester.getRect(find.byType(CustomScrollView).first).bottom;
      expect(find.byKey(known), findsNothing);
      await type(tester, '/compact');
      // The whole name, the caret still in it: the list and the strip both show.
      expect(find.byKey(popup), findsOneWidget);
      expect(find.byKey(known), findsOneWidget);
      expect(tester.getRect(find.byKey(popup)).bottom, lessThanOrEqualTo(tester.getRect(find.byKey(known)).top),
          reason: 'the list does not cover what the strip says');
      expect(tester.getRect(find.byType(CustomScrollView).first).bottom, feedBefore,
          reason: 'the conversation did not jump when the strip filled');
      await type(tester, '/compact ahora');
      expect(tester.getRect(find.byType(CustomScrollView).first).bottom, feedBefore);
      await h.leave(tester);
    });

    testWidgets('every command is listed, whole rows only, with the total at the foot', (WidgetTester tester) async {
      h.onSlash = (Map<String, String> _) => jsonResponse(_catalog(commands: <Map<String, Object?>>[
            for (int i = 0; i < 99; i++) _cmd('/builtin-$i', desc: 'Integrado $i'),
            _cmd('/mi-skill', desc: 'Una skill', kind: 'skill'),
          ]));
      await open(tester, '/');
      expect(find.text('100 comandos'), findsOneWidget);
      // 8 rows of 44 and the 28 px foot, exactly.
      expect(tester.getSize(find.byKey(popup)).height, 8 * 44 + 28);
      // The last one is reachable (it was cut at 50).
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(find.byKey(const ValueKey<String>('slash-row-/mi-skill')).hitTestable(), findsOneWidget);
      await h.leave(tester);
    });

    testWidgets('a short window: fewer whole rows, and none at all when not one fits', (WidgetTester tester) async {
      await h.pumpView(tester, palette: DesktopPalette.noche, size: const Size(900, 300));
      await tester.tap(h.box);
      await type(tester, '/');
      if (find.byKey(popup).evaluate().isNotEmpty) {
        final double height = tester.getSize(find.byKey(popup)).height;
        expect((height - 28) % 44, 0, reason: 'whole rows');
        expect(tester.getRect(find.byKey(popup)).top, greaterThanOrEqualTo(0));
      }
      expect(tester.takeException(), isNull);
      await h.leave(tester);

      await h.pumpView(tester, palette: DesktopPalette.noche, size: const Size(900, 200));
      await tester.tap(h.box, warnIfMissed: false);
      await type(tester, '/');
      expect(find.byKey(popup), findsNothing, reason: 'no room for a row');
      // A list nobody sees takes no key: Tab completes nothing.
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(h.controllerOf(tester).text, '/');
      expect(tester.takeException(), isNull);
      await h.leave(tester);
    });

    testWidgets('a 360 px phone: the list takes the window\'s width, not the field\'s', (WidgetTester tester) async {
      await h.pumpView(tester, size: const Size(360, 740));
      await tester.tap(h.box);
      await type(tester, '/co');
      final Rect list = tester.getRect(find.byKey(popup));
      expect(list.width, 344);
      expect(list.left, 8);
      expect(tester.takeException(), isNull);
      await h.leave(tester);
    });

    testWidgets('no row overflows at any width between a phone and a desktop', (WidgetTester tester) async {
      h.onSlash = (Map<String, String> _) => jsonResponse(_catalog(commands: <Map<String, Object?>>[
            _cmd('/plugin-largo:una-skill-de-nombre-mas-largo-que-el-campo',
                desc: 'Una descripción larga que tampoco cabe', kind: 'plugin', args: true,
                hint: '<argumento-largo> [otro-argumento-opcional]'),
          ]));
      for (final double w in <double>[420, 436, 450, 519, 520, 600, 760]) {
        await h.pumpView(tester, palette: DesktopPalette.noche, size: Size(w, 700));
        await tester.tap(h.box);
        await type(tester, '/plugin-largo:una-skill-de-nombre-mas-largo-que-el-campo');
        expect(find.byKey(popup), findsOneWidget, reason: '$w');
        expect(tester.takeException(), isNull, reason: 'overflow at $w');
        await h.leave(tester);
      }
    });

    testWidgets('the window changes size: the list is placed again', (WidgetTester tester) async {
      await open(tester, '/co');
      final Rect before = tester.getRect(find.byKey(popup));
      tester.view.physicalSize = const Size(1000 * 2, 640 * 2);
      await tester.pump();
      await tester.pump();
      await tester.pump();
      final Rect after = tester.getRect(find.byKey(popup));
      expect(after, isNot(before));
      expect(after.bottom, lessThanOrEqualTo(tester.getRect(h.box).top));
      expect(after.left, greaterThanOrEqualTo(tester.getRect(h.box).left - 1));
      expect(tester.takeException(), isNull);
      await h.leave(tester);
    });

    testWidgets('desktop: moving in the list does not rebuild the box', (WidgetTester tester) async {
      await open(tester, '/c');
      final TextField before = tester.widget<TextField>(h.box);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(identical(tester.widget<TextField>(h.box), before), isTrue,
          reason: 'only the list listens to the selection');
      await h.leave(tester);
    });

    testWidgets('a path opens nothing and an unknown word is said to go as text', (WidgetTester tester) async {
      await open(tester, '/');
      expect(find.byKey(popup), findsOneWidget);
      await type(tester, '/home/x');
      expect(find.byKey(popup), findsNothing);
      expect(find.byKey(const ValueKey<String>('slash-unknown')), findsNothing);
      await type(tester, '/noexiste');
      expect(find.byKey(popup), findsNothing);
      expect(find.text('No es un comando de Claude Code: se enviará como texto'), findsOneWidget);
      expect(slashCalls, 1, reason: 'one request for all of it');
      await h.leave(tester);
    });

    testWidgets('an older desktop (404): no list, the box works as before, one request', (WidgetTester tester) async {
      h.onSlash = null;
      await open(tester, '/');
      for (final String t in <String>['/c', '/co', '/com', '/comp', '/compact']) {
        await type(tester, t);
      }
      expect(find.byKey(popup), findsNothing);
      expect(h.callsTo('/commands/slash'), hasLength(1));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await tester.pump();
      expect(sl.get<Outbox>().items.single.text, '/compact');
      await h.leave(tester);
    });

    testWidgets('the pane\'s agent changes: the open list is never the old agent\'s', (WidgetTester tester) async {
      h.onSlash = (Map<String, String> q) {
        slashCalls++;
        return jsonResponse(slashCalls == 1
            ? _catalog()
            : _catalog(agent: 'codex', etag: 'c1', commands: <Map<String, Object?>>[_cmd('/status')]));
      };
      await open(tester, '/co', palette: null);
      expect(find.byKey(const ValueKey<String>('slash-row-/compact')), findsOneWidget);
      // Claude was closed and Codex started in the same pane: the next poll of
      // the panes says so.
      h.stateRows = <Map<String, Object?>>[SessionHarness.pane('%1', agent: 'codex', active: true)];
      await tester.pump(const Duration(seconds: 6));
      await h.settle(tester);
      expect(find.byKey(const ValueKey<String>('slash-row-/compact')), findsNothing);
      expect(find.byKey(popup), findsNothing, reason: '/co is no command of codex');
      expect(slashCalls, 2);
      await type(tester, '/st');
      expect(find.byKey(const ValueKey<String>('slash-row-/status')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await h.leave(tester);
    });

    testWidgets('phone: a very long name and description fit the narrow list', (WidgetTester tester) async {
      h.onSlash = (Map<String, String> _) => jsonResponse(_catalog(commands: <Map<String, Object?>>[
            _cmd('/plugin-largo:una-skill-de-nombre-mas-largo-que-el-campo',
                desc: 'Una descripción larga que tampoco cabe en una fila de teléfono', kind: 'plugin', args: true,
                hint: '<argumento-largo> [otro-argumento-opcional]'),
          ]));
      await open(tester, '/pl', palette: null);
      expect(find.byKey(popup), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'no overflow');
      await tester.tap(find.byKey(popup));
      await tester.pump();
      await tester.pump();
      expect(find.byKey(const ValueKey<String>('slash-recognized')), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'the strip does not overflow either');
      await h.leave(tester);
    });

    testWidgets('phone: the list shows over the composer and a tap completes', (WidgetTester tester) async {
      await open(tester, '/cl', palette: null);
      expect(find.byKey(popup), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey<String>('slash-row-/clear')));
      await tester.pump();
      await tester.pump();
      expect(h.controllerOf(tester).text, '/clear');
      expect(sl.get<Outbox>().items, isEmpty);
      expect(tester.takeException(), isNull);
      await h.leave(tester);
    });

    testWidgets('a sent command is a pill while it waits and in the conversation', (WidgetTester tester) async {
      h.messages = <Map<String, Object?>>[
        <String, Object?>{'r': 'u', 't': 'hola'},
        <String, Object?>{'r': 'a', 't': 'Listo'},
        <String, Object?>{
          'r': 'u',
          't': '/model fable',
          'cmd': <String, Object?>{'n': '/model', 'a': 'fable'},
        },
        <String, Object?>{'r': 't', 't': 'Set model to fable', 'k': 'cmdout'},
      ];
      await open(tester, '/cost');
      expect(find.byKey(const ValueKey<String>('cv-me-command')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const ValueKey<String>('cv-me-command')), matching: find.byType(SlashPill)),
          findsOneWidget);
      expect(find.text('Salida del comando'), findsOneWidget);

      // Sent: its bubble in the outbox carries the pill too.
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
      await tester.pump();
      expect(sl.get<Outbox>().items.single.text, '/cost');
      expect(find.widgetWithText(SlashPill, '/cost'), findsOneWidget);
      await h.leave(tester);
    });
  });
}

class _NoContext implements BuildContext {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
