import 'model.dart';
import 'operations.dart';
import 'options.dart';
import 'schema_policy.dart';
import 'snapshot.dart';
import 'sql_types.dart';
import 'traits.dart';

export 'reads.dart' show generateDartTestReads;

/// The class of every typed call, for the library that [ContractOptions.callImport] names.
const rpcCallSource = '''
/// A call and the type of its response.
final class RpcCall<T> {
  const RpcCall(this.name, this.body, this._decode);

  final String name;
  final Map<String, dynamic> body;
  final T Function(Object? json) _decode;

  T decode(Object? json) => _decode(json);

  /// The same call, with its response as something else.
  RpcCall<R> map<R>(R Function(T response) convert) =>
      RpcCall(name, body, (json) => convert(_decode(json)));
}
''';

String generateDartContract(Json contract, ContractOptions options) =>
    compileDartContract(contract, options).source;

/// Also exposes the stored enum identities used by generated table readers.
({String source, Map<String, String> responseEnums}) compileDartContract(
  Json contract,
  ContractOptions options, {
  bool allowEmptyActors = false,
  bool includeRpcArgument = false,
}) {
  final compiled = compileDartArtifacts(
    contract,
    options,
    allowEmptyActors: allowEmptyActors,
    includeRpcArgument: includeRpcArgument,
  );
  return (source: compiled.source, responseEnums: compiled.responseEnums);
}

typedef DartContractArtifacts = ({
  String source,
  String prefix,
  String errorEnum,
  String operationEnum,
  Map<String, String> operationTypes,
  Map<String, String> responseEnums,
  Map<String, List<String>> responseFields,
  Set<String> names,
});

DartContractArtifacts compileDartArtifacts(
  Json contract,
  ContractOptions options, {
  String? prefix,
  bool allowEmptyActors = false,
  bool includeRpcArgument = false,
}) {
  if (contract['version'] != 1) {
    throw const FormatException('Unknown contract version');
  }
  checkSchemas(contract, options);
  final schemas = (contract['schemas'] as Json?) ?? const {};
  final responses = (contract['responses'] as Json?) ?? const {};
  final nested = options.nestedNodes;
  final nodes = nested == null
      ? const <String, dynamic>{}
      : (contract[nested.declaredIn] as Json?) ?? const {};
  final dispatchers = options.dispatcherByRpc;
  final operations = readOperations(contract, options);
  final typed = [
    for (final operation in operations)
      if (operation.dispatcher?.inputClass != null &&
          !options.validateOnly.contains(operation.id))
        operation,
  ];
  final model = ResponseModel(
    unknownVariants: options.unknownVariants,
    unknownResponseEnums: options.unknownResponseEnums,
  );
  final rpcClass = dartName(options.rpcClass, upper: true);
  final stem =
      prefix ??
      (rpcClass.endsWith('Rpc') && rpcClass.length > 3
          ? rpcClass.substring(0, rpcClass.length - 3)
          : rpcClass);
  final operationEnum = '${stem}Operation';
  model.reserve('RpcCall', 'RPC helpers');
  model.reserve(rpcClass, 'RPC helpers');
  model.reserve(operationEnum, 'operations');
  final hasOptionalArguments = callableRpcs(contract, options).any(
    (rpc) => (rpc['parameters'] as List).cast<Json>().any(
      (parameter) => parameter['required'] != true,
    ),
  );
  if (includeRpcArgument || hasOptionalArguments || typed.isNotEmpty) {
    model.reserve('RpcArgument', 'RPC helpers');
  }
  final inputClasses = {
    for (final config in dispatchers.values)
      if (config.inputClass case final name?)
        config.rpc: dartName(name, upper: true),
  };
  for (final name in inputClasses.values) {
    model.reserve(name, 'action inputs');
  }
  final errors = options.errors == null
      ? const <String, int>{}
      : readErrors(contract, options);
  if (options.errors case final config?
      when errors.isEmpty &&
          config.infrastructure.isEmpty &&
          !config.requireDeclared) {
    throw const FormatException('No errors are declared');
  }
  final errorEnum = dartName(
    options.errors?.enumName ?? '${stem}Error',
    upper: true,
  );
  model.reserve(errorEnum, 'errors');
  readTraits(contract, options);
  final actors = readActors(contract);
  if (actors.isEmpty && options.actorEnum != null && !allowEmptyActors) {
    throw const FormatException('No actors are declared');
  }
  final actorEnum = options.actorEnum == null || actors.isEmpty
      ? null
      : dartName(options.actorEnum!, upper: true);
  if (actorEnum != null) {
    model.reserve(actorEnum, 'actors');
  }
  final nodeClass = nested?.nodeClass == null
      ? null
      : dartName(nested!.nodeClass!, upper: true);
  if (nodeClass != null) {
    model.reserve(nodeClass, 'nested nodes');
    model.reserve('${nodeClass}Unknown', 'nested nodes');
  }
  model.planNames({
    for (final entry in schemas.entries)
      if (!options.validateOnly.contains(entry.key)) entry.key: entry.value,
    for (final operation in typed) operation.inputName: ?operation.inputSchema,
  }, _argumentEnums(contract, options));
  final rpcs = _readRpcs(contract, options, model);

  for (final name in options.validateOnly) {
    if (!schemas.containsKey(name) &&
        !operations.any(
          (operation) =>
              operation.action != null &&
              operation.id == name &&
              operation.inputSchema != null,
        )) {
      throw FormatException('Unknown schema $name in validateOnly');
    }
  }
  for (final entry in schemas.entries) {
    if (!responses.containsValue(entry.key) &&
        !nodes.containsValue(entry.key)) {
      throw FormatException('Unused schema ${entry.key}');
    }
    if (options.validateOnly.contains(entry.key)) continue;
    model.readRoot(entry.key, entry.value);
  }
  for (final entry in responses.entries) {
    final parts = entry.key.split('.');
    final rpc = rpcs[parts.first];
    final type = model.roots[entry.value];
    final validated = options.validateOnly.contains(entry.value);
    if (rpc == null ||
        (type == null && !validated) ||
        (parts.length > 1 &&
            (parts.length != 2 ||
                !dispatchers.containsKey(parts.first) ||
                !dispatcherActions(
                  contract,
                  dispatchers[parts.first]!,
                ).containsKey(parts.last)))) {
      throw FormatException(
        'Response declaration does not match the API: ${entry.key}',
      );
    }
    if (rpc.mediaType != null) {
      throw FormatException(
        'RPC ${rpc.wireName} returns ${rpc.mediaType}, not JSON',
      );
    }
    if (type == null) continue;
    if (parts.length > 1 && (type.kind != ValueKind.dto || type.nullable)) {
      throw FormatException(
        'Dispatcher response ${entry.key} must be an object',
      );
    }
    final returns = rpc.returnType.toLowerCase();
    if ((returns.startsWith('setof ') || returns.startsWith('table(')) &&
        type.kind != ValueKind.list) {
      throw FormatException('Expected an array response for ${entry.key}');
    }
    if (returns == 'void' && type.kind != ValueKind.nil) {
      throw FormatException('Expected an empty response for ${entry.key}');
    }
  }
  for (final rpc in rpcs.values) {
    if (rpc.mediaType == null &&
        !const {'json', 'jsonb'}.contains(rpc.returnType) &&
        !responses.containsKey(rpc.wireName)) {
      throw FormatException(
        'Declare the wire response for RPC ${rpc.wireName} (returns ${rpc.returnType})',
      );
    }
  }
  for (final entry
      in ((contract['enforcedResponses'] as Json?) ?? const {}).entries) {
    // Named as `rpc.action`, or as `action` while that has one meaning.
    final declared = {
      for (final rpc in dispatchers.keys)
        for (final id in {
          if (entry.key.startsWith('$rpc.')) entry.key,
          '$rpc.${entry.key}',
        })
          if (schemas[responses[id]] case final Json schema)
            id: encodeSnapshot(schema),
    };
    if (declared.values.toSet().length > 1) {
      throw FormatException(
        'Enforced response ${entry.key} can be ${(declared.keys.toList()..sort()).join(', ')}',
      );
    }
    if (declared.values.firstOrNull != encodeSnapshot(entry.value as Json)) {
      throw FormatException(
        'The database enforces a different response than declared for ${entry.key}',
      );
    }
  }
  for (final entry in nodes.entries) {
    if (schemas[entry.value]?['properties']?['type']?['const'] != entry.key) {
      throw FormatException('Screen node ${entry.key} has no matching schema');
    }
  }
  if (nodeClass != null) {
    final variants = {
      for (final entry in nodes.entries)
        if (model.roots[entry.value] case final type?) entry.key: type.name,
    };
    for (final variant in variants.values) {
      (model.unions[variant] ??= []).add(nodeClass);
    }
    model.declarations.add(
      UnionDef(nodeClass, 'type', variants, '${nodeClass}Unknown'),
    );
  }
  model.planInputEnums({
    for (final MapEntry(key: rpc, value: name) in inputClasses.entries)
      name: [
        for (final operation in typed)
          if (operation.rpc == rpc) ?operation.inputSchema,
      ],
  });
  final inputs = <String, Operation>{};
  for (final operation in typed) {
    if (operation.inputSchema case final schema?) {
      final type = model.readInput(operation.inputName, schema).type;
      if (type != null) inputs[type.name] = operation;
    }
  }
  for (final rpc in inputClasses.keys) {
    final dispatcher = dispatchers[rpc]!;
    for (final field in rpcs[rpc]!.fields) {
      if (field.required &&
          field.key != dispatcher.key &&
          field.key != dispatcher.input) {
        throw FormatException(
          'Dispatcher $rpc also needs the argument ${field.key}',
        );
      }
    }
  }
  final needsArgument =
      hasOptionalArguments ||
      model.declarations.whereType<TypeDef>().any(
        (type) =>
            type.input && type.fields.any((field) => field.tracksPresence),
      );

  final callImport = options.callImport;
  if (callImport != null && !options.typedCalls) {
    throw const FormatException('callImport needs typedCalls');
  }
  final header = '// Generated by ${options.generatorPath}. Do not edit.\n\n';
  final out = StringBuffer(
    callImport != null
        ? "${header}import ${dartLiteral(callImport)};\n\nexport ${dartLiteral(callImport)};\n\n"
        : options.typedCalls
        ? '$header$rpcCallSource\n'
        : '''// Generated by ${options.generatorPath}. Do not edit.

final class RpcCall {
  const RpcCall(this.name, this.body);

  final String name;
  final Map<String, dynamic> body;
}

''',
  );
  // The declared response of an operation, or what is known without one.
  ValueType response(String id, String rpc) {
    if (rpcs[rpc]!.mediaType != null) return _anything;
    final declared = responses[id] ?? responses[rpc];
    // One that is only validated has no class, and can be any JSON.
    if (declared != null) return model.roots[declared] ?? _anything;
    return options.objectForUndeclaredResponse ? _object : _anything;
  }

  String typeOf(ValueType type) =>
      options.typedCalls ? 'RpcCall<${type.dartType}>' : 'RpcCall';
  String callType(String id, String rpc) => typeOf(response(id, rpc));
  String decoder(String id, String rpc) => options.typedCalls
      ? ', (json) => ${_decode(response(id, rpc), 'json', '$id response')}'
      : '';

  // A dispatcher RPC answers as the action that it is given. Only actions that the type of
  // the RPC itself does not cover need to be told apart.
  ({String type, String decoder}) rawCall(RpcDef rpc) {
    final id = rpc.wireName;
    final whole = response(id, id);
    final dispatcher = dispatchers[id];
    final other = {
      if (dispatcher != null)
        for (final action in dispatcherActions(contract, dispatcher).keys)
          if (response('$id.$action', id) case final type
              when !_covers(whole, type))
            action: type,
    };
    if (other.isEmpty || !options.typedCalls) {
      return (type: callType(id, id), decoder: decoder(id, id));
    }
    final key = rpc.fields
        .where((field) => field.key == dispatcher!.key)
        .firstOrNull;
    if (key == null) {
      return (type: typeOf(_anything), decoder: ', (json) => json');
    }
    final json = uniqueName('json', {for (final f in rpc.fields) f.name});
    final action = key.required
        ? _encode(key.type, key.name)
        : _encode(key.type.asNullable(), '${key.name}?.value');
    final cases = [
      for (final MapEntry(key: name, value: type) in other.entries)
        '${dartLiteral(name)} => ${_decode(type, json, '$id.$name response')}',
      '_ => ${_decode(whole, json, '$id response')}',
    ];
    final nullable = [
      whole,
      ...other.values,
    ].any((type) => type.nullable || type.kind == ValueKind.nil);
    return (
      type: typeOf(ValueType(ValueKind.any, 'Object', nullable: nullable)),
      decoder: ', ($json) => switch ($action) { ${cases.join(', ')} }',
    );
  }

  if (includeRpcArgument || needsArgument) out.writeln(rpcArgumentDeclaration);
  out.writeln('abstract final class $rpcClass {');
  for (final rpc in rpcs.values) {
    final wire = dartLiteral(rpc.wireName);
    final (:type, :decoder) = rawCall(rpc);
    if (rpc.fields.isEmpty) {
      out.writeln(
        options.typedCalls
            ? '  static $type ${rpc.name}() => RpcCall($wire, const {}$decoder);\n'
            : '  static RpcCall ${rpc.name}() => const RpcCall($wire, {});\n',
      );
      continue;
    }
    out.writeln('  static $type ${rpc.name}({');
    for (final field in rpc.fields) {
      final type = field.required
          ? 'required ${field.dartType}'
          : 'RpcArgument<${field.type.dartType}>?';
      out.writeln('    $type ${field.name},');
    }
    out.writeln('  }) => RpcCall($wire, {');
    for (final field in rpc.fields) {
      final guard = field.required ? '' : 'if (${field.name} != null) ';
      final value = field.required
          ? _encode(field.type, field.name)
          : _encode(field.type.asNullable(), '${field.name}.value');
      out.writeln('    $guard${dartLiteral(field.key)}: $value,');
    }
    out.writeln('  }$decoder);\n');
  }
  out.writeln('}');
  _writeErrors(out, errorEnum, errors, options.errors?.field ?? 'hint');
  _writeOperations(out, operationEnum, operations);
  if (actorEnum != null) {
    final used = {
      'hashCode', 'runtimeType', 'toString', 'noSuchMethod', //
      'name', 'index', 'values', 'fromWire', 'wireValue',
    };
    _writeEnum(
      out,
      ValueType(
        ValueKind.enumeration,
        actorEnum,
        enumValues: {
          for (final actor in actors) actor: uniqueName(dartName(actor), used),
        },
      ),
    );
  }
  for (final entry in inputClasses.entries) {
    out.writeln('''

/// An action of `${entry.key}`.
sealed class ${entry.value} {
  String get action;
  ${options.typedCalls ? 'RpcCall<Object?>' : 'RpcCall'} get call;
  Map<String, dynamic> toJson();
}''');
  }
  for (final definition in model.declarations) {
    switch (definition) {
      case final TypeDef object when object.input:
        final operation = inputs[object.name];
        _writeInput(
          out,
          object,
          operation,
          inputClasses[operation?.rpc],
          operation == null ? '' : callType(operation.id, operation.rpc),
          operation == null ? '' : decoder(operation.id, operation.rpc),
        );
      case final TypeDef object:
        _writeObject(out, object, model.unions[object.name] ?? const []);
      case final UnionDef union:
        _writeUnion(out, union);
      case final ValueType enumeration:
        _writeEnum(out, enumeration);
    }
  }
  final decoders = {
    for (final config in dispatchers.values)
      if (config.decoder case final name?) config.rpc: dartName(name),
  };
  final helperNames = {if (nodeClass != null) 'decode${nodeClass}s'};
  for (final name in decoders.values) {
    if (!helperNames.add(name)) {
      throw FormatException('Duplicate Dart function $name');
    }
  }
  for (final root in model.roots.entries) {
    final type = root.value;
    if (type.kind == ValueKind.dto && !type.nullable) continue;
    final name = uniqueName(
      'decode${dartName(root.key, upper: true)}',
      helperNames,
    );
    out.writeln(
      '\n${type.dartType} $name(Object? json) => ${_decode(type, 'json', root.key)};',
    );
  }
  if (nodeClass != null) _writeNodes(out, nodeClass, nested!);
  for (final MapEntry(key: rpc, value: decoder) in decoders.entries) {
    out.writeln('''
Map<String, dynamic> $decoder(
  String action,
  Map<String, dynamic> json,
) => switch (action) {''');
    final prefix = '$rpc.';
    for (final entry in responses.entries) {
      if (entry.key.startsWith(prefix) &&
          model.roots.containsKey(entry.value)) {
        out.writeln(
          '  ${dartLiteral(entry.key.substring(prefix.length))} => ${model.roots[entry.value]!.name}.fromJson(json).toJson(),',
        );
      }
    }
    out.writeln('  _ => json,\n};');
  }
  if (model.roots.values.any((type) => type.decodesInteger) ||
      model.declarations.whereType<TypeDef>().any(
        (type) =>
            !type.input &&
            type.fields.any((field) => field.type.decodesInteger),
      )) {
    // strictNumbers bounds every integer within what a JavaScript number holds
    // exactly, so a larger one is refused before the web can round it.
    out.writeln(
      options.strictNumbers
          ? '''

int _jsonInteger(Object? value, String field) {
  if (value is int && value >= -9007199254740991 && value <= 9007199254740991) {
    return value;
  }
  if (value is double &&
      value >= -9007199254740991.0 && value <= 9007199254740991.0 &&
      value == value.truncateToDouble()) {
    return value.toInt();
  }
  throw FormatException(
    'Expected \$field to be an integer from -9007199254740991 to 9007199254740991',
  );
}'''
          : '''

int _jsonInteger(Object? value, String field) {
  if (value is int) return value;
  if (value is double &&
      value >= -9223372036854775808.0 && value < 9223372036854775808.0 &&
      value == value.truncateToDouble()) {
    return value.toInt();
  }
  throw FormatException('Expected \$field to be a representable integer');
}''',
    );
  }
  if (out.toString().contains('_jsonValue<')) {
    out.writeln('''

T _jsonValue<T>(Object? value, String field) {
  if (value is T) return value;
  throw FormatException('Expected \$field to be \$T');
}''');
  }
  return (
    source: out.toString(),
    prefix: stem,
    errorEnum: errorEnum,
    operationEnum: operationEnum,
    operationTypes: {
      for (final operation in operations)
        operation.id: response(operation.id, operation.rpc).dartType,
    },
    responseEnums: model.responseEnums,
    responseFields: {
      for (final definition in model.declarations.whereType<TypeDef>())
        if (!definition.input &&
            definition.fields.isNotEmpty &&
            model.roots.values.any((root) => root.name == definition.name))
          definition.name: [for (final field in definition.fields) field.key],
    },
    names: {
      rpcClass,
      errorEnum,
      operationEnum,
      'RpcCall',
      'RpcArgument',
      ?actorEnum,
      ...inputClasses.values,
      for (final definition in model.declarations)
        if (definition
            case TypeDef(:final name) ||
                UnionDef(:final name) ||
                ValueType(:final name))
          name,
    },
  );
}

Iterable<Json> _argumentEnums(Json contract, ContractOptions options) => [
  for (final rpc in callableRpcs(contract, options))
    for (final parameter in (rpc['parameters'] as List).cast<Json>())
      if (parameter['enum'] case final Json type) type,
];

Map<String, RpcDef> _readRpcs(
  Json contract,
  ContractOptions options,
  ResponseModel model,
) {
  final rpcs = <String, RpcDef>{};
  final usedMethods = <String>{
    'hashCode',
    'runtimeType',
    'toString',
    'noSuchMethod',
  };
  for (final rpc in callableRpcs(contract, options)) {
    final wire = rpc['name'] as String;
    if (rpcs.containsKey(wire) ||
        rpc['kind'] != 'f' ||
        rpc['returns'] is! String) {
      throw FormatException('Unsupported public RPC $wire');
    }
    final usedParameters = <String>{};
    final fields = <FieldDef>[];
    for (final parameter in (rpc['parameters'] as List).cast<Json>()) {
      final key = parameter['name'] as String?;
      if (key == null || key.isEmpty) {
        throw FormatException('Unnamed argument in RPC $wire');
      }
      final name = uniqueName(
        dartName(key.replaceFirst(RegExp(r'^p_'), '')),
        usedParameters,
      );
      fields.add(
        FieldDef(
          key,
          name,
          sqlArgument(
            parameter,
            'RPC $wire.$key',
          ).dartValue(model.argumentEnum),
          required: parameter['required'] == true,
        ),
      );
    }
    rpcs[wire] = RpcDef(
      wire,
      uniqueName(dartName(wire), usedMethods),
      rpc['returns'] as String,
      fields,
      mediaType: rpc['mediaType'] as String?,
    );
  }
  return rpcs;
}

/// The caller builds an input, so its constructor is public and it has no decoder.
void _writeInput(
  StringBuffer out,
  TypeDef type,
  Operation? operation,
  String? interface,
  String callType,
  String decoder,
) {
  final name = type.name;
  final fields = [
    for (final field in type.fields)
      if (field.constant == null) field,
  ];
  String declared(FieldDef field) => field.tracksPresence
      ? 'RpcArgument<${_present(field.type).dartType}>?'
      : field.dartType;
  final override = operation == null ? '' : '  @override\n';
  out.writeln(
    '\nfinal class $name${operation == null ? '' : ' implements $interface'} {',
  );
  if (fields.isEmpty) {
    out.writeln('  const $name();\n');
  } else {
    out.writeln('  const $name({');
    for (final field in fields) {
      out.writeln(
        '    ${field.required ? 'required ' : ''}this.${field.name},',
      );
    }
    out.writeln('  });\n');
    for (final field in fields) {
      out.writeln('  final ${declared(field)} ${field.name};');
    }
    out.writeln();
  }
  if (operation != null) {
    final dispatcher = operation.dispatcher!;
    out.writeln('''
  @override
  String get action => ${dartLiteral(operation.action!)};

  @override
  $callType get call => RpcCall(${dartLiteral(operation.rpc)}, {
    ${dartLiteral(dispatcher.key)}: action,
    ${dartLiteral(dispatcher.input)}: toJson(),
  }$decoder);
''');
  }
  if (type.fields.isEmpty) {
    out.writeln('$override  Map<String, dynamic> toJson() => {};\n}');
    return;
  }
  out.writeln('$override  Map<String, dynamic> toJson() => {');
  for (final field in type.fields) {
    final key = dartLiteral(field.key);
    if (field.constant case final constant?) {
      out.writeln('    $key: ${jsonLiteral(constant)},');
      continue;
    }
    final value = field.tracksPresence
        ? _encode(_present(field.type).asNullable(), '${field.name}!.value')
        : _encode(field.type, field.name, optional: !field.required);
    final guard = field.required ? '' : 'if (${field.name} != null) ';
    out.writeln('    $guard$key: $value,');
  }
  out.writeln('  };\n}');
}

const _anything = ValueType(ValueKind.any, 'Object', nullable: true);
const _object = ValueType(ValueKind.object, 'Map<String, dynamic>');

/// Whether decoding as [whole] accepts every value of [type].
bool _covers(ValueType whole, ValueType type) =>
    identical(whole, type) ||
    whole.kind == ValueKind.any && whole.nullable ||
    whole.kind == ValueKind.object &&
        type.kind == ValueKind.dto &&
        !type.nullable;

void _writeErrors(
  StringBuffer out,
  String name,
  Map<String, int> errors,
  String field,
) {
  final used = {
    'hashCode', 'runtimeType', 'toString', 'noSuchMethod', //
    'name', 'index', 'values', 'status', 'wireValue', 'fromBody', 'tryFromWire',
  };
  final members = {
    for (final error in errors.keys) error: uniqueName(dartName(error), used),
  };
  out.writeln('''

/// The declared errors, which stay the same when their message changes.
enum $name {''');
  out.writeln(
    '${[if (members.isEmpty) "  unknown('', 0)", for (final entry in members.entries) '  ${entry.value}(${dartLiteral(entry.key)}, ${errors[entry.key]})'].join(',\n')};',
  );
  out.writeln('''

  const $name(this.wireValue, this.status);

  final String wireValue;
  final int status;

  /// The error in the body of a failed call, or null for one this client does not know.
  static $name? fromBody(Object? body) {
    final error = body is Map ? body[${dartLiteral(field)}] : null;
    return error is String ? tryFromWire(error) : null;
  }

  static $name? tryFromWire(String? wire) {
    if (wire == null || wire.isEmpty) return null;
    for (final value in values) {
      if (value.wireValue == wire) return value;
    }
    return null;
  }
}''');
}

void _writeOperations(
  StringBuffer out,
  String name,
  List<Operation> operations,
) {
  final members = operationMembers(operations);
  out.writeln('''

/// A callable RPC or dispatcher action.
enum $name {
${[if (operations.isEmpty) "  unknown('', '', null)", for (final operation in operations) '  ${members[operation.id]}(${dartLiteral(operation.id)}, ${dartLiteral(operation.rpc)}, ${operation.action == null ? 'null' : dartLiteral(operation.action!)})'].join(',\n')};

  const $name(this.wireValue, this.rpc, this.action);

  final String wireValue;
  final String rpc;
  final String? action;

  static $name? tryFromWire(String? wire) {
    if (wire == null || wire.isEmpty) return null;
    for (final value in values) {
      if (value.wireValue == wire) return value;
    }
    return null;
  }
}''');
}

void _writeNodes(StringBuffer out, String name, NestedNodesOptions options) {
  out.writeln('''

/// Every node of a response, also those inside other nodes.
List<$name> decode${name}s(Map<String, dynamic> json) {
  const recurse = <String, List<String>>{
${[for (final entry in options.recurse.entries) '    ${dartLiteral(entry.key)}: [${entry.value.map(dartLiteral).join(', ')}],\n'].join()}  };
  final nodes = <$name>[];
  void visit(Object? value, List<String> path) {
    if (value is List) {
      for (final item in value) {
        visit(item, path);
      }
    } else if (value is Map<String, dynamic>) {
      if (path.isNotEmpty) {
        return visit(value[path.first.replaceAll('[]', '')], path.sublist(1));
      }
      nodes.add($name.fromJson(value));
      for (final field in recurse[value['type']] ?? const <String>[]) {
        visit(value, field.split('.'));
      }
    }
  }

  visit(json[${dartLiteral(options.list)}], const []);
  return nodes;
}''');
}

ValueType _present(ValueType type) => ValueType(
  type.kind,
  type.name,
  items: type.items,
  enumValues: type.enumValues,
);

void _writeEnum(StringBuffer out, ValueType type) {
  final values = type.enumValues!;
  final name = type.name;
  out.writeln('\nenum $name {');
  out.writeln(
    '  ${[...values.values, if (type.unknownEnumValue) 'unknown'].join(', ')};',
  );
  if (type.unknownEnumValue) {
    out.writeln('\n  /// Every value except [unknown].');
    out.writeln('  static const knownValues = [${values.values.join(', ')}];');
  }
  out.writeln('\n  static $name fromWire(String value) => switch (value) {');
  for (final entry in values.entries) {
    out.writeln('    ${dartLiteral(entry.key)} => ${entry.value},');
  }
  out.writeln(
    type.unknownEnumValue
        ? '    _ => $name.unknown,'
        : "    _ => throw FormatException('Unknown $name value', value),",
  );
  out.writeln('  };');
  out.writeln('\n  String get wireValue => switch (this) {');
  for (final entry in values.entries) {
    out.writeln('    ${entry.value} => ${dartLiteral(entry.key)},');
  }
  if (type.unknownEnumValue) {
    out.writeln(
      "    $name.unknown => throw StateError('Unknown $name has no wire value'),",
    );
  }
  out.writeln('  };\n}');
}

void _writeUnion(StringBuffer out, UnionDef union) {
  final name = union.name;
  final unknown = union.unknown;
  out.writeln('\nsealed class $name {');
  out.writeln('  factory $name.fromJson(Map<String, dynamic> json) {');
  if (unknown != null) out.writeln('    try {');
  if (union.discriminator case final key?) {
    out.writeln('      return switch (json[${dartLiteral(key)}]) {');
    for (final variant in union.variants.entries) {
      out.writeln(
        '        ${dartLiteral(variant.key)} => ${variant.value}.fromJson(json),',
      );
    }
    out.writeln(
      unknown == null
          ? "        _ => throw const FormatException('Unknown $name'),"
          : '        _ => $unknown._(json, null),',
    );
    out.writeln('      };');
  } else {
    for (final variant in union.variants.entries) {
      out.writeln('      if (json.containsKey(${dartLiteral(variant.key)})) {');
      out.writeln('        return ${variant.value}.fromJson(json);');
      out.writeln('      }');
    }
    out.writeln(
      unknown == null
          ? "      throw const FormatException('Unknown $name');"
          : '      return $unknown._(json, null);',
    );
  }
  if (unknown != null) {
    out.writeln('    } on FormatException catch (error) {');
    out.writeln('      return $unknown._(json, error);');
    out.writeln('    }');
  }
  out.writeln('  }');
  out.writeln('\n  Map<String, dynamic> toJson();\n}');
  if (unknown == null) return;
  out.writeln('''

/// A $name this client cannot decode, kept as it was received.
final class $unknown implements $name {
  const $unknown._(this.json, this.error);

  final Map<String, dynamic> json;

  /// Why a known variant could not be decoded, or null for an unknown one.
  final FormatException? error;

  @override
  Map<String, dynamic> toJson() => json;
}''');
}

void _writeObject(StringBuffer out, TypeDef type, List<String> unions) {
  final name = type.name;
  final implemented = unions.isEmpty ? '' : ' implements ${unions.join(', ')}';
  final override = unions.isEmpty ? '' : '  @override\n';
  out.writeln('\nfinal class $name$implemented {');
  if (!type.open && type.fields.isEmpty) {
    out.writeln('''
  const $name._();

  factory $name.fromJson(Map<String, dynamic> json) => const $name._();

$override  Map<String, dynamic> toJson() => {};
}''');
    return;
  }
  final trackedFields = type.fields
      .where((field) => field.tracksPresence)
      .toList();
  // An open class keeps all of its JSON as the extra fields.
  final keepsJson =
      !type.open && type.fields.any((field) => field.type.keepsJson);
  final json = type.open ? '_extra' : '_json';
  final positional = [
    if (trackedFields.isNotEmpty) 'this._present, ',
    if (keepsJson) 'this._json, ',
  ].join();
  out.writeln('  const $name._($positional{');
  for (final field in type.fields) {
    out.writeln('    required this.${field.name},');
  }
  if (type.open) out.writeln('    required this._extra,');
  out.writeln('  });');
  out.writeln(
    '\n  factory $name.fromJson(Map<String, dynamic> json) => $name._(',
  );
  if (trackedFields.isNotEmpty) {
    out.writeln('    {');
    for (final field in trackedFields) {
      final key = dartLiteral(field.key);
      out.writeln('      if (json.containsKey($key)) $key,');
    }
    out.writeln('    },');
  }
  if (keepsJson) out.writeln('    json,');
  for (final field in type.fields) {
    final key = dartLiteral(field.key);
    final access = 'json[$key]';
    final value = _decode(
      field.required ? field.type : field.type.asNullable(),
      access,
      '$name.${field.key}',
    );
    final requireKey =
        field.required &&
        (field.type.nullable || field.type.kind == ValueKind.nil);
    final decode = requireKey
        ? 'json.containsKey($key) ? ($value) : throw FormatException(${dartLiteral('Missing $name.${field.key}')})'
        : value;
    out.writeln('    ${field.name}: $decode,');
  }
  if (type.open) out.writeln('    extra: json,');
  out.writeln('  );\n');
  for (final field in type.fields) {
    out.writeln('  final ${field.dartType} ${field.name};');
  }
  if (type.open) out.writeln('  final Map<String, dynamic> _extra;');
  if (trackedFields.isNotEmpty) out.writeln('  final Set<String> _present;');
  if (keepsJson) out.writeln('  final Map<String, dynamic> _json;');
  out.writeln('\n$override  Map<String, dynamic> toJson() => {');
  if (type.open) out.writeln('    ..._extra,');
  for (final field in type.fields) {
    final name = field.name;
    final key = dartLiteral(field.key);
    final guard = field.tracksPresence
        ? 'if (_present.contains($key)) '
        : field.required
        ? ''
        : 'if ($name != null) ';
    final encode = field.type.keepsJson
        ? '$json[$key]'
        : _encode(
            field.type,
            name,
            optional: !field.required && !field.tracksPresence,
          );
    out.writeln('    $guard$key: $encode,');
  }
  out.writeln('  };\n}');
}

String _decode(
  ValueType type,
  String json,
  String path, {
  String item = 'row',
}) {
  final field = dartLiteral(path);
  String value(String dartType) => '_jsonValue<$dartType>($json, $field)';
  final result = switch (type.kind) {
    ValueKind.integer => '_jsonInteger($json, $field)',
    ValueKind.dto => '${type.name}.fromJson(${value('Map<String, dynamic>')})',
    ValueKind.enumeration => '${type.name}.fromWire(${value('String')})',
    ValueKind.list
        when type.items!.kind == ValueKind.any && type.items!.nullable =>
      value(type.name),
    ValueKind.list =>
      '${value('List<dynamic>')}.map(($item) => ${_decode(type.items!, item, '$path[]', item: '${item}Item')}).toList()',
    ValueKind.any when type.nullable => json,
    _ => value(type.name),
  };
  if (type.nullRowFields case final fields?) {
    final tests = fields
        .map(dartLiteral)
        .map((key) => '$json.containsKey($key) && $json[$key] == null');
    return '$json is Map && $json.length == ${fields.length} && ${tests.join(' && ')} ? null : $result';
  }
  return type.nullable &&
          !const {ValueKind.nil, ValueKind.any}.contains(type.kind)
      ? '$json == null ? null : $result'
      : result;
}

bool _convertsOnWrite(ValueType type) => switch (type.kind) {
  ValueKind.dto || ValueKind.enumeration || ValueKind.timestamp => true,
  ValueKind.list => _convertsOnWrite(type.items!),
  _ => false,
};

String _encode(
  ValueType type,
  String value, {
  bool optional = false,
  String item = 'row',
}) {
  if (!_convertsOnWrite(type)) return value;
  final target = optional
      ? '$value!'
      : type.nullable
      ? '$value?'
      : value;
  return switch (type.kind) {
    ValueKind.dto => '$target.toJson()',
    ValueKind.enumeration => '$target.wireValue',
    ValueKind.timestamp => '$target.toUtc().toIso8601String()',
    ValueKind.list =>
      '$target.map(($item) => ${_encode(type.items!, item, item: '${item}Item')}).toList()',
    _ => throw StateError('Unexpected conversion for ${type.name}'),
  };
}
