import 'model.dart';
import 'options.dart';

/// Everything a caller can do: an RPC, or one action of a dispatcher RPC.
final class Operation {
  const Operation({
    required this.rpc,
    this.action,
    this.input,
    this.arguments = const [],
    this.dispatcher,
    this.errors,
    this.traits,
  });

  final String rpc;
  final String? action;

  /// The JSON Schema of an action's input. An RPC has SQL arguments instead.
  final Object? input;

  /// The names of the SQL arguments of its RPC.
  final List<String> arguments;
  final DispatcherOptions? dispatcher;

  /// The errors it may answer with beside the common ones, or null when undeclared.
  final List<String>? errors;

  /// The traits its source declares. The contract can declare them in a section instead.
  final Object? traits;

  /// How responses, coverage and error messages refer to it.
  String get id => action == null ? rpc : '$rpc.$action';

  /// What to send to [rpc] for [input].
  Json body(Json input) => dispatcher == null
      ? input
      : {dispatcher!.key: action, dispatcher!.input: input};

  /// The generated input class.
  String get inputName =>
      dartName('${dispatcher!.inputPrefix}_${action}_input', upper: true);

  /// [input], with an object that takes no fields written as one.
  Json? get inputSchema {
    final schema = input;
    if (schema is! Json) return null;
    return schema['type'] == 'object' &&
            schema['additionalProperties'] == false &&
            schema['properties'] == null
        ? {...schema, 'properties': const <String, dynamic>{}}
        : schema;
  }
}

Iterable<Json> callableRpcs(Json contract, ContractOptions options) =>
    contract['apiUsable'] == false
    ? const Iterable<Json>.empty()
    : (contract['rpcs'] as Json).values.cast<Json>().where(
        (rpc) => rpc['effectiveExecute'][options.callerRole] == true,
      );

/// The operations [ContractOptions.callerRole] may call, in a stable order.
List<Operation> readOperations(
  Json contract,
  ContractOptions options, {
  bool requireDispatchers = true,
}) {
  final dispatchers = options.dispatcherByRpc;
  final rpcs = {
    for (final rpc in callableRpcs(contract, options))
      rpc['name'] as String: rpc,
  };
  if (requireDispatchers) {
    for (final rpc in dispatchers.keys) {
      if (!rpcs.containsKey(rpc)) {
        throw FormatException('Unknown dispatcher RPC $rpc');
      }
    }
  }
  return [
    for (final MapEntry(key: rpc, value: definition) in rpcs.entries)
      if (dispatchers[rpc] case final dispatcher?)
        for (final entry in dispatcherActions(contract, dispatcher).entries)
          Operation(
            rpc: rpc,
            action: entry.key,
            input: (entry.value as Json)['schema'],
            arguments: _arguments(definition),
            dispatcher: dispatcher,
            errors: _errors(contract, '$rpc.${entry.key}', entry.value as Json),
            traits: entry.value['traits'],
          )
      else
        Operation(
          rpc: rpc,
          arguments: _arguments(definition),
          errors: _errors(contract, rpc, const {}),
        ),
  ]..sort((a, b) => a.id.compareTo(b.id));
}

Map<String, String> operationMembers(List<Operation> operations) {
  final used = {
    'name',
    'index',
    'values',
    'wireValue',
    'rpc',
    'action',
    'tryFromWire',
    'hashCode',
    'runtimeType',
    'toString',
    'noSuchMethod',
  };
  return {
    for (final operation in operations)
      operation.id: uniqueName(
        dartName(operation.id.replaceAll('.', '_')),
        used,
      ),
  };
}

List<String> _arguments(Json rpc) => [
  for (final parameter in (rpc['parameters'] as List).cast<Json>())
    ?parameter['name'] as String?,
];

List<String>? _errors(Json contract, String id, Json action) {
  final declared = (contract['operationErrors'] as Json?)?[id];
  if (declared != null && action['errors'] != null) {
    throw FormatException('The errors of $id are declared twice');
  }
  return ((declared ?? action['errors']) as List?)?.cast<String>();
}

/// The errors every operation may answer with, such as an expired session.
List<String> commonErrors(Json contract) =>
    ((contract['operationErrors'] as Json?)?['*'] as List?)?.cast<String>() ??
    const [];

/// The HTTP status of every declared error, once the declarations agree.
Map<String, int> readErrors(Json contract, ContractOptions options) {
  for (final entry
      in (options.errors?.infrastructure ?? const <String, Set<int>>{})
          .entries) {
    if (entry.key.isEmpty ||
        entry.value.isEmpty ||
        entry.value.any((status) => status < 400 || status >= 600)) {
      throw FormatException('Invalid infrastructure error ${entry.key}');
    }
  }
  final catalog = (contract['errors'] as Json?) ?? const {};
  if (options.errors case ErrorOptions(field: 'code', :final infrastructure)) {
    for (final error in infrastructure.keys.where(catalog.containsKey)) {
      throw FormatException('Error $error is also an infrastructure error');
    }
  }
  final operations = readOperations(contract, options);
  final ids = {for (final operation in operations) operation.id};
  for (final MapEntry(key: id, :value)
      in ((contract['operationErrors'] as Json?) ?? const {}).entries) {
    if (value is! List || value.any((code) => code is! String)) {
      throw FormatException('Expected an error list for $id');
    }
    if (id != '*' && !ids.contains(id)) {
      throw FormatException('Errors are declared for an unknown operation $id');
    }
  }
  final used = {
    ...commonErrors(contract),
    for (final operation in operations) ...?operation.errors,
  };
  for (final error in used) {
    if (!catalog.containsKey(error)) {
      throw FormatException('Unknown error $error');
    }
  }
  return {
    for (final entry in catalog.entries)
      entry.key: switch (entry.value) {
        {'status': final int status}
            when status >= 400 && status < 600 && used.contains(entry.key) =>
          status,
        _ when !used.contains(entry.key) => throw FormatException(
          'Unused error ${entry.key}',
        ),
        _ => throw FormatException('Error ${entry.key} needs an HTTP status'),
      },
  };
}

Json dispatcherActions(Json contract, DispatcherOptions dispatcher) =>
    (contract[dispatcher.section] as Json?) ?? const {};
