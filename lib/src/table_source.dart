import 'adapters.dart';
import 'row_changes.dart';

/// Reads the columns of [relations], which are tables or views such as `app.orders`, into
/// the section that generateDartTables uses. A column gets the values that its enum type
/// has, or that a CHECK constraint on only that column lists. A view has none of the
/// constraints of its tables.
String tableSnapshotSql(
  List<String> relations, {
  bool includeEnumTypes = false,
}) {
  if (relations.isEmpty) throw const FormatException('No tables are named');
  for (final relation in relations) {
    if (!tableName.hasMatch(relation)) {
      throw FormatException('Unsupported table $relation');
    }
  }
  final names = relations.map((name) => "('$name')").join(', ');
  final enumType = includeEnumTypes
      ? ''' || jsonb_build_object('enumType', (select jsonb_build_object('schema', ns.nspname, 'name', t.typname)
           from pg_type t join pg_namespace ns on ns.oid = t.typnamespace where t.oid = a.atttypid))'''
      : '';
  return '''
select jsonb_build_object('tables', jsonb_object_agg_unique(relation, definition)) from (
  select r.name as relation, jsonb_build_object(
    'kind', case when c.relkind in ('r', 'p') then 'table'
                 when c.relkind in ('v', 'm') then 'view'
                 else c.relkind::text end,
    'key', (select coalesce(jsonb_agg(a.attname order by k.ord), '[]')
      from pg_index i
      join unnest(i.indkey) with ordinality as k(attnum, ord) on k.ord <= i.indnkeyatts
      join pg_attribute a on a.attrelid = i.indrelid and a.attnum = k.attnum
      where i.indrelid = r.name::regclass and i.indisprimary),
    'columns', jsonb_agg(jsonb_build_object(
      'name', a.attname, 'type', format_type(a.atttypid, null), 'nullable', not a.attnotnull,
      'hasDefault', a.atthasdef, 'identity', a.attidentity::text, 'generated', a.attgenerated::text
    ) || coalesce(
      (select jsonb_build_object('values', jsonb_agg(e.enumlabel order by e.enumsortorder))$enumType
       from pg_enum e where e.enumtypid = a.atttypid having count(*) > 0),
      (select jsonb_build_object('values', (
         select jsonb_agg(replace(found[1], ${sqlLiteral("''")}, ${sqlLiteral("'")}) order by position)
         from regexp_matches(pg_get_constraintdef(c.oid), ${sqlLiteral("'((?:[^']|'')*)'::")}, 'g')
           with ordinality as listed(found, position)))
       from pg_constraint c
       where c.conrelid = a.attrelid and c.contype = 'c' and c.convalidated and c.conkey = array[a.attnum]
         and a.atttypid = 'text'::regtype
         and pg_get_constraintdef(c.oid) ~ ('^CHECK [(][(]' || quote_ident(a.attname) || ${sqlLiteral(listedValues)})
       order by c.conname limit 1), '{}') order by a.attnum)) as definition
  from (values $names) as r(name)
  join pg_catalog.pg_class c on c.oid = r.name::regclass
  join pg_attribute a on a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped
  group by r.name, c.relkind) tables;
''';
}
