import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:test/test.dart';

import 'support.dart';

const _text = {'type': 'string'};

Map<String, Object?> _object(
  Map<String, Object?> properties, {
  List<String>? required,
  bool open = false,
}) => {
  'type': 'object',
  'additionalProperties': open,
  'required': required ?? properties.keys.toList(),
  'properties': properties,
};

Map<String, Object?> _node(String type, Map<String, Object?> properties) =>
    _object({
      'type': {'const': type},
      ...properties,
    });

final _refused = throwsA(isA<FormatException>());

void main() {
  test('objects with a constant become an exhaustive sealed class', () async {
    final snapshot = contract({
      'type': 'object',
      'additionalProperties': false,
      'required': ['body', 'optional'],
      'properties': {
        'body': {
          'type': 'array',
          'items': {r'$ref': '#/definitions/node'},
        },
        'optional': {
          'anyOf': [
            {r'$ref': '#/definitions/node'},
            {'type': 'null'},
          ],
        },
        'fab': {r'$ref': '#/definitions/node'},
      },
      'definitions': {
        'node': {
          'oneOf': [
            _node('text', {'text': _text}),
            _node('price-list', {
              'rows': {
                'type': 'array',
                'items': {
                  'type': 'array',
                  'items': [
                    _text,
                    {'type': 'number'},
                  ],
                  'minItems': 2,
                  'maxItems': 2,
                },
              },
            }),
            _node('panel', {
              'children': {
                'type': 'array',
                'items': {r'$ref': '#/definitions/node'},
              },
            }),
          ],
        },
      },
    });
    await runGenerated(snapshot, r'''
String describe(Node node) => switch (node) {
  NodeText(:final text) => text,
  NodePriceList(:final rows) => '$rows',
  NodePanel(:final children) => children.map(describe).join(','),
};

void main() {
  // Fields are written in the order of the snapshot, which sorts its keys.
  final json = {
    'body': [
      {'children': [
        {'text': 'a', 'type': 'text'},
        {'rows': [['b', 1.5], ['c', 2]], 'type': 'price-list'},
      ], 'type': 'panel'},
    ],
    'fab': {'text': 'd', 'type': 'text'},
    'optional': null,
  };
  final value = StatusResult.fromJson(json);
  if ('${value.toJson()}' != '$json') throw StateError('${value.toJson()}');
  if (describe(value.body.single) != 'a,[[b, 1.5], [c, 2]]' || describe(value.fab!) != 'd') {
    throw StateError(describe(value.body.single));
  }
  for (final bad in [{'type': 'other'}, <String, dynamic>{}]) {
    try {
      Node.fromJson(bad);
    } on FormatException {
      continue;
    }
    throw StateError('Accepted $bad');
  }
}
''');
    expect(
      () => DbContract.fromJson(encodeSnapshot(snapshot), options)
          .validateResponse('status', {}, {
            'body': [
              {'type': 'other'},
            ],
            'optional': null,
          }),
      _refused,
    );
  });

  test('objects without a constant are told apart by their own key', () async {
    await runGenerated(
      contract({
        'oneOf': [
          _object({'navigate': _text}),
          _object({'open_url': _text}),
          _object(
            {
              'submit': _text,
              'input': {'type': 'object'},
            },
            required: ['submit'],
          ),
          {'type': 'null'},
        ],
      }),
      r'''
String name(StatusResult? action) => switch (action) {
  StatusResultNavigate(:final navigate) => navigate,
  StatusResultOpenUrl(:final openUrl) => openUrl,
  StatusResultSubmit(:final submit, :final input) => '$submit $input',
  null => 'none',
};

void main() {
  final names = [
    {'navigate': '/a'}, {'open_url': 'b'}, {'submit': 'c', 'input': {'d': 1}}, null,
  ].map((json) => name(decodeStatusResult(json))).join('|');
  if (names != '/a|b|c {d: 1}|none') throw StateError(names);
}
''',
    );
  });

  test('a definition may belong to several unions', () async {
    Map<String, Object?> union(List<String> names) => {
      'oneOf': [
        for (final name in names) {r'$ref': '#/definitions/$name'},
      ],
    };
    await runGenerated(
      contract({
        ..._object({
          'pet': union(['cat', 'dog']),
          'guest': union(['dog', 'human']),
        }),
        'definitions': {
          for (final name in ['cat', 'dog', 'human'])
            name: _node(name, {'name': _text}),
        },
      }),
      r'''
void main() {
  final value = StatusResult.fromJson({
    'pet': {'type': 'dog', 'name': 'Rex'}, 'guest': {'type': 'dog', 'name': 'Fido'},
  });
  final StatusResultPet pet = value.pet;
  final StatusResultGuest guest = value.guest;
  if (pet is! Dog || guest is! Dog || pet.name != 'Rex' || guest.name != 'Fido') {
    throw StateError('${value.toJson()}');
  }
}
''',
    );
  });

  test('scalar alternatives are an Object', () {
    expect(
      generateDartContract(
        contract(
          _object({
            'amount': {
              'anyOf': [
                _text,
                {'type': 'number'},
              ],
            },
          }),
        ),
        options,
      ),
      contains('final Object amount;'),
    );
  });

  for (final MapEntry(key: label, value: schemas) in {
    'share every key': [
      _object({'a': _text}),
      _object({'a': _text}),
    ],
    'are open, so any key may appear': [
      _object({'a': _text}, open: true),
      _object({'b': _text}, open: true),
    ],
    'repeat a constant': [
      _node('x', {'a': _text}),
      _node('x', {'a': _text}),
    ],
    'mix an object and a scalar': [
      _object({'a': _text}),
      _text,
    ],
  }.entries) {
    test('alternatives that $label are refused with their path', () {
      expect(
        () => generateDartContract(
          contract(
            _object({
              'choice': {'oneOf': schemas},
            }),
          ),
          options,
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('StatusResult.choice'),
          ),
        ),
      );
    });
  }

  test('constants and enums need no declared type', () {
    final generated = generateDartContract(
      contract(
        _object({
          'game': {'const': 'pokemon'},
          'foil': {'const': true},
          'count': {'const': 1},
          'condition': {
            'enum': ['mint', 'near_mint'],
          },
        }),
      ),
      options,
    );
    for (final field in [
      'String game',
      'bool foil',
      'int count',
      'StatusResultCondition condition',
    ]) {
      expect(generated, contains('final $field;'));
    }
  });

  group('validateOnly', () {
    const lean = ContractOptions(
      schema: 'example',
      callerRole: 'visitor',
      validateOnly: {'StatusResult'},
    );
    // A shape the generator refuses.
    final snapshot = contract({
      'oneOf': [
        _object({'a': _text}, open: true),
        _object({'b': _text}, open: true),
      ],
    });

    test('skips the Dart classes and still checks responses', () {
      expect(() => generateDartContract(snapshot, options), _refused);
      final generated = generateDartContract(snapshot, lean);
      expect(generated, contains('static RpcCall status('));
      expect(generated, isNot(contains('StatusResult')));
      final validator = DbContract.fromJson(encodeSnapshot(snapshot), lean);
      expect(validator.validateResponse('status', {}, {'a': 'x'}), 'status');
      expect(() => validator.validateResponse('status', {}, {}), _refused);
    });

    test('names an existing schema', () {
      expect(
        () => generateDartContract(
          snapshot,
          ContractOptions.fromJson({
            'schema': 'example',
            'callerRole': 'visitor',
            'validateOnly': ['Missing'],
          }),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            'Unknown schema Missing in validateOnly',
          ),
        ),
      );
    });

    test('leaves the names it would have used to other schemas', () {
      Map<String, Object?> list() => {
        'type': 'array',
        'items': {r'$ref': '#/definitions/Row'},
        'definitions': {
          'Row': _object({'a': _text}),
        },
      };
      final both = mergeSnapshot([
        {
          'rpcs': {
            for (final name in ['status', 'other'])
              name: {
                'name': name,
                'effectiveExecute': {'visitor': true},
                'kind': 'f',
                'returns': 'jsonb',
                'parameters': <Object>[],
              },
          },
          'responses': {'status': 'StatusResult', 'other': 'Other'},
          'schemas': <String, dynamic>{'StatusResult': list(), 'Other': list()},
        },
      ]);
      expect(generateDartContract(both, lean), contains('final class Row {'));
    });
  });
}
