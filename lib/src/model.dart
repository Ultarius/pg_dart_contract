import 'dart:convert';

import 'options.dart';

enum ValueKind {
  string,
  boolean,
  integer,
  number,
  object,
  dto,
  list,
  any,
  nil,
  enumeration,
  timestamp,
}

final class ValueType {
  const ValueType(
    this.kind,
    this.name, {
    this.items,
    this.enumValues,
    this.unknownEnumValue = false,
    this.nullable = false,
    this.nullRowFields,
  });

  final ValueKind kind;
  final String name;
  final ValueType? items;
  final Map<String, String>? enumValues;
  final bool unknownEnumValue;
  final bool nullable;
  final List<String>? nullRowFields;

  /// Whether a value can hold an enum label that only the JSON it came from knows.
  bool get keepsJson => unknownEnumValue || items?.keepsJson == true;

  bool get decodesInteger =>
      kind == ValueKind.integer || items?.decodesInteger == true;

  String get dartType => nullable && name != 'Null' ? '$name?' : name;

  ValueType asNullable({List<String>? nullRowFields}) => ValueType(
    kind,
    name,
    items: items,
    enumValues: enumValues,
    unknownEnumValue: unknownEnumValue,
    nullable: true,
    nullRowFields: nullRowFields ?? this.nullRowFields,
  );
}

final class RpcDef {
  const RpcDef(
    this.wireName,
    this.name,
    this.returnType,
    this.fields, {
    this.mediaType,
  });
  final String wireName;
  final String name;
  final String returnType;
  final List<FieldDef> fields;

  /// Set when PostgREST serves the result as raw bytes of this media type.
  final String? mediaType;
}

final class TypeDef {
  const TypeDef(this.name, this.fields, this.open, {this.input = false});
  final String name;

  /// Built by the caller, rather than decoded from a response.
  final bool input;
  final List<FieldDef> fields;
  final bool open;
}

/// One of several objects, told apart by a constant or by a key only one of them has.
final class UnionDef {
  const UnionDef(this.name, this.discriminator, this.variants, this.unknown);
  final String name;

  /// The property whose constant names the variant, or null to go by key.
  final String? discriminator;

  /// The constant, or the key, and the class it selects.
  final Map<String, String> variants;

  /// The class for JSON no variant can decode, when there is one.
  final String? unknown;
}

final class FieldDef {
  const FieldDef(
    this.key,
    this.name,
    this.type, {
    required this.required,
    this.constant,
  });

  /// The only value a required input field takes, which the generated code fills in. One
  /// with a boolean stays an argument, because that usually records consent.
  final Object? constant;

  final String key;
  final String name;
  final ValueType type;
  final bool required;

  String get dartType => required ? type.dartType : type.asNullable().dartType;

  bool get tracksPresence =>
      !required && (type.nullable || type.kind == ValueKind.nil);
}

final class ResponseModel {
  ResponseModel({
    this.unknownVariants = false,
    this.unknownResponseEnums = false,
  });

  final bool unknownVariants;
  final bool unknownResponseEnums;
  final declarations = <Object>[];
  final roots = <String, ValueType>{};

  /// The unions each generated class belongs to.
  final unions = <String, List<String>>{};
  final _names = <String>{};
  String? _input;
  final _inputEnumNames = Map<Json, String>.identity();
  final _sharedEnums = <String, ValueType>{};
  final _planned = <String, String>{};
  final _argumentEnums = <String, ValueType>{};
  final _responseEnums = <String, ValueType>{};

  Map<String, String> get responseEnums =>
      _responseEnums.map((key, value) => MapEntry(key, value.name));

  void reserve(String name, String context) {
    if (!_names.add(name)) {
      throw FormatException('Duplicate Dart type $name in $context');
    }
  }

  /// Names schema definitions and SQL enums after themselves. Every side of a
  /// collision is qualified, so adding a schema cannot move a name to another type.
  void planNames(Json schemas, Iterable<Json> enums) {
    final plain = <String, String>{};
    final qualified = <String, String>{};
    for (final root in schemas.entries) {
      for (final pointer in _definitions(root.value).keys) {
        final name = dartName(pointer.split('/').last, upper: true);
        plain['${root.key}$pointer'] = name;
        qualified['${root.key}$pointer'] =
            '${dartName(root.key, upper: true)}$name';
      }
    }
    for (final type in enums) {
      if (unknownResponseEnums) continue;
      final key = _enumKey(type);
      plain[key] = dartName(type['name'] as String, upper: true);
      qualified[key] = dartName(
        '${type['schema']}_${type['name']}',
        upper: true,
      );
    }
    void planResponseEnums(Object? node) {
      switch (node) {
        case Json():
          if (node[postgresEnumAnnotation] case final Json type) {
            final key = 'response enum ${postgresEnumIdentity(type)}';
            plain[key] = dartName(type['name'] as String, upper: true);
            qualified[key] = dartName(
              '${type['schema']}_${type['name']}_response',
              upper: true,
            );
          }
          for (final value in node.values) {
            planResponseEnums(value);
          }
        case List():
          for (final value in node) {
            planResponseEnums(value);
          }
      }
    }

    planResponseEnums(schemas);
    final uses = <String, int>{
      for (final name in _names) name: 1,
      for (final root in schemas.keys) dartName(root, upper: true): 1,
    };
    for (final name in plain.values) {
      uses[name] = (uses[name] ?? 0) + 1;
    }
    _planned.addAll(
      plain.map(
        (key, name) => MapEntry(key, uses[name] == 1 ? name : qualified[key]!),
      ),
    );
    if (unknownResponseEnums) {
      // Input enum names may move around existing DTOs and response enums.
      // They do not participate in naming those types.
      final names = {...uses.keys, ..._planned.values};
      for (final type in enums) {
        final key = _enumKey(type);
        if (_planned.containsKey(key)) continue;
        final short = dartName('${type['name']}_input', upper: true);
        final qualified = dartName(
          '${type['schema']}_${type['name']}_input',
          upper: true,
        );
        _planned[key] = uniqueName(
          names.contains(short) ? qualified : short,
          names,
        );
      }
    }
  }

  /// The Dart enum for a PostgreSQL enum, shared by every argument that uses it.
  ValueType argumentEnum(Json type) => _argumentEnums.putIfAbsent(
    _enumKey(type),
    () => _enumeration(
      _planned[_enumKey(type)]!,
      (type['values'] as List).cast<String>(),
      'SQL type ${type['schema']}.${type['name']}',
    ),
  );

  void readRoot(String key, Object? schema) {
    if (schema is! Json) throw FormatException('Schema $key is not an object');
    final name = dartName(key, upper: true);
    final scope = _Scope(this, key, _definitions(schema));
    for (final pointer in scope.definitions.keys) {
      scope.resolve(pointer, key);
    }
    if (schema['anyOf']
        case [
          final Json populated,
          {'type': 'object', 'const': final Json empty},
        ]
        when populated['type'] == 'object' &&
            populated['properties'] is Json &&
            empty.isNotEmpty &&
            empty.values.every((value) => value == null) &&
            empty.keys.toSet().containsAll(
              (populated['properties'] as Json).keys,
            ) &&
            empty.length == (populated['properties'] as Json).length) {
      roots[key] = _read(
        populated,
        key,
        name,
        scope,
      ).asNullable(nullRowFields: empty.keys.toList());
    } else {
      roots[key] = _read(schema, key, name, scope);
    }
  }

  /// Names an enum after its property when every input gives that name the same values,
  /// and after its own input otherwise. The key of [inputs] is a prefix that keeps short
  /// names out of the library. Properties and prefixes that differ can still share a name.
  void planInputEnums(Map<String, Iterable<Json>> inputs) {
    final uses = <String, List<(Json, String)>>{};
    void visit(Object? schema, String prefix, String? key) {
      if (schema is! Json) return;
      if (schema['enum'] case final List values when key != null) {
        final strings = values.whereType<String>().toList();
        final name = dartName('${prefix}_$key', upper: true);
        (uses[name] ??= []).add((schema, jsonEncode(strings)));
      }
      visit(schema['items'], prefix, key);
      for (final entry
          in ((schema['properties'] as Json?) ?? const {}).entries) {
        visit(entry.value, prefix, entry.key);
      }
    }

    for (final MapEntry(key: prefix, value: schemas) in inputs.entries) {
      for (final schema in schemas) {
        visit(schema, prefix, null);
      }
    }
    for (final MapEntry(key: name, value: enums) in uses.entries) {
      final values = {for (final (_, value) in enums) value};
      if (values.length > 1 || _names.contains(name)) continue;
      for (final (schema, _) in enums) {
        _inputEnumNames[schema] = name;
      }
    }
  }

  /// Reads the input of an action, or says why it has no Dart class. Generating it is
  /// optional, so an unsupported shape does not stop the rest of the contract.
  ({ValueType? type, String? gap}) readInput(String name, Json schema) {
    final names = {..._names};
    final count = declarations.length;
    final shared = {..._sharedEnums};
    _input = name;
    try {
      final scope = _Scope(this, name, _definitions(schema));
      final type = _read(schema, name, name, scope);
      if (type.kind == ValueKind.dto && !type.nullable) {
        return (type: type, gap: null);
      }
      throw FormatException('Unsupported input $name');
    } on FormatException catch (error) {
      if (error.message.startsWith('Duplicate Dart type')) rethrow;
      _names
        ..clear()
        ..addAll(names);
      declarations.removeRange(count, declarations.length);
      _sharedEnums
        ..clear()
        ..addAll(shared);
      return (type: null, gap: '${error.message}.');
    } finally {
      _input = null;
    }
  }

  ValueType _read(Json schema, String path, String name, _Scope scope) {
    if (schema[r'$ref'] case final String ref) return scope.resolve(ref, path);
    // Alternatives beside a declared type only narrow it, which the validator checks.
    if ((schema['anyOf'] ?? schema['oneOf']) case final List options
        when !schema.containsKey('type')) {
      return _alternatives(options, path, name, scope);
    }
    final declared = schema['type'] ?? _impliedType(schema);
    final types = declared is List ? declared : [declared];
    final nullable = declared is List && declared.contains('null');
    final present = types.where((type) => type != 'null').toSet();
    if (schema['enum'] case final List values) {
      final strings = values.whereType<String>().toList();
      // JSON Schema accepts null only when the enum lists it too.
      final listsNull = values.contains(null);
      if (present.length != 1 ||
          present.single != 'string' ||
          strings.isEmpty ||
          strings.length + (listsNull ? 1 : 0) != values.length ||
          (listsNull && !nullable)) {
        throw FormatException('Unsupported enum in $path');
      }
      if (schema[postgresEnumAnnotation] case final Json type
          when _input == null) {
        final identity = postgresEnumIdentity(type);
        final result = _responseEnums.putIfAbsent(
          identity,
          () => _enumeration(
            _planned['response enum $identity']!,
            strings,
            path,
            unknown: unknownResponseEnums,
          ),
        );
        if (jsonEncode(result.enumValues!.keys.toList()) !=
            jsonEncode(strings)) {
          throw FormatException(
            'Mismatched labels for ${type['schema']}.${type['name']} in $path',
          );
        }
        return listsNull ? result.asNullable() : result;
      }
      final sharedName = _inputEnumNames[schema];
      final result = sharedName == null
          ? _enumeration(
              name,
              strings,
              path,
              unknown: unknownResponseEnums && _input == null,
            )
          : _sharedEnums[sharedName] ??= _enumeration(
              sharedName,
              strings,
              path,
            );
      return listsNull ? result.asNullable() : result;
    }
    final result = switch (present.toList()) {
      ['string'] => const ValueType(ValueKind.string, 'String'),
      ['boolean'] => const ValueType(ValueKind.boolean, 'bool'),
      ['integer'] => const ValueType(ValueKind.integer, 'int'),
      ['number'] => const ValueType(ValueKind.number, 'num'),
      [] => const ValueType(ValueKind.nil, 'Null'),
      ['object'] when schema['properties'] is! Json => const ValueType(
        ValueKind.object,
        'Map<String, dynamic>',
      ),
      ['object'] => _object(schema, path, name, scope),
      ['array'] => _list(schema, path, name, scope),
      // The validator checks which scalars are allowed. Dart has no union type.
      [_, _, ...] when _scalars.containsAll(present) => const ValueType(
        ValueKind.any,
        'Object',
      ),
      _ => throw FormatException(
        'Unsupported response type $declared in $path',
      ),
    };
    return nullable ? result.asNullable() : result;
  }

  ValueType _enumeration(
    String name,
    List<String> values,
    String path, {
    bool unknown = false,
  }) {
    reserve(name, path);
    final used = <String>{
      ..._objectMembers,
      'name',
      'index',
      'values',
      'fromWire',
      'wireValue',
      if (unknown) ...['unknown', 'knownValues'],
    };
    final result = ValueType(
      ValueKind.enumeration,
      name,
      unknownEnumValue: unknown,
      enumValues: {
        for (final value in values) value: uniqueName(dartName(value), used),
      },
    );
    declarations.add(result);
    return result;
  }

  ValueType _list(Json schema, String path, String name, _Scope scope) {
    // Dart has no tuple class. The validator checks each position.
    if (schema['prefixItems'] is List || schema['items'] is List) {
      return const ValueType(
        ValueKind.list,
        'List<Object?>',
        items: ValueType(ValueKind.any, 'Object', nullable: true),
      );
    }
    final items = schema['items'];
    if (items is! Json) {
      throw FormatException('Unsupported array items in $path');
    }
    final item = _read(items, '$path[]', '${name}Item', scope);
    return ValueType(ValueKind.list, 'List<${item.dartType}>', items: item);
  }

  ValueType _object(Json schema, String path, String name, _Scope scope) {
    reserve(name, path);
    final properties = schema['properties'] as Json;
    final required = ((schema['required'] as List?) ?? const [])
        .cast<String>()
        .toSet();
    if (!required.every(properties.containsKey)) {
      throw FormatException('Unknown required field in $path');
    }
    final open = schema['additionalProperties'] != false;
    final names = <String>{
      ..._objectMembers,
      'toJson',
      'fromJson',
      if (open) 'extra',
      if (name == _input) ...{'action', 'call'},
    };
    final fields = <FieldDef>[];
    for (final entry in properties.entries) {
      if (entry.value is! Json) {
        throw FormatException('Unsupported property $path.${entry.key}');
      }
      final field = uniqueName(dartName(entry.key), names);
      fields.add(
        FieldDef(
          entry.key,
          field,
          _read(
            entry.value as Json,
            '$path.${entry.key}',
            '$name${title(field)}',
            scope,
          ),
          required: required.contains(entry.key),
          constant:
              _input != null &&
                  required.contains(entry.key) &&
                  !_holdsBoolean(entry.value['const'])
              ? entry.value['const']
              : null,
        ),
      );
    }
    declarations.add(TypeDef(name, fields, open, input: _input != null));
    return ValueType(ValueKind.dto, name);
  }

  ValueType _alternatives(
    List options,
    String path,
    String name,
    _Scope scope,
  ) {
    if (options.any((option) => option is! Json)) {
      throw FormatException('Unsupported alternatives in $path');
    }
    final present = options
        .cast<Json>()
        .where((option) => option['type'] != 'null')
        .toList();
    if (present.isEmpty) {
      throw FormatException('Unsupported alternatives in $path');
    }
    final result = present.length == 1
        ? _read(present.single, path, name, scope)
        : present.every((option) => _scalars.contains(option['type']))
        ? const ValueType(ValueKind.any, 'Object')
        : _union(present, path, name, scope);
    return present.length < options.length ? result.asNullable() : result;
  }

  ValueType _union(List<Json> options, String path, String name, _Scope scope) {
    if (_input != null) {
      throw FormatException('Unsupported alternatives in $path');
    }
    final shapes = [for (final option in options) scope.shape(option)];
    if (shapes.any(
      (shape) => shape['type'] != 'object' || shape['properties'] is! Json,
    )) {
      throw FormatException('Unsupported alternatives in $path');
    }
    final discriminator = _constantProperty(shapes);
    final labels = discriminator == null
        ? _ownKeys(shapes)
        : [
            for (final shape in shapes)
              shape['properties'][discriminator]['const'] as String,
          ];
    if (labels == null) {
      throw FormatException(
        'No constant or key tells the alternatives in $path apart',
      );
    }
    reserve(name, path);
    final variants = <String, String>{};
    for (var index = 0; index < options.length; index++) {
      final label = labels[index];
      variants[label] = options[index].containsKey(r'$ref')
          ? scope.resolve(options[index][r'$ref'] as String, path).name
          : _object(
              options[index],
              '$path.$label',
              dartName('${name}_$label', upper: true),
              scope,
            ).name;
    }
    for (final variant in variants.values) {
      (unions[variant] ??= []).add(name);
    }
    declarations.add(
      UnionDef(
        name,
        discriminator,
        variants,
        unknownVariants ? uniqueName('${name}Unknown', _names) : null,
      ),
    );
    return ValueType(ValueKind.dto, name);
  }

  /// A required property that holds a different string constant in every shape.
  static String? _constantProperty(List<Json> shapes) {
    for (final key in (shapes.first['properties'] as Json).keys) {
      final constants = {
        for (final shape in shapes)
          if (_required(shape).contains(key))
            if (shape['properties'][key] case {'const': final String value})
              value,
      };
      if (constants.length == shapes.length) return key;
    }
    return null;
  }

  /// A required key of each shape that no other shape allows.
  static List<String>? _ownKeys(List<Json> shapes) {
    final keys = <String>[];
    for (final shape in shapes) {
      final others = shapes.where((other) => !identical(other, shape));
      final own = _required(shape).where(
        (key) => others.every(
          (other) =>
              other['additionalProperties'] == false &&
              !(other['properties'] as Json).containsKey(key),
        ),
      );
      if (own.isEmpty) return null;
      keys.add(own.first);
    }
    return keys;
  }

  static List<String> _required(Json shape) =>
      ((shape['required'] as List?) ?? const []).cast<String>();

  /// The type that an enum or constant has without declaring one.
  static String? _impliedType(Json schema) {
    final values = switch (schema) {
      {'const': final value} => [value],
      {'enum': final List values} when values.isNotEmpty => values,
      _ => const <Object?>[],
    };
    if (values.isEmpty) return null;
    if (values.every((value) => value is String)) return 'string';
    if (values.every((value) => value is bool)) return 'boolean';
    if (values.every((value) => value is int)) return 'integer';
    if (values.every((value) => value is num)) return 'number';
    return null;
  }

  static bool _holdsBoolean(Object? value) => switch (value) {
    bool() => true,
    List() => value.any(_holdsBoolean),
    Json() => value.values.any(_holdsBoolean),
    _ => false,
  };

  static Map<String, Object?> _definitions(Object? schema) => {
    if (schema is Json)
      for (final keyword in const ['definitions', r'$defs'])
        if (schema[keyword] case final Json definitions)
          for (final entry in definitions.entries)
            '#/$keyword/${pointerSegment(entry.key)}': entry.value,
  };

  static String _enumKey(Json type) => 'enum ${type['schema']}.${type['name']}';
}

const postgresEnumAnnotation = 'x-pg-enum';

const rpcArgumentDeclaration = '''
/// A supplied argument, including an explicit SQL NULL.
final class RpcArgument<T> {
  const RpcArgument(this.value);

  final T? value;
}
''';

String postgresEnumIdentity(Json type) =>
    jsonEncode([type['schema'], type['name']]);

/// The definitions of one declared schema. References stay within it.
final class _Scope {
  _Scope(this._model, this._root, this.definitions);

  final ResponseModel _model;
  final String _root;
  final Map<String, Object?> definitions;
  final _resolved = <String, ValueType>{};
  final _resolving = <String>{};

  /// The schema itself, or the definition it refers to.
  Json shape(Json schema) {
    final target = schema[r'$ref'];
    final shape = target == null ? schema : definitions[target];
    return shape is Json ? shape : const {};
  }

  ValueType resolve(String ref, String path) {
    if (_resolved[ref] case final type?) return type;
    final schema = definitions[ref];
    if (schema is! Json) {
      throw FormatException('Unsupported reference $ref in $path');
    }
    final name = _model._planned['$_root$ref']!;
    if (!_resolving.add(ref)) {
      // An object or union may contain itself. Its class is already being written.
      final alternatives = schema['oneOf'] ?? schema['anyOf'];
      if (schema['type'] == 'object' && schema['properties'] is Json ||
          !schema.containsKey('type') &&
              alternatives is List &&
              alternatives.every(
                (option) => option is Json && option['type'] != 'null',
              )) {
        return ValueType(ValueKind.dto, name);
      }
      throw FormatException('Unsupported recursive reference $ref in $path');
    }
    return _resolved[ref] = _model._read(
      schema,
      '$_root.${ref.split('/').last}',
      name,
      this,
    );
  }
}

const _scalars = {'string', 'number', 'integer', 'boolean'};

const _objectMembers = {'hashCode', 'runtimeType', 'toString', 'noSuchMethod'};

String pointerSegment(String value) =>
    value.replaceAll('~', '~0').replaceAll('/', '~1');

String dartLiteral(String value) => "'${dartStringContent(value)}'";

String dartStringContent(String value) {
  final encoded = jsonEncode(value);
  return encoded
      .substring(1, encoded.length - 1)
      .replaceAll(r'\"', '"')
      .replaceAll("'", r"\'")
      .replaceAll(r'$', r'\$')
      .replaceAll('\u2028', r'\u2028')
      .replaceAll('\u2029', r'\u2029');
}

/// [value], as decoded from JSON.
String jsonLiteral(Object? value) => switch (value) {
  String() => dartLiteral(value),
  List() => '<dynamic>[${value.map(jsonLiteral).join(', ')}]',
  Json() =>
    '<String, dynamic>{${[for (final entry in value.entries) '${dartLiteral(entry.key)}: ${jsonLiteral(entry.value)}'].join(', ')}}',
  _ => '$value',
};

String title(String word) => word[0].toUpperCase() + word.substring(1);

String dartName(String source, {bool upper = false}) {
  final words = RegExp(r'[A-Za-z0-9]+')
      .allMatches(source)
      .map((m) => m.group(0)!)
      // A whole word in capitals, such as IN_PROGRESS, is not camel case.
      .map(
        (word) => !upper && RegExp(r'^[A-Z][A-Z0-9]+$').hasMatch(word)
            ? word.toLowerCase()
            : word,
      )
      .toList();
  final joined = words.isEmpty
      ? 'value'
      : [
          words.first[0].toLowerCase() + words.first.substring(1),
          ...words.skip(1).map(title),
        ].join();
  var name = RegExp(r'^[0-9]').hasMatch(joined)
      ? 'value${title(joined)}'
      : joined;
  if (upper) name = title(name);
  if (_keywords.contains(name) || reservedTypes.contains(name)) {
    return '${name}Value';
  }
  return name;
}

String uniqueName(String name, Set<String> used) {
  var candidate = name;
  for (var number = 2; !used.add(candidate); number++) {
    candidate = '$name$number';
  }
  return candidate;
}

/// Type names the generated libraries refer to.
const reservedTypes = {
  'DateTime',
  'FormatException',
  'String',
  'Object',
  'Null',
  'Never',
  'Map',
  'List',
  'Set',
  'Future',
  'Function',
  'Iterable',
  'Enum',
  'Record',
  'StateError',
};
const _keywords = {
  'abstract',
  'as',
  'assert',
  'async',
  'await',
  'base',
  'break',
  'case',
  'catch',
  'class',
  'const',
  'continue',
  'covariant',
  'default',
  'deferred',
  'do',
  'dynamic',
  'else',
  'enum',
  'export',
  'extends',
  'extension',
  'external',
  'factory',
  'false',
  'final',
  'finally',
  'for',
  'Function',
  'get',
  'hide',
  'if',
  'implements',
  'import',
  'in',
  'interface',
  'is',
  'late',
  'library',
  'mixin',
  'new',
  'null',
  'of',
  'on',
  'part',
  'required',
  'rethrow',
  'return',
  'sealed',
  'set',
  'show',
  'static',
  'super',
  'switch',
  'sync',
  'this',
  'throw',
  'true',
  'try',
  'typedef',
  'var',
  'void',
  'when',
  'while',
  'with',
  'yield',
  'bool',
  'double',
  'int',
  'num',
  'augment',
};
