import 'dart:convert';
import 'dart:io';

import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:test/test.dart';

import 'support.dart';

const _options = ContractOptions(
  schema: 'shop',
  callerRole: 'web',
  dispatcher: DispatcherOptions(rpc: 'act', key: 'name', input: 'payload'),
  errors: ErrorOptions(enumName: 'ShopError'),
);

Map<String, dynamic> _snapshot({bool breaking = false, bool wider = false}) =>
    mergeSnapshot([
      {
        'rpcs': {
          'act': {
            'name': 'act',
            'effectiveExecute': {'web': true},
            'parameters': [
              {'name': 'name', 'type': 'text', 'required': true},
              {'name': 'payload', 'type': 'jsonb', 'required': true},
              if (breaking)
                {'name': 'secret', 'type': 'text', 'required': true},
            ],
          },
          if (!breaking)
            'retired': {
              'name': 'retired',
              'effectiveExecute': {'web': true},
              'parameters': [],
            },
        },
        'actions': {
          'book': {
            'schema': {
              'type': 'object',
              'additionalProperties': false,
              'required': ['slot', if (breaking) 'note'],
              'properties': {
                'slot': {
                  'type': 'string',
                  'enum': ['am', if (!breaking) 'pm', if (wider) 'midday'],
                },
                if (breaking || wider) 'note': {'type': 'string'},
              },
            },
          },
          if (!breaking)
            'refund': {
              'schema': {'type': 'object'},
            },
        },
        'responses': {'act.book': 'Booking'},
        'schemas': {
          'Booking': {
            'type': 'object',
            'additionalProperties': false,
            'required': [if (!breaking) 'reference', 'phase'],
            'properties': {
              if (!breaking) 'reference': {'type': 'string'},
              'phase': {r'$ref': '#/definitions/Phase'},
            },
            'definitions': {
              'Phase': {
                'type': 'string',
                'enum': [
                  'confirmed',
                  if (!wider) 'pending',
                  if (breaking) 'waitlisted',
                ],
              },
            },
          },
        },
        'errors': {
          'taken': {'status': breaking ? 422 : 409},
          if (!breaking) 'stale': {'status': 409},
        },
        'operationErrors': {
          'act.book': ['taken', if (!breaking) 'stale'],
        },
      },
    ]);

void main() {
  test('detects direction, recursive definitions, removals and stable error changes', () {
    final issues = contractCompatibility(
      _snapshot(),
      _snapshot(breaking: true),
      _options,
    ).map((issue) => issue.toString()).toList();
    expect(
      issues,
      containsAll([
        'retired: RPC removed or caller lost EXECUTE',
        'act.refund: operation removed',
        'act: request argument secret added as required',
        'act.book: request.note may be missing but is required',
        'act.book: request.slot enum or constant does not accept all produced values',
        'act.book: response.reference may be missing but is required',
        'act.book: response.phase enum or constant does not accept all produced values',
        'act.book: error taken HTTP status changed from 409 to 422',
        'act.book: error stale removed',
      ]),
    );
  });

  test('allows wider requests, narrower responses and unchanged schemas', () {
    expect(contractCompatibility(_snapshot(), _snapshot(), _options), isEmpty);
    expect(
      contractCompatibility(_snapshot(), _snapshot(wider: true), _options),
      isEmpty,
    );
  });

  test('reports a removed dispatcher even with the same options', () {
    final previous = _snapshot();
    final candidate = _snapshot()..['rpcs'] = <String, dynamic>{};
    expect(
      contractCompatibility(
        previous,
        candidate,
        _options,
      ).map((issue) => issue.toString()),
      contains('act: RPC removed or caller lost EXECUTE'),
    );
  });

  group('schemas', () {
    Map<String, dynamic> tuple(String type) => {
      'type': 'array',
      'items': [
        {r'$ref': '#/definitions/Item'},
      ],
      'definitions': {
        'Item': {'type': type},
      },
    };
    Map<String, dynamic> beside(int? length) => {
      r'$schema': 'https://json-schema.org/draft/2020-12/schema',
      r'$ref': r'#/$defs/Name',
      'maxLength': ?length,
      r'$defs': {
        'Name': {'type': 'string'},
      },
    };
    Map<String, dynamic> choice({String type = 'object', String? note}) => {
      'description': ?note,
      'oneOf': [
        {r'$ref': '#/definitions/A'},
      ],
      'definitions': {
        'A': {'type': type},
      },
    };
    Map<String, dynamic> dense(String leaf) => {
      r'$ref': '#/definitions/N0',
      'definitions': {
        for (var node = 0; node < 12; node++)
          'N$node': {
            'type': 'object',
            'properties': {
              'leaf': {'type': leaf},
              for (var child = 0; child < 12; child++)
                'n$child': {r'$ref': '#/definitions/N$child'},
            },
          },
      },
    };
    List<String> compare(
      Map<String, dynamic> before,
      Map<String, dynamic> after,
    ) => contractCompatibility(
      contract(before),
      contract(after),
      options,
    ).map((issue) => issue.message).toList();

    test('follow references in tuples and the keywords beside them', () {
      expect(compare(tuple('string'), tuple('integer')), [
        'response[0] types may no longer fit',
      ]);
      expect(compare(beside(5), beside(null)), [
        'response constraint maxLength tightened',
      ]);
      expect(compare(beside(null), beside(5)), isEmpty);
      expect(compare(choice(), choice(type: 'string')), [
        'response constraint oneOf changed and requires review',
      ]);
    });

    test('compare a tuple with a list by position', () {
      Map<String, dynamic> list(Object items, [Object? rest]) => {
        'type': 'array',
        'items': items,
        'additionalItems': ?rest,
      };
      const text = {'type': 'string'};
      const number = {'type': 'integer'};
      expect(compare(list(text), list([text], text)), isEmpty);
      expect(compare(list(text), list([text, number], text)), [
        'response[1] types may no longer fit',
      ]);
      expect(compare(list([text], false), list([text])), [
        'response[] is no longer accepted',
      ]);
    });

    test('accept changes that no value depends on', () {
      expect(compare(choice(), choice(note: 'Shown to people')), isEmpty);
      expect(
        compare(
          {'type': 'object'},
          {
            r'$schema': 'http://json-schema.org/draft-07/schema#',
            'type': 'object',
          },
        ),
        isEmpty,
      );
      expect(
        compare(
          {'type': 'string', 'minLength': 2, 'pattern': '^o'},
          {
            'type': 'string',
            'enum': ['ok'],
          },
        ),
        isEmpty,
      );
      expect(
        compare(
          {'type': 'string', 'minLength': 2},
          {
            'type': 'string',
            'enum': ['ok', 'x'],
          },
        ),
        ['response enum or constant does not accept all produced values'],
      );
      expect(
        compare(
          {
            'type': ['object', 'null'],
            'required': ['name'],
            'properties': {
              'name': {'type': 'string'},
            },
          },
          {'type': 'null'},
        ),
        isEmpty,
      );
    });

    test('report another draft', () {
      expect(
        compare(
          {'type': 'object'},
          {
            r'$schema': 'https://json-schema.org/draft/2020-12/schema',
            'type': 'object',
          },
        ),
        ['response JSON Schema draft changed and requires review'],
      );
    });

    test('that refer to each other are each compared once', () {
      expect(compare(dense('string'), dense('string')), isEmpty);
      expect(compare(dense('string'), dense('integer')), hasLength(12));
    });
  });

  test('compares the SQL type of an undeclared response', () {
    Map<String, dynamic> returning(String type) {
      final snapshot = contract({'type': 'object'})
        ..remove('responses')
        ..remove('schemas');
      ((snapshot['rpcs'] as Map).values.single as Map)['returns'] = type;
      return snapshot;
    }

    expect(
      contractCompatibility(
        returning('jsonb'),
        returning('integer'),
        options,
      ).map((issue) => '$issue'),
      ['status: response SQL type changed from jsonb to integer'],
    );
  });

  test('reports another API schema', () {
    final snapshot = contract({'type': 'object'});
    expect(
      contractCompatibility(
        snapshot,
        snapshot,
        const ContractOptions(schema: 'v2', callerRole: 'visitor'),
        previousOptions: options,
      ).map((issue) => '$issue'),
      ['schema: API schema changed from example to v2'],
    );
  });

  group('declared errors', () {
    const withErrors = ContractOptions(
      schema: 'example',
      callerRole: 'visitor',
      errors: ErrorOptions(enumName: 'StatusError'),
    );
    Map<String, dynamic> declaring(List<String>? codes) =>
        contract({'type': 'object'})
          ..['errors'] = {
            'taken': {'status': 409},
          }
          ..['operationErrors'] = {'status': ?codes};
    List<String> compare(List<String>? before, List<String>? after) =>
        contractCompatibility(
          declaring(before),
          declaring(after),
          withErrors,
        ).map((issue) => issue.message).toList();

    test('may not become undeclared', () {
      expect(compare([], null), ['errors are no longer declared']);
      expect(compare(['taken'], null), ['errors are no longer declared']);
    });

    test('may be declared later', () {
      expect(compare(null, ['taken']), isEmpty);
      expect(compare([], ['taken']), ['error taken added']);
    });
  });

  group('nested nodes', () {
    ContractOptions nested({
      bool rejectUnknown = true,
      List<String> children = const ['children'],
    }) => ContractOptions(
      schema: 'example',
      callerRole: 'visitor',
      nestedNodes: NestedNodesOptions(
        declaredIn: 'cards',
        response: 'status',
        list: 'cards',
        rejectUnknown: rejectUnknown,
        recurse: {'group': children},
      ),
    );
    Map<String, dynamic> cards(List<String> types, {String text = 'string'}) =>
        mergeSnapshot([
          metadata,
          {
            'cards': {for (final type in types) type: type},
            'schemas': {
              for (final type in types)
                type: {
                  'type': 'object',
                  'properties': {
                    'type': {'const': type},
                    'text': {'type': text},
                  },
                },
            },
          },
        ]);
    List<String> compare(
      Map<String, dynamic> after, {
      ContractOptions? before,
      ContractOptions? options,
    }) => contractCompatibility(
      cards(['note']),
      after,
      options ?? nested(),
      previousOptions: before ?? nested(),
    ).map((issue) => '$issue').toList();

    test('are compared by type', () {
      expect(compare(cards(['note'])), isEmpty);
      expect(compare(cards(['note'], text: 'integer')), [
        'status: node note.text types may no longer fit',
      ]);
    });

    test('may gain a type that the older client keeps', () {
      expect(compare(cards(['note', 'map'])), ['status: node map added']);
      final open = nested(rejectUnknown: false);
      expect(
        compare(cards(['note', 'map']), before: open, options: open),
        isEmpty,
      );
    });

    test('may lose a type only when it is then refused', () {
      final open = nested(rejectUnknown: false);
      expect(compare(cards([])), isEmpty);
      expect(compare(cards([]), before: open, options: open), [
        'status: node note is no longer declared',
      ]);
      expect(compare(cards(['note']), options: open), [
        'status: undeclared node types are now possible',
      ]);
    });

    test('have to stay where they are', () {
      expect(compare(cards(['note']), options: nested(children: ['items'])), [
        'status: node group holds its nodes elsewhere, which requires review',
      ]);
      expect(compare(cards(['note']), options: options), [
        'status: nested nodes are no longer declared',
      ]);
    });
  });

  group('the command', () {
    late Directory directory;
    setUp(() async {
      directory = await Directory.systemTemp.createTemp('compatibility-');
    });
    tearDown(() => directory.delete(recursive: true));

    Future<ProcessResult> run(Map<String, Object> files) async {
      for (final MapEntry(key: name, value: json) in files.entries) {
        await File('${directory.path}/$name').writeAsString(jsonEncode(json));
      }
      return Process.run(Platform.resolvedExecutable, [
        'run',
        'pg_dart_contract:check_compatibility',
        for (final name in ['baseline', 'candidate', 'options'])
          '${directory.path}/$name.json',
      ]);
    }

    final settings = {'schema': 'example', 'callerRole': 'visitor'};

    test('exits with 1 and the issues', () async {
      final same = await run({
        'baseline.json': contract({'type': 'object'}),
        'candidate.json': contract({'type': 'object'}),
        'options.json': settings,
      });
      expect(same.exitCode, 0, reason: '${same.stderr}');
      final broken = await run({
        'candidate.json': contract({'type': 'string'}),
      });
      expect(broken.exitCode, 1);
      expect(broken.stderr, contains('status: response types may no longer'));
    });

    test('names a file it cannot use', () async {
      final result = await run({
        'baseline.json': contract({'type': 'object'}),
        'candidate.json': contract({'type': 'object'}),
        'options.json': {'schema': 'example'},
      });
      expect(result.exitCode, 65);
      expect(result.stderr, contains('options.json: Invalid contract options'));
      expect(result.stderr, isNot(contains('#0')));
      expect(
        (await run({'options.json': settings, 'baseline.json': []})).exitCode,
        65,
      );
      await File('${directory.path}/baseline.json').delete();
      expect((await run({})).exitCode, 66);
    });
  });
}
