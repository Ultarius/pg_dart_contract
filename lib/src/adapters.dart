/// Where a database publishes the actions of a dispatcher and their input schemas.
final class ActionSource {
  /// A table or view with one row for each action, such as `ui.contracts`.
  const ActionSource.table(
    this.relation, {
    this.key = 'action',
    String this.schema = 'schema',
    this.errors,
    this.traits,
  }) : function = null;

  /// A function that returns the schema of an action, for each [key] in [relation].
  const ActionSource.function(
    String this.function, {
    required this.relation,
    this.key = 'action',
    this.errors,
    this.traits,
  }) : schema = null;

  final String relation;
  final String key;
  final String? schema;
  final String? function;

  /// A text array column with the errors of an action.
  final String? errors;

  /// A JSON column with the traits of an action.
  final String? traits;
}

/// Reads [source] into a snapshot section. Any other source can supply the same shape,
/// `{section: {action: {"schema": …}}}`, as its own SQL or as a committed file.
String actionSnapshotSql(ActionSource source, {String section = 'actions'}) {
  final key = _name(source.key);
  final schema = source.function == null
      ? _name(source.schema!)
      : '${_qualified(source.function!)}($key)';
  final extra = [
    if (source.errors case final name?) _optional('errors', name),
    if (source.traits case final name?) _optional('traits', name),
  ].join();
  // The unique aggregate refuses an action that is published twice.
  return '''
select jsonb_build_object('${_name(section)}', coalesce(
  jsonb_object_agg_unique($key, jsonb_build_object('schema', $schema)$extra), '{}'))
from ${_qualified(source.relation)};
''';
}

/// Reads the declared errors and their HTTP status from a table or view.
String errorSnapshotSql(
  String relation, {
  String key = 'error',
  String status = 'status',
}) =>
    '''
select jsonb_build_object('errors', coalesce(
  jsonb_object_agg_unique(${_name(key)}, jsonb_build_object('status', ${_name(status)})), '{}'))
from ${_qualified(relation)};
''';

String _optional(String key, String column) =>
    " || case when ${_name(column)} is null then '{}'::jsonb else "
    "jsonb_build_object('$key', to_jsonb(${_name(column)})) end";

final _identifier = RegExp(r'^[a-z_][a-z0-9_]*$', caseSensitive: false);

String _name(String value) => _identifier.hasMatch(value)
    ? value
    : throw FormatException('Unsupported SQL name $value');

String _qualified(String value) => value.split('.').map(_name).join('.');
