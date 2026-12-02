import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:test/test.dart';

void main() {
  test(
    'the desk dispatcher enforces its published input through raw HTTP',
    () async {
      final origin = Uri.parse(
        Platform.environment['CONTRACT_TEST_POSTGREST'] ??
            (throw StateError(
              'Run the live fixture with dart run tool/check_live.dart',
            )),
      );
      Map<String, dynamic> fixture(String file) =>
          jsonDecode(File('test/fixtures/desk/$file.json').readAsStringSync())
              as Map<String, dynamic>;
      final contract = DbContract.fromJson(
        encodeSnapshot({...fixture('snapshot'), ...fixture('responses')}),
        ContractOptions.fromJson(fixture('options')),
      );
      const valid = {
        'version': 'v1',
        'room': '6f1c1d2e-3a4b-4c5d-8e9f-0a1b2c3d4e5f',
        'guests': 2,
        'mood': 'calm',
      };
      final rpc = origin.resolve('/rpc/act');
      final transport = ContractTransport(
        contract,
        http.Client(),
        origin: origin,
      );
      final client = HttpClient();
      try {
        final success = await transport.post(
          rpc,
          headers: {
            'Content-Type': 'application/json',
            'Content-Profile': 'desk_api',
          },
          body: jsonEncode({'p_do': 'book_room', 'p_with': valid}),
        );
        final denied = await transport.post(
          rpc,
          headers: {
            'Content-Type': 'application/json',
            'Content-Profile': 'desk_api',
          },
          body: jsonEncode({
            'p_do': 'close_desk',
            'p_with': <String, Object>{},
          }),
        );
        transport.verify();
        expect(success.statusCode, 200);
        expect(denied.statusCode, 401);
        expect((jsonDecode(denied.body) as Map)['code'], '42501');
        expect(transport.exercised, {'act.book_room'});
        for (final (payload, expectedStatus) in [
          (valid, 200),
          ({...valid, 'room': 'invalid'}, 400),
          ({...valid, 'guests': 0}, 400),
          ({...valid, 'guests': '2'}, 400),
          ({...valid, 'unexpected': true}, 400),
          ({...valid}..remove('mood'), 400),
        ]) {
          // Send directly so the database, rather than a Dart preflight, sees each input.
          final request = await client.postUrl(rpc);
          request.headers.contentType = ContentType.json;
          request.headers.set('Content-Profile', 'desk_api');
          request.write(jsonEncode({'p_do': 'book_room', 'p_with': payload}));
          final response = await request.close();
          final body =
              jsonDecode(await utf8.decoder.bind(response).join()) as Map;
          expect(
            response.statusCode,
            expectedStatus,
            reason: jsonEncode(payload),
          );
          if (expectedStatus == 400) {
            expect(body['code'], 'PT400');
          } else {
            expect(body['guests'], 2);
          }
        }
      } finally {
        transport.close();
        client.close(force: true);
      }
    },
  );
}
