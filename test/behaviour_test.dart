import 'dart:convert';

import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:test/test.dart';

const _options = ContractOptions(
  schema: 'shop',
  callerRole: 'web',
  errors: ErrorOptions(enumName: 'ShopError'),
);

Map<String, dynamic> _rpc(
  String name,
  List<String> parameters, {
  String volatility = 'v',
}) => {
  'name': name,
  'kind': 'f',
  'effectiveExecute': {'web': true},
  'returns': 'jsonb',
  'volatility': volatility,
  'parameters': [
    for (final parameter in parameters)
      {'name': parameter, 'type': 'text', 'required': false},
  ],
};

Map<String, dynamic> _contract([
  void Function(Map<String, dynamic> contract)? change,
]) {
  final contract = jsonDecode(
    jsonEncode({
      'version': 1,
      'rpcs': {
        'pay': _rpc('pay', ['key', 'amount']),
        'confirm': _rpc('confirm', ['draft', 'token']),
        'read': _rpc('read', [], volatility: 's'),
      },
      'actors': ['anonymous', 'viewer', 'clerk'],
      'errors': {
        'used_key': {'status': 409},
        'stale': {'status': 409},
        'gone': {'status': 404},
      },
      'operationErrors': {
        'pay': ['used_key'],
        'confirm': ['stale', 'gone'],
      },
      'traits': {
        'pay': {
          'roles': ['clerk'],
          'idempotent': {'key': 'key', 'conflict': 'used_key'},
        },
        'confirm': {
          'roles': ['clerk'],
          'idempotent': {'replay': 'refused', 'error': 'gone'},
          'confirms': {'token': 'token', 'error': 'stale'},
        },
        'read': {
          'roles': ['viewer', 'clerk'],
        },
      },
    }),
  ) as Map<String, dynamic>;
  change?.call(contract);
  return contract;
}

enum _Actor { anonymous, viewer, clerk }

/// A small API that can have one fault.
class _Shop implements BehaviourDriver<_Actor> {
  _Shop([this.fault]);

  final String? fault;
  final payments = <String, String>{};
  final drafts = <String, int>{};
  var confirmed = 0;
  var _next = 0;

  String fresh() => 'id${_next++}';
  String token(String draft) => 'token${drafts[draft]}';

  @override
  Future<Object?> state(String operation, Map<String, dynamic> input) async => {
    'payments': payments,
    'confirmed': confirmed,
  };

  CallResult _refuse(int status, String error) =>
      (status: status, body: {'hint': error});

  @override
  Future<String?> credentials(_Actor actor) async => switch (actor) {
    _Actor.anonymous => fault == 'anonymous has credentials' ? 'x' : null,
    _Actor.viewer => switch (fault) {
      'a viewer has no credentials' => null,
      'a viewer borrows credentials' => 'clerk',
      'the credentials of a viewer expired' => 'expired',
      _ => 'viewer',
    },
    _Actor.clerk => 'clerk',
  };

  @override
  Future<CallResult> call(
    String? credentials,
    String rpc,
    Map<String, dynamic> body,
  ) async {
    const ok = (status: 200, body: <String, dynamic>{});
    final actor = credentials;
    if (actor != 'viewer' && actor != 'clerk') return _refuse(401, 'sign_in');
    if (rpc == 'read') return ok;
    if (actor == 'viewer') {
      if (fault == 'a viewer writes') confirmed++;
      if (fault != 'a viewer may call') return _refuse(403, 'read_only');
    }
    if (fault == 'a clerk is refused') return _refuse(403, 'read_only');
    if (fault == 'it crashes') return _refuse(500, 'crash');
    final key = body['key'] as String?;
    if (rpc == 'pay') {
      final amount = body['amount'] as String;
      if (payments[key] case final known?) {
        if (known != amount && fault != 'a key is used again') {
          return _refuse(409, fault == 'another error' ? 'stale' : 'used_key');
        }
        if (fault == 'a repeat pays again') payments['$key again'] = amount;
        if (fault == 'a repeat is refused') return _refuse(409, 'used_key');
        if (fault == 'a repeat answers differently' && known == amount) {
          return (status: 200, body: {'replayed': true});
        }
        if (known != amount) payments[key!] = amount;
        return ok;
      }
      payments[key!] = amount;
      return ok;
    }
    final draft = body['draft'] as String;
    if (!drafts.containsKey(draft)) return _refuse(404, 'gone');
    final given = body['token'];
    final current = given == token(draft);
    if (!current &&
        !(fault == 'a stale preview is confirmed' &&
            given != null &&
            given != 'token${drafts[draft]! + 100}' &&
            _isOld(draft, given)) &&
        !(fault == 'no token is needed' && given == null) &&
        !(fault == 'any token is accepted' &&
            given != null &&
            !_isOld(draft, given))) {
      return _refuse(409, 'stale');
    }
    confirmed++;
    if (fault != 'a repeat confirms again') drafts.remove(draft);
    return ok;
  }

  bool _isOld(String draft, Object? given) => [
    for (var version = 1; version < drafts[draft]!; version++) 'token$version',
  ].contains(given);

  Map<String, BehaviourFixture> get fixtures => {
    'pay': BehaviourFixture(
      () async => {'key': fresh(), 'amount': '10'},
      vary: (input) => {...input, 'amount': '20'},
    ),
    'confirm': BehaviourFixture(
      () async {
        final draft = fresh();
        drafts[draft] = 1;
        return {'draft': draft, 'token': token(draft)};
      },
      outdate: (input) async =>
          drafts[input['draft'] as String] = drafts[input['draft']]! + 1,
    ),
    'read': BehaviourFixture(() async => {}),
  };
}

/// Signs in for every call, which writes a session.
class _SigningInShop extends _Shop {
  _SigningInShop([super.fault]);

  var sessions = 0;

  @override
  Future<Object?> state(String operation, Map<String, dynamic> input) async => {
    ...await super.state(operation, input) as Map,
    'sessions': sessions,
  };

  @override
  Future<String?> credentials(_Actor actor) {
    if (actor != _Actor.anonymous) sessions++;
    return super.credentials(actor);
  }
}

Future<Map<String, String>> _failures(
  _Shop shop, {
  Map<String, dynamic>? contract,
  Map<String, BehaviourFixture>? fixtures,
}) async {
  final failures = <String, String>{};
  for (final check in behaviourChecks(
    contract ?? _contract(),
    _options,
    actors: _Actor.values,
    named: (actor) => actor.name,
    driver: shop,
    fixtures: fixtures ?? shop.fixtures,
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
  test(
    'every trait has its checks, and an API that keeps them passes',
    () async {
      final shop = _Shop();
      expect(
        behaviourChecks(
          _contract(),
          _options,
          actors: _Actor.values,
          named: (actor) => actor.name,
          driver: shop,
          fixtures: shop.fixtures,
        ).map((check) => check.name),
        [
          'confirm: anonymous is refused',
          'confirm: viewer is refused',
          'confirm: clerk may call it',
          'confirm: repeating it changes nothing',
          'confirm: it accepts what the caller has seen',
          'confirm: it refuses a preview that is no longer current',
          'confirm: it needs the token of that preview',
          'pay: anonymous is refused',
          'pay: viewer is refused',
          'pay: clerk may call it',
          'pay: repeating it changes nothing',
          'pay: its key cannot be used for something else',
          'read: anonymous is refused',
          'read: viewer may call it',
          'read: clerk may call it',
        ],
      );
      expect(await _failures(shop), isEmpty);
    },
  );

  test('an identical replay also answers the same', () async {
    Map<String, dynamic> identical() => _contract(
      (c) => c['traits']['pay']['idempotent']['replay'] = 'identical',
    );
    expect(await _failures(_Shop(), contract: identical()), isEmpty);
    // An accepted replay may answer differently.
    expect(await _failures(_Shop('a repeat answers differently')), isEmpty);
    expect(
      await _failures(
        _Shop('a repeat answers differently'),
        contract: identical(),
      ),
      {
        'pay: repeating it changes nothing':
            'pay answered 200 {"replayed":true} when it was repeated, after '
            '200 {}.',
      },
    );
  });

  test('afterCheck runs after each check that passes', () async {
    final after = <String>[];
    List<BehaviourCheck> checks(_Shop shop) => behaviourChecks(
      _contract(),
      _options,
      actors: _Actor.values,
      named: (actor) => actor.name,
      driver: shop,
      fixtures: shop.fixtures,
      afterCheck: (check) async {
        after.add(check.name);
        if (check.name == 'read: clerk may call it') {
          throw StateError('the ledger does not balance');
        }
      },
    );
    final passing = checks(_Shop());
    final failures = <String, String>{};
    for (final check in passing) {
      try {
        await check.run();
      } on StateError catch (error) {
        failures[check.name] = error.message;
      }
    }
    expect(after, passing.map((check) => check.name));
    expect(failures, {
      'read: clerk may call it': 'the ledger does not balance',
    });

    after.clear();
    final failing = checks(_Shop('a repeat pays again'));
    for (final check in failing) {
      try {
        await check.run();
      } on StateError {
        // Reported by the check itself.
      }
    }
    expect(after, isNot(contains('pay: repeating it changes nothing')));
    expect(after, hasLength(failing.length - 1));
  });

  test('prepared variations close over the input of their own check', () async {
    final shop = _Shop();
    final keys = <String>[];
    final drafts = <String>[];
    final varied = <String>[];
    final outdated = <String>[];
    final checks = behaviourChecks(
      _contract(),
      _options,
      actors: _Actor.values,
      named: (actor) => actor.name,
      driver: shop,
      fixtures: {
        ...shop.fixtures,
        'pay': BehaviourFixture.prepare(() async {
          final key = shop.fresh();
          keys.add(key);
          return PreparedBehaviourFixture(
            {'key': key, 'amount': '10'},
            vary: () {
              varied.add(key);
              return {'key': key, 'amount': '20'};
            },
          );
        }),
        'confirm': BehaviourFixture.prepare(() async {
          final draft = shop.fresh();
          drafts.add(draft);
          shop.drafts[draft] = 1;
          return PreparedBehaviourFixture(
            {'draft': draft, 'token': shop.token(draft)},
            outdate: () async {
              outdated.add(draft);
              shop.drafts[draft] = 2;
            },
          );
        }),
      },
    );
    expect(keys, isEmpty);
    expect(drafts, isEmpty);
    final retry = checks.singleWhere(
      (check) => check.name.startsWith('pay: its key'),
    );
    final stale = checks.singleWhere(
      (check) => check.name.contains('no longer current'),
    );
    for (final check in [...checks, retry, stale]) {
      await check.run();
    }
    expect(keys.toSet(), hasLength(6));
    expect(drafts.toSet(), hasLength(8));
    expect(varied, [keys[4], keys[5]]);
    expect(outdated, [drafts[5], drafts[7]]);
  });

  group('a fault fails its check:', () {
    for (final (fault, checks) in [
      (
        'a viewer may call',
        ['confirm: viewer is refused', 'pay: viewer is refused'],
      ),
      (
        'a viewer writes',
        ['confirm: viewer is refused', 'pay: viewer is refused'],
      ),
      ('a repeat pays again', ['pay: repeating it changes nothing']),
      ('a repeat is refused', ['pay: repeating it changes nothing']),
      (
        'a key is used again',
        ['pay: its key cannot be used for something else'],
      ),
      ('another error', ['pay: its key cannot be used for something else']),
      ('a repeat confirms again', ['confirm: repeating it changes nothing']),
      (
        'a stale preview is confirmed',
        ['confirm: it refuses a preview that is no longer current'],
      ),
      ('no token is needed', ['confirm: it needs the token of that preview']),
      (
        'any token is accepted',
        ['confirm: it needs the token of that preview'],
      ),
    ]) {
      test(fault, () async {
        expect((await _failures(_Shop(fault))).keys, checks);
      });
    }

    test('a clerk is refused', () async {
      expect(
        (await _failures(_Shop('a clerk is refused'))).keys,
        containsAll(['confirm: clerk may call it', 'pay: clerk may call it']),
      );
    });

    for (final (fault, message) in [
      ('a viewer has no credentials', 'has no credentials for viewer'),
      ('a viewer borrows credentials', 'same credentials for viewer and clerk'),
      (
        'the credentials of a viewer expired',
        'did not accept the credentials of viewer',
      ),
      ('anonymous has credentials', 'should have no credentials for anonymous'),
    ]) {
      // Each of these would otherwise look like a refusal.
      test(fault, () async {
        final failures = await _failures(_Shop(fault));
        final actor = fault.startsWith('anonymous') ? 'anonymous' : 'viewer';
        expect(failures['pay: $actor is refused'], contains(message));
        expect(failures['confirm: $actor is refused'], contains(message));
      });
    }

    test('a viewer writes, also when signing in does', () async {
      expect(await _failures(_SigningInShop()), isEmpty);
      expect(
        (await _failures(_SigningInShop('a viewer writes'))).keys,
        containsAll(['pay: viewer is refused', 'confirm: viewer is refused']),
      );
    });

    test('it crashes', () async {
      final failures = await _failures(_Shop('it crashes'));
      expect(
        failures['pay: clerk may call it'],
        contains('answered 500 crash'),
      );
      // A crash is not a refusal either.
      expect(failures, contains('confirm: it needs the token of that preview'));
    });
  });

  test('the checks need every actor of the contract', () {
    for (final actors in [
      [_Actor.anonymous, _Actor.viewer],
      [..._Actor.values, _Actor.clerk],
    ]) {
      expect(
        () => behaviourChecks(
          _contract(),
          _options,
          actors: actors,
          named: (actor) => actor.name,
          driver: _Shop(),
          fixtures: _Shop().fixtures,
        ),
        throwsFormatException,
      );
    }
  });

  group('roles of the database', () {
    Map<String, dynamic> declared(
      List<Object?>? roles, [
      List<String>? values,
    ]) => _contract((c) {
      c['databaseRoles'] = roles;
      c['responses'] = {'read': 'Session'};
      c['schemas'] = {
        'Session': {
          'type': 'object',
          'required': ['role'],
          'properties': {
            'role': {r'$ref': '#/definitions/ShopRole'},
          },
          'definitions': {
            'ShopRole': {
              'type': 'string',
              'enum': values ?? ['viewer', 'clerk'],
            },
          },
        },
      };
      c['roleFields'] = ['Session.role'];
    });

    test('match the actors beside the one without a role', () {
      const options = ContractOptions(
        schema: 'shop',
        callerRole: 'web',
        errors: ErrorOptions(enumName: 'ShopError'),
        actorEnum: 'ShopActor',
      );
      final generated = generateDartContract(
        declared(['clerk', 'viewer']),
        options,
      );
      expect(
        generated,
        contains('enum ShopActor {\n  anonymous, viewer, clerk;'),
      );
      expect(generated, contains('enum ShopRole {\n  viewer, clerk;'));
    });

    test('are found through references, as in the response', () {
      for (final reference in ['definitions', r'$defs']) {
        final contract = declared(['clerk', 'viewer']);
        final session = contract['schemas']['Session'] as Map<String, dynamic>;
        session[reference] = {
          'ShopRole': session.remove('definitions')['ShopRole'],
          'alias': {r'$ref': '#/$reference/a~1b~0c'},
          'a/b~c': {r'$ref': '#/$reference/ShopRole'},
        };
        session['properties']['role'] = {r'$ref': '#/$reference/alias'};
        expect(
          generateDartContract(contract, _options),
          contains('final ShopRole role;'),
        );
      }
    });

    for (final (name, contract, message) in [
      (
        'a field that only refers to itself',
        _contract((c) {
          c.addAll(declared(['clerk', 'viewer']));
          c['schemas']['Session']['definitions']['ShopRole'] = {
            r'$ref': '#/definitions/ShopRole',
          };
        }),
        'no listed values',
      ),
      (
        'a constraint that cannot be read',
        _contract((c) {
          c['databaseRoles'] = {
            'unsupported': ["CHECK ((role <> 'x'::text))"],
          };
        }),
        "cannot be read from CHECK ((role <> 'x'::text))",
      ),
      (
        'a role nobody tests',
        declared(['auditor', 'clerk', 'viewer']),
        'No actor is declared for role auditor',
      ),
      ('two actors without a role', declared(['clerk']), 'anonymous, viewer'),
      (
        'a response with other roles',
        declared(['clerk', 'viewer'], ['viewer', 'owner']),
        'Session.role allows viewer, owner, and the database clerk, viewer',
      ),
      ('no roles at all', declared(null), 'publishes no roles'),
    ]) {
      test('refuse $name', () {
        expect(
          () => generateDartContract(contract, _options),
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

  group('a missing fixture fails:', () {
    Future<Map<String, String>> without(
      String operation,
      BehaviourFixture? Function(BehaviourFixture) change,
    ) async {
      final shop = _Shop();
      final fixtures = {...shop.fixtures};
      final changed = change(fixtures[operation]!);
      changed == null
          ? fixtures.remove(operation)
          : fixtures[operation] = changed;
      return _failures(shop, fixtures: fixtures);
    }

    test('all of it', () async {
      expect(await without('read', (_) => null), hasLength(3));
    });
    test('the varied input', () async {
      final failures = await without('pay', (f) => BehaviourFixture(f.input));
      expect(failures.values.single, contains('varies its input'));
    });
    test('a varied input that is the same', () async {
      final failures = await without(
        'pay',
        (f) => BehaviourFixture(f.input, vary: (input) => {...input}),
      );
      expect(failures.values.single, contains('changes something else'));
    });
    test('the key of a repeated call', () async {
      for (final input in [
        {'amount': '10'},
        {'key': null, 'amount': '10'},
      ]) {
        final shop = _Shop();
        final check = behaviourChecks(
          _contract(),
          _options,
          actors: _Actor.values,
          named: (actor) => actor.name,
          driver: shop,
          fixtures: {
            ...shop.fixtures,
            'pay': BehaviourFixture(
              () async => input,
              vary: (input) => {...input, 'amount': '20'},
            ),
          },
        ).singleWhere((check) => check.name.contains('pay: its key'));
        await expectLater(
          check.run(),
          throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'message',
              contains('needs a fixture with key'),
            ),
          ),
        );
      }
    });
    test('the change that outdates a preview', () async {
      final failures = await without(
        'confirm',
        (f) => BehaviourFixture(f.input),
      );
      expect(failures.values.single, contains('outdates its input'));
    });
    test('a fixture nobody asked for', () {
      final shop = _Shop();
      expect(
        () => _failures(
          shop,
          fixtures: {...shop.fixtures, 'other': shop.fixtures['read']!},
        ),
        throwsFormatException,
      );
    });
  });

  group('declarations are refused:', () {
    for (final (name, change, message)
        in <(String, void Function(Map<String, dynamic>), String)>[
          (
            'an unknown operation',
            (c) => c['traits']['fly'] = {
              'roles': ['clerk'],
            },
            'unknown operation fly',
          ),
          (
            'an unknown actor',
            (c) => c['traits']['read']['roles'] = ['ghost'],
            'Unknown actor ghost',
          ),
          (
            'no role at all',
            (c) => c['traits']['read']['roles'] = <String>[],
            'at least one role',
          ),
          (
            'an unknown trait',
            (c) => c['traits']['read']['fast'] = true,
            'Unknown trait fast',
          ),
          (
            'an unknown setting',
            (c) => c['traits']['pay']['idempotent']['kye'] = 'key',
            'Unknown setting kye',
          ),
          (
            'an unknown replay',
            (c) => c['traits']['pay']['idempotent']['replay'] = 'maybe',
            'Unknown replay',
          ),
          (
            'an error of another operation',
            (c) => c['traits']['pay']['idempotent']['conflict'] = 'stale',
            'does not declare the error stale',
          ),
          (
            'a key that is no argument',
            (c) => c['traits']['pay']['idempotent']['key'] = 'typo',
            'pay has no input typo',
          ),
          (
            'a token that is no argument',
            (c) => c['traits']['confirm']['confirms']['token'] = 'typo',
            'confirm has no input typo',
          ),
          (
            'an enum of no errors',
            (c) => c
              ..remove('errors')
              ..remove('operationErrors')
              ..remove('traits'),
            'No errors are declared',
          ),
          (
            'a preview without a token',
            (c) => c['traits']['confirm']['confirms'] = {'error': 'stale'},
            'needs a token',
          ),
        ]) {
      test(name, () {
        expect(
          () => generateDartContract(_contract(change), _options),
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

  test(
    'coverage asks who may call it, and whether a write can be repeated',
    () {
      Map<String, String>? traitGaps(
        void Function(Map<String, dynamic>) change,
      ) => contractGaps(_contract(change), _options).map(
        (id, gaps) => MapEntry(id, gaps['traits'] ?? ''),
      )..removeWhere((_, gap) => gap.isEmpty);
      expect(traitGaps((c) {}), isEmpty);
      expect(traitGaps((c) => c['traits'].remove('read')), {
        'read': 'Nobody declared who may call it.',
      });
      expect(traitGaps((c) => c['traits']['pay'].remove('idempotent')), {
        'pay': 'Nobody declared whether repeating it is safe.',
      });
      // Saying that it is not safe is a declaration too.
      expect(
        traitGaps((c) => c['traits']['pay']['idempotent'] = false),
        isEmpty,
      );
      expect(
        traitGaps(
          (c) => c.remove('actors') == null ? null : c.remove('traits'),
        ),
        isEmpty,
      );
    },
  );

  test('the state of a database is read with safe names only', () {
    expect(
      stateSnapshotSql(['app'], except: ['app.log']),
      contains("'app.log'"),
    );
    expect(() => stateSnapshotSql(["a'; drop"]), throwsFormatException);
  });
}
