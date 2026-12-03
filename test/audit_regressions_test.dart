import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:test/test.dart';

import 'support.dart';

const _strict = ContractOptions(
  schema: 'example',
  callerRole: 'visitor',
  strictNumbers: true,
);
const _nullableEnum = ContractOptions(
  schema: 'example',
  callerRole: 'visitor',
  unknownResponseEnums: true,
  typedCalls: true,
);
const _withErrors = ContractOptions(
  schema: 'example',
  callerRole: 'visitor',
  errors: ErrorOptions(
    enumName: 'StatusError',
    infrastructure: {
      '42501': {401, 403},
    },
  ),
);

Map<String, dynamic> _readable(Map<String, dynamic> schema) {
  final snapshot = contract(schema);
  final rpc = (snapshot['rpcs'] as Map).values.single as Map;
  rpc['volatility'] = 's';
  return snapshot;
}

DbContract _validator(
  Map<String, dynamic> snapshot, [
  ContractOptions settings = options,
]) => DbContract.fromJson(encodeSnapshot(snapshot), settings);

void main() {
  test('linting reaches nested schema fields in generation and validation', () {
    final snapshot = contract({
      'type': 'object',
      'properties': {
        'name': {'type': 'string', 'minLenght': 2},
      },
    });
    final rejects = throwsA(
      isA<FormatException>().having(
        (error) => error.message,
        'message',
        contains('minLenght'),
      ),
    );
    expect(() => generateDartContract(snapshot, options), rejects);
    expect(() => _validator(snapshot), rejects);
    expect(
      () => _validator(contract({'type': 'string', 'format': 'dateTypo'})),
      throwsFormatException,
    );
    expect(
      () => _validator(
        contract({
          r'$schema': 'https://json-schema.org/draft/2020-12/schema',
          'type': 'string',
          'format': 'date',
        }),
      ),
      throwsFormatException,
    );
    expect(
      () => _validator(
        contract({
          'type': 'array',
          'prefixItems': [
            {'type': 'string'},
          ],
        }),
      ),
      throwsFormatException,
    );
    expect(
      () => _validator(
        contract({
          'type': 'object',
          'properties': {
            'nested': {
              r'$schema': 'https://json-schema.org/draft/2020-12/schema',
              'type': 'array',
            },
          },
        }),
      ),
      throwsFormatException,
    );
  });

  test('UUIDs are checked and runtime-only compositions require opt-in', () {
    final validator = _validator(
      contract({'type': 'string', 'format': 'uuid'}),
    );
    expect(
      () => validator.validateResponse('status', {}, 'invalid'),
      throwsFormatException,
    );
    expect(
      validator.validateResponse(
        'status',
        {},
        '6f1c1d2e-3a4b-4c5d-8e9f-0a1b2c3d4e5f',
      ),
      'status',
    );
    final composed = contract({
      'type': 'string',
      'allOf': [
        {'minLength': 3},
      ],
    });
    expect(() => _validator(composed), throwsFormatException);
    expect(
      () => generateDartContract(composed, options),
      throwsFormatException,
    );
    const validateOnly = ContractOptions(
      schema: 'example',
      callerRole: 'visitor',
      validateOnly: {'StatusResult'},
    );
    expect(
      () => _validator(
        composed,
        validateOnly,
      ).validateResponse('status', {}, 'x'),
      throwsFormatException,
    );
    expect(
      generateDartContract(composed, validateOnly),
      isNot(contains('class StatusResult')),
    );
  });

  test('strict numbers require exact string values or bounded integers', () {
    expect(
      () => _validator(contract({'type': 'number'}), _strict),
      throwsFormatException,
    );
    expect(
      () => generateDartContract(contract({'type': 'integer'}), _strict),
      throwsFormatException,
    );
    final bounded = contract({'type': 'integer', 'minimum': 0, 'maximum': 50});
    expect(
      _validator(bounded, _strict).validateResponse('status', {}, 20),
      'status',
    );
    expect(
      () => _validator(bounded, _strict).validateResponse('status', {}, 51),
      throwsFormatException,
    );
    final exact = contract({'type': 'string'});
    final args =
        ((exact['rpcs'] as Map).values.single as Map)['parameters'] as List;
    args.add({'name': 'p_amount', 'type': 'bigint', 'required': true});
    expect(() => generateDartContract(exact, _strict), throwsFormatException);
  });

  test(
    'response enum fallback decodes new values while validation remains strict',
    () async {
      final snapshot = contract({
        'type': 'string',
        'enum': ['open', 'unknown'],
      });
      final args =
          ((snapshot['rpcs'] as Map).values.single as Map)['parameters']
              as List;
      args.add({
        'name': 'p_kind',
        'type': 'example.kind',
        'required': false,
        'enum': {
          'schema': 'example',
          'name': 'kind',
          'values': ['one'],
        },
      });
      final output = await runGenerated(snapshot, '''
void main() {
  final rpc = ApiRpc.status();
  print(rpc.decode('open').wireValue);
  print(rpc.decode('unknown').wireValue);
  print(rpc.decode('closed') == StatusResult.unknown);
  try {
    KindInput.fromWire('two');
    throw StateError('A request enum accepted an unknown label');
  } on FormatException {
    print('strict request enum');
  }
}
''', _nullableEnum);
      expect(output.trim().split(RegExp(r'\r?\n')), [
        'open',
        'unknown',
        'true',
        'strict request enum',
      ]);
      expect(
        () => _validator(
          snapshot,
          _nullableEnum,
        ).validateResponse('status', {}, 'closed'),
        throwsFormatException,
      );
    },
  );

  test('adding an enum argument leaves the response enum name unchanged', () {
    final snapshot = contract({
      'type': 'object',
      'properties': {
        'status': {
          'type': 'string',
          'enum': ['confirmed', 'cancelled'],
          'x-pg-enum': {'schema': 'example', 'name': 'booking_status'},
        },
      },
    });
    final before = compileDartContract(snapshot, _nullableEnum);
    final args =
        ((snapshot['rpcs'] as Map).values.single as Map)['parameters'] as List;
    args.add({
      'name': 'p_status',
      'type': 'example.booking_status',
      'required': true,
      'enum': {
        'schema': 'example',
        'name': 'booking_status',
        'values': ['confirmed', 'cancelled'],
      },
    });
    final after = compileDartContract(snapshot, _nullableEnum);
    expect(after.responseEnums, before.responseEnums);
    expect(after.responseEnums.values.single, 'BookingStatus');
    expect(after.source, contains('required BookingStatusInput status'));
    expect(after.source, contains('enum BookingStatus {'));
  });

  test('native error allowlist checks status separately and live coverage excludes mocks', () async {
    final snapshot = contract({'type': 'string'})
      ..['errors'] = {
        'room_taken': {'status': 409},
      }
      ..['operationErrors'] = {
        'status': ['room_taken'],
      };
    final db = _validator(snapshot, _withErrors);
    final url = Uri.parse('https://api.example/rpc/status');
    http.Response reply(int status, String code, [String? hint]) =>
        http.Response(
          jsonEncode({'code': code, 'message': 'test', 'hint': hint}),
          status,
        );
    var response = reply(401, '42501');
    final wrapped = ContractTransport(db, MockClient((_) async => response));
    addTearDown(wrapped.close);
    expect((await wrapped.post(url, body: '{}')).statusCode, 401);
    response = reply(403, '42501', 'native prose');
    expect((await wrapped.post(url, body: '{}')).statusCode, 403);
    expect(wrapped.mockExercised, isEmpty);
    response = reply(404, '42501');
    await expectLater(wrapped.post(url, body: '{}'), throwsFormatException);
    response = reply(401, 'PGRST301');
    await expectLater(wrapped.post(url, body: '{}'), throwsFormatException);
    response = reply(409, 'PT409', 'room_taken');
    expect((await wrapped.post(url, body: '{}')).statusCode, 409);
    final mock = ContractMockTransport(db, (_) async => response);
    addTearDown(mock.close);
    await mock.post(url, body: '{}');
    expect(mock.exercised, isEmpty);
    expect(mock.mockExercised, {'status!room_taken'});
    expect(wrapped.mockExercised, {'status!room_taken'});
    expect(db.unexercised(wrapped.exercised), {'status', 'status!room_taken'});
    expect(db.unexercised(mock.exercised), {'status', 'status!room_taken'});
  });

  test('bound RPC routing, schema profiles and repeated GET arguments fail before sending', () async {
    final db = _validator(
      _readable({
        'type': 'array',
        'items': {'type': 'string'},
      }),
    );
    final origin = Uri.parse('https://api.example');
    final rpc = origin.resolve('/rest/v1/rpc/status');
    var calls = 0;
    final client = ContractTransport(
      db,
      MockClient((request) async {
        calls++;
        expect(request.followRedirects, isFalse);
        return http.Response('[]', 200);
      }),
      origin: origin,
      basePath: '/rest/v1',
      requireProfile: true,
    );
    addTearDown(client.close);
    await expectLater(
      client.post(rpc.replace(host: 'elsewhere.example'), body: '{}'),
      throwsFormatException,
    );
    await expectLater(
      client.post(rpc, headers: {'Content-Profile': 'other'}, body: '{}'),
      throwsFormatException,
    );
    await expectLater(
      client.get(rpc, headers: {'Accept-Profile': 'other'}),
      throwsFormatException,
    );
    await expectLater(client.post(rpc, body: '{}'), throwsFormatException);
    await expectLater(client.get(rpc), throwsFormatException);
    await expectLater(
      client.get(
        rpc.replace(query: 'p-class=x&p-class=y'),
        headers: {'Accept-Profile': 'example'},
      ),
      throwsFormatException,
    );
    await expectLater(
      client.get(
        rpc,
        headers: {
          'Accept-Profile': 'example',
          'Accept': 'application/vnd.pgrst.object+json',
        },
      ),
      throwsFormatException,
    );
    expect(calls, 0);
    await client.get(rpc, headers: {'Accept-Profile': 'example'});
    expect(calls, 1);

    final shared = ContractTransport(
      db,
      MockClient((_) async => http.Response('auth response', 200)),
      origin: origin,
      basePath: '/rest/v1',
      passThroughUnmatched: true,
    );
    addTearDown(shared.close);
    expect(
      (await shared.get(origin.resolve('/auth/v1/token'))).body,
      'auth response',
    );
    expect(shared.exercised, isEmpty);
  });

  test(
    'a singular Accept header is refused only for a response without an object',
    () async {
      Future<int> send(Map<String, dynamic> schema) async {
        final client = ContractMockTransport(
          _validator(contract(schema)),
          (_) async => http.Response('{}', 200),
        );
        addTearDown(client.close);
        final response = await client.post(
          Uri.parse('https://api.example/rpc/status'),
          headers: {'Accept': 'application/vnd.pgrst.object+json'},
          body: '{}',
        );
        return response.statusCode;
      }

      for (final schema in <Map<String, dynamic>>[
        {'type': 'object'},
        {
          'type': ['object', 'null'],
        },
        {
          'anyOf': [
            {'type': 'null'},
            {r'$ref': '#/definitions/A'},
          ],
          'definitions': {
            'A': {'type': 'object'},
          },
        },
        {
          'enum': [<String, dynamic>{}, null],
        },
      ]) {
        expect(await send(schema), 200, reason: '$schema');
      }
      for (final schema in <Map<String, dynamic>>[
        {'type': 'array', 'items': <String, dynamic>{}},
        {
          'enum': ['a', 'b'],
        },
        {'const': 1},
      ]) {
        await expectLater(
          send(schema),
          throwsFormatException,
          reason: '$schema',
        );
      }
    },
  );

  test('a stub behind other clients is not live', () async {
    final db = _validator(contract({'type': 'string'}));
    Future<http.Response> stub(http.Request _) async =>
        http.Response('"ok"', 200);
    for (final client in [
      ContractTransport(db, ContractMockTransport(db, stub)),
      ContractTransport(db, _Wrapped(MockClient(stub)), mock: true),
    ]) {
      addTearDown(client.close);
      await client.post(
        Uri.parse('https://api.example/rpc/status'),
        body: '{}',
      );
      expect(client.exercised, isEmpty);
      expect(client.mockExercised, {'status'});
    }
  });

  test('strict numbers cover every column of a result', () {
    Map<String, dynamic> returning(String returns, [String arguments = '']) {
      final snapshot = contract({'type': 'string'});
      ((snapshot['rpcs'] as Map).values.single as Map)
        ..['returns'] = returns
        ..['arguments'] = arguments;
      return snapshot;
    }

    for (final (returns, arguments) in [
      ('TABLE(id bigint, name text)', ''),
      ('TABLE(name text, "a, ""b"" (x" numeric)', ''),
      ('TABLE(rates double precision[])', ''),
      ('record', 'p_id uuid, OUT name text, OUT total numeric'),
      ('SETOF record', 'OUT id bigint, OUT name text'),
    ]) {
      expect(
        () => _validator(returning(returns, arguments), _strict),
        throwsFormatException,
        reason: '$returns $arguments',
      );
    }
    for (final (returns, arguments) in [
      ('TABLE(id integer, "total numeric" text, kind example."a, real")', ''),
      ('record', 'p_id uuid, OUT name text, OUT bigint text'),
    ]) {
      _validator(returning(returns, arguments), _strict);
    }
  });

  test('strict numbers need a type for every declared value', () {
    void accept(Map<String, dynamic> schema) =>
        _validator(contract(schema), _strict);
    Map<String, dynamic> field(Object? schema) => {
      'type': 'object',
      'properties': {'value': schema},
    };
    for (final (schema, path) in <(Object?, String)>[
      (<String, dynamic>{}, 'value'),
      (true, 'value'),
      ({'minimum': 0}, 'value'),
      ({'description': 'A price'}, 'value'),
      ({'type': 'array', 'items': <String, dynamic>{}}, 'value/items'),
      (
        {
          'anyOf': [
            <String, dynamic>{},
            {'type': 'null'},
          ],
        },
        'value/anyOf/0',
      ),
      (
        {
          'type': 'object',
          'additionalProperties': {'minimum': 0},
        },
        'value/additionalProperties',
      ),
    ]) {
      expect(
        () => accept(field(schema)),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            'schema StatusResult/properties/$path must declare its type with strictNumbers',
          ),
        ),
        reason: '$schema',
      );
      _validator(contract(field(schema)));
    }
    for (final schema in <Object?>[
      false,
      {'const': 'x'},
      // Every value is listed, so each is known to be safe.
      {
        'enum': [1, 2],
      },
      {'type': 'object', 'additionalProperties': true},
      {
        'anyOf': [
          {'type': 'string'},
          {'type': 'null'},
        ],
      },
      // These limit a value that is declared beside them.
      {
        'type': 'object',
        'anyOf': [
          {
            'required': ['a'],
          },
          {
            'required': ['b'],
          },
        ],
        'propertyNames': {'maxLength': 3},
      },
    ]) {
      accept(field(schema));
    }
  });

  test('strict numbers need a declared response for a domain or a row', () {
    Map<String, dynamic> returning(String type, {bool declared = false}) {
      final snapshot = contract({'type': 'string'});
      ((snapshot['rpcs'] as Map).values.single as Map)['returns'] = type;
      if (!declared) snapshot.remove('responses');
      return snapshot;
    }

    for (final type in [
      'example.amount',
      'SETOF example.orders',
      'example.amount[]',
      'TABLE(name text, total example.amount)',
    ]) {
      expect(
        () => _validator(returning(type), _strict),
        throwsFormatException,
        reason: type,
      );
      _validator(returning(type, declared: true), _strict);
      _validator(returning(type));
    }
    // PostgreSQL writes money as a JSON string.
    for (final type in [
      'jsonb',
      'money',
      'uuid[]',
      'SETOF text',
      'character varying',
      'timestamp with time zone',
      'void',
      'TABLE(id integer, name text)',
    ]) {
      _validator(returning(type), _strict);
    }
    final bytes = returning('example."*/*"');
    ((bytes['rpcs'] as Map).values.single as Map)['mediaType'] = '*/*';
    _validator(bytes, _strict);
  });

  test('known values leave out the member for an unknown label', () async {
    final snapshot = contract({
      'type': 'string',
      'enum': ['open', 'known_values', 'unknown'],
    });
    final output = await runGenerated(snapshot, '''
void main() {
  print([for (final value in StatusResult.knownValues) value.wireValue]);
  print(StatusResult.values.length);
}
''', _nullableEnum);
    expect(output.trim().split(RegExp(r'\r?\n')), [
      '[open, known_values, unknown]',
      '4',
    ]);
    await analyzeDart(generateDartContract(snapshot, _nullableEnum));
    expect(
      generateDartContract(snapshot, options),
      isNot(contains('static const knownValues')),
    );
  });

  test('a response writes back an enum label it does not know', () async {
    for (final open in [true, false]) {
      final label = {
        'type': 'string',
        'enum': ['a', 'b'],
      };
      final snapshot = contract({
        'type': 'object',
        'additionalProperties': open,
        'required': ['phase', 'list', 'maybe'],
        'properties': {
          'phase': label,
          'list': {'type': 'array', 'items': label},
          'maybe': {
            'type': ['string', 'null'],
            'enum': ['a', null],
          },
          'later': label,
          'empty': {
            'type': ['string', 'null'],
            'enum': ['a', null],
          },
        },
      });
      final output = await runGenerated(snapshot, '''
void main() {
  for (final json in <Map<String, dynamic>>[
    {'empty': 'z', 'later': 'z', 'list': ['a', 'z'], 'maybe': 'z', 'phase': 'z'},
    {'empty': null, 'list': [], 'maybe': null, 'phase': 'a'},
  ]) {
    final decoded = StatusResult.fromJson(json);
    print(decoded.phase.name);
    print('\${decoded.toJson()}' == '\$json');
  }
}
''', _nullableEnum);
      expect(output.trim().split(RegExp(r'\r?\n')), [
        'unknown',
        'true',
        'a',
        'true',
      ], reason: 'open: $open');
      await analyzeDart(generateDartContract(snapshot, _nullableEnum));
    }
  });

  test('an input that is only validated is a gap', () {
    Map<String, dynamic> snapshot() => mergeSnapshot([
      {
        'rpcs': {
          'act': {
            'name': 'act',
            'effectiveExecute': {'visitor': true},
            'kind': 'f',
            'returns': 'jsonb',
            'parameters': [
              {'name': 'name', 'type': 'text', 'required': true},
              {'name': 'payload', 'type': 'jsonb', 'required': true},
            ],
          },
        },
        'actions': {
          'book': {
            'schema': {
              'type': 'object',
              'additionalProperties': false,
              'properties': <String, dynamic>{},
            },
          },
        },
      },
    ]);
    ContractOptions settings(Set<String> validateOnly) => ContractOptions(
      schema: 'example',
      callerRole: 'visitor',
      validateOnly: validateOnly,
      dispatcher: const DispatcherOptions(
        rpc: 'act',
        key: 'name',
        input: 'payload',
        inputClass: 'Act',
      ),
    );
    expect(
      contractGaps(snapshot(), settings({}))['act.book'],
      isNot(contains('input')),
    );
    expect(
      contractGaps(snapshot(), settings({'act.book'}))['act.book'],
      containsPair('input', 'The input is only validated.'),
    );
  });

  test('one code is not both an application and an infrastructure error', () {
    final snapshot = contract({'type': 'string'})
      ..['errors'] = {
        '42501': {'status': 403},
      }
      ..['operationErrors'] = {
        'status': ['42501'],
      };
    ContractOptions settings(String field) => ContractOptions(
      schema: 'example',
      callerRole: 'visitor',
      errors: ErrorOptions(
        enumName: 'StatusError',
        field: field,
        infrastructure: const {
          '42501': {401},
        },
      ),
    );
    expect(
      () => _validator(snapshot, settings('code')),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          'Error 42501 is also an infrastructure error',
        ),
      ),
    );
    _validator(snapshot, settings('hint'));
  });

  test('a format the validator accepts anything for is refused', () {
    expect(
      () => _validator(contract({'type': 'string', 'format': 'idn-email'})),
      throwsFormatException,
    );
  });
}

final class _Wrapped extends http.BaseClient {
  _Wrapped(this._inner);

  final http.Client _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _inner.send(request);
}
