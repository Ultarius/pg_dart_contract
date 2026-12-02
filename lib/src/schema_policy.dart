import 'package:json_schema/json_schema.dart';

import 'operations.dart';
import 'options.dart';
import 'model.dart' show postgresEnumAnnotation;

/// Checks the schema features this package can actually enforce at the wire.
void checkSchemas(Json contract, ContractOptions options) {
  for (final entry in ((contract['schemas'] as Json?) ?? const {}).entries) {
    if (entry.value is! Json) {
      throw FormatException('Schema ${entry.key} must be an object');
    }
    _check(
      entry.value,
      'schema ${entry.key}',
      null,
      options.strictNumbers,
      typed: !options.validateOnly.contains(entry.key),
    );
  }
  for (final dispatcher in options.dispatcherByRpc.values) {
    for (final entry in dispatcherActions(contract, dispatcher).entries) {
      final schema = (entry.value as Json)['schema'];
      if (schema == null) continue;
      final id = '${dispatcher.rpc}.${entry.key}';
      if (schema is! Json) {
        throw FormatException('Action $id schema must be an object');
      }
      _check(
        schema,
        'action $id',
        null,
        options.strictNumbers,
        typed:
            dispatcher.inputClass != null && !options.validateOnly.contains(id),
      );
    }
  }
  if (options.strictNumbers) {
    for (final rpc in callableRpcs(contract, options)) {
      final name = rpc['name'] as String;
      for (final parameter in (rpc['parameters'] as List).cast<Json>()) {
        _checkSqlNumber(
          parameter['type'] as String,
          '$name.${parameter['name']}',
        );
      }
      final declared =
          rpc['mediaType'] != null ||
          _declaresResponse(contract, options, name);
      for (final type in _resultTypes(rpc)) {
        _checkSqlNumber(type, '$name response');
        if (!declared && !_readable.hasMatch(type)) {
          throw FormatException(
            '$name response uses SQL $type with strictNumbers, which can hold any number. Declare its response.',
          );
        }
      }
    }
  }
}

/// Whether the JSON of [rpc] is described by a schema, for every action of a dispatcher.
bool _declaresResponse(Json contract, ContractOptions options, String rpc) {
  final responses = (contract['responses'] as Json?) ?? const {};
  if (responses.containsKey(rpc)) return true;
  final dispatcher = options.dispatcherByRpc[rpc];
  if (dispatcher == null) return false;
  final actions = dispatcherActions(contract, dispatcher).keys;
  return actions.isNotEmpty &&
      actions.every((action) => responses.containsKey('$rpc.$action'));
}

JsonSchema wireSchema(Json schema) => JsonSchema.create(
  schema,
  customFormats: {
    'uuid': (context, value) {
      if (!_uuid.hasMatch(value)) context.addError('Expected a UUID');
      return context;
    },
  },
);

final _uuid = RegExp(
  r'^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$',
  caseSensitive: false,
);
final _sqlNumber = RegExp(
  r'^(?:SETOF\s+)?(?:bigint|numeric|decimal|real|double precision)(?:\s*\([^)]*\))?(?:\[\])?$',
  caseSensitive: false,
);

/// The SQL types whose JSON is known without looking them up. A domain, or a column of a
/// row, can be a number. JSON itself is described by schemas.
final _readable = RegExp(
  r'^(?:SETOF\s+)?(?:TABLE\(.*|record|void|json|jsonb|text|character(?: varying)?|uuid|boolean|bytea|integer|smallint|date|time(?:stamp)? with(?:out)? time zone|interval|money)(?:\[\])*$',
  caseSensitive: false,
  dotAll: true,
);
const _safeInteger = 9007199254740991;

/// The type of the result, or of every column of one, as PostgreSQL writes them.
Iterable<String> _resultTypes(Json rpc) {
  final returns = rpc['returns'] as String;
  final columns = returns.startsWith('TABLE(')
      ? _column.allMatches(returns.substring(6, returns.length - 1))
      // Several OUT arguments make a record.
      : _outArgument.allMatches('${rpc['arguments'] ?? ''}');
  return [returns, for (final column in columns) column[1]!];
}

const _sqlName = r'(?:"(?:[^"]|"")*"|[^\s",()]+)';
const _sqlType = r'((?:"(?:[^"]|"")*"|\([^)]*\)|[^",()])+)';
final _column = RegExp('(?:^|, )$_sqlName $_sqlType');
final _outArgument = RegExp('(?:^|, )OUT $_sqlName $_sqlType');

void _checkSqlNumber(String type, String path) {
  if (_sqlNumber.hasMatch(type)) {
    throw FormatException(
      '$path uses SQL $type with strictNumbers. Expose exact values as text.',
    );
  }
}

/// The JSON Schema draft of a whole schema.
int schemaDraft(Json schema, String path) => _draft(schema, null, path);

int _draft(Json schema, int? inherited, String path) {
  if (!schema.containsKey(r'$schema')) return inherited ?? 7;
  final uri = schema[r'$schema'];
  final version = uri is String ? SchemaVersion.fromString(uri) : null;
  final draft = switch (version) {
    SchemaVersion.draft4 => 4,
    SchemaVersion.draft6 => 6,
    SchemaVersion.draft7 => 7,
    SchemaVersion.draft2019_09 => 2019,
    SchemaVersion.draft2020_12 => 2020,
    _ => throw FormatException('$path uses unsupported JSON Schema draft $uri'),
  };
  if (inherited != null && draft != inherited) {
    throw FormatException(
      '$path changes the JSON Schema draft within a schema',
    );
  }
  return draft;
}

void _check(
  Object? schema,
  String path,
  int? inheritedDraft,
  bool strictNumbers, {
  required bool typed,

  /// Whether this says by itself what a value is, rather than limiting another schema.
  bool value = true,
}) {
  if (schema is bool && (inheritedDraft ?? 7) >= 6) {
    if (schema && strictNumbers && value) throw _untyped(path);
    return;
  }
  if (schema is! Json) throw FormatException('$path must be a JSON Schema');
  final draft = _draft(schema, inheritedDraft, path);
  for (final key in schema.keys) {
    if (!_allowed(key, draft)) {
      throw FormatException(
        '$path uses unsupported JSON Schema keyword $key for draft $draft',
      );
    }
    if (typed && const {'allOf', 'not', 'if', 'then', 'else'}.contains(key)) {
      throw FormatException(
        '$path uses $key. Add its schema or action ID to validateOnly.',
      );
    }
    if (draft <= 7 &&
        schema.containsKey(r'$ref') &&
        !schemaDefinitions.contains(key) &&
        !schemaAnnotations.contains(key) &&
        !const {r'$schema', r'$ref', r'$id', 'id'}.contains(key)) {
      throw FormatException(
        '$path: $key beside \$ref is ignored in draft $draft',
      );
    }
  }
  if (schema.containsKey('format')) {
    final format = schema['format'];
    // The dependency resets format assertions in nested validation for newer drafts.
    if (draft >= 2019 ||
        !_formats.contains(format) ||
        (draft < 7 && _draft7Formats.contains(format)) ||
        (draft < 6 && _draft6Formats.contains(format))) {
      throw FormatException(
        '$path uses unenforced format $format for draft $draft. Use a pattern or an asserting draft.',
      );
    }
  }
  if (schema.containsKey(postgresEnumAnnotation) &&
      (schema[postgresEnumAnnotation] is! Map<String, dynamic> ||
          schema[postgresEnumAnnotation]['schema'] is! String ||
          schema[postgresEnumAnnotation]['name'] is! String ||
          schema['enum'] is! List)) {
    throw FormatException('$path has invalid PostgreSQL enum metadata');
  }
  if (strictNumbers) _checkNumber(schema, path, draft, value: value);
  for (final MapEntry(:key, value: child) in schema.entries) {
    if (schemaMaps.contains(key) && child is Json) {
      for (final child in child.entries) {
        if (key == 'dependencies' && child.value is List) continue;
        _check(
          child.value,
          '$path/$key/${child.key}',
          draft,
          strictNumbers,
          typed: typed,
          value: value && _valueMaps.contains(key),
        );
      }
    } else if (schemaLists.contains(key) || key == 'items' && child is List) {
      if (child is! List) {
        throw FormatException('$path/$key must be a schema list');
      }
      for (var index = 0; index < child.length; index++) {
        _check(
          child[index],
          '$path/$key/$index',
          draft,
          strictNumbers,
          typed: typed,
          value:
              value &&
              switch (key) {
                'items' || 'prefixItems' => true,
                'allOf' => false,
                _ => !schema.containsKey('type'),
              },
        );
      }
    } else if (schemaChildren.contains(key)) {
      if (child is bool &&
          const {'additionalItems', 'additionalProperties'}.contains(key)) {
        continue;
      }
      _check(
        child,
        '$path/$key',
        draft,
        strictNumbers,
        typed: typed,
        value: value && _valueChildren.contains(key),
      );
    }
  }
}

FormatException _untyped(String path) =>
    FormatException('$path must declare its type with strictNumbers');

void _checkNumber(Json schema, String path, int draft, {required bool value}) {
  if (value && !_says.any(schema.containsKey)) throw _untyped(path);
  final type = schema['type'];
  final types = type is List ? type : [type];
  final values = schema['enum'];
  final numericConstants = [
    if (schema['const'] case final num value) value,
    if (schema['enum'] case final List values) ...values.whereType<num>(),
  ];
  if (schema.containsKey('const') && !_safeLiteral(schema['const']) ||
      values is List && !values.every(_safeLiteral)) {
    throw FormatException(
      '$path must declare exact numeric values as strings with strictNumbers',
    );
  }
  if (types.contains('number')) {
    throw FormatException(
      '$path must declare decimals as strings with strictNumbers',
    );
  }
  if (!types.contains('integer') || numericConstants.isNotEmpty) return;
  final lower = schema['minimum'];
  final upper = schema['maximum'];
  final exclusiveLower = schema['exclusiveMinimum'];
  final exclusiveUpper = schema['exclusiveMaximum'];
  if (!(lower is num && lower >= -_safeInteger ||
          draft >= 6 &&
              exclusiveLower is num &&
              exclusiveLower >= -_safeInteger - 1) ||
      !(upper is num && upper <= _safeInteger ||
          draft >= 6 &&
              exclusiveUpper is num &&
              exclusiveUpper <= _safeInteger + 1)) {
    throw FormatException(
      '$path needs safe integer bounds or a string type with strictNumbers',
    );
  }
}

bool _safeLiteral(Object? value) => switch (value) {
  int() => value >= -_safeInteger && value <= _safeInteger,
  num() => false,
  List() => value.every(_safeLiteral),
  Json() => value.values.every(_safeLiteral),
  _ => true,
};

bool _allowed(String key, int draft) =>
    _base.contains(key) ||
    _annotations.contains(key) ||
    schemaDefinitions.contains(key) ||
    (draft == 4 ? key == 'id' : _draft6.contains(key)) ||
    (draft >= 7 && _draft7.contains(key)) ||
    (draft >= 2019 && _modern.contains(key)) ||
    (draft == 2019 &&
        const {r'$recursiveAnchor', r'$recursiveRef'}.contains(key)) ||
    (draft == 2020 && key == 'prefixItems') ||
    (draft < 2019 && key == 'dependencies') ||
    (draft < 2020 && key == 'additionalItems');

const schemaDefinitions = {'definitions', r'$defs'};
const _annotations = {
  'title',
  'description',
  'default',
  postgresEnumAnnotation,
};
const schemaAnnotations = {
  ..._annotations,
  r'$comment',
  'examples',
  'readOnly',
  'writeOnly',
};
const _base = {
  r'$schema',
  r'$ref',
  'type',
  'enum',
  'format',
  'pattern',
  'minLength',
  'maxLength',
  'minimum',
  'maximum',
  'exclusiveMinimum',
  'exclusiveMaximum',
  'multipleOf',
  'properties',
  'patternProperties',
  'additionalProperties',
  'required',
  'minProperties',
  'maxProperties',
  'items',
  'minItems',
  'maxItems',
  'uniqueItems',
  'allOf',
  'anyOf',
  'oneOf',
  'not',
};
const _draft6 = {r'$id', 'const', 'contains', 'examples', 'propertyNames'};
const _draft7 = {
  r'$comment',
  'if',
  'then',
  'else',
  'readOnly',
  'writeOnly',
  'contentMediaType',
  'contentEncoding',
};
const _modern = {
  r'$anchor',
  'dependentRequired',
  'dependentSchemas',
  'minContains',
  'maxContains',
  'unevaluatedItems',
  'unevaluatedProperties',
  'deprecated',
  'contentSchema',
};
const schemaMaps = {
  ...schemaDefinitions,
  'properties',
  'patternProperties',
  'dependencies',
  'dependentSchemas',
};

/// The keywords that say what a value is.
const _says = {
  r'$ref', r'$recursiveRef', 'type', 'enum', 'const', //
  'anyOf', 'oneOf', 'allOf',
};
const _valueMaps = {...schemaDefinitions, 'properties', 'patternProperties'};
const _valueChildren = {'items', 'additionalItems', 'additionalProperties'};
const schemaLists = {'allOf', 'oneOf', 'anyOf', 'prefixItems'};
const schemaChildren = {
  'items',
  'contains',
  'additionalItems',
  'unevaluatedItems',
  'additionalProperties',
  'unevaluatedProperties',
  'propertyNames',
  'not',
  'if',
  'then',
  'else',
  'contentSchema',
};
const _draft6Formats = {'json-pointer', 'uri-reference', 'uri-template'};
const _draft7Formats = {
  'date',
  'idn-hostname',
  'iri',
  'iri-reference',
  'regex',
  'relative-json-pointer',
  'time',
};
const _formats = {
  ..._draft6Formats,
  ..._draft7Formats,
  'date-time',
  'email',
  'hostname',
  'ipv4',
  'ipv6',
  'uri',
  'uuid',
};
