import 'dart:convert';

import 'operations.dart';
import 'options.dart';
import 'row_changes.dart';
import 'scenarios.dart';
import 'traits.dart';

/// The answer to a call, with its decoded body.
typedef CallResult = ({int status, Object? body});

/// How the checks reach an API. A project writes one, and any test framework can run them.
/// [A] is its generated actor enum, so a switch over it has to handle a new actor.
abstract interface class BehaviourDriver<A extends Object> {
  /// What identifies [actor], such as a session token, or null for the actor without any.
  Future<String?> credentials(A actor);

  Future<CallResult> call(String? credentials, String rpc, Json body);

  /// Anything that differs when [operation] has had an effect, such as a hash of the tables
  /// it writes. It is compared as JSON.
  Future<Object?> state(String operation, Json input);
}

/// Runs [calls] at the same time and returns their answers in order. The harness
/// holds each call at its first write to one of [tables] until all of them wait,
/// so they meet in the database rather than one after the other.
typedef RaceCalls = Future<List<CallResult>> Function(
  Set<String> tables,
  List<Future<CallResult> Function()> calls,
);

/// Optional route for the generated probe that deliberately omits a confirmation
/// argument. Ordinary behavior calls continue to use [BehaviourDriver.call].
abstract interface class StructuralOmissionDriver {
  Future<CallResult> callWithOmittedArgument(
    String? credentials,
    String rpc,
    Json body,
  );
}

/// What a check needs to know about one operation.
final class BehaviourFixture {
  const BehaviourFixture(
    Future<Json> Function() input, {
    this.vary,
    this.outdate,
  }) : _input = input,
       _prepare = null;

  /// Seeds an independent fixture for each check. Its callbacks can close over
  /// the typed values used to construct the input.
  const BehaviourFixture.prepare(
    Future<PreparedBehaviourFixture> Function() prepare,
  ) : _prepare = prepare,
      _input = null,
      vary = null,
      outdate = null;

  final Future<Json> Function()? _input;
  final Future<PreparedBehaviourFixture> Function()? _prepare;

  /// An input that succeeds. Each call prepares new records, so checks do not meet.
  Future<Json> Function() get input =>
      _input ?? () async => (await _prepare!()).input;

  /// The same key with another meaning, for an idempotent operation with a key.
  final Json Function(Json input)? vary;

  /// Changes what [input] was shown, for an operation that confirms a preview.
  final Future<void> Function(Json input)? outdate;

  Future<PreparedBehaviourFixture> _forCheck() async {
    if (_prepare case final prepare?) return prepare();
    final body = await input();
    final change = vary;
    final expire = outdate;
    return PreparedBehaviourFixture(
      body,
      vary: change == null ? null : () => change(body),
      outdate: expire == null ? null : () => expire(body),
    );
  }
}

/// Input and lazy variations that belong to one run of a behaviour check.
final class PreparedBehaviourFixture {
  const PreparedBehaviourFixture(this.input, {this.vary, this.outdate});

  /// Operation input. For a dispatcher action this is the payload inside the envelope.
  final Json input;
  final Json Function()? vary;
  final Future<void> Function()? outdate;
}

final class BehaviourCheck {
  const BehaviourCheck(this.name, this.run, {this.fixtureName});

  /// The fixture whose stored rows this check verifies.
  final String? fixtureName;

  final String name;

  /// Throws a StateError when the API does not behave as declared.
  final Future<void> Function() run;
}

/// The checks for every declared trait, and for every failure a project declares. An
/// operation without the fixture it needs gets a check that fails, so a new trait cannot go
/// untested. [fixtures] come before those of the scenarios. [query] runs SQL that returns
/// one value, which finding what a fixture made and checking what it stores need. Those checks
/// also expect that no other table changes when [BehaviourDriver.state] is a map by table, such as of
/// [stateSnapshotSql].
///
/// [callerId] identifies an actor the way rows do, for the authors that fixtures store.
///
/// [actors] are the values of the generated enum, and [named] gives their wire values.
///
/// With [race], an idempotent operation also gets a check for each fixture that says
/// what it stores: the same call, arriving twice at once, still changes those rows once,
/// and both answers keep the trait. [afterCheck] runs after each check that passes, for
/// what must hold whatever was called, such as a ledger that balances.
List<BehaviourCheck> behaviourChecks<A extends Object>(
  Json contract,
  ContractOptions options, {
  required List<A> actors,
  required String Function(A actor) named,
  required BehaviourDriver<A> driver,
  Map<String, BehaviourFixture> fixtures = const {},
  Map<String, FixtureOutput> resolvers = const {},
  Future<Object> Function(A actor)? callerId,
  Future<Object?> Function(String sql)? query,
  RaceCalls? race,
  Future<void> Function(BehaviourCheck check)? afterCheck,
}) {
  final scenarios = readScenarios(contract, options);
  final wanted = scenarioResolvers(scenarios);
  for (final name in wanted.difference(resolvers.keys.toSet())) {
    throw FormatException('No Dart resolver for $name');
  }
  for (final name in resolvers.keys.toSet().difference(wanted)) {
    throw FormatException('No fixture uses the resolver $name');
  }
  if (callerId == null && scenariosNeedCaller(scenarios)) {
    throw const FormatException(
      'The scenarios store their caller, so they need callerId',
    );
  }
  final operations = {
    for (final operation in readOperations(contract, options))
      operation.id: operation,
  };
  final traits = readTraits(contract, options);
  final unknown = fixtures.keys.where((id) => !traits.containsKey(id));
  if (unknown.isNotEmpty) {
    throw FormatException('No traits are declared for ${unknown.join(', ')}');
  }
  final byName = {for (final actor in actors) named(actor): actor};
  final declaredActors = readActors(contract);
  if (byName.length != actors.length ||
      byName.length != declaredActors.length ||
      !declaredActors.every(byName.containsKey)) {
    throw FormatException(
      'The contract has the actors ${declaredActors.join(', ')}, and not ${byName.keys.join(', ')}',
    );
  }
  final statuses = options.errors == null
      ? const <String, int>{}
      : readErrors(contract, options);
  late final Map<String, _Checks<A>> checks;
  Future<Object?> ask(String sql) => query == null
      ? throw StateError('The scenarios need a query.')
      : query(sql);
  ScenarioWorld world() => ScenarioWorld(
    scenarios,
    operations,
    (operation, rpc, body) async => driver.call(
      await checks[operation]!._credentials(checks[operation]!._scenarioActor),
      rpc,
      body,
    ),
    ask,
    resolvers: resolvers,
  );
  checks = {
    for (final operation in operations.values)
      operation.id: _Checks(
        operation,
        traits[operation.id] ?? const Traits(),
        {for (final name in declaredActors) name: byName[name]!},
        readAnonymous(contract),
        options,
        driver,
        fixtures[operation.id] ??
            switch (scenarios.example(operation.id)) {
              null => null,
              final fixture => BehaviourFixture(
                () => world().input(fixture),
                vary: fixture.vary == null
                    ? null
                    : (input) => {...input, ...fixture.vary!},
              ),
            },
      ),
  };
  final all = [
    for (final check in checks.values) ...check.all(),
    for (final fixture in scenarios.fixtures.values)
      if (fixture.stored != null) ...[
        checks[fixture.operation]!.stored(fixture, world, ask, callerId),
        if (race != null &&
            checks[fixture.operation]!.traits.repeat?.safe == true)
          checks[fixture.operation]!.storedOnce(
            fixture,
            world,
            ask,
            callerId,
            race,
          ),
      ],
    for (final failure in scenarios.failures)
      checks[failure.operation]!.failure(
        failure,
        statuses[failure.error],
        () => world().input(scenarios.example(failure.operation), failure),
      ),
  ];
  if (afterCheck == null) return all;
  return [
    for (final check in all)
      BehaviourCheck(check.name, () async {
        await check.run();
        await afterCheck(check);
      }, fixtureName: check.fixtureName),
  ];
}

typedef _Call = Future<CallResult> Function(Json input, {bool omittedArgument});

/// JSON values that are the same, whatever the order of their keys.
bool _sameJson(Object? a, Object? b) => switch ((a, b)) {
  (final Map a, final Map b) =>
    a.length == b.length &&
        a.keys.every((key) => b.containsKey(key) && _sameJson(a[key], b[key])),
  (final List a, final List b) =>
    a.length == b.length &&
        Iterable<int>.generate(a.length).every((i) => _sameJson(a[i], b[i])),
  _ => a == b,
};

final class _Checks<A extends Object> {
  _Checks(
    this.operation,
    this.traits,
    this.actors,
    this.anonymous,
    this.options,
    this.driver,
    this.fixture,
  );

  final Operation operation;
  final Traits traits;
  final Map<String, A> actors;
  final String? anonymous;
  final ContractOptions options;
  final BehaviourDriver<A> driver;
  final BehaviourFixture? fixture;

  String get id => operation.id;

  Iterable<BehaviourCheck> all() sync* {
    if (traits.roles case final roles?) {
      for (final actor in actors.keys) {
        yield roles.contains(actor)
            ? _check('$actor may call it', (input) async {
                final call = await _caller(actor);
                _accepted(await call(input), 'as $actor');
              })
            : _check('$actor is refused', (input) async {
                final call = await _caller(actor);
                await _unchanged(input, () async {
                  final result = await call(input);
                  if (actor != anonymous && result.status == 401) {
                    _fail('did not accept the credentials of $actor');
                  }
                  if (!const {401, 403}.contains(result.status)) {
                    _fail('answered ${_describe(result)} to $actor');
                  }
                });
              });
      }
    }
    final repeat = traits.repeat;
    if (repeat != null && repeat.safe) {
      yield _check('repeating it changes nothing', (input) async {
        final call = await _caller(_actor);
        final first = await call(input);
        _accepted(first, 'first');
        await _unchanged(input, () async {
          final again = await call(input);
          repeat.refused
              ? _refused(again, repeat.error, 'when it was repeated')
              : _accepted(again, 'when it was repeated');
          if (repeat.identical) _same(first, again, 'when it was repeated');
        });
      });
      if (repeat.key case final key?) {
        yield _preparedCheck('its $key cannot be used for something else', (
          prepared,
        ) async {
          final input = prepared.input;
          if (input[key] == null) _fail('needs a fixture with $key');
          final vary = prepared.vary;
          if (vary == null) _fail('needs a fixture that varies its input');
          final other = vary();
          if (other[key] != input[key] ||
              jsonEncode(other) == jsonEncode(input)) {
            _fail('needs a fixture that keeps $key and changes something else');
          }
          final call = await _caller(_actor);
          _accepted(await call(input), 'first');
          await _unchanged(input, () async {
            _refused(
              await call(other),
              repeat.conflict,
              'when $key was used again',
            );
          });
        });
      }
    }
    if (traits.confirms case final confirms?) {
      yield _check('it accepts what the caller has seen', (input) async {
        if (input[confirms.token] == null) {
          _fail('needs a fixture with ${confirms.token}');
        }
        final call = await _caller(_actor);
        _accepted(await call(input), 'with a current preview');
      });
      yield _preparedCheck('it refuses a preview that is no longer current', (
        prepared,
      ) async {
        final input = prepared.input;
        final outdate = prepared.outdate;
        if (outdate == null) _fail('needs a fixture that outdates its input');
        await outdate();
        final call = await _caller(_actor);
        await _unchanged(input, () async {
          _refused(
            await call(input),
            confirms.error,
            'with an outdated preview',
          );
        });
      });
      yield _check('it needs the ${confirms.token} of that preview', (
        input,
      ) async {
        final token = input[confirms.token];
        final call = await _caller(_actor);
        for (final (name, changed, omitted) in [
          ('without it', {...input}..remove(confirms.token), true),
          if (token is String && token.isNotEmpty)
            (
              'with another one',
              {...input, confirms.token: _other(token)},
              false,
            ),
        ]) {
          await _unchanged(input, () async {
            final result = await call(changed, omittedArgument: omitted);
            // A required field may already be refused as part of the input.
            if (result.status < 400 || result.status >= 500) {
              _fail('answered ${_describe(result)} $name');
            }
          });
        }
      });
    }
  }

  BehaviourCheck failure(
    ScenarioFailure failure,
    int? status,
    Future<Json> Function() prepare,
  ) => BehaviourCheck(
    '$id: it can answer ${failure.id.split('!').last}',
    () async {
      final input = await prepare();
      final call = await _caller(failure.actor ?? _scenarioActor);
      await _unchanged(input, () async {
        final result = await call(input);
        _refused(result, failure.error, 'in its scenario');
        if (result.status != status) {
          _fail('answered ${_describe(result)} instead of $status');
        }
      });
    },
  );

  BehaviourCheck stored(
    ScenarioFixture fixture,
    ScenarioWorld Function() newWorld,
    Future<Object?> Function(String sql) ask,
    Future<Object> Function(A actor)? callerId,
  ) => BehaviourCheck(
    '$id: ${fixture.name} changes the rows it says, and no others',
    () => _stores(fixture, newWorld, ask, callerId, (call, input) async {
      final result = await call(input);
      _accepted(result, 'in its fixture');
      return result;
    }),
    fixtureName: fixture.name,
  );

  /// The stored check of [fixture], with the call sent twice at once through [race].
  /// The rows must still change as declared, so a duplicate that slips past a check
  /// made before the write, such as a missing unique index, fails.
  BehaviourCheck storedOnce(
    ScenarioFixture fixture,
    ScenarioWorld Function() newWorld,
    Future<Object?> Function(String sql) ask,
    Future<Object> Function(A actor)? callerId,
    RaceCalls race,
  ) => BehaviourCheck(
    '$id: ${fixture.name} changes the rows it says once, when it arrives '
    'twice at once',
    () => _stores(fixture, newWorld, ask, callerId, (call, input) async {
      const when = 'when it arrived twice at once';
      final results = await race(fixture.stored!.keys.toSet(), [
        () => call(input),
        () => call(input),
      ]);
      if (results.length != 2) _fail('got ${results.length} answers $when');
      final repeat = traits.repeat!;
      final accepted = [
        for (final (index, result) in results.indexed)
          if (result.status >= 200 && result.status < 300) index,
      ];
      if (repeat.refused) {
        if (accepted.length != 1) {
          _fail(
            'answered ${results.map(_describe).join(' and ')} $when, '
            'instead of one success and one refusal',
          );
        }
        _refused(results[1 - accepted.single], repeat.error, when);
        return results[accepted.single];
      }
      for (final result in results) {
        _accepted(result, when);
      }
      if (repeat.identical) _same(results[0], results[1], when);
      return results[0];
    }),
    fixtureName: fixture.name,
  );

  Future<void> _stores(
    ScenarioFixture fixture,
    ScenarioWorld Function() newWorld,
    Future<Object?> Function(String sql) ask,
    Future<Object> Function(A actor)? callerId,
    Future<CallResult> Function(_Call call, Json input) act,
  ) async {
    Future<Map<String, ({List<String> key, List<Json> rows})>> read() async => {
      for (final table in fixture.stored!.keys)
        table: readTableRows(await ask(tableRowsSql(table))),
    };
    final world = newWorld();
    final input = await world.input(fixture);
    final call = await _caller(_scenarioActor);
    final before = await driver.state(id, input);
    final rowsBefore = await read();
    final result = await act(call, input);
    final rowsAfter = await read();
    final after = await driver.state(id, input);
    if (before is Map && after is Map) {
      for (final table in {...before.keys, ...after.keys}) {
        if (jsonEncode(before[table]) != jsonEncode(after[table]) &&
            !rowsBefore.containsKey(table)) {
          _fail('changed $table, which its fixture does not say');
        }
      }
    }
    final expected = await world.stored(
      fixture,
      input,
      result.body,
      caller: _scenarioActor == anonymous
          ? null
          : await callerId?.call(actors[_scenarioActor]!),
    );
    for (final MapEntry(key: table, value: rows) in expected.entries) {
      final found = RowChanges.between(
        rowsBefore[table]!.rows,
        rowsAfter[table]!.rows,
        rowsAfter[table]!.key,
      );
      if (found.differenceFrom(
            rows,
            table,
            strictColumns: options.strictRowChanges,
          )
          case final difference?) {
        _fail(difference);
      }
    }
  }

  BehaviourCheck _check(String name, Future<void> Function(Json input) run) =>
      _preparedCheck(name, (prepared) => run(prepared.input));

  BehaviourCheck _preparedCheck(
    String name,
    Future<void> Function(PreparedBehaviourFixture) run,
  ) => BehaviourCheck('$id: $name', () async {
    final setup = fixture;
    if (setup == null) _fail('needs a fixture');
    await run(await setup._forCheck());
  });

  /// The actor of scenarios. An operation without roles is for callers without credentials.
  String get _scenarioActor => traits.roles == null
      ? anonymous ?? (throw StateError('$id needs its roles.'))
      : _actor;

  /// The first actor that may call it.
  String get _actor {
    final roles = traits.roles;
    if (roles == null) _fail('needs its roles, to know who to call it as');
    return actors.keys.firstWhere(roles.contains);
  }

  /// A missing or borrowed identity would make a refusal look right.
  Future<String?> _credentials(String actor) async {
    final own = await driver.credentials(actors[actor]!);
    if ((own == null) != (actor == anonymous)) {
      _fail(
        '${own == null ? 'has no' : 'should have no'} credentials for $actor',
      );
    }
    if (own == null) return null;
    for (final other in actors.keys) {
      if (other != actor && await driver.credentials(actors[other]!) == own) {
        _fail('has the same credentials for $actor and $other');
      }
    }
    return own;
  }

  /// Calls as [actor]. Signing in may write, so it comes before any state is compared.
  Future<Future<CallResult> Function(Json input, {bool omittedArgument})>
  _caller(String actor) async {
    final credentials = await _credentials(actor);
    return (input, {omittedArgument = false}) {
      final body = operation.body(input);
      if (driver case final StructuralOmissionDriver omission
          when omittedArgument) {
        return omission.callWithOmittedArgument(
          credentials,
          operation.rpc,
          body,
        );
      }
      return driver.call(credentials, operation.rpc, body);
    };
  }

  Future<void> _unchanged(Json input, Future<void> Function() act) async {
    final before = jsonEncode(await driver.state(id, input));
    await act();
    if (jsonEncode(await driver.state(id, input)) != before) {
      _fail('changed something, although it should not have');
    }
  }

  void _accepted(CallResult result, String when) {
    if (result.status < 200 || result.status >= 300) {
      _fail('answered ${_describe(result)} $when');
    }
  }

  void _refused(CallResult result, String? error, String when) {
    if (result.status < 400 || result.status >= 500) {
      _fail('answered ${_describe(result)} $when');
    }
    if (error != null && _errorOf(result) != error) {
      _fail('answered ${_describe(result)} instead of $error $when');
    }
  }

  void _same(CallResult first, CallResult again, String when) {
    if (first.status != again.status || !_sameJson(first.body, again.body)) {
      _fail(
        'answered ${again.status} ${jsonEncode(again.body)} $when, after '
        '${first.status} ${jsonEncode(first.body)}',
      );
    }
  }

  Object? _errorOf(CallResult result) =>
      result.body is Map ? (result.body as Map)[options.errors?.field] : null;

  String _describe(CallResult result) {
    final error = _errorOf(result);
    return '${result.status}${error == null ? '' : ' $error'}';
  }

  /// Another token of the same length and alphabet, so it passes the same schema.
  static String _other(String token) {
    final last = token.length - 1;
    for (final unit in token.split('')) {
      if (unit != token[last]) return token.substring(0, last) + unit;
    }
    return token.substring(0, last) + (token[last] == '0' ? '1' : '0');
  }

  Never _fail(String problem) => throw StateError('$id $problem.');
}

/// Hashes every table of [schemas], for [BehaviourDriver.state]. It reads them from start
/// to end, so it suits a disposable test database that nothing else writes to.
String stateSnapshotSql(
  List<String> schemas, {
  List<String> except = const [],
}) {
  for (final name in [...schemas, ...except]) {
    if (!RegExp(r'^[a-z_][a-z0-9_]*(\.[a-z_][a-z0-9_]*)?$').hasMatch(name)) {
      throw FormatException('Unsupported SQL name $name');
    }
  }
  String list(List<String> names) =>
      "array[${names.map((name) => "'$name'").join(', ')}]::text[]";
  return '''
with recursive excluded(oid) as (
  select c.oid from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname || '.' || c.relname = any(${list(except)})
  union
  select i.inhrelid from excluded e join pg_inherits i on i.inhparent = e.oid
  join pg_class child on child.oid = i.inhrelid and child.relispartition
)
select coalesce(jsonb_object_agg(name, hash), '{}') from (
  select n.nspname || '.' || c.relname as name, (xpath('/row/hash/text()', query_to_xml(format(
    'select md5(string_agg(r::text, E''\\n'' order by r::text)) as hash from only %I.%I r', n.nspname, c.relname),
    false, true, '')))[1]::text as hash
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where c.relkind = 'r' and (n.nspname = any(${list(schemas)})
    or n.nspname || '.' || c.relname = any(${list(schemas)}))
    and not exists (select from excluded e where e.oid = c.oid)
) tables;
''';
}
