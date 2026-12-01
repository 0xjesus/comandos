import 'dart:typed_data';

import 'package:comandos_mobile/features/voice/openai_client.dart';
import 'package:comandos_mobile/features/voice/speech.dart';
import 'package:comandos_mobile/features/voice/voice_services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final Future<void> never = Future<void>.delayed(const Duration(days: 1));
  Future<Uint8List> openai(String text, Future<void> abort) async => Uint8List.fromList(<int>[1]);
  Matcher missingKey() =>
      throwsA(isA<OpenAiException>().having((OpenAiException e) => e.kind, 'kind', OpenAiErrorKind.missingKey));

  test('with a key «Leer» uses OpenAI and never asks Edge', () async {
    bool asked = false;
    final Synthesizer s = keyedOrFree(
      key: () async => 'sk-x',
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
    final Synthesizer unpaired = keyedOrFree(key: () async => null, keyed: openai, edge: () => null);
    await expectLater(unpaired('hola', never), missingKey());
    final Synthesizer failing = keyedOrFree(
      key: () async => null,
      keyed: openai,
      edge: () => (String text) async => throw StateError('503'),
    );
    await expectLater(failing('hola', never), missingKey());
  });
}
