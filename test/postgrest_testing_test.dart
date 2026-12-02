import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:pg_dart_contract/postgrest_testing.dart';
import 'package:test/test.dart';

import 'support.dart' as fixture;

void main() {
  final uri = Uri.parse('http://localhost/rest/v1/rpc/status');
  final contract = DbContract.fromJson(
    encodeSnapshot(
      fixture.contract({'type': 'string'})
        ..['errors'] = {
          'gone': {'status': 404},
        }
        ..['operationErrors'] = {
          'status': ['gone'],
        },
    ),
    const ContractOptions(
      schema: 'example',
      callerRole: 'visitor',
      errors: ErrorOptions(enumName: 'StatusError'),
    ),
  );

  test(
    'several transports contribute without mixing live and stub coverage',
    () async {
      final coverage = ContractCoverage();
      final success = ContractTransport(
        contract,
        _ResponseClient(200, '"ready"'),
        coverage: coverage,
        basePath: '/rest/v1',
      );
      final failure = ContractTransport(
        contract,
        _ResponseClient(404, '{"hint":"gone","code":"PT404","message":"gone"}'),
        coverage: coverage,
        basePath: '/rest/v1',
      );
      final stub = ContractMockTransport(
        contract,
        (_) async => http.Response('"ready"', 200),
        coverage: coverage,
        basePath: '/rest/v1',
      );
      for (final client in [success, failure, stub]) {
        addTearDown(client.close);
        await client.post(uri, body: '{}');
      }
      expect(success.exercised, {'status'});
      expect(failure.exercised, {'status!gone'});
      expect(coverage.exercised, {'status', 'status!gone'});
      expect(coverage.mockExercised, {'status'});
    },
  );

  test('structural omission reaches HTTP while invalid ordinary calls stay guarded', () async {
    final snapshot = fixture.contract({'type': 'string'});
    final rpc = (snapshot['rpcs'] as Map).values.single as Map;
    (rpc['parameters'] as List).add({
      'name': 'p_version',
      'type': 'integer',
      'required': true,
    });
    final contract = DbContract.fromJson(
      encodeSnapshot(snapshot),
      fixture.options,
    );
    final client = _ResponseClient(400, '{"code":"PGRST202"}');
    final coverage = ContractCoverage();
    final driver = PostgrestBehaviourDriver<String>(
      baseUrl: Uri.parse('http://localhost/rest/v1/'),
      contract: contract,
      jwt: PostgrestJwt.hs256('local-fixture-signing-key'),
      claims: (actor) => {'sub': actor},
      state: (_, _) async => null,
      client: client,
      coverage: coverage,
    );
    addTearDown(driver.close);
    final token = await driver.credentials('clerk');
    expect(
      (await driver.callWithOmittedArgument(token, 'status', {})).status,
      400,
    );
    expect(client.requests.single.url, uri);
    expect(client.requests.single.followRedirects, isFalse);
    expect(client.requests.single.headers['Authorization'], 'Bearer $token');
    expect(coverage.exercised, isEmpty);
    driver.verify();
    await expectLater(driver.call(token, 'status', {}), throwsFormatException);
    expect(client.requests, hasLength(1));
    expect(driver.verify, throwsStateError);
  });
}

final class _ResponseClient extends http.BaseClient {
  _ResponseClient(this.status, this.body);
  final int status;
  final String body;
  final requests = <http.BaseRequest>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request);
    return http.StreamedResponse(Stream.value(utf8.encode(body)), status);
  }
}
