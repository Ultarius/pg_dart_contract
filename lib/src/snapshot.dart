import 'dart:convert';
import 'dart:io';

import 'options.dart';

/// Each producer owns its top-level sections, and each of the schemas it adds. Losing live
/// metadata to a local declaration would make the drift check compare against the wrong
/// contract.
Json mergeSnapshot(Iterable<Json> sections) {
  final merged = <String, dynamic>{'version': 1};
  for (final section in sections) {
    for (final entry in section.entries) {
      if (entry.key == 'schemas' && merged['schemas'] is Json) {
        final schemas = merged['schemas'] as Json;
        for (final name in (entry.value as Json).keys) {
          if (schemas.containsKey(name)) {
            throw FormatException('Duplicate schema $name');
          }
        }
        merged['schemas'] = {...schemas, ...entry.value as Json};
        continue;
      }
      if (merged.containsKey(entry.key)) {
        throw FormatException('Duplicate snapshot section ${entry.key}');
      }
      merged[entry.key] = entry.value;
    }
  }
  return _sortJson(_withRoles(merged)) as Json;
}

/// Fills in what follows from the roles of the database: the actors, when only
/// `anonymousActor` is declared, and each schema that says `{"$databaseRoles": true}`.
Json _withRoles(Json merged) {
  Object? fill(Object? value) {
    if (value is List) return value.map(fill).toList();
    if (value is! Json) return value;
    if (value.containsKey(r'$databaseRoles')) {
      return {'type': 'string', 'enum': _roles(merged)};
    }
    return {for (final entry in value.entries) entry.key: fill(entry.value)};
  }

  final anonymous = merged['anonymousActor'];
  if (anonymous != null && merged.containsKey('actors')) {
    throw const FormatException('The actors follow from anonymousActor');
  }
  return {
    ...merged,
    if (merged['schemas'] case final schemas?) 'schemas': fill(schemas),
    if (anonymous != null) 'actors': [anonymous, ..._roles(merged)],
  }..remove('anonymousActor');
}

List<Object?> _roles(Json merged) => switch (merged['databaseRoles']) {
  final List roles => roles,
  _ => throw const FormatException('The database publishes no roles'),
};

String encodeSnapshot(Json snapshot) =>
    '${const JsonEncoder.withIndent('  ').convert(_sortJson(snapshot))}\n';

Object? _sortJson(Object? value) => switch (value) {
  Json() => {
    for (final key in value.keys.toList()..sort()) key: _sortJson(value[key]),
  },
  List() => value.map(_sortJson).toList(),
  _ => value,
};

Future<bool> syncContractFile(
  File file,
  String expected, {
  required bool update,
}) async {
  if (await file.exists() &&
      (await file.readAsString()).replaceAll('\r\n', '\n') == expected) {
    return true;
  }
  if (update) {
    await file.writeAsString(expected);
    stdout.writeln('  Updated ${file.path}.');
    return true;
  }
  stderr.writeln('  ${file.path} differs from the generated contract.');
  return false;
}

String catalogSnapshotSql(
  ContractOptions options, {
  Iterable<String> auditRoles = const [],
}) {
  final schema = _literal(options.schema);
  final caller = _literal(options.callerRole);
  final roles = {
    options.callerRole,
    ...options.roles,
    ...auditRoles,
  }.map((role) => '(${_literal(role)})').join(', ');
  return '''
with routines as (
  select p.*, n.nspname
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname !~ '^pg_' and n.nspname <> 'information_schema'
    and not exists (select from pg_depend d where d.classid = 'pg_proc'::regclass
      and d.objid = p.oid and d.deptype = 'e')
), api as (
  select p.oid::regprocedure::text as signature, jsonb_build_object(
    'name', p.proname,
    'kind', p.prokind::text,
    'arguments', pg_get_function_arguments(p.oid),
    'parameters', coalesce((select jsonb_agg(jsonb_build_object(
      'name', p.proargnames[arg.position],
      'type', format_type(arg.type, null),
      'required', arg.input_position <= p.pronargs - p.pronargdefaults
    ) || case when arg.variadic then '{"variadic": true}' else '{}'::jsonb end || coalesce((select jsonb_build_object('enum', jsonb_build_object(
        'schema', en.nspname, 'name', et.typname,
        'values', (select jsonb_agg(label.enumlabel order by label.enumsortorder)
          from pg_enum label where label.enumtypid = et.oid)))
      from pg_type t
      join pg_type et on et.oid = case when t.typcategory = 'A' then t.typelem else t.oid end
      join pg_namespace en on en.oid = et.typnamespace
      where t.oid = arg.type and et.typtype = 'e'), '{}') order by arg.position)
    from (
      select type, position, row_number() over (order by position) as input_position,
        coalesce(p.proargmodes[position] = 'v', false) as variadic
      from unnest(coalesce(p.proallargtypes, p.proargtypes::oid[]))
        with ordinality as parameters(type, position)
      where p.proargmodes is null or p.proargmodes[position] in ('i', 'b', 'v')
    ) arg), '[]'::jsonb),
    'returns', pg_get_function_result(p.oid),
    'volatility', p.provolatile::text,
    'executeGrants', (select jsonb_agg(jsonb_build_object(
      'role', case when acl.grantee = 0 then 'PUBLIC' else pg_get_userbyid(acl.grantee) end,
      'grantable', acl.is_grantable
    ) order by acl.grantee = 0, pg_get_userbyid(acl.grantee), acl.is_grantable)
      from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) acl
      where acl.privilege_type = 'EXECUTE'),
    'effectiveExecute', (select jsonb_object_agg(role.name, has_function_privilege(role.name, p.oid, 'execute'))
      from (values $roles) role(name))
  -- PostgREST serves a domain named after a media type as raw bytes.
  ) || coalesce((select jsonb_build_object('mediaType', t.typname) from pg_type t
    where t.oid = p.prorettype and t.typtype = 'd' and t.typname like '%/%'), '{}') as definition
  from routines p where p.nspname = $schema
)
select jsonb_build_object(
  'rpcs', coalesce((select jsonb_object_agg(signature, definition) from api), '{}'),
  'apiUsageGrants', (select jsonb_agg(jsonb_build_object(
    'role', case when acl.grantee = 0 then 'PUBLIC' else pg_get_userbyid(acl.grantee) end,
    'grantable', acl.is_grantable
  ) order by acl.grantee = 0, pg_get_userbyid(acl.grantee), acl.is_grantable)
    from pg_namespace n cross join lateral aclexplode(coalesce(n.nspacl, acldefault('n', n.nspowner))) acl
    where n.nspname = $schema and acl.privilege_type = 'USAGE'),
  'anonymousExecutable', (select jsonb_agg(oid::regprocedure::text order by oid::regprocedure::text)
    from routines where has_function_privilege($caller, oid, 'execute'))
) || case when (select has_schema_privilege($caller, n.oid, 'usage')
                  from pg_namespace n where n.nspname = $schema) is true
     then '{}'::jsonb else '{"apiUsable": false}'::jsonb end;
''';
}

// An escape string makes the values safe under either setting of standard_conforming_strings.
String _literal(String value) =>
    "E'${value.replaceAll(r'\', r'\\').replaceAll("'", "''")}'";
