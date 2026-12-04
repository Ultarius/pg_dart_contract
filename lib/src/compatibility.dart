import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

import 'operations.dart';
import 'options.dart';
import 'schema_policy.dart';
import 'snapshot.dart';

/// A wire change that can break an older client or needs compatibility review.
final class CompatibilityIssue {
  const CompatibilityIssue(this.operation, this.message) : change = null;

  const CompatibilityIssue._(this.operation, this.message, this.change);

  final String operation;
  final String message;

  /// Present on every issue returned by [contractCompatibility].
  /// A diagnostic constructed with only a message cannot be accepted by ID.
  final CompatibilityChange? change;

  String? get fingerprint => change?.fingerprint;

  @override
  String toString() => '$operation: $message';
}

/// Requires exactly one proof for every issue reported by the current diff.
void requireCompatibilityProofs(
  Iterable<CompatibilityIssue> issues,
  Iterable<String> proofFingerprints,
) {
  final live = <String, CompatibilityIssue>{};
  for (final issue in issues) {
    final fingerprint = issue.fingerprint;
    if (fingerprint == null) {
      throw StateError('Compatibility issue has no fingerprint: $issue');
    }
    if (live.containsKey(fingerprint)) {
      throw StateError('Duplicate compatibility issue: $issue ($fingerprint)');
    }
    live[fingerprint] = issue;
  }
  final proofs = <String>{};
  for (final fingerprint in proofFingerprints) {
    if (!proofs.add(fingerprint)) {
      throw StateError('Duplicate compatibility proof: $fingerprint');
    }
  }
  final missing = live.keys.toSet().difference(proofs).toList()..sort();
  final obsolete = proofs.difference(live.keys.toSet()).toList()..sort();
  if (missing.isNotEmpty || obsolete.isNotEmpty) {
    throw StateError(
      [
        for (final key in missing)
          'Missing compatibility proof: ${live[key]} ($key)',
        for (final key in obsolete) 'Obsolete compatibility proof: $key',
      ].join('\n'),
    );
  }
}

/// One versioned wire change, independent of the diagnostic and baseline name.
final class CompatibilityChange {
  CompatibilityChange._(
    this.operation,
    this.kind,
    List<Object> path,
    Object? before,
    Object? after,
  ) : path = List.unmodifiable(path),
      before = _freeze(before),
      after = _freeze(after);

  final String operation;
  final String kind;

  /// A structured path with strings for names and integers for tuple positions.
  final List<Object> path;

  /// Values are oriented from the previous contract to the candidate.
  /// Enum membership uses a singleton list so a JSON null label has an identity.
  final Object? before;
  final Object? after;

  Map<String, Object?> toJson() => {
    'operation': operation,
    'kind': kind,
    'path': path,
    'before': before,
    'after': after,
  };

  late final String fingerprint =
      'v1:${sha256.convert(utf8.encode(jsonEncode(toJson())))}';
}

Object? _freeze(Object? value) => switch (value) {
  Json() => Map<String, Object?>.unmodifiable({
    for (final key in value.keys.toList()..sort()) key: _freeze(value[key]),
  }),
  List() => List<Object?>.unmodifiable(value.map(_freeze)),
  _ => value,
};

typedef _ReportIssue = void Function(
  String kind,
  List<Object> path,
  Object? before,
  Object? after,
  String message,
);

_ReportIssue _reporter(List<CompatibilityIssue> issues, String operation) =>
    (kind, path, before, after, message) => issues.add(
      CompatibilityIssue._(
        operation,
        message,
        CompatibilityChange._(operation, kind, path, before, after),
      ),
    );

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
    _reporter(issues, 'schema')(
      'api_schema_changed',
      ['schema'],
      old.options.schema,
      next.options.schema,
      'API schema changed from ${old.options.schema} to ${next.options.schema}',
    );
  }
  for (final entry in old.rpcs.entries) {
    final name = entry.key;
    final add = _reporter(issues, name);
    final newer = next.rpcs[name];
    if (newer == null) {
      if (candidate['apiUsable'] == false) {
        add(
          'schema_usage_lost',
          ['schema', 'usage'],
          [old.options.schema, old.options.callerRole, true],
          [next.options.schema, next.options.callerRole, false],
          'RPC unavailable because the caller lost schema USAGE',
        );
      } else {
        final stillDeclared = ((candidate['rpcs'] as Json?) ?? const {}).values
            .any((routine) => routine['name'] == name);
        add(
          stillDeclared ? 'rpc_execute_lost' : 'rpc_removed',
          stillDeclared ? ['rpc', 'execute'] : ['rpc'],
          stillDeclared
              ? [old.options.callerRole, true]
              : _signature(entry.value),
          stillDeclared ? [next.options.callerRole, false] : null,
          'RPC removed or caller lost EXECUTE',
        );
      }
      continue;
    }
    _compareArguments(entry.value, newer, add);
    if (entry.value['mediaType'] != newer['mediaType']) {
      add(
        'media_type_changed',
        ['response', 'mediaType'],
        entry.value['mediaType'],
        newer['mediaType'],
        'response media type changed',
      );
    }
    if (const {'s', 'i'}.contains(entry.value['volatility']) &&
        !const {'s', 'i'}.contains(newer['volatility'])) {
      add(
        'get_support_lost',
        ['rpc', 'volatility'],
        entry.value['volatility'],
        newer['volatility'],
        'RPC no longer supports GET',
      );
    }
    final oldDispatcher = old.dispatchers[name];
    final newDispatcher = next.dispatchers[name];
    if (oldDispatcher?.key != newDispatcher?.key) {
      add(
        'dispatcher_argument_changed',
        ['dispatcher', 'selector'],
        oldDispatcher?.key,
        newDispatcher?.key,
        'dispatcher selector argument changed',
      );
    }
    if (oldDispatcher?.input != newDispatcher?.input) {
      add(
        'dispatcher_argument_changed',
        ['dispatcher', 'payload'],
        oldDispatcher?.input,
        newDispatcher?.input,
        'dispatcher payload argument changed',
      );
    }
  }
  for (final operation in old.operations.values) {
    if (!next.rpcs.containsKey(operation.rpc)) continue;
    final add = _reporter(issues, operation.id);
    final newer = next.operations[operation.id];
    if (newer == null) {
      add(
        'operation_removed',
        ['operation'],
        {'rpc': operation.rpc, 'action': operation.action},
        null,
        'operation removed',
      );
      continue;
    }
    if (operation.inputSchema case final oldInput?) {
      if (newer.inputSchema case final newInput?) {
        _compareShape(
          oldInput,
          newInput,
          ('request', ['request']),
          add,
          request: true,
        );
      } else {
        add(
          'request_schema_removed',
          ['request'],
          _schemaValue(oldInput, oldInput),
          null,
          'request action schema removed',
        );
      }
    }
    _compareShape(next.response(newer), old.response(operation), (
      'response',
      ['response'],
    ), add);
    _compareReturns(old, next, operation, newer, add);
    _compareErrors(old, next, operation, newer, add);
  }
  _compareNodes(old, next, issues);
  // A client without declared errors accepts every failure.
  if (old.options.errors case final oldErrors?) {
    final before = oldErrors.infrastructure;
    final after =
        next.options.errors?.infrastructure ?? const <String, Set<int>>{};
    final add = _reporter(issues, 'infrastructure');
    for (final code in {...before.keys, ...after.keys}) {
      final from = before[code] ?? const <int>{};
      final to = after[code] ?? const <int>{};
      for (final status in from.difference(to)) {
        add(
          'infrastructure_status_removed',
          ['errors', 'infrastructure', code],
          status,
          null,
          'error $code HTTP status $status removed',
        );
      }
      for (final status in to.difference(from)) {
        add(
          'infrastructure_status_added',
          ['errors', 'infrastructure', code],
          null,
          status,
          'error $code HTTP status $status added',
        );
      }
    }
  }
  return issues..sort((a, b) {
    final label = a.toString().compareTo(b.toString());
    return label != 0 ? label : a.fingerprint!.compareTo(b.fingerprint!);
  });
}

Json _signature(Json rpc) => {
  for (final key in [
    'name',
    'parameters',
    'returns',
    'mediaType',
    'volatility',
  ])
    if (rpc.containsKey(key)) key: rpc[key],
};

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
  _ReportIssue add,
) {
  if (old.declared(operation) != null && next.declared(newer) != null) return;
  final before = old.rpcs[operation.rpc]!;
  final after = next.rpcs[newer.rpc]!;
  if (before['mediaType'] != null || after['mediaType'] != null) return;
  final from = before['returns'];
  final to = after['returns'];
  if (from != null && to != null && from != to) {
    add(
      'sql_type_changed',
      ['response', 'sqlType'],
      from,
      to,
      'response SQL type changed from $from to $to',
    );
  }
}

void _compareErrors(
  _Surface old,
  _Surface next,
  Operation operation,
  Operation newer,
  _ReportIssue add,
) {
  if (old.errors.isNotEmpty && old.errorField != next.errorField) {
    add(
      'error_field_changed',
      ['errors', 'field'],
      old.errorField,
      next.errorField,
      'error identifier field changed',
    );
  }
  final wasDeclared = old.declaredErrors(operation) != null;
  final isDeclared = next.declaredErrors(newer) != null;
  if (wasDeclared && !isDeclared) {
    add(
      'error_declaration_removed',
      ['errors', 'declared'],
      true,
      false,
      'errors are no longer declared',
    );
  }
  final before = old.operationErrors(operation);
  final after = next.operationErrors(newer);
  for (final code in {...before, ...after}.toList()..sort()) {
    if (!after.contains(code)) {
      if (isDeclared) {
        add(
          'error_removed',
          ['errors', code],
          old.errors[code],
          null,
          'error $code removed',
        );
      }
    } else if (wasDeclared && !before.contains(code)) {
      add(
        'error_added',
        ['errors', code],
        null,
        next.errors[code],
        'error $code added',
      );
    } else if (old.errors[code] case final status?
        when status != next.errors[code]) {
      add(
        'error_status_changed',
        ['errors', code, 'status'],
        status,
        next.errors[code],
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
  final add = _reporter(issues, before.response);
  if (after == null) {
    return add(
      'nested_nodes_removed',
      ['nodes'],
      [before.response, before.list],
      null,
      'nested nodes are no longer declared',
    );
  }
  if (before.response != after.response || before.list != after.list) {
    return add(
      'nested_nodes_moved',
      ['nodes', 'location'],
      [before.response, before.list],
      [after.response, after.list],
      'nested nodes moved to ${after.response}.${after.list}',
    );
  }
  final oldNodes = old.nodes(before);
  final newNodes = next.nodes(after);
  final known = {...oldNodes.keys, ...before.recurse.keys};
  if (before.rejectUnknown) {
    if (!after.rejectUnknown) {
      add(
        'unknown_nodes_allowed',
        ['nodes', 'rejectUnknown'],
        true,
        false,
        'undeclared node types are now possible',
      );
    }
    final added = {...newNodes.keys, ...after.recurse.keys}.difference(known);
    for (final type in added) {
      add('node_added', ['nodes', type], null, type, 'node $type added');
    }
  }
  for (final MapEntry(key: type, value: name) in oldNodes.entries) {
    if (newNodes[type] case final newName?) {
      _compareShape(next.schema(newName), old.schema(name), (
        'node $type',
        ['nodes', type],
      ), add);
    } else if (!after.rejectUnknown || after.recurse.containsKey(type)) {
      add(
        'node_removed',
        ['nodes', type],
        type,
        null,
        'node $type is no longer declared',
      );
    }
  }
  for (final type in known) {
    final from = {...?before.recurse[type]};
    final to = {...?after.recurse[type]};
    for (final field in from.difference(to)) {
      add(
        'node_children_removed',
        ['nodes', type, 'children'],
        field,
        null,
        'node $type holds its nodes elsewhere, which requires review (removed $field)',
      );
    }
    for (final field in to.difference(from)) {
      add(
        'node_children_added',
        ['nodes', type, 'children'],
        null,
        field,
        'node $type holds its nodes elsewhere, which requires review (added $field)',
      );
    }
  }
}

void _compareArguments(Json old, Json next, _ReportIssue add) {
  Map<Object, Json> args(Json rpc) => {
    for (final (index, arg) in (rpc['parameters'] as List).cast<Json>().indexed)
      arg['name'] as String? ?? index: arg,
  };
  final before = args(old);
  final after = args(next);
  for (final entry in before.entries) {
    final name = entry.key;
    final path = ['request', 'arguments', name];
    final parameter = after[name];
    if (parameter == null) {
      add(
        'argument_removed',
        path,
        entry.value,
        null,
        'request argument $name removed',
      );
      continue;
    }
    if (entry.value['required'] != true && parameter['required'] == true) {
      add(
        'argument_required',
        [...path, 'required'],
        false,
        true,
        'request argument $name became required',
      );
    }
    if (entry.value['type'] != parameter['type']) {
      add(
        'sql_type_changed',
        [...path, 'sqlType'],
        entry.value['type'],
        parameter['type'],
        'request argument $name SQL type changed',
      );
    }
    final accepted = (parameter['enum'] as Json?)?['values'] as List?;
    final oldValues = (entry.value['enum'] as Json?)?['values'] as List?;
    if (accepted != null) {
      if (oldValues == null) {
        add(
          'argument_enum_restricted',
          [...path, 'enum'],
          entry.value['type'],
          _sortedValues(accepted),
          'request argument $name no longer accepts all previous enum values',
        );
      } else {
        for (final removed in oldValues.where(
          (value) => !accepted.contains(value),
        )) {
          add(
            'enum_value_removed',
            [...path, 'enum'],
            [removed],
            null,
            'request argument $name no longer accepts enum value ${jsonEncode(removed)}',
          );
        }
      }
    }
  }
  for (final entry in after.entries) {
    if (!before.containsKey(entry.key) && entry.value['required'] == true) {
      add(
        'required_argument_added',
        ['request', 'arguments', entry.key],
        null,
        entry.value,
        'request argument ${entry.key} added as required',
      );
    }
  }
}

typedef _SchemaPath = (String label, List<Object> parts);

/// Every value of [producer] has to fit [consumer].
void _compareShape(
  Object? producer,
  Object? consumer,
  _SchemaPath path,
  _ReportIssue add, {
  bool request = false,
}) {
  final comparison = _Comparison(producer, consumer, add, request);
  if (producer is Json && consumer is Json) {
    final (label, parts) = path;
    final from = schemaDraft(producer, label);
    final to = schemaDraft(consumer, label);
    if (from != to) {
      comparison.issue(
        'schema_draft_changed',
        [...parts, r'$schema'],
        from,
        to,
        '$label JSON Schema draft changed and requires review',
      );
    }
  }
  comparison.compare(producer, consumer, path, {});
}

final class _Comparison {
  _Comparison(this.producerRoot, this.consumerRoot, this.report, this.request);

  final Object? producerRoot;
  final Object? consumerRoot;
  final _ReportIssue report;
  final bool request;

  /// Definitions already compared. One is reported where it is first used.
  final _definitions = <(Object, Object)>{};

  void issue(
    String kind,
    List<Object> path,
    Object? produced,
    Object? accepted,
    String message,
  ) => report(
    kind,
    path,
    request ? produced : accepted,
    request ? accepted : produced,
    message,
  );

  void _enumValue(_SchemaPath path, Object? value) {
    final (label, parts) = path;
    issue(
      request ? 'enum_value_removed' : 'enum_value_added',
      [...parts, 'enum'],
      [value],
      null,
      '$label enum or constant does not accept ${jsonEncode(value)}',
    );
  }

  void compare(
    Object? produced,
    Object? accepted,
    _SchemaPath path,
    Set<(Object?, Object?)> visited,
  ) {
    if (accepted == null || accepted == true || produced == false) return;
    final seen = {...visited};
    if (!seen.add((produced, accepted))) return;
    final (label, parts) = path;
    if (accepted == false) {
      return issue(
        'schema_rejected',
        parts,
        _schemaValue(produced, producerRoot),
        false,
        '$label is no longer accepted',
      );
    }
    if (accepted is! Json) throw FormatException('$label is not a JSON Schema');
    if (produced is Json && _same(produced, accepted)) return;
    final from = produced is Json ? produced : const <String, dynamic>{};
    final to = accepted;
    if (from.containsKey(r'$ref') || to.containsKey(r'$ref')) {
      final source = _parts(from, producerRoot);
      final targets = _parts(to, consumerRoot);
      if (source == null || targets == null) {
        return issue(
          'schema_reference_changed',
          [...parts, r'$ref'],
          _schemaValue(from, producerRoot),
          _schemaValue(to, consumerRoot),
          '$label has a changed reference requiring review',
        );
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
    final toValues = _values(to);
    if (fromValues != null && _references(to).isEmpty) {
      final root = consumerRoot;
      final schema = wireSchema({
        if (root is Json) r'$schema': ?root[r'$schema'],
        ...to,
      });
      for (final value in fromValues) {
        if (schema.validate(value).isValid) continue;
        if (toValues != null && !toValues.any((item) => _equal(item, value))) {
          _enumValue(path, value);
        } else {
          issue(
            'schema_value_rejected',
            parts,
            [value],
            _schemaValue(to, consumerRoot),
            '$label enum or constant does not accept ${jsonEncode(value)}',
          );
        }
      }
      return;
    }
    final fromTypes = _types(from, fromValues);
    final toTypes = _types(to, null);
    if (toTypes != null) {
      if (fromTypes == null) {
        issue(
          'schema_types_unbounded',
          [...parts, 'type'],
          _schemaValue(from, producerRoot),
          _sortedValues(toTypes),
          '$label types may no longer fit',
        );
      } else {
        for (final type in fromTypes) {
          if (toTypes.contains(type) ||
              type == 'integer' && toTypes.contains('number')) {
            continue;
          }
          issue(
            'schema_type_incompatible',
            [...parts, 'type'],
            [type],
            _sortedValues(toTypes),
            '$label types may no longer fit',
          );
        }
      }
    }
    if (toValues != null) {
      if (fromValues == null) {
        issue(
          'schema_enum_unbounded',
          [...parts, 'enum'],
          _schemaValue(from, producerRoot),
          _sortedValues(toValues),
          '$label enum or constant does not accept all produced values',
        );
      } else {
        for (final value in fromValues) {
          if (!toValues.any((item) => _equal(item, value))) {
            _enumValue(path, value);
          }
        }
      }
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
          issue(
            'schema_bound_tightened',
            [...parts, key],
            oldLimit,
            limit,
            '$label constraint $key tightened',
          );
        }
      }
    }
    for (final (types, keys) in _exact) {
      if (!may(types)) continue;
      for (final key in keys) {
        if (to[key] != null && !_equal(from[key], to[key])) {
          issue(
            'schema_constraint_changed',
            [...parts, key],
            from[key],
            to[key],
            '$label constraint $key changed and requires review',
          );
        }
      }
    }
    for (final key in _complex) {
      final source = {key: ?from[key]};
      final target = {key: ?to[key]};
      if (!_same(source, target)) {
        issue(
          'schema_constraint_changed',
          [...parts, key],
          _schemaValue(source, producerRoot),
          _schemaValue(target, consumerRoot),
          '$label constraint $key changed and requires review',
        );
      }
    }
  }

  void _compareFields(
    Json from,
    Json to,
    _SchemaPath path,
    Set<(Object?, Object?)> seen,
  ) {
    final oldFields = (from['properties'] as Json?) ?? const {};
    final newFields = (to['properties'] as Json?) ?? const {};
    final (label, parts) = path;
    final oldRequired = ((from['required'] as List?) ?? const []).toSet();
    final newRequired = ((to['required'] as List?) ?? const [])
        .cast<String>()
        .toSet();
    for (final field in newRequired.difference(oldRequired)) {
      issue(
        'schema_field_missing',
        [...parts, 'properties', field, 'required'],
        {
          'required': false,
          'schema': _schemaValue(oldFields[field], producerRoot),
        },
        {
          'required': true,
          'schema': _schemaValue(newFields[field], consumerRoot),
        },
        '$label.$field may be missing but is required',
      );
    }
    final oldExtra = from['additionalProperties'] ?? true;
    final newExtra = to['additionalProperties'] ?? true;
    for (final key in {...oldFields.keys, ...newFields.keys}.toList()..sort()) {
      compare(oldFields[key] ?? oldExtra, newFields[key] ?? newExtra, (
        '$label.$key',
        [...parts, 'properties', key],
      ), seen);
    }
    compare(oldExtra, newExtra, (
      '$label additional fields',
      [...parts, 'additionalProperties'],
    ), seen);
  }

  void _compareItems(
    Json from,
    Json to,
    _SchemaPath path,
    Set<(Object?, Object?)> seen,
  ) {
    final (label, parts) = path;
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
        ('$label[$index]', [...parts, 'items', index]),
        seen,
      );
    }
    compare(oldRest, newRest, ('$label[]', [...parts, 'items']), seen);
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
          List() when const {'type', 'enum', 'required'}.contains(key) =>
            _sortedValues(value),
          _ when schemaChildren.contains(key) => _canonical(value),
          _ => value,
        },
  };
}

List<Object?> _sortedValues(Iterable<Object?> values) =>
    values.toList()..sort((a, b) => _text(a).compareTo(_text(b)));

/// Includes the contents of referenced definitions in a changed schema fragment.
Object? _schemaValue(Object? schema, Object? root) {
  final value = _canonical(schema);
  final references = <String, Object?>{};
  void collect(Object? node) {
    for (final ref in _references(node)) {
      if (references.containsKey(ref)) continue;
      final resolved = _canonical(_resolve(ref, root));
      references[ref] = resolved;
      collect(resolved);
    }
  }

  collect(value);
  if (references.isEmpty) return value;
  return {
    'schema': value,
    'references': references,
    if (references.values.contains(null)) 'document': root,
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
