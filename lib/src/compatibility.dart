import 'dart:math';

import 'operations.dart';
import 'options.dart';
import 'schema_policy.dart';
import 'snapshot.dart';

/// A wire change that can break an older client or needs compatibility review.
final class CompatibilityIssue {
  const CompatibilityIssue(this.operation, this.message);

  final String operation;
  final String message;

  @override
  String toString() => '$operation: $message';
}

/// Checks that old requests still fit the new contract and new responses still
/// fit the old contract. Changes to complex schema constraints require review.
List<CompatibilityIssue> contractCompatibility(
  Json previous,
  Json candidate,
  ContractOptions options, {
  ContractOptions? previousOptions,
}) {
  final old = _Surface(previous, previousOptions ?? options);
  final next = _Surface(candidate, options);
  final issues = <CompatibilityIssue>[];
  if (old.options.schema != next.options.schema) {
    issues.add(
      CompatibilityIssue(
        'schema',
        'API schema changed from ${old.options.schema} to ${next.options.schema}',
      ),
    );
  }
  for (final entry in old.rpcs.entries) {
    final name = entry.key;
    final newer = next.rpcs[name];
    if (newer == null) {
      issues.add(
        CompatibilityIssue(
          name,
          candidate['apiUsable'] == false
              ? 'RPC unavailable because the caller lost schema USAGE'
              : 'RPC removed or caller lost EXECUTE',
        ),
      );
      continue;
    }
    _compareArguments(name, entry.value, newer, issues);
    if (entry.value['mediaType'] != newer['mediaType']) {
      issues.add(CompatibilityIssue(name, 'response media type changed'));
    }
    if (const {'s', 'i'}.contains(entry.value['volatility']) &&
        !const {'s', 'i'}.contains(newer['volatility'])) {
      issues.add(CompatibilityIssue(name, 'RPC no longer supports GET'));
    }
    final oldDispatcher = old.dispatchers[name];
    final newDispatcher = next.dispatchers[name];
    if (oldDispatcher?.key != newDispatcher?.key ||
        oldDispatcher?.input != newDispatcher?.input) {
      issues.add(
        CompatibilityIssue(
          name,
          'dispatcher selector or payload argument changed',
        ),
      );
    }
  }
  for (final operation in old.operations.values) {
    if (!next.rpcs.containsKey(operation.rpc)) continue;
    final id = operation.id;
    final newer = next.operations[id];
    if (newer == null) {
      issues.add(CompatibilityIssue(id, 'operation removed'));
      continue;
    }
    void add(String message) => issues.add(CompatibilityIssue(id, message));
    if (operation.inputSchema case final oldInput?) {
      if (newer.inputSchema case final newInput?) {
        _compareShape(oldInput, newInput, 'request', add);
      } else {
        add('request action schema removed');
      }
    }
    _compareShape(
      next.response(newer),
      old.response(operation),
      'response',
      add,
    );
    _compareReturns(old, next, operation, newer, add);
    _compareErrors(old, next, operation, newer, add);
  }
  _compareNodes(old, next, issues);
  // A client without declared errors accepts every failure.
  if (old.options.errors case final oldErrors?) {
    final before = oldErrors.infrastructure;
    final after =
        next.options.errors?.infrastructure ?? const <String, Set<int>>{};
    for (final code in {...before.keys, ...after.keys}) {
      final from = before[code] ?? const <int>{};
      final to = after[code] ?? const <int>{};
      if (from.length != to.length || !from.containsAll(to)) {
        issues.add(
          CompatibilityIssue(
            'infrastructure',
            'error $code HTTP statuses changed from ${from.toList()..sort()} to ${to.toList()..sort()}',
          ),
        );
      }
    }
  }
  return issues..sort((a, b) => a.toString().compareTo(b.toString()));
}

final class _Surface {
  _Surface(this.contract, this.options) {
    if (contract['version'] != 1) {
      throw const FormatException('Unknown contract version');
    }
    for (final rpc in callableRpcs(contract, options)) {
      final name = rpc['name'] as String;
      if (rpcs.containsKey(name)) throw FormatException('Ambiguous RPC $name');
      rpcs[name] = rpc;
    }
    operations = {
      for (final operation in readOperations(
        contract,
        options,
        requireDispatchers: false,
      ))
        operation.id: operation,
    };
    errors = {
      if (options.errors != null)
        for (final entry in ((contract['errors'] as Json?) ?? const {}).entries)
          entry.key: entry.value['status'] as int,
    };
  }

  final Json contract;
  final ContractOptions options;
  final rpcs = <String, Json>{};
  late final Map<String, Operation> operations;
  late final Map<String, int> errors;
  late final dispatchers = options.dispatcherByRpc;
  late final responses = (contract['responses'] as Json?) ?? const {};
  late final schemas = (contract['schemas'] as Json?) ?? const {};
  String? get errorField => options.errors?.field;

  Object? declared(Operation operation) =>
      responses[operation.id] ?? responses[operation.rpc];

  Object? schema(Object? name) => schemas.containsKey(name)
      ? schemas[name]
      : throw FormatException('Unknown schema $name');

  Object? response(Operation operation) => switch (declared(operation)) {
    final name? => schema(name),
    _ when options.objectForUndeclaredResponse => const {'type': 'object'},
    _ => null,
  };

  /// The errors [operation] declares, or null when it may answer with any.
  List<String>? declaredErrors(Operation operation) {
    final errors = options.errors;
    if (errors == null) return null;
    return operation.errors ?? (errors.requireDeclared ? const [] : null);
  }

  Set<String> operationErrors(Operation operation) => options.errors == null
      ? const {}
      : {...commonErrors(contract), ...?operation.errors};

  Json nodes(NestedNodesOptions nested) =>
      (contract[nested.declaredIn] as Json?) ?? const {};
}

/// Without a declared response, its SQL type is all that is known.
void _compareReturns(
  _Surface old,
  _Surface next,
  Operation operation,
  Operation newer,
  void Function(String) add,
) {
  if (old.declared(operation) != null && next.declared(newer) != null) return;
  final before = old.rpcs[operation.rpc]!;
  final after = next.rpcs[newer.rpc]!;
  if (before['mediaType'] != null || after['mediaType'] != null) return;
  final from = before['returns'];
  final to = after['returns'];
  if (from != null && to != null && from != to) {
    add('response SQL type changed from $from to $to');
  }
}

void _compareErrors(
  _Surface old,
  _Surface next,
  Operation operation,
  Operation newer,
  void Function(String) add,
) {
  if (old.errors.isNotEmpty && old.errorField != next.errorField) {
    add('error identifier field changed');
  }
  final wasDeclared = old.declaredErrors(operation) != null;
  final isDeclared = next.declaredErrors(newer) != null;
  if (wasDeclared && !isDeclared) add('errors are no longer declared');
  final before = old.operationErrors(operation);
  final after = next.operationErrors(newer);
  for (final code in {...before, ...after}.toList()..sort()) {
    if (!after.contains(code)) {
      if (isDeclared) add('error $code removed');
    } else if (wasDeclared && !before.contains(code)) {
      add('error $code added');
    } else if (old.errors[code] case final status?
        when status != next.errors[code]) {
      add(
        'error $code HTTP status changed from $status to ${next.errors[code]}',
      );
    }
  }
}

/// Nodes are found by their type, at any depth of the response that holds them.
void _compareNodes(
  _Surface old,
  _Surface next,
  List<CompatibilityIssue> issues,
) {
  final before = old.options.nestedNodes;
  final after = next.options.nestedNodes;
  if (before == null || !next.rpcs.containsKey(before.response)) return;
  void add(String message) =>
      issues.add(CompatibilityIssue(before.response, message));
  if (after == null) return add('nested nodes are no longer declared');
  if (before.response != after.response || before.list != after.list) {
    return add('nested nodes moved to ${after.response}.${after.list}');
  }
  final oldNodes = old.nodes(before);
  final newNodes = next.nodes(after);
  final known = {...oldNodes.keys, ...before.recurse.keys};
  if (before.rejectUnknown) {
    if (!after.rejectUnknown) add('undeclared node types are now possible');
    final added = {...newNodes.keys, ...after.recurse.keys}.difference(known);
    for (final type in added) {
      add('node $type added');
    }
  }
  for (final MapEntry(key: type, value: name) in oldNodes.entries) {
    if (newNodes[type] case final newName?) {
      _compareShape(next.schema(newName), old.schema(name), 'node $type', add);
    } else if (!after.rejectUnknown || after.recurse.containsKey(type)) {
      add('node $type is no longer declared');
    }
  }
  for (final type in known) {
    final from = {...?before.recurse[type]};
    final to = {...?after.recurse[type]};
    if (from.length != to.length || !from.containsAll(to)) {
      add('node $type holds its nodes elsewhere, which requires review');
    }
  }
}

void _compareArguments(
  String name,
  Json old,
  Json next,
  List<CompatibilityIssue> issues,
) {
  Map<Object?, Json> args(Json rpc) => {
    for (final arg in (rpc['parameters'] as List).cast<Json>())
      arg['name']: arg,
  };
  final before = args(old);
  final after = args(next);
  void add(String message) => issues.add(CompatibilityIssue(name, message));
  for (final entry in before.entries) {
    final parameter = after[entry.key];
    if (parameter == null) {
      add('request argument ${entry.key} removed');
      continue;
    }
    if (entry.value['required'] != true && parameter['required'] == true) {
      add('request argument ${entry.key} became required');
    }
    if (entry.value['type'] != parameter['type']) {
      add('request argument ${entry.key} SQL type changed');
    }
    final accepted = (parameter['enum'] as Json?)?['values'] as List?;
    final oldValues = (entry.value['enum'] as Json?)?['values'] as List?;
    if (accepted != null &&
        (oldValues == null || !oldValues.every(accepted.contains))) {
      add(
        'request argument ${entry.key} no longer accepts all previous enum values',
      );
    }
  }
  for (final entry in after.entries) {
    if (!before.containsKey(entry.key) && entry.value['required'] == true) {
      add('request argument ${entry.key} added as required');
    }
  }
}

/// Every value of [producer] has to fit [consumer].
void _compareShape(
  Object? producer,
  Object? consumer,
  String path,
  void Function(String) add,
) {
  if (producer is Json &&
      consumer is Json &&
      schemaDraft(producer, path) != schemaDraft(consumer, path)) {
    add('$path JSON Schema draft changed and requires review');
  }
  _Comparison(producer, consumer, add).compare(producer, consumer, path, {});
}

final class _Comparison {
  _Comparison(this.producerRoot, this.consumerRoot, this.add);

  final Object? producerRoot;
  final Object? consumerRoot;
  final void Function(String) add;

  /// Definitions already compared. One is reported where it is first used.
  final _definitions = <(Object, Object)>{};

  void compare(
    Object? produced,
    Object? accepted,
    String path,
    Set<(Object?, Object?)> visited,
  ) {
    if (accepted == null || accepted == true || produced == false) return;
    final seen = {...visited};
    if (!seen.add((produced, accepted))) return;
    if (accepted == false) return add('$path is no longer accepted');
    if (accepted is! Json) throw FormatException('$path is not a JSON Schema');
    if (produced is Json && _same(produced, accepted)) return;
    final from = produced is Json ? produced : const <String, dynamic>{};
    final to = accepted;
    if (from.containsKey(r'$ref') || to.containsKey(r'$ref')) {
      final source = _parts(from, producerRoot);
      final targets = _parts(to, consumerRoot);
      if (source == null || targets == null) {
        return add('$path has a changed reference requiring review');
      }
      if (source.length == 1 &&
          targets.length == 1 &&
          !_definitions.add((source.single, targets.single))) {
        return;
      }
      for (final target in targets) {
        compare(_merge(source), target, path, seen);
      }
      return;
    }
    final fromValues = _values(from);
    if (fromValues != null && _references(to).isEmpty) {
      final root = consumerRoot;
      final schema = wireSchema({
        if (root is Json) r'$schema': ?root[r'$schema'],
        ...to,
      });
      if (!fromValues.every((value) => schema.validate(value).isValid)) {
        add('$path enum or constant does not accept all produced values');
      }
      return;
    }
    final toValues = _values(to);
    final fromTypes = _types(from, fromValues);
    final toTypes = _types(to, null);
    if (toTypes != null &&
        (fromTypes == null ||
            !fromTypes.every(
              (type) =>
                  toTypes.contains(type) ||
                  type == 'integer' && toTypes.contains('number'),
            ))) {
      add('$path types may no longer fit');
    }
    if (toValues != null &&
        (fromValues == null ||
            !fromValues.every(
              (value) => toValues.any((accepted) => _equal(value, accepted)),
            ))) {
      add('$path enum or constant does not accept all produced values');
    }
    bool may(Iterable<String> types) =>
        fromTypes == null || types.any(fromTypes.contains);
    if (may(const ['object'])) _compareFields(from, to, path, seen);
    if (may(const ['array'])) _compareItems(from, to, path, seen);
    for (final (types, keys) in _limits) {
      if (!may(types)) continue;
      for (final key in keys) {
        final limit = to[key];
        final oldLimit = from[key];
        if (limit is num &&
                (oldLimit is! num ||
                    (key.toLowerCase().contains('min')
                        ? oldLimit < limit
                        : oldLimit > limit)) ||
            limit == true && oldLimit != true) {
          add('$path constraint $key tightened');
        }
      }
    }
    for (final (types, keys) in _exact) {
      if (!may(types)) continue;
      for (final key in keys) {
        if (to[key] != null && !_equal(from[key], to[key])) {
          add('$path constraint $key changed and requires review');
        }
      }
    }
    for (final key in _complex) {
      if (!_same({key: ?from[key]}, {key: ?to[key]})) {
        add('$path constraint $key changed and requires review');
      }
    }
  }

  void _compareFields(
    Json from,
    Json to,
    String path,
    Set<(Object?, Object?)> seen,
  ) {
    final oldFields = (from['properties'] as Json?) ?? const {};
    final newFields = (to['properties'] as Json?) ?? const {};
    final oldRequired = ((from['required'] as List?) ?? const []).toSet();
    final newRequired = ((to['required'] as List?) ?? const []).toSet();
    for (final field in newRequired.difference(oldRequired)) {
      add('$path.$field may be missing but is required');
    }
    final oldExtra = from['additionalProperties'] ?? true;
    final newExtra = to['additionalProperties'] ?? true;
    for (final key in {...oldFields.keys, ...newFields.keys}) {
      compare(
        oldFields[key] ?? oldExtra,
        newFields[key] ?? newExtra,
        '$path.$key',
        seen,
      );
    }
    compare(oldExtra, newExtra, '$path additional fields', seen);
  }

  void _compareItems(
    Json from,
    Json to,
    String path,
    Set<(Object?, Object?)> seen,
  ) {
    final (oldItems, oldRest) = _items(from);
    final (newItems, newRest) = _items(to);
    for (
      var index = 0;
      index < max(oldItems.length, newItems.length);
      index++
    ) {
      compare(
        oldItems.elementAtOrNull(index) ?? oldRest,
        newItems.elementAtOrNull(index) ?? newRest,
        '$path[$index]',
        seen,
      );
    }
    compare(oldRest, newRest, '$path[]', seen);
  }

  /// Whether two schemas and everything they refer to agree, apart from annotations.
  bool _same(Object? from, Object? to, [Set<String>? visited]) {
    final seen = visited ?? {};
    final left = _canonical(from);
    if (!_equal(left, _canonical(to))) return false;
    for (final ref in _references(left)) {
      if (!seen.add(ref)) continue;
      final source = _resolve(ref, producerRoot);
      final target = _resolve(ref, consumerRoot);
      if (source == null || target == null
          ? !_equal(producerRoot, consumerRoot)
          : !_same(source, target, seen)) {
        return false;
      }
    }
    return true;
  }
}

/// The schemas that all apply to a value of [schema], or null when its reference leaves
/// the document. Newer drafts also apply the keywords beside a reference.
List<Object>? _parts(Json schema, Object? root) {
  final ref = schema[r'$ref'];
  if (ref == null) return [schema];
  final target = _resolve(ref, root);
  if (target == null) return null;
  final beside = {
    for (final entry in schema.entries)
      if (entry.key != r'$ref' && !_ignored.contains(entry.key))
        entry.key: entry.value,
  };
  return [target, if (beside.isNotEmpty) beside];
}

/// One schema that accepts at least what all [parts] accept together.
Object _merge(List<Object> parts) {
  final first = parts.first;
  if (parts.length == 1 || first == false) return first;
  final second = parts.last as Json;
  if (first is! Json) return second;
  return first.containsKey(r'$ref') || first.keys.any(second.containsKey)
      ? first
      : {...first, ...second};
}

/// The schemas of the first items, and the schema of all that follow.
(List, Object) _items(Json schema) {
  final items = schema['items'];
  if (schema['prefixItems'] case final List first) {
    return (first, items ?? true);
  }
  return items is List
      ? (items, schema['additionalItems'] ?? true)
      : (const [], items ?? true);
}

Object? _resolve(Object? ref, Object? root) {
  if (ref == '#') return root;
  if (ref is! String || !ref.startsWith('#/')) return null;
  Object? target = root;
  for (final part in ref.substring(2).split('/')) {
    final String key;
    try {
      key = Uri.decodeComponent(part)
          .replaceAll('~1', '/')
          .replaceAll('~0', '~');
    } on ArgumentError {
      return null;
    }
    target = switch (target) {
      Json() => target[key],
      List() => target.elementAtOrNull(int.tryParse(key) ?? target.length),
      _ => null,
    };
  }
  return target;
}

/// [schema] without what no value depends on, and with unordered lists in one order.
Object? _canonical(Object? schema) {
  if (schema is! Json) return schema;
  return <String, dynamic>{
    for (final MapEntry(:key, :value) in schema.entries)
      if (!_ignored.contains(key))
        key: switch (value) {
          Json() when schemaMaps.contains(key) => {
            for (final child in value.entries)
              child.key: _canonical(child.value),
          },
          List() when schemaLists.contains(key) || key == 'items' => [
            ...value.map(_canonical),
          ],
          List() when const {'type', 'enum', 'required'}.contains(key) => [
            ...value,
          ]..sort((a, b) => _text(a).compareTo(_text(b))),
          _ when schemaChildren.contains(key) => _canonical(value),
          _ => value,
        },
  };
}

Set<String> _references(Object? value) => switch (value) {
  Json() => {
    if (value[r'$ref'] case final String ref) ref,
    for (final child in value.values) ..._references(child),
  },
  List() => {for (final child in value) ..._references(child)},
  _ => const {},
};

List<Object?>? _values(Json schema) => schema.containsKey('const')
    ? [schema['const']]
    : (schema['enum'] as List?)?.cast<Object?>();

Set<Object?>? _types(Json schema, List<Object?>? values) {
  final type = schema['type'];
  if (type is List) return type.toSet();
  if (type != null) return {type};
  if (values == null) return null;
  return {
    for (final value in values)
      switch (value) {
        null => 'null',
        bool() => 'boolean',
        String() => 'string',
        int() => 'integer',
        num() => 'number',
        List() => 'array',
        _ => 'object',
      },
  };
}

String _text(Object? value) => encodeSnapshot({'value': value});

bool _equal(Object? a, Object? b) => identical(a, b) || _text(a) == _text(b);

/// Keywords that do not decide by themselves whether a value is valid.
const _ignored = {
  ...schemaAnnotations,
  ...schemaDefinitions,
  r'$schema',
  'deprecated',
};

/// The constraints on each type that a higher or lower value tightens.
const _limits = [
  (['string'], ['minLength', 'maxLength']),
  (['array'], ['minItems', 'maxItems', 'uniqueItems']),
  (['object'], ['minProperties', 'maxProperties']),
  (
    ['number', 'integer'],
    ['minimum', 'exclusiveMinimum', 'maximum', 'exclusiveMaximum'],
  ),
];

/// The constraints on each type that have no order.
const _exact = [
  (['string'], ['pattern', 'format']),
  (['number', 'integer'], ['multipleOf']),
];

const _complex = [
  'allOf',
  'anyOf',
  'oneOf',
  'not',
  'if',
  'then',
  'else',
  'contains',
  'minContains',
  'maxContains',
  'patternProperties',
  'propertyNames',
  'dependencies',
  'dependentSchemas',
  'dependentRequired',
  'unevaluatedItems',
  'unevaluatedProperties',
  r'$id',
  r'$recursiveRef',
];
