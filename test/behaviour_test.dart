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

/// A small API that can have one fault.
class _Shop implements BehaviourDriver {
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
  Future<CallResult> call(
    String actor,
    String rpc,
    Map<String, dynamic> body,
  ) async {
    const ok = (status: 200, body: <String, dynamic>{});
    if (actor == 'anonymous') return _refuse(401, 'sign_in');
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

Future<Map<String, String>> _failures(
  _Shop shop, {
  Map<String, dynamic>? contract,
  Map<String, BehaviourFixture>? fixtures,
}) async {
  final failures = <String, String>{};
  for (final check in behaviourChecks(
    contract ?? _contract(),
    _options,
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
