import 'dart:convert';

import 'operations.dart';
import 'options.dart';
import 'traits.dart';

/// The answer to a call, with its decoded body.
typedef CallResult = ({int status, Object? body});

/// How the checks reach an API. A project writes one, and any test framework can run them.
abstract interface class BehaviourDriver {
  /// Calls [rpc] as [actor], one of the contract's actors.
  Future<CallResult> call(String actor, String rpc, Json body);

  /// Anything that differs when [operation] has had an effect, such as a hash of the tables
  /// it writes. It is compared as JSON.
  Future<Object?> state(String operation, Json input);
}

/// What a check needs to know about one operation.
final class BehaviourFixture {
  const BehaviourFixture(this.input, {this.vary, this.outdate});

  /// An input that succeeds. Each call prepares new records, so checks do not meet.
  final Future<Json> Function() input;

  /// The same key with another meaning, for an idempotent operation with a key.
  final Json Function(Json input)? vary;

  /// Changes what [input] was shown, for an operation that confirms a preview.
  final Future<void> Function(Json input)? outdate;
}

final class BehaviourCheck {
  const BehaviourCheck(this.name, this.run);

  final String name;

  /// Throws a StateError when the API does not behave as declared.
  final Future<void> Function() run;
}

/// The checks for every declared trait. An operation without the fixture it needs gets a
/// check that fails, so a new trait cannot go untested.
List<BehaviourCheck> behaviourChecks(
  Json contract,
  ContractOptions options, {
  required BehaviourDriver driver,
  required Map<String, BehaviourFixture> fixtures,
}) {
  final traits = readTraits(contract, options);
  final unknown = fixtures.keys.where((id) => !traits.containsKey(id));
  if (unknown.isNotEmpty) {
    throw FormatException('No traits are declared for ${unknown.join(', ')}');
  }
  final actors = readActors(contract);
  return [
    for (final operation in readOperations(contract, options))
      if (traits[operation.id] case final declared?)
        ..._Checks(
          operation,
          declared,
          actors,
          options,
          driver,
          fixtures[operation.id],
        ).all(),
  ];
}

final class _Checks {
  _Checks(
    this.operation,
    this.traits,
    this.actors,
    this.options,
    this.driver,
    this.fixture,
  );

  final Operation operation;
  final Traits traits;
  final List<String> actors;
  final ContractOptions options;
  final BehaviourDriver driver;
  final BehaviourFixture? fixture;

  String get id => operation.id;

  Iterable<BehaviourCheck> all() sync* {
    if (traits.roles case final roles?) {
      for (final actor in actors) {
        yield roles.contains(actor)
            ? _check('$actor may call it', (input) async {
                _accepted(await _call(actor, input), 'as $actor');
              })
            : _check('$actor is refused', (input) async {
                await _unchanged(input, () async {
                  final result = await _call(actor, input);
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
        _accepted(await _call(_actor, input), 'first');
        await _unchanged(input, () async {
          final again = await _call(_actor, input);
          repeat.refused
              ? _refused(again, repeat.error, 'when it was repeated')
              : _accepted(again, 'when it was repeated');
        });
      });
      if (repeat.key case final key?) {
        yield _check('its $key cannot be used for something else', (
          input,
        ) async {
          final vary = fixture!.vary;
          if (vary == null) _fail('needs a fixture that varies its input');
          final other = vary(input);
          if (other[key] != input[key] ||
              jsonEncode(other) == jsonEncode(input)) {
            _fail('needs a fixture that keeps $key and changes something else');
          }
          _accepted(await _call(_actor, input), 'first');
          await _unchanged(input, () async {
            _refused(
              await _call(_actor, other),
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
        _accepted(await _call(_actor, input), 'with a current preview');
      });
      yield _check('it refuses a preview that is no longer current', (
        input,
      ) async {
        final outdate = fixture!.outdate;
        if (outdate == null) _fail('needs a fixture that outdates its input');
        await outdate(input);
        await _unchanged(input, () async {
          _refused(
            await _call(_actor, input),
            confirms.error,
            'with an outdated preview',
          );
        });
      });
      yield _check('it needs the ${confirms.token} of that preview', (
        input,
      ) async {
        final token = input[confirms.token];
        for (final (name, changed) in [
          ('without it', {...input}..remove(confirms.token)),
          if (token is String && token.isNotEmpty)
            ('with another one', {...input, confirms.token: _other(token)}),
        ]) {
          await _unchanged(input, () async {
            final result = await _call(_actor, changed);
            // A required field may already be refused as part of the input.
            if (result.status < 400 || result.status >= 500) {
              _fail('answered ${_describe(result)} $name');
            }
          });
        }
      });
    }
  }

  BehaviourCheck _check(String name, Future<void> Function(Json input) run) =>
      BehaviourCheck('$id: $name', () async {
        final prepared = fixture;
        if (prepared == null) _fail('needs a fixture');
        await run(await prepared.input());
      });

  /// The first actor that may call it.
  String get _actor {
    final roles = traits.roles;
    if (roles == null) _fail('needs its roles, to know who to call it as');
    return actors.firstWhere(roles.contains);
  }

  Future<CallResult> _call(String actor, Json input) {
    final dispatcher = operation.dispatcher;
    return driver.call(
      actor,
      operation.rpc,
      dispatcher == null
          ? input
          : {dispatcher.key: operation.action, dispatcher.input: input},
    );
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
select coalesce(jsonb_object_agg(name, hash), '{}') from (
  select n.nspname || '.' || c.relname as name, (xpath('/row/hash/text()', query_to_xml(format(
    'select md5(string_agg(r::text, E''\\n'' order by r::text)) as hash from %I.%I r', n.nspname, c.relname),
    false, true, '')))[1]::text as hash
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where c.relkind = 'r' and n.nspname = any(${list(schemas)})
    and n.nspname || '.' || c.relname <> all(${list(except)})
) tables;
''';
}
