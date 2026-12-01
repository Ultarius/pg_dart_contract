import 'dart:convert';

import 'operations.dart';
import 'options.dart';
import 'row_changes.dart';
import 'traits.dart';

/// A call that succeeds, which others can build on.
final class ScenarioFixture {
  const ScenarioFixture._(
    this.name,
    this.operation,
    this.input,
    this.outputs,
    this.vary,
    this.stored,
  );

  final String name;
  final String operation;
  final Json input;

  /// What to read from the tables once it was called: the `column` of the one row of `table`
  /// that has the values of `where`.
  final Map<String, Json> outputs;

  /// Other values for the same key, for an idempotent operation with a key.
  final Json? vary;

  /// What it adds, changes and removes, by table, or null when nobody said. Other tables
  /// stay as they are.
  final Map<String, RowChanges>? stored;
}

/// How to make an operation answer with a declared error.
final class ScenarioFailure {
  const ScenarioFailure._(
    this.id,
    this.operation,
    this.error,
    this.input,
    this.after,
    this.actor,
  );

  /// Such as `submit.reserve!gone`, or `submit.reserve!gone#no_lot` for one of several ways.
  final String id;
  final String operation;
  final String error;

  /// The values that differ from the fixture of the operation, or all without one.
  final Json input;

  /// The fixtures that have to exist, beside those the input refers to.
  final List<String> after;

  /// Who calls it, when that is not the actor that may.
  final String? actor;
}

/// The scenarios a project declares, once they agree with the rest of the contract.
final class Scenarios {
  const Scenarios._(this.fixtures, this.failures);

  final Map<String, ScenarioFixture> fixtures;
  final List<ScenarioFailure> failures;

  /// The fixture of an operation. Of several, the first by name.
  ScenarioFixture? example(String operation) {
    for (final name in fixtures.keys.toList()..sort()) {
      if (fixtures[name]!.operation == operation) return fixtures[name];
    }
    return null;
  }
}

Scenarios readScenarios(Json contract, ContractOptions options) {
  final section = (contract['scenarios'] as Json?) ?? const {};
  for (final name in section.keys) {
    if (!const {'fixtures', 'failures'}.contains(name)) {
      throw FormatException('Unknown scenarios $name');
    }
  }
  final operations = {
    for (final operation in readOperations(contract, options))
      operation.id: operation,
  };
  void known(String operation, String user) {
    if (!operations.containsKey(operation)) {
      throw FormatException('$user is for an unknown operation $operation');
    }
  }

  final fixtures = <String, ScenarioFixture>{};
  for (final MapEntry(key: name, value: json)
      in ((section['fixtures'] as Json?) ?? const {}).entries) {
    if (!RegExp(r'^[A-Za-z_]\w*$').hasMatch(name)) {
      throw FormatException('Unsupported fixture name $name');
    }
    final config = json as Json;
    final operation = config['operation'] as String;
    known(operation, 'Fixture $name');
    fixtures[name] = ScenarioFixture._(
      name,
      operation,
      (config['input'] as Json?) ?? const {},
      ((config['outputs'] as Json?) ?? const {}).cast<String, Json>(),
      config['vary'] as Json?,
      (config['stored'] as Json?)?.map(
        (table, rows) => MapEntry(
          table,
          RowChanges.fromJson(rows, 'Fixture $name for $table'),
        ),
      ),
    );
  }
  final failures = [
    for (final MapEntry(key: id, value: json)
        in ((section['failures'] as Json?) ?? const {}).entries)
      switch (_failureId.firstMatch(id)) {
        final match? => ScenarioFailure._(
          id,
          match[1]!,
          match[2]!,
          ((json as Json)['input'] as Json?) ?? const {},
          ((json['after'] as List?) ?? const []).cast<String>(),
          json['actor'] as String?,
        ),
        null => throw FormatException('Unsupported failure $id'),
      },
  ];
  final scenarios = Scenarios._(fixtures, failures);
  final common = commonErrors(contract);
  final actors = readActors(contract);
  for (final failure in failures) {
    known(failure.operation, 'Failure ${failure.id}');
    if (!common.contains(failure.error) &&
        operations[failure.operation]!.errors?.contains(failure.error) !=
            true) {
      throw FormatException('Failure ${failure.id} has an undeclared error');
    }
    for (final name in failure.after) {
      _fixture(fixtures, name, failure.id);
    }
    if (failure.actor case final actor? when !actors.contains(actor)) {
      throw FormatException('Failure ${failure.id} has an unknown actor');
    }
    _checkTemplate(
      failure.input,
      fixtures,
      'Failure ${failure.id}',
      allowed: const {..._functions, r'$omit'},
    );
  }
  for (final fixture in fixtures.values) {
    final user = 'Fixture ${fixture.name}';
    _checkTemplate(fixture.input, fixtures, user);
    if (jsonEncode(fixture.vary).contains(r'"$')) {
      throw FormatException('$user varies its input with a template');
    }
    for (final MapEntry(key: table, value: rows)
        in (fixture.stored ?? const <String, RowChanges>{}).entries) {
      if (!tableName.hasMatch(table)) {
        throw FormatException('$user stores in an unsupported table $table');
      }
      _checkTemplate(
        rows.byKind.values.toList(),
        fixtures,
        user,
        allowed: const {..._functions, r'$input', r'$output'},
        own: fixture,
      );
    }
    for (final output in fixture.outputs.values) {
      if (output
          case {
            'table': final String table,
            'where': final Json where,
            'column': final String column,
          }
          when output.length == 3 &&
              tableName.hasMatch(table) &&
              _column.hasMatch(column)) {
        _checkTemplate(
          where,
          fixtures,
          user,
          allowed: const {..._functions, r'$input'},
          own: fixture,
        );
      } else {
        throw FormatException('$user has an unsupported output');
      }
    }
  }
  _checkCycles(fixtures);
  return scenarios;
}

/// The errors the checks of [traits] reach.
Set<String> traitErrors(Traits? traits) => {
  ?traits?.repeat?.error,
  ?traits?.repeat?.conflict,
  ?traits?.confirms?.error,
};

ScenarioFixture _fixture(
  Map<String, ScenarioFixture> fixtures,
  String reference,
  String user,
) =>
    fixtures[reference.split('#').first] ??
    (throw FormatException('$user needs an unknown fixture $reference'));

/// A reference such as `lot.id`, `lot.input.code` or `lot#other.id`.
({String fixture, String? output, String? input}) _reference(Object? value) {
  if (value is String) {
    final match = RegExp(r'^(\w+(?:#\w+)?)\.(?:input\.(\w+)|(\w+))$')
        .firstMatch(value);
    if (match != null) {
      return (fixture: match[1]!, input: match[2], output: match[3]);
    }
  }
  throw FormatException('Unsupported reference $value');
}

const _functions = {r'$ref', r'$unique', r'$uuid'};
final _column = RegExp(r'^[a-z_][a-z0-9_]*$');
final _failureId = RegExp(r'^([^!#]+)!([^!#]+)(?:#\w+)?$');

/// The operation and error of a failure, such as `submit.reserve!gone#no_lot`.
(String, String)? failureParts(String id) =>
    switch (_failureId.firstMatch(id)) {
      final match? => (match[1]!, match[2]!),
      null => null,
    };

String _hasValues(Json row) {
  final json = jsonEncode(row).replaceAll(r'\', r'\\').replaceAll("'", "''");
  return "to_jsonb(stored) @> E'$json'::jsonb";
}

void _checkTemplate(
  Object? template,
  Map<String, ScenarioFixture> fixtures,
  String user, {
  Set<String> allowed = _functions,
  ScenarioFixture? own,
}) {
  void check(Object? value) =>
      _checkTemplate(value, fixtures, user, allowed: allowed, own: own);
  if (template is List) template.forEach(check);
  if (template is! Json) return;
  for (final key in template.keys.where((key) => key.startsWith(r'$'))) {
    if (!allowed.contains(key) || template.length != 1) {
      throw FormatException('$user has an unsupported template $key');
    }
  }
  if (template[r'$ref'] case final reference?) {
    final target = _reference(reference);
    final fixture = _fixture(fixtures, target.fixture, user);
    if (target.output != null && !fixture.outputs.containsKey(target.output) ||
        target.input != null && !fixture.input.containsKey(target.input)) {
      throw FormatException('$user refers to an unknown $reference');
    }
  }
  if (template[r'$input'] case final field?
      when !own!.input.containsKey(field)) {
    throw FormatException('$user stores an unknown input $field');
  }
  if (template[r'$output'] case final name?
      when !own!.outputs.containsKey(name)) {
    throw FormatException('$user stores an unknown output $name');
  }
  template.values.forEach(check);
}

Iterable<({String fixture, String? output, String? input})> _references(
  Object? template,
) sync* {
  if (template is List) {
    for (final value in template) {
      yield* _references(value);
    }
  } else if (template is Json) {
    if (template[r'$ref'] case final reference?) {
      yield _reference(reference);
    }
    for (final value in template.values) {
      yield* _references(value);
    }
  }
}

void _checkCycles(Map<String, ScenarioFixture> fixtures) {
  final done = <String>{};
  void visit(String name, Set<String> path) {
    if (path.contains(name)) {
      throw FormatException('Fixture $name needs itself');
    }
    if (done.contains(name)) return;
    final inside = {...path, name};
    void follow(Object? template) {
      for (final target in _references(template)) {
        final next = target.fixture.split('#').first;
        visit(next, inside);
        // Reading an output can need more than the fixture itself.
        if (fixtures[next]!.outputs[target.output] case final output?) {
          follow(output['where']);
        }
      }
    }

    follow(fixtures[name]!.input);
    done.add(name);
  }

  for (final name in fixtures.keys) {
    visit(name, const {});
  }
}

/// How fixtures reach the API: calls [rpc] as an actor that may call [operation].
typedef ScenarioCall = Future<({int status, Object? body})> Function(
  String operation,
  String rpc,
  Json body,
);

/// The records of one check. Nothing in it is shared, so checks do not meet.
final class ScenarioWorld {
  ScenarioWorld(this._scenarios, this._operations, this._call, this._query);

  final Scenarios _scenarios;
  final Map<String, Operation> _operations;
  final ScenarioCall _call;
  final Future<Object?> Function(String sql) _query;
  final _records = <String, Future<_Record>>{};
  final _outputs = <String, Future<Object?>>{};
  static var _next = 0;
  static final _start = DateTime.now().microsecondsSinceEpoch;

  /// The input of [fixture], which is not called itself, or of a [failure] of it.
  Future<Json> input(
    ScenarioFixture? fixture, [
    ScenarioFailure? failure,
  ]) async {
    for (final name in failure?.after ?? const <String>[]) {
      await _record(name);
    }
    final template = {...?fixture?.input, ...?failure?.input}
      ..removeWhere((_, value) => value is Json && value.containsKey(r'$omit'));
    return await _resolve(template, '') as Json;
  }

  /// The rows that calling [fixture] with [input] has to change, once it gave [answer].
  Future<Map<String, RowChanges>> stored(
    ScenarioFixture fixture,
    Json input,
    Object? answer,
  ) async {
    final own = _Record(fixture, '', input, answer);
    Future<List<Json>> resolved(List<Json> rows) async => [
      for (final row in rows) await _resolve(row, '', own) as Json,
    ];
    return {
      for (final MapEntry(key: table, value: rows)
          in (fixture.stored ?? const <String, RowChanges>{}).entries)
        table: RowChanges(
          added: await resolved(rows.added),
          changed: await resolved(rows.changed),
          removed: await resolved(rows.removed),
        ),
    };
  }

  Future<_Record> _record(String reference) {
    final [name, ...rest] = reference.split('#');
    final scope = rest.isEmpty ? '' : '#${rest.single}';
    return _records[reference] ??= () async {
      final fixture = _scenarios.fixtures[name]!;
      final input = await _resolve(fixture.input, scope) as Json;
      final operation = _operations[fixture.operation]!;
      final answer = await _answer(
        fixture,
        operation.rpc,
        operation.body(input),
      );
      return _Record(fixture, scope, input, answer);
    }();
  }

  Future<Object?> _answer(
    ScenarioFixture fixture,
    String rpc,
    Json body,
  ) async {
    final result = await _call(fixture.operation, rpc, body);
    if (result.status < 200 || result.status >= 300) {
      throw StateError(
        'Fixture ${fixture.name} got ${result.status} ${jsonEncode(result.body)} from $rpc.',
      );
    }
    return result.body;
  }

  Future<Object?> _resolve(
    Object? template,
    String scope, [
    _Record? own,
  ]) async {
    if (template is List) {
      return [for (final value in template) await _resolve(value, scope, own)];
    }
    if (template is! Json) return template;
    if (template[r'$input'] case final field?) return own!.input[field];
    if (template[r'$output'] case final String name?) {
      return _output(own!, name);
    }
    if (template.containsKey(r'$uuid')) return _uuid();
    if (template[r'$unique'] case final prefix?) {
      return '$prefix-$_start-${_next++}';
    }
    if (template[r'$ref'] case final value?) {
      final target = _reference(value);
      final name = target.fixture.contains('#')
          ? target.fixture
          : '${target.fixture}$scope';
      final record = await _record(name);
      return target.input == null
          ? _outputs['$name.${target.output}'] ??= _output(
              record,
              target.output!,
            )
          : record.input[target.input];
    }
    return {
      for (final entry in template.entries)
        entry.key: await _resolve(entry.value, scope, own),
    };
  }

  Future<Object?> _output(_Record record, String name) async {
    final output = record.fixture.outputs[name]!;
    final where = await _resolve(output['where'], record.scope, record) as Json;
    final table = output['table'] as String;
    final found = await _query(
      "select coalesce(jsonb_agg(to_jsonb(stored)->'${output['column']}'), '[]')::text "
      'from $table stored where ${_hasValues(where)}',
    );
    final values = jsonDecode('$found') as List;
    if (values.length != 1) {
      throw StateError(
        'Fixture ${record.fixture.name} finds ${values.length} rows in $table for $name.',
      );
    }
    return values.single;
  }

  static String _uuid() {
    final tail = '$_start${(_next++).toString().padLeft(6, '0')}';
    return '00000000-0000-4000-8000-${tail.substring(tail.length - 12)}';
  }
}

final class _Record {
  const _Record(this.fixture, this.scope, this.input, this.answer);

  final ScenarioFixture fixture;
  final String scope;
  final Json input;
  final Object? answer;
}
