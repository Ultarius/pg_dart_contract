import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:test/test.dart';

import 'support.dart';

const _text = {'type': 'string'};
const _lenient = ContractOptions(
  schema: 'example',
  callerRole: 'visitor',
  rpcClass: 'ExampleRpc',
  unknownVariants: true,
);
const _strict = ContractOptions(
  schema: 'example',
  callerRole: 'visitor',
  rpcClass: 'ExampleRpc',
  strictNumbers: true,
);

Map<String, Object?> _object(
  Map<String, Object?> properties, {
  List<String>? required,
}) => {
  'type': 'object',
  'additionalProperties': false,
  'required': required ?? properties.keys.toList(),
  'properties': properties,
};

Map<String, Object?> _node(String type, Map<String, Object?> properties) =>
    _object({
      'type': {'const': type},
      ...properties,
    });

Map<String, Object?> _list(Object? items) => {'type': 'array', 'items': items};

/// Nodes as a screen sends them, with an action told apart by its keys.
Map<String, dynamic> _screen([Map<String, Object?> extraNode = const {}]) =>
    contract({
      ..._object({
        'body': _list({r'$ref': '#/definitions/node'}),
      }),
      'definitions': {
        'action': {
          'oneOf': [
            _object({'navigate': _text}),
            _object({'open_url': _text}),
          ],
        },
        'node': {
          'oneOf': [
            _node('text', {'text': _text}),
            _node('button', {
              'action': {r'$ref': '#/definitions/action'},
            }),
            _node('panel', {
              'children': _list({r'$ref': '#/definitions/node'}),
            }),
            if (extraNode.isNotEmpty) extraNode,
          ],
        },
      },
    });

void main() {
  group('unknownVariants', () {
    test('keeps what it cannot decode and the rest of the screen', () async {
      await runGenerated(_screen(), r'''
String describe(Node node) => switch (node) {
  NodeText(:final text) => text,
  NodeButton(:final action) => switch (action) {
    ActionNavigate(:final navigate) => navigate,
    ActionOpenUrl(:final openUrl) => openUrl,
    ActionUnknown(:final json, :final error) => '?$json:$error',
  },
  NodePanel(:final children) => '[${children.map(describe).join(',')}]',
  NodeUnknown(:final json, :final error) => '?${json['type']}:${error?.message}',
};

void main() {
  final json = {'body': [
    {'text': 'a', 'type': 'text'},
    {'type': 'chart', 'points': [1]},
    {'children': [
      {'type': 'text'},
      {'text': 'b', 'type': 'text'},
      {'children': 'none', 'type': 'panel'},
    ], 'type': 'panel'},
    {'action': {'submit': 'x'}, 'type': 'button'},
    {'no': 'type'},
  ]};
  final screen = StatusResult.fromJson(json);
  final seen = screen.body.map(describe).join(' ');
  const expected = 'a ?chart:null '
      '[?text:Expected NodeText.text to be String,b,'
      '?panel:Expected NodePanel.children to be List<dynamic>] '
      '?{submit: x}:null ?null:null';
  if (seen != expected) throw StateError(seen);
  if ('${screen.toJson()}' != '$json') throw StateError('${screen.toJson()}');
}
''', _lenient);
    });

    // What a client cannot recover from: the screen itself, and a value that is no object
    // where the screen lists its nodes. Both stay a FormatException that names the place.
    group('at the root of a screen', () {
      const good = {'type': 'text', 'text': 'a'};
      final snapshot = contract({
        ..._object({
          'type': {'const': 'screen'},
          'title': _text,
          'body': _list({r'$ref': '#/definitions/node'}),
        }),
        'definitions': {
          'node': {
            'oneOf': [
              _node('text', {'text': _text}),
              _node('section', {
                'children': _list({r'$ref': '#/definitions/node'}),
              }),
            ],
          },
        },
      });
      const screen = {'type': 'screen', 'title': 't'};
      final broken = <String, Map<String, dynamic>>{
        'StatusResult.body[] to be Map<String, dynamic>': {
          ...screen,
          'body': [good, 'oops'],
        },
        'StatusResult.body[] to be Map<String, dynamic> ': {
          ...screen,
          'body': [good, null],
        },
        'StatusResult.body to be List<dynamic>': {...screen, 'body': good},
        'StatusResult.body to be List<dynamic> ': screen,
        'StatusResult.title to be String': {
          'type': 'screen',
          'body': [good],
        },
        'StatusResult.title to be String ': {
          ...screen,
          'title': null,
          'body': [good],
        },
        'StatusResult.type to be String': {
          'title': 't',
          'body': [good],
        },
      };

      test('decoding names what is wrong', () async {
        final cases = {
          for (final entry in broken.entries)
            jsonEncode(entry.value): 'Expected ${entry.key.trim()}',
        };
        await runGenerated(
          snapshot,
          r'''
void check(Map<String, dynamic> json, String message) {
  try {
    StatusResult.fromJson(json);
  } on FormatException catch (error) {
    if (error.message == message) return;
    throw StateError('${error.message} instead of $message');
  }
  throw StateError('Accepted $json');
}

void main() {
''' +
              [
                for (final entry in cases.entries)
                  '  check(${_dart(jsonDecode(entry.key))}, ${jsonEncode(entry.value)});',
              ].join('\n') +
              r'''

  // Inside a node the same fault is contained.
  final screen = StatusResult.fromJson({
    'type': 'screen', 'title': 't',
    'body': [
      {'type': 'section', 'children': [{'type': 'text', 'text': 'a'}, 'oops']},
      {'type': 'text', 'text': 'b'},
    ],
  });
  final first = screen.body.first;
  if (first is! NodeUnknown || first.error == null || screen.body.last is! NodeText) {
    throw StateError('${screen.body}');
  }
}
''',
          _lenient,
        );
      });

      test('validation refuses the same screens', () {
        final validator = DbContract.fromJson(
          encodeSnapshot(snapshot),
          _lenient,
        );
        validator.validateResponse('status', {}, {
          ...screen,
          'body': [good],
        });
        for (final value in [
          ...broken.values,
          {...screen, 'type': 'page', 'body': <Object>[]},
          {
            ...screen,
            'body': [
              {
                'type': 'section',
                'children': [good, 'oops'],
              },
            ],
          },
        ]) {
          expect(
            () => validator.validateResponse('status', {}, value),
            throwsA(isA<FormatException>()),
            reason: '$value',
          );
        }
      });
    });

    test('hands an incomplete node to another renderer as it came', () async {
      await runGenerated(_screen(), r'''
/// The map renderer of a client that has not moved to the classes yet.
String fromMap(Map<String, dynamic> json) => switch (json) {
  {'type': 'panel', 'children': final List<dynamic> children} =>
    '[${children.map((child) => child is Map<String, dynamic> ? fromMap(child) : '-').join(',')}]',
  {'type': 'text', 'text': final String text} => text,
  {'type': 'text'} => '(empty)',
  {'type': final type} => 'cannot show $type',
  _ => '-',
};

String render(Node node) => switch (node) {
  NodeText(:final text) => text,
  NodePanel(:final children) => '[${children.map(render).join(',')}]',
  NodeButton() => 'button',
  NodeUnknown(:final json) => fromMap(json),
};

void main() {
  final body = [
    {'type': 'text'},
    {'type': 'panel', 'children': [{'type': 'text', 'text': 'a'}, 'oops']},
    {'type': 'panel', 'children': [{'type': 'text'}, {'type': 'text', 'text': 'b'}]},
    {'type': 'hologram_3d'},
  ];
  final seen = StatusResult.fromJson({'body': body}).body.map(render).join(' ');
  if (seen != body.map(fromMap).join(' ')) throw StateError(seen);
  if (seen != '(empty) [a,-] [(empty),b] cannot show hologram_3d') throw StateError(seen);
}
''', _lenient);
    });

    test('does not loosen validation', () {
      final validator = DbContract.fromJson(
        encodeSnapshot(_screen()),
        _lenient,
      );
      expect(
        () => validator.validateResponse('status', {}, {
          'body': [
            {'type': 'chart'},
          ],
        }),
        throwsA(isA<FormatException>()),
      );
    });

    test('avoids the name of a declared variant', () {
      final generated = generateDartContract(
        _screen(_node('unknown', {'text': _text})),
        _lenient,
      );
      expect(generated, contains('final class NodeUnknown implements Node {'));
      expect(generated, contains('final class NodeUnknown2 implements Node {'));
    });

    test('is off by default', () async {
      final generated = generateDartContract(_screen(), options);
      expect(generated, isNot(contains('Unknown implements')));
      await runGenerated(_screen(), r'''
void main() {
  for (final bad in [{'type': 'chart'}, {'type': 'button', 'action': {'submit': 'x'}}]) {
    try {
      Node.fromJson(bad);
    } on FormatException {
      continue;
    }
    throw StateError('Accepted $bad');
  }
}
''');
    });

    test('can be set in JSON', () {
      expect(
        ContractOptions.fromJson({
          'schema': 'example',
          'callerRole': 'visitor',
          'unknownVariants': true,
        }).unknownVariants,
        isTrue,
      );
    });
  });

  test('decode errors are FormatExceptions that name the field', () async {
    final snapshot = contract(
      _object(
        {
          'name': _text,
          'done': {'type': 'boolean'},
          'amount': {'type': 'number'},
          'count': {'type': 'integer'},
          'state': {
            'type': 'string',
            'enum': ['open'],
          },
          'owner': _object({'name': _text}),
          'tags': _list(_text),
          'rows': _list(_object({'id': _text})),
          'any': {
            'type': ['string', 'number'],
          },
          'data': {'type': 'object'},
          'note': {
            'type': ['string', 'null'],
          },
          r'a$b': _text,
        },
        required: [
          'name',
          'done',
          'amount',
          'count',
          'state',
          'owner',
          'tags',
          'rows',
          'any',
          'data',
          'note',
        ],
      ),
    );
    await runGenerated(snapshot, r'''
void main() {
  final good = <String, dynamic>{
    'name': 'a', 'done': true, 'amount': 1.5, 'count': 1, 'state': 'open', 'owner': {'name': 'b'},
    'tags': ['c'], 'rows': [{'id': 'd'}], 'any': 1, 'data': <String, dynamic>{}, 'note': null,
  };
  StatusResult.fromJson(good);
  final wrong = <String, (Object?, String)>{
    'name': (null, 'Expected StatusResult.name to be String'),
    'done': ('yes', 'Expected StatusResult.done to be bool'),
    'amount': ('1', 'Expected StatusResult.amount to be num'),
    'count': (1.5, 'Expected StatusResult.count to be a representable integer'),
    'state': ('shut', 'Unknown StatusResultState value'),
    'owner': ({'name': 3}, 'Expected StatusResultOwner.name to be String'),
    'tags': (['c', 3], 'Expected StatusResult.tags[] to be String'),
    'rows': ([3], 'Expected StatusResult.rows[] to be Map<String, dynamic>'),
    'any': (null, 'Expected StatusResult.any to be Object'),
    'data': ([], 'Expected StatusResult.data to be Map<String, dynamic>'),
    'a\$b': (3, 'Expected StatusResult.a\$b to be String'),
  };
  for (final entry in wrong.entries) {
    try {
      StatusResult.fromJson({...good, entry.key: entry.value.$1});
    } on FormatException catch (error) {
      if (error.message == entry.value.$2) continue;
      throw StateError('${entry.key}: ${error.message}');
    }
    throw StateError('Accepted ${entry.key}');
  }
  try {
    StatusResult.fromJson({...good}..remove('note'));
    throw StateError('Accepted a missing note');
  } on FormatException catch (error) {
    if (error.message != 'Missing StatusResult.note') throw StateError(error.message);
  }
}
''');
  });

  test('strictNumbers refuses an integer that a JavaScript number cannot '
      'hold exactly', () async {
    const safe = 9007199254740991;
    final snapshot = contract(
      _object(
        {
          'count': {'type': 'integer', 'minimum': -safe, 'maximum': safe},
        },
        required: ['count'],
      ),
    );
    await runGenerated(snapshot, r'''
void main() {
  const refused = 'Expected StatusResult.count to be an integer from -9007199254740991 to 9007199254740991';
  final cases = <(Object?, String)>[
    (9007199254740991, '9007199254740991'),
    (-9007199254740991, '-9007199254740991'),
    (12.0, '12'),
    (9007199254740992, refused),
    (-9007199254740992, refused),
    (9007199254740993.0, refused),
    (1e300, refused),
    (1.5, refused),
    ('12', refused),
  ];
  for (final (value, expected) in cases) {
    String result;
    try {
      result = '${StatusResult.fromJson({'count': value}).count}';
    } on FormatException catch (error) {
      result = error.message;
    }
    if (result != expected) throw StateError('$value: $result');
  }
}
''', _strict);
  });

  for (final generator in [options, _lenient]) {
    test('generated code passes the recommended lints '
        '(unknownVariants: ${generator.unknownVariants})', () async {
      final snapshot = contract({
        ..._object(
          {
            'body': _list({r'$ref': '#/definitions/node'}),
            'node': {
              'anyOf': [
                {r'$ref': '#/definitions/node'},
                {'type': 'null'},
              ],
            },
            'state': {
              'type': ['string', 'null'],
              'enum': ['open', 'in-progress', null],
            },
            'states': {
              'type': ['array', 'null'],
              'items': {
                'type': ['string', 'null'],
                'enum': ['a', null],
              },
            },
            'lists': _list(
              _list({
                'anyOf': [
                  {r'$ref': '#/definitions/node'},
                  {'type': 'null'},
                ],
              }),
            ),
            'count': {
              'type': ['integer', 'null'],
            },
            'pair': {
              'type': 'array',
              'items': [_text, _text],
            },
            'optional': _object({'a': _text}),
            'optional_null': {
              'type': ['string', 'null'],
            },
            'open': {
              'type': 'object',
              'properties': {'a': _text},
            },
          },
          required: [
            'body',
            'node',
            'state',
            'states',
            'lists',
            'count',
            'pair',
          ],
        ),
        'definitions': {
          'node': {
            'oneOf': [
              _node('text', {'text': _text}),
              _node('empty', {}),
            ],
          },
        },
      });
      ((snapshot['rpcs'] as Map).values.single as Map)['parameters'] = [
        for (final type in ['timestamp with time zone', 'example.mood[]'])
          for (final required in [true, false])
            {
              'name': 'p_${type.split(RegExp('[ .]')).first}_$required',
              'type': type,
              'required': required,
              if (type.endsWith('[]'))
                'enum': {
                  'schema': 'example',
                  'name': 'mood',
                  'values': ['calm'],
                },
            },
      ];
      await analyzeDart(
        generateDartContract(
          jsonDecode(jsonEncode(snapshot)) as Map<String, dynamic>,
          generator,
        ),
      );
    });
  }

  group('a violation that the client swallows', () {
    final contractDb = DbContract.fromJson(
      encodeSnapshot(contract(_object({'text': _text}))),
      options,
    );
    Future<String> call(http.Client client) async {
      try {
        await client.post(Uri.parse('http://example/rpc/status'), body: '{}');
        return 'ok';
      } catch (_) {
        return 'offline';
      }
    }

    test('is kept by the transport', () async {
      final transport = ContractMockTransport(
        contractDb,
        (_) async => http.Response('{"text": 3}', 200),
      );
      addTearDown(transport.close);
      expect(transport.verify, returnsNormally);
      expect(await call(transport), 'offline');
      expect(transport.violations, hasLength(1));
      expect(
        transport.verify,
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('status response violates the database contract'),
          ),
        ),
      );
    });

    test('is told apart from a network failure', () async {
      final transport = ContractMockTransport(
        contractDb,
        (_) async => throw http.ClientException('no route'),
      );
      addTearDown(transport.close);
      expect(await call(transport), 'offline');
      expect(transport.verify, returnsNormally);
    });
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
