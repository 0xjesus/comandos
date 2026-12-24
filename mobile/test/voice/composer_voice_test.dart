import 'dart:async';
import 'dart:io';

import 'package:comandos_mobile/core/locator.dart';
import 'package:comandos_mobile/core/outbox/drafts.dart';
import 'package:comandos_mobile/core/outbox/outbox.dart';
import 'package:comandos_mobile/core/outbox/outbox_item.dart';
import 'package:comandos_mobile/core/outbox/outbox_store.dart';
import 'package:comandos_mobile/core/outbox/message_transport.dart';
import 'package:comandos_mobile/features/chat/composer.dart';
import 'package:comandos_mobile/features/voice/chat_voice.dart';
import 'package:comandos_mobile/features/voice/dictation.dart';
import 'package:comandos_mobile/features/voice/voice.dart';
import 'package:comandos_mobile/features/voice/voice_services.dart';
import 'package:comandos_mobile/ui/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'voice_fakes.dart';

/// The network never answers: a sent message stays queued in the outbox.
class _NoTransport implements MessageTransport {
  @override
  dynamic noSuchMethod(Invocation invocation) => Completer<Never>().future;
}

void main() {
  late Directory dir;
  late FakeRecorder rec;
  late TextEditingController text;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('composer');
    rec = FakeRecorder();
    text = TextEditingController(text: 'Revisa');
    sl.reset();
    final Outbox outbox = Outbox(store: MemoryOutboxStore(), transport: _NoTransport());
    await outbox.load();
    outbox.setHost('equipo.test');
    sl
      ..register<Outbox>(outbox)
      ..register<DraftStore>(DraftStore('${dir.path}/drafts.json'));
    registerVoice();
  });

  tearDown(() async {
    sl.reset();
    VoiceServices.instance = null;
    text.dispose();
    await dir.delete(recursive: true);
  });

  Future<void> pumpComposer(WidgetTester tester, {String? blocked}) async {
    await tester.pumpWidget(MaterialApp(
      theme: buildTheme(),
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: Composer(
            session: 's1',
            pane: () => '%1',
            baselineFor: (_) => 0,
            onSent: () {},
            controller: text,
            sendBlockedReason: blocked,
          ),
        ),
      ),
    ));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pump();
  }

  testWidgets('with a key: mic → recording strip (time, level, Cancelar) → cancel', (WidgetTester tester) async {
    final VoiceServices v = VoiceServices.instance =
        testVoiceServices(dir: dir.path, key: 'sk-' 'test-0000000000000000000000abcd', recorder: rec);
    // Its disk scan is memoised: run it in the real zone first.
    await tester.runAsync(() => v.dictation.load());
    await pumpComposer(tester);
    expect(find.byTooltip('Dictar'), findsOneWidget);

    // Real I/O (files) must run in the real zone: tap inside runAsync.
    await tester.runAsync(() async {
      await tester.tap(find.byTooltip('Dictar'));
      await waitFor(() => rec.path != null);
    });
    await tester.pump();
    expect(find.textContaining('Escuchando'), findsOneWidget);
    expect(find.byTooltip('Terminar y revisar el texto'), findsOneWidget);
    expect(find.text('Revisar'), findsOneWidget);
    expect(find.byTooltip('Terminar y enviar'), findsOneWidget);
    expect(find.text('Enviar'), findsOneWidget);
    expect(find.byKey(const ValueKey<String>('dictation-level')), findsOneWidget);

    await tester.runAsync(() async {
      await v.dictation.cancel(); // what Cancelar calls
      await waitFor(() => v.dictation.phase == DictationPhase.idle);
    });
    await tester.pump();
    expect(find.textContaining('Escuchando'), findsNothing);
    expect(rec.cancels, 1);
    expect(text.text, 'Revisa');
    expect(sl.get<Outbox>().items, isEmpty, reason: 'dictation never sends by itself');
    await tester.pumpWidget(const SizedBox());
  });

  /// Records in the composer and ends with the key [tooltip]; the desktop
  /// hears «[heard]».
  Future<VoiceServices> dictateAndEnd(WidgetTester tester, String tooltip,
      {String heard = 'el último commit', String? blocked}) async {
    final VoiceServices v = VoiceServices.instance = testVoiceServices(
      dir: dir.path,
      key: 'sk-' 'test-0000000000000000000000abcd',
      recorder: rec,
      transcribe: (String p, Future<void> a) async => heard,
    );
    await tester.runAsync(() => v.dictation.load());
    await pumpComposer(tester, blocked: blocked);
    await tester.runAsync(() async {
      await tester.tap(find.byTooltip('Dictar'));
      await waitFor(() => rec.path != null);
      File(rec.path!).writeAsBytesSync(<int>[1, 2, 3]);
    });
    await tester.pump();
    await tester.runAsync(() async {
      await tester.tap(find.byTooltip(tooltip));
      if (tooltip == 'Terminar y enviar' && blocked == null) {
        await waitFor(() => sl.get<Outbox>().items.isNotEmpty);
      } else {
        await waitFor(() => v.dictation.phase == DictationPhase.idle && text.text.contains(heard));
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
    return v;
  }

  testWidgets('«Revisar»: the text lands in the box and waits there', (WidgetTester tester) async {
    await dictateAndEnd(tester, 'Terminar y revisar el texto');
    expect(text.text, 'Revisa el último commit');
    expect(sl.get<Outbox>().items, isEmpty);
    expect(find.byTooltip('Dictar'), findsOneWidget, reason: 'back to the round mic');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('«Enviar»: the text goes out through the outbox and the box clears', (WidgetTester tester) async {
    await dictateAndEnd(tester, 'Terminar y enviar');
    expect(sl.get<Outbox>().items.map((OutboxItem i) => i.text), <String>['Revisa el último commit']);
    expect(text.text, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('«Enviar» while a permission is open: nothing goes, the text stays', (WidgetTester tester) async {
    await dictateAndEnd(tester, 'Terminar y enviar', blocked: 'Responde primero el permiso de arriba');
    expect(sl.get<Outbox>().items, isEmpty);
    expect(text.text, 'Revisa el último commit');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('«Enviar» keeps transcribing and sends in background even after leaving the session',
      (WidgetTester tester) async {
    final Completer<String> whisper = Completer<String>();
    final VoiceServices v = VoiceServices.instance = testVoiceServices(
      dir: dir.path,
      key: 'sk-' 'test-0000000000000000000000abcd',
      recorder: rec,
      transcribe: (String p, Future<void> a) => whisper.future,
    );
    await tester.runAsync(() => v.dictation.load());
    await pumpComposer(tester);
    await tester.runAsync(() async {
      await tester.tap(find.byTooltip('Dictar'));
      await waitFor(() => rec.path != null);
      File(rec.path!).writeAsBytesSync(<int>[1, 2, 3]);
    });
    await tester.pump();
    await tester.runAsync(() async {
      await tester.tap(find.byTooltip('Terminar y enviar'));
      await waitFor(() => v.dictation.phase == DictationPhase.idle);
    });
    await tester.pump();
    // User switches tabs / disposes this composer before Whisper finishes.
    await tester.pumpWidget(const SizedBox());
    expect(sl.get<Outbox>().items, isEmpty);

    await tester.runAsync(() async {
      whisper.complete('mándalo aunque cambie de pane');
      await waitFor(() => sl.get<Outbox>().items.isNotEmpty);
    });
    expect(sl.get<Outbox>().items.map((OutboxItem i) => i.text), <String>['Revisa mándalo aunque cambie de pane']);
    expect(sl.get<Outbox>().items.first.session, 's1');
    expect(sl.get<Outbox>().items.first.pane, '%1');
  });

  testWidgets('ReadAloudAct switches to Callar on first tap even before VoiceServices exists',
      (WidgetTester tester) async {
    VoiceServices.instance = null;
    readAloudActive.value = null;
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: ReadAloudAct(text: 'Hola mundo')),
    ));
    expect(find.text('Leer'), findsOneWidget);
    readAloudActive.value = 'Hola mundo';
    await tester.pump();
    expect(find.text('Callar'), findsOneWidget);
    readAloudActive.value = null;
    await tester.pump();
    expect(find.text('Leer'), findsOneWidget);
  });

  testWidgets('no key: no mic', (WidgetTester tester) async {
    VoiceServices.instance = testVoiceServices(dir: dir.path);
    await pumpComposer(tester);
    expect(find.byTooltip('Dictar'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
