typedef Json = Map<String, dynamic>;

final class ContractOptions {
  const ContractOptions({
    required this.schema,
    required this.callerRole,
    this.roles = const [],
    this.rpcClass = 'ApiRpc',
    this.readsSchema = 'test_harness',
    this.readsClass = 'TestHarnessDb',
    this.generatorPath = 'pg_dart_contract',
    this.dispatcher,
    this.nestedNodes,
    this.objectForUndeclaredResponse = false,
    this.validateOnly = const {},
    this.unknownVariants = false,
  });

  factory ContractOptions.fromJson(Json json) => ContractOptions(
    schema: json['schema'] as String,
    callerRole: json['callerRole'] as String,
    roles: (json['roles'] as List?)?.cast<String>().toList() ?? const [],
    rpcClass: json['rpcClass'] as String? ?? 'ApiRpc',
    readsSchema: json['readsSchema'] as String? ?? 'test_harness',
    readsClass: json['readsClass'] as String? ?? 'TestHarnessDb',
    generatorPath: json['generatorPath'] as String? ?? 'pg_dart_contract',
    dispatcher: switch (json['dispatcher']) {
      final Json config => DispatcherOptions(
        rpc: config['rpc'] as String,
        key: config['key'] as String,
        input: config['input'] as String,
        decoder: config['decoder'] as String,
      ),
      _ => null,
    },
    nestedNodes: switch (json['nestedNodes']) {
      final Json config => NestedNodesOptions(
        declaredIn: config['declaredIn'] as String,
        response: config['response'] as String,
        list: config['list'] as String,
        recurse: {
          for (final entry
              in ((config['recurse'] as Json?) ?? const {}).entries)
            entry.key: switch (entry.value) {
              final List paths => paths.cast<String>(),
              final path => [path as String],
            },
        },
        rejectUnknown: config['rejectUnknown'] == true,
        requestPathField: config['requestPathField'] as String?,
      ),
      _ => null,
    },
    objectForUndeclaredResponse: json['objectForUndeclaredResponse'] == true,
    validateOnly: {...?(json['validateOnly'] as List?)?.cast<String>()},
    unknownVariants: json['unknownVariants'] == true,
  );

  final String schema;
  final String callerRole;
  final List<String> roles;
  final String rpcClass;
  final String readsSchema;
  final String readsClass;
  final String generatorPath;
  final DispatcherOptions? dispatcher;
  final NestedNodesOptions? nestedNodes;
  final bool objectForUndeclaredResponse;

  /// Schemas that check responses but get no Dart classes.
  final Set<String> validateOnly;

  /// Gives every sealed class a variant that keeps the JSON it cannot decode, so a
  /// newer server does not break an older client. Validation stays strict.
  final bool unknownVariants;
}

final class DispatcherOptions {
  const DispatcherOptions({
    required this.rpc,
    required this.key,
    required this.input,
    required this.decoder,
  });

  final String rpc;
  final String key;
  final String input;
  final String decoder;
}

final class NestedNodesOptions {
  const NestedNodesOptions({
    required this.declaredIn,
    required this.response,
    required this.list,
    this.recurse = const {},
    this.rejectUnknown = false,
    this.requestPathField,
  });

  final String declaredIn;
  final String response;
  final String list;

  /// Where each node type holds further nodes, such as `children` or
  /// `columns[].children`. A path may end at one node or at a list of them.
  final Map<String, List<String>> recurse;

  /// Refuses a node whose type is neither declared nor listed in [recurse].
  final bool rejectUnknown;

  /// The request field that names the response in error messages, such as a route.
  final String? requestPathField;
}
