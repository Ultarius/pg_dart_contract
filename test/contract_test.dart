import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  test(
    'preserves wire keys and values while naming nullable and optional fields',
    () {
      final generated = generateDartContract(
        contract({
          'type': 'object',
          'required': ['class'],
          'properties': {
            'class': {
              'type': ['integer', 'null'],
            },
            'status-code': {
              'type': 'string',
              'enum': ['default', 'in-progress'],
            },
          },
        }),
        options,
      );
      expect(generated, contains('final int? classValue;'));
      expect(generated, contains('final StatusResultStatusCode? statusCode;'));
      expect(generated, contains("'default' => defaultValue"));
      expect(generated, contains("'in-progress' => inProgress"));
      expect(
        generated,
        contains(
          "if (statusCode != null) 'status-code': statusCode!.wireValue,",
        ),
      );
      expect(generated, contains('RpcArgument<String>? pClass,'));
      expect(
        generated,
        contains("if (pClass != null) 'p-class': pClass.value,"),
      );
      expect(generated, contains('..._extra,'));
      expect(generated, isNot(contains('import ')));
    },
  );

  test('unsupported response types name the field', () {
    expect(
      () => generateDartContract(
        contract({
          'type': 'object',
          'properties': {
            'amount': {'type': 'decimal'},
          },
        }),
        options,
      ),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          contains('StatusResult.amount'),
        ),
      ),
    );
  });

  test(
    'snapshot sections have a single owner and serialization is deterministic',
    () {
      expect(
        () => mergeSnapshot([metadata, metadata]),
        throwsA(isA<FormatException>()),
      );
      expect(
        encodeSnapshot({'z': 1, 'a': 2}),
        encodeSnapshot({'a': 2, 'z': 1}),
      );
    },
  );

  test('validator supports an empty successful PostgREST response', () async {
    final validator = DbContract.fromJson(
      encodeSnapshot(contract({'type': 'null'})),
      options,
    );
    final transport = ContractMockTransport(
      validator,
      (_) async => http.Response('', 204),
    );
    addTearDown(transport.close);
    final response = await transport.post(
      Uri.parse('http://example/rpc/status'),
      body: jsonEncode({}),
    );
    expect(response.statusCode, 204);
    expect(response.body, isEmpty);
    expect(
      () => validator.validateRequest('status', {'p-class': 3}),
      throwsA(isA<FormatException>()),
    );
    expect(
      () => validator.validateResponse('status', {}, []),
      throwsA(isA<FormatException>()),
    );
  });

  test('transport validates RPC calls under a configured base path', () async {
    final validator = DbContract.fromJson(
      encodeSnapshot(contract({'type': 'null'})),
      options,
    );
    var requests = 0;
    final transport = ContractMockTransport(validator, (_) async {
      requests++;
      return http.Response('', 204);
    }, basePath: '/rest/v1/');
    addTearDown(transport.close);
    final response = await transport.post(
      Uri.parse('http://example/rest/v1/rpc/status'),
      body: jsonEncode({'p-class': null}),
    );
    expect(response.statusCode, 204);
    for (final path in ['/rest/v2/rpc/status', '/rest/v1/rpc/status/extra']) {
      await expectLater(
        transport.post(Uri.parse('http://example$path'), body: '{}'),
        throwsA(isA<FormatException>()),
      );
    }
    expect(requests, 1);
  });

  test(
    'array items can reference an object definition on the array root',
    () async {
      await runGenerated(
        contract({
          'type': 'array',
          'items': {r'$ref': '#/definitions/Row'},
          'definitions': {
            'Row': {
              'type': 'object',
              'required': ['label'],
              'properties': {
                'label': {'type': 'string'},
              },
            },
          },
        }),
        r'''
void main() {
  final List<Row> rows = decodeStatusResult([{'label': 'first row'}]);
  if (rows.single.label != 'first row') throw StateError('Lost the row value');
}
''',
      );
    },
  );

  test('dispatcher validation falls back to the RPC response declaration', () {
    final snapshot = mergeSnapshot([
      {
        'rpcs': {
          'example.submit(text,jsonb)': {
            'name': 'submit',
            'effectiveExecute': {'visitor': true},
            'parameters': [],
          },
        },
        'responses': {'submit': 'Common', 'submit.special': 'Special'},
        'schemas': {
          'Common': {
            'type': 'object',
            'required': ['ok'],
            'properties': {
              'ok': {'type': 'boolean'},
            },
          },
          'Special': {
            'type': 'object',
            'required': ['reference'],
            'properties': {
              'reference': {'type': 'string'},
            },
          },
        },
      },
    ]);
    final validator = DbContract.fromJson(
      encodeSnapshot(snapshot),
      const ContractOptions(
        schema: 'example',
        callerRole: 'visitor',
        dispatcher: DispatcherOptions(
          rpc: 'submit',
          key: 'p_action',
          input: 'p_input',
          decoder: 'decodeAction',
        ),
      ),
    );
    expect(
      () => validator.validateResponse(
        'submit',
        {'p_action': 'ordinary'},
        {'ok': 42},
      ),
      throwsA(isA<FormatException>()),
    );
    expect(
      validator.validateResponse(
        'submit',
        {'p_action': 'ordinary'},
        {'ok': true},
      ),
      'submit',
    );
    expect(
      validator.validateResponse(
        'submit',
        {'p_action': 'special'},
        {'reference': 'A'},
      ),
      'submit.special',
    );
    expect(
      () => validator.validateResponse(
        'submit',
        {'p_action': 'special'},
        {'ok': true},
      ),
      throwsA(isA<FormatException>()),
    );
  });

  test(
    'optional nullable DTO keys round trip through the generated Dart',
    () async {
      await runGenerated(
        contract({
          'type': 'object',
          'additionalProperties': false,
          'properties': {
            'note': {
              'type': ['string', 'null'],
            },
          },
        }),
        r'''
void main() {
  final cleared = StatusResult.fromJson({'note': null}).toJson();
  if (!cleared.containsKey('note') || cleared['note'] != null) {
    throw StateError('The explicitly null note was lost');
  }
  if (StatusResult.fromJson({}).toJson().containsKey('note')) {
    throw StateError('The absent note was added');
  }
  if (StatusResult.fromJson({'note': 'memo'}).toJson()['note'] != 'memo') {
    throw StateError('The note value was lost');
  }
}
''',
      );
    },
  );

  test('empty objects and enum values inherited from Object compile', () async {
    await runGenerated(
      contract({
        'type': 'object',
        'properties': {
          'empty': {
            'type': 'object',
            'additionalProperties': false,
            'properties': {},
          },
          'label': {
            'type': 'string',
            'enum': ['toString', 'hashCode', 'default'],
          },
        },
      }),
      r'''
void main() {
  for (final value in ['toString', 'hashCode', 'default']) {
    final result = StatusResult.fromJson({'empty': <String, dynamic>{}, 'label': value}).toJson();
    if (result['label'] != value || (result['empty'] as Map).isNotEmpty) {
      throw StateError('The wire values changed: $result');
    }
  }
}
''',
    );
  });

  test(
    'integer-valued JSON numbers decode consistently as scalars and lists',
    () async {
      final scalar = contract({'type': 'integer'});
      final list = contract({
        'type': 'array',
        'items': {'type': 'integer'},
      });
      expect(
        DbContract.fromJson(
          encodeSnapshot(scalar),
          options,
        ).validateResponse('status', {}, 1.0),
        'status',
      );
      expect(
        DbContract.fromJson(
          encodeSnapshot(list),
          options,
        ).validateResponse('status', {}, [1.0, 2]),
        'status',
      );
      await runGenerated(scalar, r'''
void main() {
  if (decodeStatusResult(1.0) != 1 || decodeStatusResult(2) != 2) {
    throw StateError('Integral scalar was not decoded');
  }
  for (final bad in [1.5, double.infinity, '1', 9223372036854775808.0]) {
    try { decodeStatusResult(bad); } on FormatException { continue; }
    throw StateError('Accepted an invalid integer: $bad');
  }
}
''');
      await runGenerated(list, r'''
void main() {
  if (decodeStatusResult([1.0, 2]).join(',') != '1,2') {
    throw StateError('Integral list values were not decoded');
  }
  try { decodeStatusResult([1, 2.5]); } on FormatException { return; }
  throw StateError('Accepted a fractional list value');
}
''');
    },
  );
}
