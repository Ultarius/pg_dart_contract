import 'dart:convert';

import 'package:json_schema/json_schema.dart';

import 'operations.dart';
import 'options.dart';
import 'schema_policy.dart';
import 'sql_types.dart';

/// Matches requests and responses against the same snapshot in offline and live tests.
final class DbContract {
  DbContract.fromJson(String source, this.options) {
    final snapshot = jsonDecode(source) as Json;
    if (snapshot['version'] != 1) {
      throw const FormatException('Unknown contract version');
    }
    checkSchemas(snapshot, options);

    for (final rpc in (snapshot['rpcs'] as Json).values.cast<Json>()) {
      if (rpc['effectiveExecute'][options.callerRole] != true) continue;
      final name = rpc['name'] as String;
      if (_requests.containsKey(name)) {
        throw FormatException('Ambiguous request for RPC $name');
      }
      if (rpc['mediaType'] case final String type) _mediaTypes[name] = type;
      if (const {'s', 'i'}.contains(rpc['volatility'])) _readOnly.add(name);
      final parameters = (rpc['parameters'] as List).cast<Json>();
      _requests[name] = JsonSchema.create({
        'type': 'object',
        'additionalProperties': false,
        'required': [
          for (final parameter in parameters)
            if (parameter['required'] == true) parameter['name'],
        ],
        'properties': {
          for (final parameter in parameters)
            parameter['name'] as String: sqlArgument(
              parameter,
              'RPC $name.${parameter['name']}',
            ).jsonSchema(nullable: parameter['required'] != true),
        },
      });
    }

    _actions = {
      for (final dispatcher in _dispatchers.values)
        dispatcher.rpc: {
          for (final entry
              in ((snapshot[dispatcher.section] as Json?) ?? const {}).entries)
            if (entry.value['schema'] case final Json schema)
              entry.key: wireSchema(schema),
        },
    };
    if (options.errors != null) {
      _errors = readErrors(snapshot, options);
      _common = commonErrors(snapshot).toSet();
      for (final operation in readOperations(snapshot, options)) {
        if (operation.errors case final errors?) {
          _operationErrors[operation.id] = errors.toSet();
        }
      }
    }
    final schemas = _schemas(snapshot['schemas'], (entry) => entry);
    _responses = _references(snapshot['responses'], schemas);
    final nodes = options.nestedNodes;
    _nodes = nodes == null
        ? const {}
        : _references(snapshot[nodes.declaredIn], schemas);
  }

  final ContractOptions options;
  final _requests = <String, JsonSchema>{};
  final _mediaTypes = <String, String>{};
  final _readOnly = <String>{};
  late final _dispatchers = options.dispatcherByRpc;
  late final Map<String, Map<String, JsonSchema>> _actions;
  late final Map<String, JsonSchema> _responses;
  late final Map<String, JsonSchema> _nodes;

  var _errors = const <String, int>{};
  var _common = const <String>{};
  final _operationErrors = <String, Set<String>>{};

  Set<String> get declaredResponses => _responses.keys.toSet();

  /// Every declared error of an operation, such as `submit.confirm_import!stale_preview`,
  /// and once each that any operation may answer with, such as `*!sign_in_required`.
  Set<String> get declaredErrors => {
    for (final error in _common) '*!$error',
    for (final entry in _operationErrors.entries)
      for (final error in entry.value) '${entry.key}!$error',
  };

  /// The declared responses and errors that [exercised], of one transport or several,
  /// leaves out.
  Set<String> unexercised(Iterable<String> exercised) =>
      {...declaredResponses, ...declaredErrors}.difference(exercised.toSet());

  /// Returns the declared error a refused call answered with, when there is one. An
  /// operation that declares its errors may answer with no other.
  String? validateError(String rpc, Object? request, int status, Object? body) {
    final field = options.errors?.field;
    if (field == null ||
        body is! Json ||
        !body.containsKey('code') ||
        !body.containsKey('message')) {
      return null;
    }
    final dispatcher = _dispatchers[rpc];
    final id = dispatcher == null || request is! Json
        ? rpc
        : '$rpc.${request[dispatcher.key]}';
    final error = body[field];
    // A known application code retains its operation and status checks.
    final infrastructure = options.errors!.infrastructure[body['code']];
    if (!_errors.containsKey(error) && infrastructure != null) {
      if (!infrastructure.contains(status)) {
        throw FormatException(
          '$id answered ${body['code']} with unexpected HTTP status $status',
        );
      }
      return null;
    }
    final declared =
        _operationErrors[id] ??
        (options.errors!.requireDeclared ? const <String>{} : null);
    if (declared != null &&
        !declared.contains(error) &&
        !_common.contains(error)) {
      throw FormatException(
        '$id answered $status with the undeclared error $error: ${body['message']}',
      );
    }
    if (_errors[error] case final expected? when expected != status) {
      throw FormatException(
        '$id answered $error with status $status instead of $expected',
      );
    }
    if (declared?.contains(error) == true) return '$id!$error';
    return _common.contains(error) ? '*!$error' : null;
  }

  void validateRequest(String rpc, Object? body) {
    final schema = _requests[rpc];
    if (schema == null) throw FormatException('Unknown RPC $rpc');
    _validate('$rpc request', schema, body);
    if (_dispatchers[rpc] case final dispatcher?) {
      final payload = body as Json;
      final action = payload[dispatcher.key];
      final actionSchema = _actions[rpc]![action];
      if (actionSchema == null) throw FormatException('Unknown action $action');
      _validate('$action input', actionSchema, payload[dispatcher.input]);
    }
  }

  /// Whether a successful response is JSON, rather than bytes of a media type.
  bool returnsJson(String rpc) => !_mediaTypes.containsKey(rpc);

  void validateSingularResponse(String rpc, Json request) {
    final key = _responseKey(rpc, request);
    final schema = _responses[key];
    if (!returnsJson(rpc) || (schema != null && !_allowsObject(schema))) {
      throw FormatException(
        '$key response does not support a singular Accept header',
      );
    }
  }

  static bool _allowsObject(JsonSchema schema, [Set<JsonSchema>? visited]) {
    final seen = visited ?? Set<JsonSchema>.identity();
    if (!seen.add(schema)) return true;
    try {
      if (schema.schemaBool == false) return false;
      if (schema.typeList case final types?
          when !types.any((type) => '$type' == 'object')) {
        return false;
      }
      if (schema.hasConst && schema.constValue is! Json) return false;
      // Without an enum this list is empty.
      if (schema.enumValues case final List values
          when values.isNotEmpty && !values.any((value) => value is Json)) {
        return false;
      }
      if (schema.ref case final ref?) {
        if (!_allowsObject(schema.resolvePath(ref), seen)) return false;
      }
      if (!schema.allOf.every((part) => _allowsObject(part, seen))) {
        return false;
      }
      return [schema.anyOf, schema.oneOf].every(
        (parts) =>
            parts.isEmpty || parts.any((part) => _allowsObject(part, seen)),
      );
    } finally {
      seen.remove(schema);
    }
  }

  /// The arguments of a GET, which PostgREST allows for functions that only read.
  Json queryArguments(String rpc, Map<String, String> query) {
    final schema = _requests[rpc];
    if (schema == null) throw FormatException('Unknown RPC $rpc');
    if (!_readOnly.contains(rpc)) {
      throw FormatException('RPC $rpc may write, so it needs a POST');
    }
    return {
      for (final entry in query.entries)
        entry.key: _queryValue(schema.properties[entry.key], entry.value),
    };
  }

  static Object? _queryValue(JsonSchema? schema, String value) {
    final types = [...?schema?.typeList?.map((type) => '$type')];
    if (types.contains('integer')) return int.tryParse(value) ?? value;
    if (types.contains('number')) return num.tryParse(value) ?? value;
    if (types.contains('boolean')) {
      return switch (value.trim().toLowerCase()) {
        '1' ||
        't' ||
        'tr' ||
        'tru' ||
        'true' ||
        'y' ||
        'ye' ||
        'yes' ||
        'on' => true,
        '0' ||
        'f' ||
        'fa' ||
        'fal' ||
        'fals' ||
        'false' ||
        'n' ||
        'no' ||
        'of' ||
        'off' => false,
        _ => value,
      };
    }
    return value;
  }

  /// Returns the response declaration exercised by a successful call, when present.
  String? validateResponse(String rpc, Json request, Object? body) {
    final key = _responseKey(rpc, request);
    final schema = _responses[key];
    if (schema == null) {
      if (options.objectForUndeclaredResponse && body is! Json) {
        throw FormatException('$key response must be an object');
      }
      return null;
    }
    _validate('$key response', schema, body);
    final nodes = options.nestedNodes;
    if (nodes != null && rpc == nodes.response) {
      final list = body is Json ? body[nodes.list] : null;
      if (list is! List) {
        throw FormatException('Expected list $key.${nodes.list}');
      }
      final route = request[nodes.requestPathField];
      final source = route is String && route.isNotEmpty ? route : key;
      _validateNodes(list, '$source.${nodes.list}', nodes);
    }
    return key;
  }

  String _responseKey(String rpc, Json request) {
    final dispatcher = _dispatchers[rpc];
    final actionKey = dispatcher != null
        ? '$rpc.${request[dispatcher.key]}'
        : rpc;
    return _responses.containsKey(actionKey) || !_responses.containsKey(rpc)
        ? actionKey
        : rpc;
  }

  void _validateNodes(Object? value, String path, NestedNodesOptions options) {
    if (value is List) {
      for (var index = 0; index < value.length; index++) {
        _validateNodes(value[index], '$path[$index]', options);
      }
      return;
    }
    if (value is! Json) return;
    final type = value['type'];
    final schema = _nodes[type];
    final fields = options.recurse[type];
    if (schema == null && fields == null && options.rejectUnknown) {
      throw FormatException('$path has the undeclared node type $type');
    }
    if (schema != null) _validate('$path ($type)', schema, value);
    for (final field in fields ?? const <String>[]) {
      _visit(value, field.split('.'), path, options);
    }
  }

  void _visit(
    Object? value,
    List<String> segments,
    String path,
    NestedNodesOptions options,
  ) {
    if (segments.isEmpty) return _validateNodes(value, path, options);
    if (value is! Json) return;
    final list = segments.first.endsWith('[]');
    final key = list
        ? segments.first.substring(0, segments.first.length - 2)
        : segments.first;
    final rest = segments.sublist(1);
    final child = value[key];
    if (!list) return _visit(child, rest, '$path.$key', options);
    if (child is! List) return;
    for (var index = 0; index < child.length; index++) {
      _visit(child[index], rest, '$path.$key[$index]', options);
    }
  }

  static Map<String, JsonSchema> _schemas(
    Object? value,
    Json Function(Json) source,
  ) => ((value as Json?) ?? const <String, dynamic>{}).map(
    (name, definition) =>
        MapEntry(name, wireSchema(source(definition as Json))),
  );

  static Map<String, JsonSchema> _references(
    Object? value,
    Map<String, JsonSchema> schemas,
  ) => ((value as Json?) ?? const <String, dynamic>{}).map(
    (name, reference) => MapEntry(
      name,
      schemas[reference] ??
          (throw FormatException('Unknown schema $reference for $name')),
    ),
  );

  static void _validate(String label, JsonSchema schema, Object? data) {
    final result = schema.validate(data);
    if (!result.isValid) {
      throw FormatException(
        '$label violates the database contract: ${result.errors.join(', ')}',
      );
    }
  }
}
