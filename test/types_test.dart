import 'dart:convert';

import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:test/test.dart';

import 'support.dart';

const _mood = {
  'schema': 'example',
  'name': 'mood',
  'values': ['calm', 'in-progress', 'DONE'],
};

Map<String, dynamic> _argument(
  String type, {
  bool required = true,
  Map<String, Object?>? enumType,
  String name = 'p_value',
}) => {'name': name, 'type': type, 'required': required, 'enum': ?enumType};

/// A contract whose only RPC, status, takes [parameters] and returns nothing.
Map<String, dynamic> _call(List<Map<String, dynamic>> parameters) => _schemas({
  'StatusResult': {'type': 'null'},
}, parameters: parameters);

/// A contract in which the first schema answers status, and the others one RPC each.
Map<String, dynamic> _schemas(
  Map<String, Object?> schemas, {
  List<Map<String, dynamic>> parameters = const [],
}) {
  final names = schemas.keys.toList();
  String rpc(int index) => index == 0 ? 'status' : 'status$index';
  // The snapshot always comes from JSON, so give the generator JSON types.
  return jsonDecode(
    jsonEncode({
      'version': 1,
      'rpcs': {
        for (final index in Iterable<int>.generate(names.length))
          'example.${rpc(index)}': {
            'name': rpc(index),
            'effectiveExecute': {'visitor': true},
            'kind': 'f',
            'returns': 'jsonb',
            'parameters': index == 0 ? parameters : const <Object>[],
          },
      },
      'responses': {
        for (final (index, name) in names.indexed) rpc(index): name,
      },
      'schemas': schemas,
    }),
  ) as Map<String, dynamic>;
}

Map<String, Object?> _object(
  Map<String, Object?> properties, {
  List<String>? required,
  Map<String, Object?> extra = const {},
}) => {
  'type': 'object',
  'additionalProperties': false,
  'required': required ?? properties.keys.toList(),
  'properties': properties,
  ...extra,
};

DbContract _validator(Map<String, dynamic> snapshot) =>
    DbContract.fromJson(encodeSnapshot(snapshot), options);

final _refused = throwsA(isA<FormatException>());

void main() {
  group('request validation', () {
    for (final (type, accepted, refused) in [
      (
        'date',
        ['2026-01-31', '2024-02-29'],
        ['2026-1-31', '2026-13-01', '2026-01-32', '2026-01-31T00:00:00Z', 3],
      ),
      (
        'timestamp with time zone',
        [
          '2026-01-31T10:00:00.123456Z',
          '2026-01-31 10:00+01',
          '2026-01-31T10:00:00-05:30',
        ],
        ['2026-01-31T10:00:00', '2026-01-31', 'now'],
      ),
      (
        'timestamp without time zone',
        ['2026-01-31T10:00:00', '2026-01-31 10:00'],
        ['2026-01-31T10:00:00Z', '2026-01-31T10:00:00+01:00', '2026-01-31'],
      ),
      (
        'text[]',
        [
          <Object?>[],
          ['a'],
        ],
        [
          'a',
          [1],
          [null],
          null,
        ],
      ),
      (
        'date[]',
        [
          ['2026-01-31'],
        ],
        [
          ['tomorrow'],
        ],
      ),
      (
        'jsonb[]',
        [
          [<String, Object?>{}],
        ],
        [
          ['x'],
        ],
      ),
    ]) {
      test(type, () {
        final contract = _validator(_call([_argument(type)]));
        for (final value in accepted) {
          contract.validateRequest('status', {'p_value': value});
        }
        for (final value in refused) {
          expect(
            () => contract.validateRequest('status', {'p_value': value}),
            _refused,
            reason: '$value',
          );
        }
      });
    }

    test('enums, arrays of enums and optional NULL', () {
      final contract = _validator(
        _call([
          _argument('example.mood', enumType: _mood),
          _argument('example.mood[]', enumType: _mood, name: 'p_list'),
          _argument(
            'example.mood',
            enumType: _mood,
            name: 'p_next',
            required: false,
          ),
          _argument('date', name: 'p_until', required: false),
          _argument('date[]', name: 'p_days', required: false),
        ]),
      );
      const body = {
        'p_value': 'in-progress',
        'p_list': ['DONE'],
      };
      contract.validateRequest('status', body);
      contract.validateRequest('status', {
        ...body,
        'p_next': null,
        'p_until': null,
        'p_days': null,
      });
      for (final change in [
        {'p_value': 'angry'},
        {'p_value': null},
        {
          'p_list': ['angry'],
        },
        {'p_next': 'angry'},
        {'p_until': 'tomorrow'},
      ]) {
        expect(
          () => contract.validateRequest('status', {...body, ...change}),
          _refused,
          reason: '$change',
        );
      }
    });

    test('a variadic argument is refused', () {
      final snapshot = _call([
        {..._argument('integer[]'), 'variadic': true},
      ]);
      expect(() => generateDartContract(snapshot, options), _refused);
      expect(() => _validator(snapshot), _refused);
    });

    test('an unsupported argument names itself', () {
      expect(
        () => generateDartContract(_call([_argument('bytea')]), options),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            'Unsupported SQL type bytea in RPC status.p_value',
          ),
        ),
      );
    });
  });

  test('typed arguments encode the JSON that PostgREST accepts', () async {
    await runGenerated(
      _call([
        _argument('date', name: 'p_day'),
        _argument('timestamp with time zone', name: 'p_at'),
        _argument('example.mood', enumType: _mood, name: 'p_mood'),
        _argument('example.mood[]', enumType: _mood, name: 'p_moods'),
        _argument('timestamp with time zone[]', name: 'p_times'),
        _argument(
          'example.mood',
          enumType: _mood,
          name: 'p_next',
          required: false,
        ),
        _argument('timestamp with time zone', name: 'p_later', required: false),
      ]),
      r'''
void main() {
  final at = DateTime.parse('2026-10-25T02:30:00.123456+01:00');
  final call = ExampleRpc.status(
    day: '2026-10-25', at: at.toLocal(), mood: Mood.inProgress, moods: [Mood.done],
    times: [at], next: const RpcArgument<Mood>(null), later: RpcArgument(at),
  );
  const instant = '2026-10-25T01:30:00.123456Z';
  final expected = {
    'p_day': '2026-10-25', 'p_at': instant, 'p_mood': 'in-progress', 'p_moods': ['DONE'],
    'p_times': [instant], 'p_next': null, 'p_later': instant,
  };
  if ('${call.body}' != '$expected') throw StateError('${call.body}');
  final omitted = ExampleRpc.status(day: '', at: at, mood: Mood.calm, moods: [], times: []);
  if (omitted.body.containsKey('p_next') || omitted.body.containsKey('p_later')) {
    throw StateError('An omitted argument was sent: ${omitted.body}');
  }
}
''',
    );
  });

  group('definitions', () {
    final row = _object({
      'label': {'type': 'string'},
    });
    Map<String, Object?> list(String keyword, Object? definition) => {
      'type': 'array',
      'items': {r'$ref': '#/$keyword/Row'},
      keyword: {'Row': definition},
    };

    test('keep their name until another schema uses it', () {
      final alone = generateDartContract(
        _schemas({'Orders': list('definitions', row)}),
        options,
      );
      expect(alone, contains('final class Row {'));
      final shared = generateDartContract(
        _schemas({
          'Invoices': list(r'$defs', row),
          'Orders': list('definitions', row),
        }),
        options,
      );
      expect(shared, contains('final class OrdersRow {'));
      expect(shared, contains('final class InvoicesRow {'));
      expect(shared, isNot(contains('final class Row {')));
    });

    test('resolve within their own schema', () async {
      final snapshot = _schemas({
        'Invoices': list(
          'definitions',
          _object({
            'cents': {'type': 'integer'},
          }),
        ),
        'Orders': list('definitions', row),
      });
      await runGenerated(snapshot, '''
void main() {
  final List<InvoicesRow> invoices = decodeInvoices([{'cents': 5}]);
  final List<OrdersRow> orders = decodeOrders([{'label': 'a'}]);
  if (invoices.single.cents != 5 || orders.single.label != 'a') throw StateError('Mixed rows');
}
''');
      expect(
        () => _validator(snapshot).validateResponse('status', {}, [
          {'label': 'a'},
        ]),
        _refused,
      );
    });

    test('may share a name with a schema or a SQL enum', () {
      final generated = generateDartContract(
        _schemas(
          {
            'Row': row,
            'Orders': {
              ...list('definitions', row),
              r'$defs': {'Mood': row},
            },
          },
          parameters: [_argument('example.mood', enumType: _mood)],
        ),
        options,
      );
      for (final name in ['Row', 'OrdersRow', 'OrdersMood']) {
        expect(generated, contains('final class $name {'));
      }
      expect(generated, contains('enum ExampleMood {'));
    });

    test('may be recursive objects, enums, scalars or lists', () async {
      await runGenerated(
        _schemas({
          'StatusResult': _object(
            {
              'tree': {r'$ref': '#/definitions/Node'},
              'state': {r'$ref': '#/definitions/State'},
              'days': {r'$ref': '#/definitions/Days'},
            },
            extra: {
              'definitions': {
                'Days': {
                  'type': 'array',
                  'items': {r'$ref': '#/definitions/Day'},
                },
                'Day': {'type': 'string'},
                'State': {
                  'type': 'string',
                  'enum': ['open', 'in-progress'],
                },
                'Node': _object({
                  'state': {r'$ref': '#/definitions/State'},
                  'children': {
                    'type': 'array',
                    'items': {r'$ref': '#/definitions/Node'},
                  },
                }),
              },
            },
          ),
        }),
        r'''
void main() {
  final json = {
    'tree': {'state': 'open', 'children': [{'state': 'in-progress', 'children': <Object>[]}]},
    'state': 'in-progress',
    'days': ['2026-01-31'],
  };
  final value = StatusResult.fromJson(json);
  final State child = value.tree.children.single.state;
  if (child != State.inProgress || value.state != child || value.days.single != '2026-01-31' ||
      '${value.toJson()}' != '$json') {
    throw StateError('${value.toJson()}');
  }
}
''',
      );
    });

    test('a list that contains only itself is refused', () {
      expect(
        () => generateDartContract(
          _schemas({
            'StatusResult': {
              'type': 'array',
              'items': {r'$ref': '#/definitions/Loop'},
              'definitions': {
                'Loop': {
                  'type': 'array',
                  'items': {r'$ref': '#/definitions/Loop'},
                },
              },
            },
          }),
          options,
        ),
        _refused,
      );
    });
  });

  test('nullable enums, alternatives and unions round trip', () async {
    final schema = _object(
      {
        'state': {
          'type': ['string', 'null'],
          'enum': ['IN_PROGRESS', 'default', null],
        },
        'owner': {
          'anyOf': [
            _object({
              'name': {'type': 'string'},
            }),
            {'type': 'null'},
          ],
        },
        'amount': {
          'type': ['string', 'number'],
        },
        'maybe': {
          'type': ['string', 'boolean', 'null'],
        },
        'mixed': {
          'type': 'array',
          'items': {
            'type': ['string', 'integer'],
          },
        },
        'note': {
          'type': ['string', 'number'],
        },
      },
      required: ['state', 'owner', 'amount', 'maybe', 'mixed'],
    );
    final snapshot = _schemas({'StatusResult': schema});
    const values = [
      {
        'state': 'IN_PROGRESS',
        'owner': {'name': 'Ada'},
        'amount': 1.5,
        'maybe': true,
        'mixed': ['a', 1],
        'note': 'x',
      },
      {
        'state': null,
        'owner': null,
        'amount': 'many',
        'maybe': null,
        'mixed': <Object>[],
      },
    ];
    final contract = _validator(snapshot);
    for (final value in values) {
      contract.validateResponse('status', {}, value);
    }
    for (final change in [
      {'state': 'other'},
      {'owner': 3},
      {'amount': true},
      {'amount': null},
      {
        'mixed': [true],
      },
    ]) {
      expect(
        () => contract.validateResponse('status', {}, {
          ...values.first,
          ...change,
        }),
        _refused,
        reason: '$change',
      );
    }
    await runGenerated(snapshot, '''
void main() {
  final values = ${_dart(values)};
  for (final value in values) {
    final decoded = StatusResult.fromJson(value);
    if ('\${decoded.toJson()}' != '\$value') throw StateError('\${decoded.toJson()}');
  }
  final StatusResultState? state = StatusResult.fromJson(values.first).state;
  if (state != StatusResultState.inProgress) throw StateError('\$state');
  for (final bad in [
    {...values.first, 'amount': null},
    {...values.first, 'state': 'other'},
    {...values.first}..remove('maybe'),
  ]) {
    try {
      StatusResult.fromJson(bad);
    } on TypeError {
      continue;
    } on FormatException {
      continue;
    }
    throw StateError('Accepted \$bad');
  }
}
''');
  });

  test('an enum that cannot be null stays non-null in Dart', () async {
    // Without null among its values, JSON Schema refuses null whatever the type says.
    final snapshot = _schemas({
      'StatusResult': _object({
        'state': {
          'type': ['string', 'null'],
          'enum': ['open'],
        },
      }),
    });
    expect(
      () =>
          _validator(snapshot).validateResponse('status', {}, {'state': null}),
      _refused,
    );
    expect(
      generateDartContract(snapshot, options),
      contains('final StatusResultState state;'),
    );
  });

  test('alternatives beside a type are left to the validator', () {
    final snapshot = _schemas({
      'StatusResult': {
        ..._object({
          'a': {'type': 'string'},
          'b': {'type': 'string'},
        }, required: []),
        'anyOf': [
          {
            'required': ['a'],
          },
          {
            'required': ['b'],
          },
        ],
      },
    });
    expect(
      generateDartContract(snapshot, options),
      contains('final String? a;'),
    );
    expect(
      () => _validator(snapshot).validateResponse('status', {}, {}),
      _refused,
    );
  });

  test('a response type may share a name with a Dart type', () async {
    await runGenerated(
      _schemas(
        {
          'FormatException': _object({
            'count': {'type': 'integer'},
          }),
          'DateTime': {'type': 'null'},
        },
        parameters: [_argument('timestamp with time zone')],
      ),
      '''
void main() {
  ExampleRpc.status(value: DateTime.utc(2026));
  if (FormatExceptionValue.fromJson({'count': 1}).count != 1) throw StateError('Lost the count');
}
''',
    );
  });

  group('nested node errors', () {
    final snapshot = _schemas({
      'Screen': _object({
        'body': {
          'type': 'array',
          'items': {'type': 'object'},
        },
      }),
      'TextNode': _object({
        'type': {'type': 'string', 'const': 'text'},
        'text': {'type': 'string'},
      }),
    });
    snapshot['nodes'] = {'text': 'TextNode'};
    final contract = DbContract.fromJson(
      encodeSnapshot(snapshot),
      const ContractOptions(
        schema: 'example',
        callerRole: 'visitor',
        nestedNodes: NestedNodesOptions(
          declaredIn: 'nodes',
          response: 'status',
          list: 'body',
          recurse: {
            'panel': ['children'],
          },
          requestPathField: 'p_route',
        ),
      ),
    );
    const response = {
      'body': [
        {
          'type': 'panel',
          'children': [
            {'type': 'text', 'text': 3},
          ],
        },
      ],
    };
    for (final (label, request, source) in [
      ('name the request', {'p_route': '/orders/7'}, '/orders/7'),
      ('name the RPC without a route', <String, Object?>{}, 'status'),
      ('name the RPC for an unusable route', {'p_route': 7}, 'status'),
      ('name the RPC for an empty route', {'p_route': ''}, 'status'),
    ]) {
      test(label, () {
        expect(
          () => contract.validateResponse('status', request, response),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              startsWith('$source.body[0].children[0] (text)'),
            ),
          ),
        );
      });
    }
  });
}

/// A Dart literal for JSON values.
String _dart(Object? value) => switch (value) {
  final Map<String, Object?> map =>
    '<String, dynamic>{${map.entries.map((e) => "'${e.key}': ${_dart(e.value)}").join(', ')}}',
  final List<Object?> list => '[${list.map(_dart).join(', ')}]',
  final String text => "'$text'",
  _ => '$value',
};
