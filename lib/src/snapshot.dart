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
  'anonymousExecutable', (select jsonb_agg(oid::regprocedure::text order by oid::regprocedure::text collate "C")
    from routines where has_function_privilege($caller, oid, 'execute'))
) || case when (select has_schema_privilege($caller, n.oid, 'usage')
                  from pg_namespace n where n.nspname = $schema) is true
     then '{}'::jsonb else '{"apiUsable": false}'::jsonb end;
''';
}

/// The tables and views in the API schema, as `{apiRelations: {relation: {kind, access}}}`,
/// or an empty object when there are none. PostgREST serves each of them next to the
/// RPCs, so a role that can read or write one reaches the data without the contract.
///
/// `access` lists, for the caller, [ContractOptions.roles], [auditRoles] and `PUBLIC`,
/// the privileges among SELECT, INSERT, UPDATE and DELETE that the role holds, granted
/// directly, through membership or to PUBLIC, on the relation or any of its columns.
/// A view also says whether it runs as its caller (`securityInvoker`), and a table
/// whether row-level security applies (`rowSecurity`). A view or materialized view
/// lists under `readsDefinerViews` the views it reads, directly or through other views,
/// that run with their owner's rights: views without `security_invoker` and
/// materialized views, in any schema but PostgreSQL's own. Relations owned by an
/// extension are left out.
String apiRelationsSnapshotSql(
  ContractOptions options, {
  Iterable<String> auditRoles = const [],
}) {
  final roles = {
    options.callerRole,
    ...options.roles,
    ...auditRoles,
  }.map((role) => '(${_literal(role)}, ${_literal(role)})').join(', ');
  return '''
with recursive relations as (
  select c.oid, n.nspname || '.' || c.relname as name, c.relkind, c.relrowsecurity, c.reloptions
  from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace
  where n.nspname = ${_literal(options.schema)} and c.relkind in ('r', 'p', 'v', 'm', 'f')
    and not exists (select from pg_catalog.pg_depend d
      where d.classid = 'pg_catalog.pg_class'::regclass and d.objid = c.oid and d.deptype = 'e')
), roles(name, checked) as (
  values $roles, ('PUBLIC', 'public')
), reads(root, relation) as (
  select r.oid, d.refobjid
  from relations r
  join pg_catalog.pg_rewrite w on w.ev_class = r.oid
  join pg_catalog.pg_depend d on d.classid = 'pg_catalog.pg_rewrite'::regclass
    and d.objid = w.oid and d.refclassid = 'pg_catalog.pg_class'::regclass and d.refobjid <> r.oid
  where r.relkind in ('v', 'm')
  union
  select reads.root, d.refobjid
  from reads
  join pg_catalog.pg_class v on v.oid = reads.relation and v.relkind in ('v', 'm')
  join pg_catalog.pg_rewrite w on w.ev_class = v.oid
  join pg_catalog.pg_depend d on d.classid = 'pg_catalog.pg_rewrite'::regclass
    and d.objid = w.oid and d.refclassid = 'pg_catalog.pg_class'::regclass and d.refobjid <> v.oid
), definer_reads as (
  select reads.root, n.nspname || '.' || c.relname as name
  from reads
  join pg_catalog.pg_class c on c.oid = reads.relation
  join pg_catalog.pg_namespace n on n.oid = c.relnamespace
  where (c.relkind = 'm' or c.relkind = 'v' and not exists (
      select from pg_catalog.pg_options_to_table(c.reloptions) o
      where o.option_name = 'security_invoker' and o.option_value::boolean))
    and n.nspname !~ '^pg_' and n.nspname <> 'information_schema'
    and not exists (select from pg_catalog.pg_depend e
      where e.classid = 'pg_catalog.pg_class'::regclass and e.objid = c.oid and e.deptype = 'e')
)
select case when count(*) = 0 then '{}'::jsonb else jsonb_build_object('apiRelations',
  jsonb_object_agg(r.name, jsonb_build_object(
    'kind', case r.relkind when 'v' then 'view' when 'm' then 'materialized view'
      when 'f' then 'foreign table' else 'table' end,
    'access', coalesce((
      select jsonb_object_agg(granted.name, granted.privileges)
      from (
        select role.name, jsonb_agg(p.privilege order by p.position) as privileges
        from roles role
        cross join unnest(array['SELECT', 'INSERT', 'UPDATE', 'DELETE'])
          with ordinality as p(privilege, position)
        where case when p.privilege = 'DELETE'
          then pg_catalog.has_table_privilege(role.checked, r.oid, p.privilege)
          else pg_catalog.has_any_column_privilege(role.checked, r.oid, p.privilege) end
        group by role.name
      ) granted), '{}'::jsonb)
  ) || case
    when r.relkind = 'v' then jsonb_build_object('securityInvoker', exists (
      select from pg_catalog.pg_options_to_table(r.reloptions) o
      where o.option_name = 'security_invoker' and o.option_value::boolean))
    when r.relkind in ('r', 'p') then jsonb_build_object('rowSecurity', r.relrowsecurity)
    else '{}'::jsonb end || coalesce((
    select jsonb_build_object('readsDefinerViews', jsonb_agg(dr.name order by dr.name collate "C"))
    from definer_reads dr where dr.root = r.oid having count(*) > 0), '{}'::jsonb)))
end
from relations r;
''';
}

/// Why the role `r` of pg_roles escapes row-level security, as rows of
/// `risk(position, reason)` for a lateral join: it is a superuser, it bypasses
/// row-level security, or it is a member of a role that does either. A superuser
/// counts as a member of every role, so its memberships are left out.
const privilegedRoleReasonsSql = '''
lateral (
    select 1 as position, 'SUPERUSER' as reason where r.rolsuper
    union all select 2, 'BYPASSRLS' where r.rolbypassrls
    union all select 3, 'member of ' || m.rolname
        || case when m.rolsuper then ' (SUPERUSER)' else ' (BYPASSRLS)' end
      from pg_catalog.pg_roles m
      where not r.rolsuper and m.oid <> r.oid and (m.rolsuper or m.rolbypassrls)
        and pg_catalog.pg_has_role(r.oid, m.oid, 'MEMBER')
  ) risk''';

/// SECURITY DEFINER routines, writable schemas and privileged API roles, as
/// `{security: {definers, writableSchemas, privilegedRoles}}` with empty parts left
/// out, or an empty object when there is nothing to record. `generate` and `check`
/// refuse unsafe entries unless the project waives them.
///
/// The API roles are the caller, [ContractOptions.roles], [auditRoles] and PUBLIC.
///
/// - `definers` maps each SECURITY DEFINER routine that an API role may run, in a
///   schema it may use, to its `owner`, its `searchPath` setting when it has one,
///   `superuserOwner` when a superuser owns it, and `publicExecute` when PUBLIC may
///   run it. Routines in any schema count, because an API function that runs as
///   its caller reaches them too.
/// - `writableSchemas` maps each schema where API roles may CREATE to those roles.
/// - `privilegedRoles` maps each API role that is a superuser, bypasses row-level
///   security or is a member of a role that does, to the reasons.
///
/// PostgreSQL's own schemas and objects owned by extensions are left out.
String securitySnapshotSql(
  ContractOptions options, {
  Iterable<String> auditRoles = const [],
}) {
  final roles = {
    options.callerRole,
    ...options.roles,
    ...auditRoles,
  }.map((role) => '(${_literal(role)}, ${_literal(role)})').join(', ');
  return '''
with roles(name, checked) as (
  values $roles, ('PUBLIC', 'public')
), definers as (
  select p.oid::regprocedure::text as name, jsonb_strip_nulls(jsonb_build_object(
      'owner', owner.rolname::text,
      'searchPath', (select substr(c, 13) from unnest(p.proconfig) c where c like 'search_path=%'),
      'superuserOwner', case when owner.rolsuper then true end,
      'publicExecute', case when exists (
        select from pg_catalog.aclexplode(coalesce(p.proacl, pg_catalog.acldefault('f', p.proowner))) acl
        where acl.grantee = 0 and acl.privilege_type = 'EXECUTE') then true end)) as details
  from pg_catalog.pg_proc p
  join pg_catalog.pg_namespace n on n.oid = p.pronamespace
  join pg_catalog.pg_roles owner on owner.oid = p.proowner
  where p.prosecdef and n.nspname !~ '^pg_' and n.nspname <> 'information_schema'
    and not exists (select from pg_catalog.pg_depend d
      where d.classid = 'pg_catalog.pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e')
    and exists (select from roles role
      where pg_catalog.has_function_privilege(role.checked, p.oid, 'EXECUTE')
        and pg_catalog.has_schema_privilege(role.checked, n.oid, 'USAGE'))
), writable as (
  select n.nspname::text as schema,
    jsonb_agg(role.name order by role.name = 'PUBLIC' desc, role.name collate "C") as roles
  from pg_catalog.pg_namespace n cross join roles role
  where n.nspname !~ '^pg_' and n.nspname <> 'information_schema'
    and pg_catalog.has_schema_privilege(role.checked, n.oid, 'CREATE')
  group by n.nspname
), privileged as (
  select role.name, jsonb_agg(risk.reason order by risk.position, risk.reason collate "C") as reasons
  from roles role join pg_catalog.pg_roles r on r.rolname = role.name
  cross join $privilegedRoleReasonsSql
  group by role.name
)
select case when not exists (select from definers) and not exists (select from writable)
    and not exists (select from privileged) then '{}'::jsonb
  else jsonb_build_object('security', jsonb_strip_nulls(jsonb_build_object(
    'definers', (select jsonb_object_agg(name, details) from definers),
    'writableSchemas', (select jsonb_object_agg(schema, roles) from writable),
    'privilegedRoles', (select jsonb_object_agg(name, reasons) from privileged))))
end;
''';
}

// An escape string makes the values safe under either setting of standard_conforming_strings.
String _literal(String value) =>
    "E'${value.replaceAll(r'\', r'\\').replaceAll("'", "''")}'";
