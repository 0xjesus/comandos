import 'dart:typed_data';

import 'package:comandos_mobile/features/voice/dictation.dart';
import 'package:comandos_mobile/features/voice/openai_client.dart';
import 'package:comandos_mobile/features/voice/speech.dart';
import 'package:comandos_mobile/features/voice/voice_services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final Future<void> never = Future<void>.delayed(const Duration(days: 1));
  Future<Uint8List> openai(String text, Future<void> abort) async => Uint8List.fromList(<int>[1]);
  Matcher missingKey() =>
      throwsA(isA<OpenAiException>().having((OpenAiException e) => e.kind, 'kind', OpenAiErrorKind.missingKey));

  test('with a key and OpenAI chosen «Leer» uses OpenAI and never asks Edge', () async {
    bool asked = false;
    final Synthesizer s = keyedOrFree(
      key: () async => 'sk-x',
      preferKeyed: () => true,
      keyed: openai,
      edge: () {
        asked = true;
        return null;
      },
    );
    expect(await s('hola', never), <int>[1]);
    expect(asked, isFalse);
  });

  test('without a key «Leer» is Edge through the desktop', () async {
    final List<String> said = <String>[];
    final Synthesizer s = keyedOrFree(
      key: () async => null,
      preferKeyed: () => true,
      keyed: openai,
      edge: () => (String text) async {
        said.add(text);
        return Uint8List.fromList(<int>[2]);
      },
    );
    expect(await s('hola', never), <int>[2]);
    expect(said, <String>['hola']);
  });

  test('without a key and without Edge the phone is told to read (missingKey)', () async {
    final Synthesizer unpaired = keyedOrFree(key: () async => null, preferKeyed: () => false, keyed: openai, edge: () => null);
    await expectLater(unpaired('hola', never), missingKey());
    final Synthesizer failing = keyedOrFree(
      key: () async => null,
      preferKeyed: () => false,
      keyed: openai,
      edge: () => (String text) async => throw StateError('503'),
    );
    await expectLater(failing('hola', never), missingKey());
  });

  test('by default «Leer» is free even with a key: OpenAI is never called', () async {
    bool paid = false;
    final Synthesizer s = keyedOrFree(
      key: () async => 'sk-x',
      preferKeyed: () => false,
      keyed: (String text, Future<void> abort) async {
        paid = true;
        return Uint8List(0);
      },
      edge: () => (String text) async => Uint8List.fromList(<int>[2]),
    );
    expect(await s('hola', never), <int>[2]);
    expect(paid, isFalse);
  });

  test('OpenAI chosen but out of balance: Edge reads; without Edge the error is told', () async {
    Future<Uint8List> broke(String text, Future<void> abort) async => throw const OpenAiException(OpenAiErrorKind.quota);
    final Synthesizer covered = keyedOrFree(
      key: () async => 'sk-x',
      preferKeyed: () => true,
      keyed: broke,
      edge: () => (String text) async => Uint8List.fromList(<int>[2]),
    );
    expect(await covered('hola', never), <int>[2]);
    final Synthesizer alone = keyedOrFree(key: () async => 'sk-x', preferKeyed: () => true, keyed: broke, edge: () => null);
    await expectLater(
        alone('hola', never), throwsA(isA<OpenAiException>().having((OpenAiException e) => e.kind, 'kind', OpenAiErrorKind.quota)));
  });

  group('dictation', () {
    Matcher kind(OpenAiErrorKind k) =>
        throwsA(isA<OpenAiException>().having((OpenAiException e) => e.kind, 'kind', k));

    test('by default the desktop transcribes and OpenAI is never asked, even with a key', () async {
      bool paid = false;
      final Transcriber t = desktopOrKeyed(
        key: () async => 'sk-x',
        preferKeyed: () => false,
        keyed: (String path, Future<void> abort) async {
          paid = true;
          return 'openai';
        },
        desktop: () => (String path, Future<void> abort) async => 'whisper',
      );
      expect(await t('take.m4a', never), 'whisper');
      expect(paid, isFalse);
    });

    test('OpenAI chosen but out of balance: the desktop transcribes', () async {
      final Transcriber t = desktopOrKeyed(
        key: () async => 'sk-x',
        preferKeyed: () => true,
        keyed: (String path, Future<void> abort) async => throw const OpenAiException(OpenAiErrorKind.quota),
        desktop: () => (String path, Future<void> abort) async => 'whisper',
      );
      expect(await t('take.m4a', never), 'whisper');
    });

    test('a desktop failure is said as the desktop\'s, not OpenAI\'s', () async {
      final Transcriber t = desktopOrKeyed(
        key: () async => null,
        preferKeyed: () => true,
        keyed: (String path, Future<void> abort) async => 'openai',
        desktop: () => (String path, Future<void> abort) async =>
            throw const OpenAiException(OpenAiErrorKind.desktopPreparing),
      );
      await expectLater(t('take.m4a', never), kind(OpenAiErrorKind.desktopPreparing));
      expect(const OpenAiException(OpenAiErrorKind.desktopPreparing).retryable, isFalse);
      expect(const OpenAiException(OpenAiErrorKind.desktopOffline).retryable, isTrue);
    });

    test('nothing paired and no key: it says what is missing', () async {
      final Transcriber t = desktopOrKeyed(
        key: () async => null,
        preferKeyed: () => false,
        keyed: (String path, Future<void> abort) async => 'openai',
        desktop: () => null,
      );
      await expectLater(t('take.m4a', never), kind(OpenAiErrorKind.noTranscriber));
    });

    test('paired only to OpenAI: its own error stays when there is no desktop', () async {
      final Transcriber t = desktopOrKeyed(
        key: () async => 'sk-x',
        preferKeyed: () => true,
        keyed: (String path, Future<void> abort) async => throw const OpenAiException(OpenAiErrorKind.quota),
        desktop: () => null,
      );
      await expectLater(t('take.m4a', never), kind(OpenAiErrorKind.quota));
    });
  });
}
