import 'model.dart';
import 'options.dart';

/// A PostgreSQL argument type, as Dart code and as the JSON PostgREST accepts.
final class SqlArgument {
  const SqlArgument._(
    this._value,
    this._schema, {
    this.enumType,
    this.array = false,
  });

  final ValueType _value;
  final Json _schema;

  /// The catalog's schema, name and values, for an enum or an array of one.
  final Json? enumType;
  final bool array;

  ValueType dartValue(ValueType Function(Json enumType) enumeration) {
    final type = enumType;
    final value = type == null ? _value : enumeration(type);
    return array
        ? ValueType(ValueKind.list, 'List<${value.dartType}>', items: value)
        : value;
  }

  Json jsonSchema({required bool nullable}) {
    final schema = array ? {'type': 'array', 'items': _schema} : _schema;
    return {
      ...schema,
      if (nullable) 'type': [schema['type'], 'null'],
      if (nullable && schema['enum'] is List)
        'enum': [...schema['enum'] as List, null],
    };
  }
}

SqlArgument sqlArgument(Json parameter, String context) {
  final declared = parameter['type'] as String;
  // PostgreSQL matches a VARIADIC argument by position, and PostgREST calls by name.
  if (parameter['variadic'] == true) {
    throw FormatException('Unsupported VARIADIC argument in $context');
  }
  final array = declared.endsWith('[]');
  if (parameter['enum'] case final Json type) {
    return SqlArgument._(
      const ValueType(ValueKind.string, 'String'),
      {'type': 'string', 'enum': type['values']},
      enumType: type,
      array: array,
    );
  }
  final element = array ? declared.substring(0, declared.length - 2) : declared;
  return switch (element) {
    'text' || 'character varying' || 'character' || 'uuid' => SqlArgument._(
      const ValueType(ValueKind.string, 'String'),
      const {'type': 'string'},
      array: array,
    ),
    'boolean' => SqlArgument._(
      const ValueType(ValueKind.boolean, 'bool'),
      const {'type': 'boolean'},
      array: array,
    ),
    'integer' || 'bigint' || 'smallint' => SqlArgument._(
      const ValueType(ValueKind.integer, 'int'),
      {
        'type': 'integer',
        if (element == 'smallint') ...{'minimum': -32768, 'maximum': 32767},
        if (element == 'integer') ...{
          'minimum': -2147483648,
          'maximum': 2147483647,
        },
      },
      array: array,
    ),
    'numeric' || 'real' || 'double precision' => SqlArgument._(
      const ValueType(ValueKind.number, 'num'),
      const {'type': 'number'},
      array: array,
    ),
    'json' || 'jsonb' => SqlArgument._(
      const ValueType(ValueKind.object, 'Map<String, dynamic>'),
      const {'type': 'object'},
      array: array,
    ),
    // A calendar day has no time zone, so it is not a DateTime.
    'date' => SqlArgument._(const ValueType(ValueKind.string, 'String'), const {
      'type': 'string',
      'pattern': '^$_day\$',
    }, array: array),
    // PostgreSQL silently ignores an offset here, so one is refused.
    'timestamp without time zone' => SqlArgument._(
      const ValueType(ValueKind.string, 'String'),
      const {'type': 'string', 'pattern': '^$_day[T ]$_time\$'},
      array: array,
    ),
    // Without an offset PostgreSQL would assume the session's time zone.
    'timestamp with time zone' => SqlArgument._(
      const ValueType(ValueKind.timestamp, 'DateTime'),
      const {
        'type': 'string',
        'pattern': '^$_day[T ]$_time(Z|[+-][0-9]{2}(:?[0-9]{2})?)\$',
      },
      array: array,
    ),
    _ => throw FormatException('Unsupported SQL type $declared in $context'),
  };
}

const _day = '[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])';
const _time = '[0-9]{2}:[0-9]{2}(:[0-9]{2}([.][0-9]{1,6})?)?';
