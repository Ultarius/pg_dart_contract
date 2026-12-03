/// Where a database publishes the actions of a dispatcher and their input schemas.
final class ActionSource {
  /// A table or view with one row for each action, such as `ui.contracts`.
  const ActionSource.table(
    this.relation, {
    this.key = 'action',
    String this.schema = 'schema',
    this.errors,
    this.traits,
    this.handler,
  }) : function = null;

  /// A function that returns the schema of an action, for each [key] in [relation].
  const ActionSource.function(
    String this.function, {
    required this.relation,
    this.key = 'action',
    this.errors,
    this.traits,
    this.handler,
  }) : schema = null;

  final String relation;
  final String key;
  final String? schema;
  final String? function;

  /// A text array column with the errors of an action.
  final String? errors;

  /// A JSON column with the traits of an action.
  final String? traits;

  /// The function that implements the action, when the catalog publishes it.
  final String? handler;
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
    if (source.handler case final name?) _optional('handler', name),
  ].join();
  // The unique aggregate refuses an action that is published twice.
  return '''
select jsonb_build_object('${_name(section)}', coalesce(
  jsonb_object_agg_unique($key, jsonb_build_object('schema', $schema)$extra), '{}'))
from ${_qualified(source.relation)};
''';
}

/// Where a database says which roles its accounts can have.
final class RoleSource {
  /// The values that every CHECK constraint on only [column] allows, such as
  /// `role in ('a', 'b')` on text, varchar or an enum. Any other condition is refused,
  /// rather than read as a role. A view in [RoleSource.table] can list the roles instead.
  const RoleSource.check(this.relation, String this.column) : _kind = 'check';

  /// The labels of an enum type.
  const RoleSource.enumType(this.relation) : column = null, _kind = 'enum';

  /// A table or view with one row for each role.
  const RoleSource.table(this.relation, String this.column) : _kind = 'table';

  final String relation;
  final String? column;
  final String _kind;
}

/// Reads [source] into the section `databaseRoles`, which the declared actors must match.
String roleSnapshotSql(RoleSource source) {
  final relation = _qualified(source.relation);
  if (source._kind == 'check') {
    return _checkedRoles(relation, _name(source.column!));
  }
  final roles = source._kind == 'enum'
      ? 'select enumlabel::text as role from pg_enum '
            "where enumtypid = '$relation'::regtype"
      : 'select ${_name(source.column!)}::text as role from $relation';
  return "select jsonb_build_object('databaseRoles', "
      'jsonb_agg(role order by role)) from ($roles) roles;\n';
}

const _value = "'(?:[^']|'')*'::[A-Za-z0-9_ .\"]+";
// A varchar array is cast as a whole, and after a restore by item.
const _item = '(?:$_value|[(]$_value[)]::text)';
const _items = 'ARRAY[[]$_item(?:, $_item)*[]]';

/// What follows the column in a CHECK constraint that lists its values.
const listedValues =
    ' = (?:$_item|ANY [(](?:$_items|[(]$_items[)]::text[[][]])[)])[)][)]\$';

/// Reads a constraint only when its whole definition lists values, so not with NOT VALID
/// or NOT ENFORCED either. The type of the column decides how PostgreSQL writes it, and
/// one that does not compare by its exact text, such as char or citext, is not read.
String _checkedRoles(String relation, String column) {
  const list = listedValues;
  return '''
with checks as (
  select c.oid, pg_get_constraintdef(c.oid) as definition, '^CHECK [(][(]' || case
    when t.typtype = 'e' or t.oid = 'text'::regtype then quote_ident(a.attname)
    when t.oid = 'varchar'::regtype then '[(]' || quote_ident(a.attname) || '[)]::text'
  end || ${sqlLiteral(list)} as listed, coalesce(l.collisdeterministic, true) as exact
  from pg_constraint c
  join pg_attribute a on a.attrelid = c.conrelid and c.conkey = array[a.attnum]
  join pg_type t on t.oid = a.atttypid
  left join pg_collation l on l.oid = a.attcollation
  where c.contype = 'c' and c.conrelid = '$relation'::regclass and a.attname = '$column'
), unread as (
  select definition from checks where not (exact and coalesce(definition ~ listed, false))
), roles as (
  select replace(found[1], ${sqlLiteral("''")}, ${sqlLiteral("'")}) as role
  from checks, regexp_matches(definition, ${sqlLiteral("'((?:[^']|'')*)'::")}, 'g') found
  group by 1 having count(distinct oid) = (select count(*) from checks)
)
select jsonb_build_object('databaseRoles', case
  when exists (select from unread) then
    (select jsonb_build_object('unsupported', jsonb_agg(definition order by definition)) from unread)
  else (select jsonb_agg(role order by role) from roles) end);
''';
}

String sqlLiteral(String value) => "'${value.replaceAll("'", "''")}'";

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

/// Reads a named map of declarations, rejecting duplicate keys.
String metadataSnapshotSql(
  String relation, {
  required String section,
  required String key,
  required String value,
}) =>
    '''
select jsonb_build_object(${sqlLiteral(section)}, coalesce(
  jsonb_object_agg_unique(${_name(key)}, ${_name(value)}), '{}'))
from ${_qualified(relation)};
''';

/// Reads a table or view with `operation` and `traits` columns.
String traitSnapshotSql(String relation) =>
    '''
select jsonb_build_object('traits', coalesce(jsonb_object_agg_unique(operation, traits), '{}'))
from ${_qualified(relation)};
''';

/// Reads the names in a table or view with a `name` column.
String actorSnapshotSql(String relation, {String section = 'actors'}) =>
    '''
select jsonb_build_object(${sqlLiteral(section)}, coalesce(jsonb_agg(name order by name), '[]'))
from ${_qualified(relation)};
''';

/// Reads the fixtures and failures that checks are made of, from two tables or views:
///
/// - [fixtures] has the columns `name`, `operation`, `input`, `outputs`, `vary` and `stored`.
/// - [failures] has the columns `operation`, `error`, `name` for one of several ways, `actor`,
///   `input` and `after`, a text array.
///
/// They hold data only. Everything is set up through the API itself, so a database needs no
/// functions for tests. Use temporary views, and no database has to keep them either.
String scenarioSnapshotSql({
  required String fixtures,
  required String failures,
}) =>
    '''
select jsonb_build_object('scenarios', jsonb_build_object(
  'fixtures', (select coalesce(jsonb_object_agg_unique(name, jsonb_strip_nulls(jsonb_build_object(
    'operation', operation, 'outputs', outputs, 'vary', vary))
      || jsonb_build_object('input', input)
      || case when stored is null then '{}' else jsonb_build_object('stored', stored) end), '{}')
    from ${_qualified(fixtures)}),
  'failures', (select coalesce(jsonb_object_agg_unique(operation || '!' || error || coalesce('#' || name, ''),
    jsonb_strip_nulls(jsonb_build_object('after', after, 'actor', actor))
      || case when input is null then '{}' else jsonb_build_object('input', input) end), '{}')
    from ${_qualified(failures)})));
''';

/// Reads the nodes of nested responses from a table or view with the columns `type`, `name`
/// of the schema and `schema`.
String nodeSnapshotSql(String relation, {String section = 'nodes'}) =>
    '''
select jsonb_build_object(
  '${_name(section)}', coalesce(jsonb_object_agg_unique(type, name), '{}'),
  'schemas', coalesce(jsonb_object_agg(name, schema), '{}'))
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
