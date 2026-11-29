import 'dart:convert';

import 'package:json_schema/json_schema.dart';

import 'options.dart';
import 'sql_types.dart';

/// Matches requests and responses against the same snapshot in offline and live tests.
final class DbContract {
  DbContract.fromJson(String source, this.options) {
    final snapshot = jsonDecode(source) as Json;
    if (snapshot['version'] != 1) {
      throw const FormatException('Unknown contract version');
    }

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

    _actions = _schemas(
      snapshot['actions'],
      (entry) => entry['schema'] as Json,
    );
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
  late final Map<String, JsonSchema> _actions;
  late final Map<String, JsonSchema> _responses;
  late final Map<String, JsonSchema> _nodes;

  Set<String> get declaredResponses => _responses.keys.toSet();

  void validateRequest(String rpc, Object? body) {
    final schema = _requests[rpc];
    if (schema == null) throw FormatException('Unknown RPC $rpc');
    _validate('$rpc request', schema, body);
    final dispatcher = options.dispatcher;
    if (dispatcher != null && rpc == dispatcher.rpc) {
      final payload = body as Json;
      final action = payload[dispatcher.key];
      final actionSchema = _actions[action];
      if (actionSchema == null) throw FormatException('Unknown action $action');
      _validate('$action input', actionSchema, payload[dispatcher.input]);
    }
  }

  /// Whether a successful response is JSON, rather than bytes of a media type.
  bool returnsJson(String rpc) => !_mediaTypes.containsKey(rpc);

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
    if (types.contains('boolean')) return bool.tryParse(value) ?? value;
    return value;
  }

  /// Returns the response declaration exercised by a successful call, when present.
  String? validateResponse(String rpc, Json request, Object? body) {
    final dispatcher = options.dispatcher;
    final actionKey = dispatcher != null && rpc == dispatcher.rpc
        ? '$rpc.${request[dispatcher.key]}'
        : rpc;
    final key =
        _responses.containsKey(actionKey) || !_responses.containsKey(rpc)
        ? actionKey
        : rpc;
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
        MapEntry(name, JsonSchema.create(source(definition as Json))),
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
