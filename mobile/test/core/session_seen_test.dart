import 'package:comandos_mobile/core/api/api_client.dart';
import 'package:comandos_mobile/core/config/paired_server.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('sessionSeen offline: catchError((_) {}) swallows it (no ArgumentError banner)', () async {
    final ComandosApi api = ComandosApi(
      const PairedServer(host: 'mi-equipo.mi-red.ts.net', token: 'TOKEN'),
      client: MockClient((http.Request r) async => throw http.ClientException('network is unreachable')),
    );
    await expectLater(api.sessionSeen('alfa').catchError((Object _) {}), completes);
  });
}
