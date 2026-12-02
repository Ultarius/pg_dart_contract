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
    this.dispatchers = const [],
    this.nestedNodes,
    this.objectForUndeclaredResponse = false,
    this.validateOnly = const {},
    this.unknownVariants = false,
    this.unknownResponseEnums = false,
    this.strictNumbers = false,
    this.strictRowChanges = false,
    this.typedCalls = false,
    this.callImport,
    this.tablesClass = 'TestTables',
    this.errors,
    this.actorEnum,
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
      final Json config => DispatcherOptions.fromJson(config),
      _ => null,
    },
    dispatchers: [
      for (final config in (json['dispatchers'] as List?) ?? const [])
        DispatcherOptions.fromJson(config as Json),
    ],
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
        nodeClass: config['nodeClass'] as String?,
      ),
      _ => null,
    },
    objectForUndeclaredResponse: json['objectForUndeclaredResponse'] == true,
    validateOnly: {...?(json['validateOnly'] as List?)?.cast<String>()},
    unknownVariants: json['unknownVariants'] == true,
    unknownResponseEnums: json['unknownResponseEnums'] == true,
    strictNumbers: json['strictNumbers'] == true,
    strictRowChanges: json['strictRowChanges'] == true,
    typedCalls: json['typedCalls'] == true,
    callImport: json['callImport'] as String?,
    tablesClass: json['tablesClass'] as String? ?? 'TestTables',
    errors: switch (json['errors']) {
      final Json config => ErrorOptions(
        enumName: config['enumName'] as String,
        field: config['field'] as String? ?? 'hint',
        infrastructure: {
          for (final entry
              in ((config['infrastructure'] as Json?) ?? const {}).entries)
            entry.key: (entry.value as List).cast<int>().toSet(),
        },
        requireDeclared: config['requireDeclared'] == true,
      ),
      _ => null,
    },
    actorEnum: json['actorEnum'] as String?,
  );

  final String schema;
  final String callerRole;
  final List<String> roles;
  final String rpcClass;
  final String readsSchema;
  final String readsClass;
  final String generatorPath;
  final DispatcherOptions? dispatcher;

  /// Further dispatchers, for an API with more than one.
  final List<DispatcherOptions> dispatchers;
  final NestedNodesOptions? nestedNodes;

  Map<String, DispatcherOptions> get dispatcherByRpc {
    final result = <String, DispatcherOptions>{};
    for (final config in [?dispatcher, ...dispatchers]) {
      if (result.containsKey(config.rpc)) {
        throw FormatException('Duplicate dispatcher RPC ${config.rpc}');
      }
      result[config.rpc] = config;
    }
    return result;
  }

  final bool objectForUndeclaredResponse;

  /// Schemas that check responses but get no Dart classes.
  final Set<String> validateOnly;

  /// Gives every sealed class a variant that keeps the JSON it cannot decode, so a
  /// newer server does not break an older client. Validation stays strict.
  final bool unknownVariants;

  /// Decodes unfamiliar response enum labels as an `unknown` member. The response they
  /// are part of writes them back as they were received.
  final bool unknownResponseEnums;

  /// Requires exact numeric data to use strings or bounded safe integers on the wire.
  final bool strictNumbers;

  /// Requires fixtures to account for every changed column of an updated row.
  final bool strictRowChanges;

  /// Gives every call the type of its declared response, and a decoder for it.
  final bool typedCalls;

  /// The library that declares `RpcCall<T>`, for [typedCalls] of several contracts that one
  /// client sends. [rpcCallSource] is that class, which needs no package.
  final String? callImport;

  /// The class of the reads that generateDartTables makes.
  final String tablesClass;

  /// Generates an enum of the actors the traits name.
  final String? actorEnum;

  /// How a failed call says which declared error it is.
  final ErrorOptions? errors;
}

/// PostgREST answers a failure with `{code, message, details, hint}`. The message is for
/// people and may change, so one field carries a stable identifier instead, such as
/// `raise exception using errcode = 'PT409', message = '…', hint = 'stale_preview'`.
final class ErrorOptions {
  const ErrorOptions({
    required this.enumName,
    this.field = 'hint',
    this.infrastructure = const {},
    this.requireDeclared = false,
  });

  final String enumName;
  final String field;

  /// Native `code` values and HTTP statuses accepted independently of [field].
  final Map<String, Set<int>> infrastructure;

  /// Lets an operation without declared errors answer with the common ones only, rather
  /// than with any error.
  final bool requireDeclared;
}

final class DispatcherOptions {
  const DispatcherOptions({
    required this.rpc,
    required this.key,
    required this.input,
    this.decoder,
    this.section = 'actions',
    this.inputClass,
    this.inputPrefix = '',
  });

  factory DispatcherOptions.fromJson(Json json) => DispatcherOptions(
    rpc: json['rpc'] as String,
    key: json['key'] as String,
    input: json['input'] as String,
    decoder: json['decoder'] as String?,
    section: json['section'] as String? ?? 'actions',
    inputClass: json['inputClass'] as String?,
    inputPrefix: json['inputPrefix'] as String? ?? '',
  );

  final String rpc;
  final String key;
  final String input;
  final String? decoder;

  /// The snapshot section that holds the input schemas of the actions.
  final String section;

  /// Generates a typed input for every action, as the variants of this sealed class.
  final String? inputClass;

  /// Keeps the inputs of two dispatchers with the same action apart.
  final String inputPrefix;
}

final class NestedNodesOptions {
  const NestedNodesOptions({
    required this.declaredIn,
    required this.response,
    required this.list,
    this.recurse = const {},
    this.rejectUnknown = false,
    this.requestPathField,
    this.nodeClass,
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

  /// Generates a sealed class of the declared nodes, and a function that lists them.
  final String? nodeClass;
}
