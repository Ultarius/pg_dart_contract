import 'dart:convert';

import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:test/test.dart';

typedef _Json = Map<String, dynamic>;

const _options = ContractOptions(
  schema: 'shelf',
  callerRole: 'web',
  errors: ErrorOptions(enumName: 'ShelfError', requireDeclared: true),
  dispatchers: [
    DispatcherOptions(rpc: 'submit', key: 'action', input: 'input'),
  ],
);

_Json _rpc(String name, List<String> parameters) => {
  'name': name,
  'kind': 'f',
  'effectiveExecute': {'web': true},
  'returns': 'jsonb',
  'volatility': 'v',
  'parameters': [
    for (final parameter in parameters)
      {'name': parameter, 'type': 'text', 'required': true},
  ],
};

_Json _input(Iterable<String> fields) => {
  'schema': {
    'type': 'object',
    'additionalProperties': false,
    'properties': {
      for (final field in fields) field: {'type': 'string'},
    },
  },
};

/// Boxes go on a shelf, and an item goes in a box.
_Json _contract([void Function(_Json contract)? change]) {
  final contract = jsonDecode(
    jsonEncode({
      'version': 1,
      'rpcs': {
        'list': _rpc('list', ['what']),
        'submit': _rpc('submit', ['action', 'input']),
      },
      'actions': {
        'add_box': {
          ..._input(['code']),
          'traits': {
            'roles': ['clerk'],
            'idempotent': {'replay': 'refused', 'error': 'used_code'},
          },
        },
        'put': {
          ..._input(['item_id', 'box_id', 'other_id']),
          'traits': {
            'roles': ['clerk'],
            'idempotent': {'key': 'item_id', 'conflict': 'used_code'},
          },
        },
      },
      'actors': ['anonymous', 'clerk'],
      'errors': {
        'gone': {'status': 404},
        'too_long': {'status': 414},
        'same_box': {'status': 409},
        'full': {'status': 409},
        'used_code': {'status': 409},
        'sign_in': {'status': 401},
      },
      'operationErrors': {
        '*': ['sign_in'],
        'list': ['too_long'],
        'submit.add_box': ['used_code'],
        'submit.put': ['full', 'gone', 'same_box', 'used_code'],
      },
      'scenarios': {
        'fixtures': {
          'box': {
            'operation': 'submit.add_box',
            'input': {
              'code': {
                r'$concat': [
                  'A-',
                  {r'$unique': 'B'},
                ],
              },
            },
            'stored': {
              'shelf.boxes': [
                {
                  'code': {r'$input': 'code'},
                  'route': {r'$output': 'route'},
                },
              ],
            },
            'outputs': {
              'id': {
                'table': 'shelf.boxes',
                'where': {
                  'code': {r'$input': 'code'},
                },
                'column': 'id',
              },
              'route': {
                'table': 'shelf.boxes',
                'where': {
                  'code': {r'$input': 'code'},
                },
                'column': 'route',
              },
            },
          },
          'item': {
            'operation': 'submit.put',
            'input': {
              'item_id': {r'$uuid': true},
              'box_id': {r'$ref': 'box.id'},
            },
            'vary': {'other_id': 'x'},
            'stored': {
              'shelf.items': [
                {
                  'id': {r'$input': 'item_id'},
                  'put_by': {r'$caller': true},
                  'box': {r'$input': 'box_id'},
                  'route': {r'$ref': 'box.route'},
                },
              ],
            },
          },
        },
        'failures': {
          'list!too_long': {
            'input': {'what': 'xxxxx'},
          },
          'submit.put!full': {
            'after': ['item'],
          },
          'submit.put!sign_in#nobody': {'actor': 'anonymous'},
          'submit.put!gone#no_box': {
            'input': {
              'item_id': {r'$uuid': true},
              'box_id': 'none',
              'other_id': {r'$omit': true},
            },
          },
          'submit.put!gone': {
            'input': {
              'box_id': {r'$uuid': true},
            },
          },
          'submit.put!same_box': {
            'input': {
              'box_id': {r'$ref': 'box.id'},
              'other_id': {r'$ref': 'box.id'},
            },
          },
        },
      },
    }),
  ) as _Json;
  change?.call(contract);
  return contract;
}

enum _Actor { anonymous, clerk }

Future<Object> _callerId(_Actor actor) async => 'id-${actor.name}';

class _Shelf implements BehaviourDriver<_Actor> {
  _Shelf([this.fault]);

  final String? fault;
  final boxes = <String, String>{};
  final items = <String, String>{};
  final log = <String>[];
  final notes = <String>[];
  final raced = <Set<String>>[];
  var _racing = false;

  /// Sends the calls together. Each sees the database as the other left it, as
  /// two requests do once a lock releases them.
  Future<List<CallResult>> race(
    Set<String> tables,
    List<Future<CallResult> Function()> calls,
  ) async {
    raced.add(tables);
    _racing = true;
    try {
      return await Future.wait([for (final call in calls) call()]);
    } finally {
      _racing = false;
    }
  }

  @override
  Future<String?> credentials(_Actor actor) async => switch (actor) {
    _Actor.anonymous => null,
    _Actor.clerk => 'clerk',
  };

  List<_Json> _rows(String table) => switch (table) {
    'shelf.boxes' => [
      for (final entry in boxes.entries)
        {
          'id': entry.value,
          'code': entry.key,
          'route': '/boxes/${entry.value}',
        },
    ],
    'shelf.items' => [
      for (final entry in items.entries)
        {
          'id': entry.key,
          'box': entry.value.split(' ').first,
          'route': '/boxes/${entry.value.split(' ').first}',
          'put_by': fault == 'it stores another author'
              ? 'id-chief'
              : 'id-clerk',
        },
    ],
    _ => throw StateError('unknown table $table'),
  };

  /// Answers the queries of scenarios.
  Future<Object?> query(String sql) async {
    if (RegExp("'(\\S+)'::regclass").firstMatch(sql) case final match?) {
      return jsonEncode({
        'key': ['id'],
        'rows': _rows(match[1]!),
      });
    }
    final match = RegExp(
      "->'(\\w+)'.* from (\\S+) stored where .*E'(.*)'::jsonb",
    ).firstMatch(sql)!;
    final row = jsonDecode(match[3]!) as _Json;
    return jsonEncode([
      for (final stored in _rows(match[2]!))
        if (row.entries.every((e) => stored[e.key] == e.value))
          stored[match[1]],
    ]);
  }

  @override
  Future<Object?> state(String operation, _Json input) async => {
    'shelf.boxes': {...boxes},
    'shelf.items': {...items},
    'shelf.notes': [...notes],
  };

  CallResult _refuse(int status, String error) =>
      (status: status, body: {'hint': error});

  @override
  Future<CallResult> call(String? credentials, String rpc, _Json body) async {
    log.add('$credentials ${body['action'] ?? rpc}');
    if (rpc == 'list') {
      if ((body['what'] as String).length > 5) {
        throw StateError('unreachable');
      }
      if (body['what'] != 'boxes') {
        return _refuse(fault == 'another status' ? 400 : 414, 'too_long');
      }
      return (
        status: 200,
        body: {
          'labels': {
            for (final entry in boxes.entries)
              entry.value: '${entry.key} · box',
          },
        },
      );
    }
    if (credentials == null) return _refuse(401, 'sign_in');
    final input = body['input'] as _Json;
    if (body['action'] == 'add_box') {
      if (boxes.containsKey(input['code'])) return _refuse(409, 'used_code');
      final id = 'id${boxes.length}';
      boxes[input['code'] as String] = id;
      return (status: 200, body: {'navigate': '/boxes/$id'});
    }
    final box = input['box_id'] as String;
    final item = input['item_id'] as String;
    if (items[item] case final known?) {
      // A check that read before the other call wrote, with no unique index.
      if (fault == 'a duplicate at once is stored twice' && _racing) {
        items['$item again'] = known;
        return (status: 200, body: <String, dynamic>{});
      }
      return known == '$box ${input['other_id']}'
          ? (status: 200, body: <String, dynamic>{})
          : _refuse(409, 'used_code');
    }
    if (!boxes.containsValue(box)) {
      if (fault == 'it writes before it refuses') items['lost'] = box;
      return _refuse(404, fault == 'another error' ? 'full' : 'gone');
    }
    if (input['other_id'] == box) return _refuse(409, 'same_box');
    if (fault != 'nothing is full' &&
        items.values.any((known) => known.startsWith('$box '))) {
      return _refuse(409, 'full');
    }
    if (fault == 'it stores nothing') {
      return (status: 200, body: <String, dynamic>{});
    }
    if (fault == 'it also writes elsewhere') notes.add(item);
    if (fault == 'a row is added twice') items['$item again'] = 'id99 x';
    items[item] = fault == 'it stores another box'
        ? 'id99 ${input['other_id']}'
        : '$box ${input['other_id']}';

    return (status: 200, body: <String, dynamic>{});
  }
}

Future<Map<String, String>> _run(
  _Shelf shelf, [
  _Json? contract,
  bool race = false,
]) async {
  final failures = <String, String>{};
  for (final check in behaviourChecks(
    contract ?? _contract(),
    _options,
    actors: _Actor.values,
    named: (actor) => actor.name,
    driver: shelf,
    query: shelf.query,
    callerId: _callerId,
    race: race ? shelf.race : null,
  )) {
    try {
      await check.run();
    } on StateError catch (error) {
      failures[check.name] = error.message;
    }
  }
  return failures;
}

void main() {
  test('scenario layers preserve all distinct IDs and refuse duplicates', () {
    final saved = scenarioSnapshot(
      fixtures: {'saved': const FixtureSpec('status', input: {})},
      failures: {'status!gone': const FailureSpec()},
    );
    final overlay = scenarioSnapshot(
      fixtures: {'dart': const FixtureSpec('status', input: {})},
      failures: {'status!gone#dart': const FailureSpec()},
    );
    final merged = mergeScenarioLayers(saved, overlay);
    expect(merged['scenarios']['fixtures'].keys, ['saved', 'dart']);
    expect(merged['scenarios']['failures'].keys, [
      'status!gone',
      'status!gone#dart',
    ]);
    final withGroups = mergeScenarioLayers(
      saved,
      overlay,
      failures: {
        'status!gone#grouped': const FailureSpec(after: ['saved']),
      },
    );
    expect(
      withGroups['scenarios']['fixtures'],
      merged['scenarios']['fixtures'],
    );
    expect(withGroups['scenarios']['failures'].keys, [
      'status!gone',
      'status!gone#dart',
      'status!gone#grouped',
    ]);

    for (final (source, id, kind) in [
      (
        scenarioSnapshot(
          fixtures: {'saved': const FixtureSpec('status', input: {})},
          failures: {},
        ),
        'saved',
        'fixture',
      ),
      (
        scenarioSnapshot(
          fixtures: {},
          failures: {'status!gone': const FailureSpec()},
        ),
        'status!gone',
        'failure',
      ),
    ]) {
      expect(
        () => mergeScenarioLayers(saved, source),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            'Duplicate scenario $kind $id',
          ),
        ),
      );
    }
    for (final id in ['status!gone', 'status!gone#dart']) {
      expect(
        () => mergeScenarioLayers(
          saved,
          overlay,
          failures: {id: const FailureSpec()},
        ),
        throwsFormatException,
      );
    }
  });

  test('strict row changes account for each updated column', () {
    final actual = RowChanges.between(
      [
        {'id': 1, 'state': 'open', 'amount': 10, 'updated_at': null},
      ],
      [
        {'id': 1, 'state': 'closed', 'amount': 20, 'updated_at': 'now'},
      ],
      ['id'],
    );
    const expected = RowChanges(
      changed: [
        {'id': 1, 'state': 'closed'},
      ],
      alsoChanges: ['updated_at'],
    );
    expect(actual.differenceFrom(expected, 'app.orders'), isNull);
    expect(
      actual.differenceFrom(expected, 'app.orders', strictColumns: true),
      contains('[amount]'),
    );
    expect(
      actual.differenceFrom(
        const RowChanges(
          changed: [
            {'id': 1, 'state': 'closed', 'amount': 20},
          ],
          alsoChanges: ['updated_at'],
        ),
        'app.orders',
        strictColumns: true,
      ),
      isNull,
    );
  });

  test(
    'a Dart output resolver receives the completed fixture input and response',
    () async {
      final shelf = _Shelf();
      final contract = _contract((c) {
        c['scenarios']['fixtures']['box']['outputs']['id'] = {
          'resolve': 'boxId',
        };
      });
      final checks = behaviourChecks(
        contract,
        _options,
        actors: _Actor.values,
        named: (a) => a.name,
        driver: shelf,
        callerId: _callerId,
        query: shelf.query,
        resolvers: {
          'boxId': (input, response) async {
            final id = shelf.boxes[input['code']]!;
            expect(response, {'navigate': '/boxes/$id'});
            return id;
          },
        },
      );
      await checks
          .singleWhere((c) => c.name == 'submit.put: it can answer same_box')
          .run();
    },
  );

  test('resolvers are the ones that fixtures name', () {
    List<BehaviourCheck> checks(
      Map<String, FixtureOutput> resolvers, {
      bool named = true,
      bool callers = true,
    }) => behaviourChecks(
      _contract((c) {
        if (named) {
          c['scenarios']['fixtures']['box']['outputs']['id'] = {
            'resolve': 'boxId',
          };
        }
      }),
      _options,
      actors: _Actor.values,
      named: (a) => a.name,
      driver: _Shelf(),
      resolvers: resolvers,
      callerId: callers ? _callerId : null,
    );
    expect(() => checks({}), throwsFormatException);
    expect(
      () => checks({'boxId': (_, _) async => 'x'}, named: false),
      throwsFormatException,
    );
    expect(
      () => checks({'boxId': (_, _) async => 'x'}, callers: false),
      throwsFormatException,
    );
    expect(checks({'boxId': (_, _) async => 'x'}), isNotEmpty);
  });

  test('every failure gets a check, and traits get their fixtures', () async {
    final shelf = _Shelf();
    expect(await _run(shelf), isEmpty);
    final names = behaviourChecks(
      _contract(),
      _options,
      actors: _Actor.values,
      named: (actor) => actor.name,
      driver: shelf,
      callerId: _callerId,
      query: shelf.query,
    ).map((check) => check.name);
    expect(
      names,
      containsAll([
        'list: it can answer too_long',
        'submit.put: it can answer full',
        'submit.put: it can answer gone',
        'submit.put: it can answer same_box',
        'submit.put: it can answer gone#no_box',
        'submit.put: it can answer sign_in#nobody',
        'submit.put: item changes the rows it says, and no others',
        'submit.put: its item_id cannot be used for something else',
      ]),
    );
  });

  test('a fixture makes what it refers to, once for each check', () async {
    final shelf = _Shelf();
    final check =
        behaviourChecks(
          _contract(),
          _options,
          actors: _Actor.values,
          named: (actor) => actor.name,
          driver: shelf,
          callerId: _callerId,
          query: shelf.query,
        ).singleWhere(
          (check) => check.name == 'submit.put: it can answer same_box',
        );
    await check.run();
    expect(shelf.log, ['clerk add_box', 'clerk put']);
    await check.run();
    expect(shelf.boxes, hasLength(2));
  });

  test('another scope has its own records, and shares none', () async {
    final shelf = _Shelf();
    final contract = _contract((contract) {
      ((contract['scenarios'] as _Json)['failures'] as _Json)
        ..clear()
        ..['submit.put!full'] = {
          'after': ['item#other'],
          'input': {
            'box_id': {r'$ref': 'item#other.input.box_id'},
            'other_id': {r'$ref': 'box.route'},
          },
        };
    });
    final check = behaviourChecks(
      contract,
      _options,
      actors: _Actor.values,
      named: (actor) => actor.name,
      driver: shelf,
      callerId: _callerId,
      query: shelf.query,
    ).singleWhere((check) => check.name == 'submit.put: it can answer full');
    await check.run();
    expect(shelf.boxes, hasLength(2));
    expect(shelf.items, hasLength(1));
  });

  group('a fault fails its check:', () {
    for (final (fault, check, message) in [
      (
        'another error',
        'submit.put: it can answer gone',
        'answered 404 full instead of gone',
      ),
      (
        'another status',
        'list: it can answer too_long',
        'answered 400 too_long instead of 414',
      ),
      (
        'it writes before it refuses',
        'submit.put: it can answer gone',
        'changed something',
      ),
      ('nothing is full', 'submit.put: it can answer full', 'answered 200'),
      (
        'it also writes elsewhere',
        'submit.put: item changes the rows it says, and no others',
        'changed shelf.notes, which its fixture does not say',
      ),
      (
        'a row is added twice',
        'submit.put: item changes the rows it says, and no others',
        'added 2 rows in shelf.items instead of 1',
      ),
    ]) {
      test(fault, () async {
        final failures = await _run(_Shelf(fault));
        expect(failures, contains(check));
        expect(failures[check], contains(message));
      });
    }

    test('a duplicate at once is stored twice', () async {
      const once =
          'submit.put: item changes the rows it says once, when it arrives '
          'twice at once';
      final shelf = _Shelf();
      expect(await _run(shelf, null, true), isEmpty);
      // Each race holds the tables its fixture says it changes.
      expect(shelf.raced, [
        {'shelf.boxes'},
        {'shelf.items'},
      ]);
      // One after the other, the fault does not show.
      expect(
        await _run(_Shelf('a duplicate at once is stored twice')),
        isEmpty,
      );
      final failures = await _run(
        _Shelf('a duplicate at once is stored twice'),
        null,
        true,
      );
      expect(failures.keys, [once]);
      expect(
        failures[once],
        contains('added 2 rows in shelf.items instead of 1'),
      );
    });

    test('a refused replay at once needs one success and one refusal', () async {
      const once =
          'submit.add_box: box changes the rows it says once, when it arrives '
          'twice at once';
      final shelf = _Shelf();
      final checks = behaviourChecks(
        _contract(),
        _options,
        actors: _Actor.values,
        named: (actor) => actor.name,
        driver: shelf,
        query: shelf.query,
        callerId: _callerId,
        race: (tables, calls) async => [
          for (final _ in calls) (status: 200, body: <String, dynamic>{}),
        ],
      );
      await expectLater(
        checks.singleWhere((check) => check.name == once).run(),
        throwsA(
          isStateError.having(
            (error) => error.message,
            'message',
            contains(
              'answered 200 and 200 when it arrived twice at once, instead '
              'of one success and one refusal',
            ),
          ),
        ),
      );
    });

    for (final (fault, message) in [
      ('it stores another box', 'added no row in shelf.items like'),
      ('it stores another author', 'added no row in shelf.items like'),
      ('it stores nothing', 'added 0 rows in shelf.items instead of 1'),
    ]) {
      test(fault, () async {
        expect(
          (await _run(
            _Shelf(fault),
          ))['submit.put: item changes the rows it says, and no others'],
          contains(message),
        );
      });
    }

    test('nothing can read what is stored', () async {
      final check = behaviourChecks(
        _contract(),
        _options,
        actors: _Actor.values,
        named: (actor) => actor.name,
        driver: _Shelf(),
        callerId: _callerId,
      ).firstWhere((check) => check.name.contains('changes the rows'));
      await expectLater(
        check.run(),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('The scenarios need a query'),
          ),
        ),
      );
    });

    test('a fixture that leaves no row', () async {
      final contract = _contract((contract) {
        final fixtures = (contract['scenarios'] as _Json)['fixtures'] as _Json;
        (fixtures['box'] as _Json)['outputs']['id']['where'] = {'code': 'x'};
      });
      expect(
        (await _run(_Shelf(), contract))['submit.put: it can answer full'],
        'Fixture box finds 0 rows in shelf.boxes for id.',
      );
    });

    test('a fixture that does not succeed', () async {
      final contract = _contract((contract) {
        final fixtures = (contract['scenarios'] as _Json)['fixtures'] as _Json;
        (fixtures['box'] as _Json)['input'] = {'code': 'same'};
      });
      expect(
        (await _run(_Shelf(), contract))['submit.put: it can answer full'],
        'Fixture box got 409 {"hint":"used_code"} from submit.',
      );
    });
  });

  test('an error stays declared when nothing causes it any more', () {
    final contract = _contract((contract) {
      ((contract['scenarios'] as _Json)['failures'] as _Json).remove(
        'submit.put!same_box',
      );
    });
    expect(
      DbContract.fromJson(encodeSnapshot(contract), _options).declaredErrors,
      contains('submit.put!same_box'),
    );
    expect(
      contractGaps(contract, _options)['submit.put']!['scenarios'],
      'Nothing causes same_box.',
    );
  });

  test('a shared error counts once, whoever answers with it', () {
    final contract = DbContract.fromJson(encodeSnapshot(_contract()), _options);
    expect(contract.declaredErrors, contains('*!sign_in'));
    expect(
      contract.validateError('list', <String, dynamic>{}, 401, {
        'code': 'PT401',
        'message': 'Sign in',
        'hint': 'sign_in',
      }),
      '*!sign_in',
    );
    expect(
      contract.unexercised(['submit.put!full']),
      containsAll(['*!sign_in', 'submit.put!gone']),
    );
  });

  test('coverage names an error that nothing causes', () {
    Map<String, Map<String, String>> gaps(_Json contract) =>
        contractGaps(contract, _options);
    expect(
      gaps(_contract()).values.any((gap) => gap.containsKey('scenarios')),
      isFalse,
    );
    final contract = _contract((contract) {
      ((contract['operationErrors'] as _Json)['submit.put'] as List).add(
        'too_long',
      );
      final scenarios = contract['scenarios'] as _Json;
      (scenarios['fixtures'] as _Json).remove('item');
      (scenarios['failures'] as _Json).remove('submit.put!full');
    });
    expect(
      gaps(contract)['submit.put']!['scenarios'],
      'No fixture calls it. Nothing causes full, too_long.',
    );
    expect(
      gaps(
        _contract((contract) {
          (((contract['scenarios'] as _Json)['fixtures'] as _Json)['item']
                  as _Json)
              .remove('stored');
        }),
      )['submit.put']!['scenarios'],
      'Nothing says what it stores.',
    );
  });

  group('configuration mistakes are refused:', () {
    void fixture(_Json contract, String name, _Json config) =>
        ((contract['scenarios'] as _Json)['fixtures'] as _Json)[name] = config;
    _Json item(_Json contract) =>
        ((contract['scenarios'] as _Json)['fixtures'] as _Json)['item']
            as _Json;
    _Json failures(_Json contract) =>
        (contract['scenarios'] as _Json)['failures'] as _Json;
    for (final (name, change, message)
        in <(String, void Function(_Json), String)>[
          (
            'an unknown section',
            (c) => (c['scenarios'] as _Json)['setup'] = 'select 1',
            'Unknown scenarios setup',
          ),
          (
            'an unknown operation',
            (c) => item(c)['operation'] = 'submit.drop',
            'unknown operation submit.drop',
          ),
          (
            'a failure of an unknown operation',
            (c) => failures(c)['submit.drop!gone'] = <String, dynamic>{},
            'unknown operation submit.drop',
          ),
          (
            'an undeclared error',
            (c) => failures(c)['submit.put!lost'] = <String, dynamic>{},
            'undeclared error',
          ),
          (
            'an unknown fixture',
            (c) => item(c)['input']['box_id'] = {r'$ref': 'crate.id'},
            'unknown fixture crate',
          ),
          (
            'an unknown output',
            (c) => item(c)['input']['box_id'] = {r'$ref': 'box.key'},
            'unknown box.key',
          ),
          (
            'an unknown input',
            (c) => item(c)['input']['box_id'] = {r'$ref': 'box.input.key'},
            'unknown box.input.key',
          ),
          (
            'a malformed reference',
            (c) => item(c)['input']['box_id'] = {r'$ref': 'box'},
            'Unsupported reference box',
          ),
          (
            'an unknown template',
            (c) => item(c)['input']['box_id'] = {r'$sql': 'select 1'},
            r'unsupported template $sql',
          ),
          (
            'a fixture after an unknown one',
            (c) => failures(c)['submit.put!full']['after'] = ['crate'],
            'unknown fixture crate',
          ),

          (
            'a fixture that needs itself',
            (c) => item(c)['input']['box_id'] = {r'$ref': 'item.input.item_id'},
            'needs itself',
          ),
          (
            'an output that needs its own reader',
            (c) => fixture(c, 'box', {
              'operation': 'submit.add_box',
              'input': {'code': 'x'},
              'outputs': {
                for (final name in ['id', 'route'])
                  name: {
                    'table': 'shelf.boxes',
                    'where': {
                      'code': {r'$ref': 'item.input.item_id'},
                    },
                    'column': 'id',
                  },
              },
            }),
            'needs itself',
          ),
          (
            'a caller in an input',
            (c) => item(c)['input']['other_id'] = {r'$caller': true},
            r'has an unsupported template $caller',
          ),
          (
            'joined text that is not a list',
            (c) => item(c)['input']['other_id'] = {r'$concat': 'x'},
            r'has an unsupported template $concat',
          ),
          (
            'a field that its operation does not have',
            (c) => item(c)['input']['item'] = 'x',
            'Fixture item has no field item in submit.put',
          ),
          (
            'a field that an RPC does not have',
            (c) => failures(c)['list!too_long']['input']['which'] = 'x',
            'has no field which in list',
          ),
          (
            'a fixture without a required field',
            (c) => c['actions']['put']['schema']['required'] = ['other_id'],
            'Fixture item needs other_id of submit.put',
          ),
          (
            'a value that its operation refuses',
            (c) => item(c)['input']['other_id'] = 3,
            'has a other_id that submit.put refuses',
          ),
          (
            'another value for a field that does not exist',
            (c) => item(c)['vary'] = {'other': 'x'},
            'has no field other in submit.put',
          ),
          (
            'a stored column that its table does not have',
            (c) => c['tables'] = {
              'shelf.items': {
                'key': ['id'],
                'columns': [
                  {'name': 'id'},
                  {'name': 'box'},
                ],
              },
            },
            'Fixture item has no column put_by in shelf.items',
          ),
          (
            'an output column that its table does not have',
            (c) => c['tables'] = {
              'shelf.boxes': {
                'key': ['id'],
                'columns': [
                  {'name': 'code'},
                  {'name': 'route'},
                ],
              },
            },
            'Fixture box has no column id in shelf.boxes',
          ),
          (
            'an unknown actor',
            (c) => failures(c)['submit.put!full']['actor'] = 'visitor',
            'unknown actor',
          ),
          (
            'a malformed failure',
            (c) => failures(c)['submit.put'] = <String, dynamic>{},
            'Unsupported failure submit.put',
          ),
          (
            'a table that is not a name',
            (c) => item(c)['stored'] = {'items; drop table x': <Object>[]},
            'unsupported table',
          ),
          (
            'an unknown stored input',
            (c) =>
                item(c)['stored']['shelf.items'][0]['id'] = {r'$input': 'key'},
            'stores an unknown input key',
          ),
          (
            'an unknown stored output',
            (c) =>
                item(c)['stored']['shelf.items'][0]['id'] = {r'$output': 'id'},
            'stores an unknown output id',
          ),
          (
            'an input that is left out of a fixture',
            (c) => item(c)['input']['box_id'] = {r'$omit': true},
            r'unsupported template $omit',
          ),
          (
            'an output that names no column',
            (c) => fixture(c, 'box', {
              'operation': 'submit.add_box',
              'input': {'code': 'x'},
              'outputs': {
                for (final name in ['id', 'route'])
                  name: {'table': 'shelf.boxes', 'where': <String, dynamic>{}},
              },
            }),
            'unsupported output',
          ),
          (
            'an output of something that is not a table',
            (c) => fixture(c, 'box', {
              'operation': 'submit.add_box',
              'input': {'code': 'x'},
              'outputs': {
                for (final name in ['id', 'route'])
                  name: {
                    'table': 'boxes; drop table x',
                    'where': <String, dynamic>{},
                    'column': 'id',
                  },
              },
            }),
            'unsupported output',
          ),
          (
            'a template where a call is varied',
            (c) => item(c)['vary'] = {
              'other_id': {r'$uuid': true},
            },
            'varies its input with a template',
          ),
        ]) {
      test(name, () {
        expect(
          () => readScenarios(_contract(change), _options),
          throwsA(
            isA<FormatException>().having(
              (error) => error.message,
              'message',
              contains(message),
            ),
          ),
        );
      });
    }
  });

  test('schemas come from several producers with names of their own', () {
    _Json schemas(String name) => {
      'schemas': {
        name: {'type': 'string'},
      },
    };
    expect(
      (mergeSnapshot([schemas('A'), schemas('B')])['schemas'] as _Json).keys,
      ['A', 'B'],
    );
    expect(
      () => mergeSnapshot([schemas('A'), schemas('A')]),
      throwsFormatException,
    );
  });

  group('failure sites', () {
    final sites = readFailureSites(
      jsonEncode([
        {'function': 'shelf.put', 'line': 4, 'error': 'gone'},
        {'function': 'shelf.put', 'line': 9, 'error': 'full'},
        {'function': 'shelf.put', 'line': 12, 'error': 'full'},
      ]),
    );
    _Json refusal(int line) => {
      'details':
          'PL/pgSQL function ui.fail(text,text) line 8 at GET DIAGNOSTICS\n'
          "SQL statement \"SELECT ui.fail('full')\"\n"
          'PL/pgSQL function shelf.put(jsonb,uuid) line $line at PERFORM\n'
          'PL/pgSQL function api.submit(text,jsonb) line 20 at RETURN',
    };

    test('come from the details of a traced refusal', () {
      expect(failureSiteOf(refusal(9), 'ui.fail'), 'shelf.put line 9');
      for (final body in [
        null,
        'text',
        <String, dynamic>{},
        {'details': null},
        {'details': 'something else'},
      ]) {
        expect(failureSiteOf(body, 'ui.fail'), isNull);
      }
    });

    test('are unreached until each was, or has a reason', () {
      const reached = {'shelf.put line 4', 'shelf.put line 9'};
      expect(unreachedFailures(sites, reached), ['shelf.put line 12: full']);
      expect(
        unreachedFailures(
          sites,
          reached,
          accepted: {'shelf.put: full': 'A race.'},
        ),
        isEmpty,
      );
      expect(
        unreachedFailures(
          sites,
          reached,
          accepted: {'shelf.put: full': ' ', 'shelf.put: gone': 'Once.'},
        ),
        [
          'shelf.put: full needs a reason',
          'shelf.put: gone is accepted, and was reached or is gone',
        ],
      );
      expect(
        unreachedFailures(sites, {...reached, 'shelf.put line 12'}),
        isEmpty,
      );
    });

    test('have to name their error', () {
      expect(
        () => readFailureSites([
          {'function': 'shelf.put', 'line': 4, 'error': null},
        ]),
        throwsFormatException,
      );
      for (final name in ['fail', 'ui.fail()', 'ui.fail; drop table x']) {
        expect(() => failureSitesSql(name), throwsFormatException);
        expect(() => traceFailuresSql(name), throwsFormatException);
      }
    });
  });

  group('row changes', () {
    RowChanges between(
      List<_Json> before,
      List<_Json> after, [
      List<String> key = const ['id'],
    ]) => RowChanges.between(before, after, key);
    const customer = {'id': 1, 'kind': 'Customer'};
    const supplier = {'id': 2, 'kind': 'Supplier'};

    test('an older row does not stand in for a wrong new one', () {
      final changes = between([customer], [customer, supplier]);
      expect(changes.added, [supplier]);
      expect(
        changes.differenceFrom(
          const RowChanges(
            added: [
              {'kind': 'Customer'},
            ],
          ),
          'shop.parties',
        ),
        'added no row in shop.parties like {"kind":"Customer"}',
      );
      expect(
        changes.differenceFrom(
          const RowChanges(
            added: [
              {'kind': 'Supplier'},
            ],
          ),
          'shop.parties',
        ),
        isNull,
      );
    });

    test('tell a changed row from a new one by its key', () {
      final changes = between(
        [customer, supplier],
        [
          {'kind': 'Supplier', 'id': 1},
          {'id': 3, 'kind': 'Customer'},
        ],
      );
      expect(changes.changed, [
        {'id': 1, 'kind': 'Supplier'},
      ]);
      expect(changes.added, [
        {'id': 3, 'kind': 'Customer'},
      ]);
      expect(changes.removed, [supplier]);
      expect(
        changes.differenceFrom(
          RowChanges.fromJson({
            'changed': [
              {'id': 1},
            ],
            'added': [
              {'kind': 'Customer'},
            ],
          }, 'Fixture'),
          'shop.parties',
        ),
        'removed 1 rows in shop.parties instead of 0',
      );
    });

    test('without a key, compare whole rows as often as they are there', () {
      const note = {'text': 'a'};
      expect(between([note], [note, note], []).added, [note]);
      expect(between([note, note], [note], []).removed, [note]);
      final changed = between(
        [note],
        [
          {'text': 'b'},
        ],
        [],
      );
      expect((changed.added.length, changed.removed.length), (1, 1));
    });

    test('give each wanted row a found one of its own', () {
      final changes = between([], [
        {'id': 1, 'a': 1, 'b': 1},
        {'id': 2, 'a': 1, 'b': 2},
      ]);
      String? difference(List<_Json> added) =>
          changes.differenceFrom(RowChanges(added: added), 't.t');
      expect(
        difference([
          {'a': 1},
          {'b': 1},
        ]),
        isNull,
      );
      expect(
        difference([
          {'b': 1},
          {'b': 1},
        ]),
        isNotNull,
      );
    });

    test('are unchanged when a row reads the same in another order', () {
      final changes = between(
        [
          {
            'id': 1,
            'data': {
              'a': [1, 2],
              'b': null,
            },
          },
        ],
        [
          {
            'data': {
              'b': null,
              'a': [1, 2],
            },
            'id': 1,
          },
        ],
      );
      expect(changes.byKind.values.expand((rows) => rows), isEmpty);
    });

    test('refuse other shapes', () {
      for (final json in [
        {'moved': <Object>[]},
        {'added': 1},
        [1],
      ]) {
        expect(
          () => RowChanges.fromJson(json, 'Fixture'),
          throwsFormatException,
        );
      }
    });
  });

  test('each fixture that says what it changes gets a check', () async {
    final contract = _contract((contract) {
      ((contract['scenarios'] as _Json)['fixtures'] as _Json)['another_box'] = {
        'operation': 'submit.add_box',
        'input': {
          'code': {r'$unique': 'C'},
        },
        'stored': {
          'shelf.boxes': [
            {'code': 'wrong'},
          ],
        },
      };
    });
    final failures = await _run(_Shelf(), contract);
    expect(failures, {
      'submit.add_box: another_box changes the rows it says, and no others':
          'submit.add_box added no row in shelf.boxes like {"code":"wrong"}.',
    });
  });

  test('actors and role schemas follow from the database', () {
    final merged = mergeSnapshot([
      {
        'databaseRoles': ['finance', 'viewer'],
      },
      {
        'anonymousActor': 'anonymous',
        'schemas': {
          'SignIn': {
            'type': 'object',
            'properties': {
              'role': {r'$databaseRoles': true},
            },
          },
        },
      },
    ]);
    expect(merged['actors'], ['anonymous', 'finance', 'viewer']);
    expect(merged.containsKey('anonymousActor'), isFalse);
    expect((merged['schemas'] as _Json)['SignIn']['properties']['role'], {
      'type': 'string',
      'enum': ['finance', 'viewer'],
    });
    for (final sections in [
      [
        {'anonymousActor': 'anonymous'},
      ],
      [
        {
          'databaseRoles': ['viewer'],
          'anonymousActor': 'anonymous',
          'actors': ['viewer'],
        },
      ],
    ]) {
      expect(() => mergeSnapshot(sections), throwsFormatException);
    }
  });

  test('several contracts share one call class', () async {
    final settings = ContractOptions.fromJson({
      'schema': 'shelf',
      'callerRole': 'web',
      'typedCalls': true,
      'callImport': 'package:shop/rpc_call.dart',
    });
    final source = generateDartContract({
      ..._contract(),
      'responses': {'list': 'Boxes'},
      'schemas': {
        'Boxes': {'type': 'object'},
      },
    }, settings);
    expect(source, startsWith('// Generated by'));
    expect(source, contains("import 'package:shop/rpc_call.dart';"));
    expect(source, contains("export 'package:shop/rpc_call.dart';"));
    expect(source, isNot(contains('final class RpcCall<T>')));
    expect(
      rpcCallSource,
      allOf(contains('final class RpcCall<T>'), isNot(contains('import'))),
    );
    expect(
      () => generateDartContract(
        _contract(),
        ContractOptions.fromJson({
          'schema': 'shelf',
          'callerRole': 'web',
          'callImport': 'package:shop/rpc_call.dart',
        }),
      ),
      throwsFormatException,
    );
  });

  test('the adapters refuse names that are not names', () {
    for (final name in ['a; drop table b', "a'b", 'a b']) {
      expect(
        () => scenarioSnapshotSql(fixtures: name, failures: 'ui.failures'),
        throwsFormatException,
      );
      expect(
        () => scenarioSnapshotSql(fixtures: 'ui.fixtures', failures: name),
        throwsFormatException,
      );
      expect(() => nodeSnapshotSql(name), throwsFormatException);
    }
  });
}
