import 'dart:convert';

import 'package:postgres/postgres.dart' as pg;

import '../postgres.dart';
import 'adapters.dart';
import 'failure_sites.dart';
import 'model.dart' show dartName, postgresEnumAnnotation;
import 'operations.dart';
import 'options.dart';
import 'snapshot.dart';
import 'sql_types.dart';
import 'table_source.dart';

Future<Json> readProjectSnapshot(
  pg.Session session,
  ContractOptions options,
  Json config,
  Json declarations,
) async {
  final db = PostgresTestSession(session);
  Future<Json> query(String sql) async =>
      _decode(await db.queryValue(sql)) as Json;

  // The same catalog gives the same snapshot whoever reads it. Type and routine
  // names follow search_path, and deparsed constants follow the date, time
  // zone and float settings. Each setting lasts until the transaction ends.
  await session.execute('''
    select pg_catalog.set_config('search_path', 'pg_catalog, public', true),
      pg_catalog.set_config('TimeZone', 'UTC', true),
      pg_catalog.set_config('DateStyle', 'ISO, MDY', true),
      pg_catalog.set_config('IntervalStyle', 'postgres', true),
      pg_catalog.set_config('extra_float_digits', '1', true)
  ''');

  final tableSchemas = (config['table_schemas'] as List?)?.cast<String>() ?? [];
  final excluded = (config['exclude_tables'] as List?)?.cast<String>() ?? [];
  final meta = config['meta_schema'] as String? ?? 'meta';
  await _checkSchemas(session, [options.schema, ...tableSchemas]);
  final tables = {
    ...await _tables(
      session,
      tableSchemas,
      excluded,
      includeViews: config['include_views'] == true,
    ),
    ...((config['tables'] as List?) ?? const []).cast<String>(),
  }.toList()..sort();
  final metadata = await _relations(session, meta);
  final explicitErrors = config['errors'] as String?;
  final errors =
      explicitErrors ??
      (metadata.containsKey('errors') ? '$meta.errors' : null);
  final grantees = await _apiGrantees(session, options.schema);
  final sections = [
    await query(catalogSnapshotSql(options, auditRoles: grantees)),
    await query(apiRelationsSnapshotSql(options, auditRoles: grantees)),
    await query(securitySnapshotSql(options, auditRoles: grantees)),
    if (tables.isNotEmpty)
      await query(tableSnapshotSql(tables, includeEnumTypes: true)),
    if (errors != null)
      await query(
        errorSnapshotSql(
          errors,
          key: config['error_code_column'] as String? ?? 'code',
          status: config['error_status_column'] as String? ?? 'http_status',
        ),
      ),
    if (metadata['actions'] case final columns?)
      await query(
        actionSnapshotSql(
          ActionSource.table(
            '$meta.actions',
            errors: columns.contains('errors') ? 'errors' : null,
            traits: columns.contains('traits') ? 'traits' : null,
            handler: columns.contains('handler') ? 'handler' : null,
          ),
        ),
      ),
    if (metadata.containsKey('nodes'))
      await query(
        nodeSnapshotSql(
          '$meta.nodes',
          section: options.nestedNodes?.declaredIn ?? 'nodes',
        ),
      ),
    if (metadata.containsKey('traits'))
      await query(traitSnapshotSql('$meta.traits')),
    if (metadata.containsKey('actors'))
      await query(actorSnapshotSql('$meta.actors')),
    if (metadata.containsKey('roles'))
      await query(actorSnapshotSql('$meta.roles', section: 'databaseRoles')),
    for (final (table, section, key, value) in const [
      ('schemas', 'schemas', 'name', 'schema'),
      ('responses', 'responses', 'operation', 'schema_name'),
      ('operation_errors', 'operationErrors', 'operation', 'errors'),
      ('enforced_responses', 'enforcedResponses', 'operation', 'schema'),
      ('test_reads', 'testReads', 'name', 'columns'),
    ])
      if (metadata.containsKey(table))
        await query(
          metadataSnapshotSql(
            '$meta.$table',
            section: section,
            key: key,
            value: value,
          ),
        ),
    declarations,
  ];
  final snapshot = mergeSnapshot(sections);
  if (snapshot['apiUsable'] == false) return snapshot;
  await _addResponses(
    session,
    options,
    snapshot,
    ((config['nullable_rows'] as List?) ?? const []).cast<String>().toSet(),
  );
  if (config['failure_function'] case final String function) {
    await _addErrors(session, options, snapshot, function);
  } else if (options.errors?.requireDeclared == true &&
      (snapshot['errors'] as Map?)?.isNotEmpty != true) {
    final declared =
        (snapshot['operationErrors'] ??= <String, dynamic>{}) as Json;
    for (final operation in readOperations(snapshot, options)) {
      if (operation.errors == null) declared[operation.id] = <String>[];
    }
  }
  return snapshot;
}

Object? _decode(Object? value) => value is String ? jsonDecode(value) : value;

Future<List<String>> _apiGrantees(pg.Session db, String schema) async {
  final rows = await db.execute(
    r'''
    with api as (
      select oid, nspacl, nspowner from pg_catalog.pg_namespace where nspname = $1
    ), grantees as (
      select acl.grantee
      from api n cross join lateral pg_catalog.aclexplode(n.nspacl) acl
      where acl.privilege_type = 'USAGE' and acl.grantee <> n.nspowner
      union
      select acl.grantee
      from api n join pg_catalog.pg_proc p on p.pronamespace = n.oid
      cross join lateral pg_catalog.aclexplode(p.proacl) acl
      where acl.privilege_type = 'EXECUTE' and acl.grantee <> p.proowner
        and not exists (select from pg_catalog.pg_depend d
          where d.classid = 'pg_catalog.pg_proc'::regclass
            and d.objid = p.oid and d.deptype = 'e')
    )
    select role.rolname::text
    from grantees join pg_catalog.pg_roles role on role.oid = grantees.grantee
    where not role.rolsuper and role.rolname !~ '^pg_'
    order by role.rolname::text collate "C"
  ''',
    parameters: [schema],
  );
  return [for (final row in rows) row.single as String];
}

Future<void> _checkSchemas(pg.Session db, List<String> schemas) async {
  final missing = await db.execute(
    r'''
    select name from unnest($1::text[]) as target(name)
    where not exists (select from pg_catalog.pg_namespace where nspname = name)
  ''',
    parameters: [pg.TypedValue(pg.Type.textArray, schemas.toSet().toList())],
  );
  if (missing.isNotEmpty) {
    throw FormatException(
      'Unknown PostgreSQL schemas: ${missing.map((row) => row.single).join(', ')}',
    );
  }
}

Future<List<String>> _tables(
  pg.Session db,
  List<String> schemas,
  List<String> exclude, {
  required bool includeViews,
}) async {
  if (schemas.isEmpty) return [];
  final rows = await db.execute(
    r'''
    select n.nspname || '.' || c.relname
      from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace
    where n.nspname = any($1::text[])
      and (c.relkind in ('r', 'p') or ($3::boolean and c.relkind = 'v'))
      and not c.relispartition
      and not (n.nspname || '.' || c.relname = any($2::text[]))
      and not exists (select from pg_catalog.pg_depend d
        where d.classid = 'pg_catalog.pg_class'::regclass and d.objid = c.oid and d.deptype = 'e')
    order by n.nspname, c.relname
  ''',
    parameters: [
      pg.TypedValue(pg.Type.textArray, schemas),
      pg.TypedValue(pg.Type.textArray, exclude),
      includeViews,
    ],
  );
  return [for (final row in rows) row.single as String];
}

Future<Map<String, Set<String>>> _relations(
  pg.Session db,
  String schema,
) async {
  final rows = await db.execute(
    r'''
    select c.relname, array(select a.attname::text from pg_catalog.pg_attribute a
      where a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped)
    from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace
    where n.nspname = $1 and c.relname in (
      'errors', 'actions', 'nodes', 'traits', 'actors', 'schemas', 'responses',
      'operation_errors', 'enforced_responses', 'test_reads', 'roles'
    )
      and c.relkind in ('r', 'p', 'v', 'm', 'f')
  ''',
    parameters: [schema],
  );
  return {
    for (final row in rows)
      row[0] as String: (row[1] as List).cast<String>().toSet(),
  };
}

Future<void> _addResponses(
  pg.Session db,
  ContractOptions options,
  Json snapshot,
  Set<String> nullableRows,
) async {
  final responses = (snapshot['responses'] ??= <String, dynamic>{}) as Json;
  final schemas = (snapshot['schemas'] ??= <String, dynamic>{}) as Json;
  final pending = [
    for (final rpc in callableRpcs(snapshot, options))
      if (!responses.containsKey(rpc['name']) &&
          rpc['mediaType'] == null &&
          !options.dispatcherByRpc.containsKey(rpc['name']))
        rpc['name'] as String,
  ];
  final invalid = nullableRows.difference(pending.toSet());
  if (invalid.isNotEmpty) {
    throw FormatException(
      'nullable_rows needs inferred RPCs: ${invalid.join(', ')}',
    );
  }
  if (pending.isEmpty) return;
  final rows = await db.execute(
    r'''
    with recursive base_types(declared, oid, required) as (
      select oid, oid, false from pg_type
      union all
      select b.declared, t.typbasetype, b.required or t.typnotnull
      from base_types b join pg_type t on t.oid = b.oid where t.typtype = 'd'
    )
    select p.proname, jsonb_agg(jsonb_build_object(
      'name', col.name, 'type', format_type(t.oid, null), 'nullable', not (col.required or b.required),
      'enumType', case when en.typtype = 'e' then jsonb_build_object('schema', en_ns.nspname, 'name', en.typname) end,
      'enum', (select jsonb_agg(e.enumlabel order by e.enumsortorder)
        from pg_enum e where e.enumtypid = en.oid))
      order by col.position), p.proretset,
      case when result.typtype = 'c' then result.typname::text end,
      case when result.typtype = 'c' then result.oid::bigint end
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    join pg_type result on result.oid = p.prorettype
    cross join lateral (
      select a.attname as name, a.atttypid as type, a.attnum as position, a.attnotnull as required
      from pg_attribute a
      where a.attrelid = result.typrelid and a.attnum > 0 and not a.attisdropped
      union all
      select p.proargnames[arg.position], arg.type, arg.position, false
      from unnest(p.proallargtypes) with ordinality as arg(type, position)
      where p.proargmodes[arg.position] in ('b', 'o', 't')
        -- A single non-composite OUT arg is returned as a scalar.
        and (p.proargmodes[arg.position] = 't' or result.typname = 'record')
        and result.typrelid = 0
    ) col
    join base_types b on b.declared = col.type
    join pg_type t on t.oid = b.oid and t.typtype <> 'd'
    join pg_type en on en.oid = case when t.typcategory = 'A' then t.typelem else t.oid end
    join pg_namespace en_ns on en_ns.oid = en.typnamespace
    where n.nspname = $1 and p.proname = any($2::text[])
      and has_function_privilege($3::text, p.oid, 'execute')
    group by p.oid, p.proname, result.oid order by p.proname
  ''',
    parameters: [
      options.schema,
      pg.TypedValue(pg.Type.textArray, pending),
      options.callerRole,
    ],
  );
  final named = <(int, bool), String>{};
  final unmatched = {...nullableRows};
  for (final row in rows) {
    final operation = row[0] as String;
    if (responses.containsKey(operation)) {
      throw FormatException('Ambiguous return shape for RPC $operation');
    }
    final set = row[2] == true;
    final typeName = row[3] as String?;
    final identity = row[4] as int?;
    final nullable = nullableRows.contains(operation);
    if (nullable && (set || identity == null)) {
      throw FormatException(
        '$operation must return a single named composite for nullable_rows',
      );
    }
    unmatched.remove(operation);
    if (named[(identity, set)] case final String existing when !nullable) {
      responses[operation] = existing;
      continue;
    }
    final columns = (_decode(row[1]) as List).cast<Json>();
    final properties = <String, dynamic>{};
    for (final column in columns) {
      final name = column['name'] as String;
      final type = column['type'] as String;
      final context = '$operation.$name';
      if (const {'json', 'jsonb', 'json[]', 'jsonb[]'}.contains(type)) {
        throw FormatException('Declare the dynamic JSON response for $context');
      }
      final schema = sqlArgument({
        'type': type,
        if (column['enum'] case final List labels) 'enum': {'values': labels},
      }, context).jsonSchema(nullable: column['nullable'] as bool);
      final element = type.endsWith('[]')
          ? type.substring(0, type.length - 2)
          : type;
      final items = schema['items'] as Json?;
      final scalar = items == null ? schema : {...items};
      if (items != null) {
        scalar['type'] = [items['type'], 'null'];
        if (items['enum'] case final List labels) {
          scalar['enum'] = [...labels, null];
        }
        schema['items'] = scalar;
      }
      if (column['enumType'] case final Json type) {
        scalar[postgresEnumAnnotation] = type;
      }
      switch (element) {
        case 'uuid':
          scalar['format'] = 'uuid';
      }
      properties[name] = schema;
    }
    final name = dartName(
      nullable
          ? '${operation}_lookup_result'
          : typeName == null
          ? '${operation}_result'
          : set
          ? '${typeName}_list'
          : typeName,
      upper: true,
    );
    if (schemas.containsKey(name)) {
      throw FormatException('Response name $name is already used');
    }
    responses[operation] = name;
    if (identity != null && !nullable) named[(identity, set)] = name;
    final object = {
      'type': 'object',
      'additionalProperties': false,
      'required': properties.keys.toList(),
      'properties': properties,
    };
    schemas[name] = nullable
        ? {
            'anyOf': [
              object,
              {
                'type': 'object',
                'const': {for (final field in properties.keys) field: null},
              },
            ],
          }
        : set
        ? {'type': 'array', 'items': object}
        : object;
  }
  if (unmatched.isNotEmpty) {
    throw FormatException(
      'No composite response for ${unmatched.join(', ')} in nullable_rows',
    );
  }
}

Future<void> _addErrors(
  pg.Session db,
  ContractOptions options,
  Json snapshot,
  String function,
) async {
  final sites = _decode(
    await PostgresTestSession(db).queryValue(failureSitesSql(function)),
  ) as List;
  final failureSites = sites.cast<Json>();
  final rows = await db.execute('''
    select n.nspname || '.' || p.proname, source.body,
       array(select target_ns.nspname || '.' || target.proname
         from pg_depend d join pg_proc target on target.oid = d.refobjid
         join pg_namespace target_ns on target_ns.oid = target.pronamespace
         where d.classid = 'pg_proc'::regclass and d.objid = p.oid
           and d.refclassid = 'pg_proc'::regclass), l.lanname
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
      join pg_language l on l.oid = p.prolang
      cross join lateral (${maskedRoutineBodySql()}) source
    where l.lanname in ('sql','plpgsql') and n.nspname !~ '^pg_' and n.nspname <> 'information_schema'
    order by (n.nspname || '.' || p.proname) collate "C", p.oid::regprocedure::text collate "C"
  ''');
  final edges = <String, Set<String>>{};
  final dynamicSql = <String>{};
  final names = {for (final row in rows) row[0] as String};
  // Follow qualified helper calls in stored bodies and catalog-recorded edges
  // from SQL-standard bodies. Dynamic and ambiguous calls need declarations.
  final call = RegExp(
    r'\b([a-z_][a-z0-9_$]*)\s*\.\s*([a-z_][a-z0-9_$]*)\s*\(',
    caseSensitive: false,
  );
  final execute = RegExp(r'\bexecute\b', caseSensitive: false);
  for (final row in rows) {
    final routine = row[0] as String;
    final callees = edges.putIfAbsent(routine, () => {});
    callees.addAll((row[2] as List).cast<String>());
    final source = row[1] as String;
    if (row[3] == 'plpgsql' && execute.hasMatch(source)) {
      dynamicSql.add(routine);
    }
    for (final match in call.allMatches(source)) {
      final qualified = '${match[1]}.${match[2]}'.toLowerCase();
      if (names.contains(qualified)) callees.add(qualified);
    }
  }
  final published =
      (snapshot['operationErrors'] ??= <String, dynamic>{}) as Json;
  final common = (published['*'] as List?) ?? const [];
  final operations = readOperations(snapshot, options);
  final explicit = _failureSiteLinks(snapshot, failureSites, operations);
  final linked = <int>{};
  for (final operation in operations) {
    final visited = <String>{};
    void visit(String target) {
      if (target == function || !visited.add(target)) return;
      for (final callee in edges[target] ?? const <String>{}) {
        visit(callee);
      }
    }

    visit('${options.schema}.${operation.rpc}');
    final dynamicCalls = visited.intersection(dynamicSql);
    if (operation.errors == null &&
        dynamicCalls.isNotEmpty &&
        operation.action == null) {
      throw FormatException(
        'Declare errors for ${operation.rpc}: dynamic SQL in ${dynamicCalls.join(', ')}',
      );
    }
    final discovered = <String>{};
    for (final (index, site) in failureSites.indexed) {
      final code = site['error'];
      final linkedExplicitly =
          explicit[_failureSiteName(site)]?.contains(operation.id) ?? false;
      final linkedByCall =
          visited.contains(site['function']) &&
          (operation.action == null ||
              operation.errors?.contains(code) == true ||
              common.contains(code));
      if (!linkedExplicitly && !linkedByCall) continue;
      linked.add(index);
      if (code is String) {
        if (!common.contains(code)) discovered.add(code);
      } else if (operation.errors == null) {
        throw FormatException(
          'Declare errors for ${operation.rpc}: cannot read failure code at ${site['function']}:${site['line']}',
        );
      }
    }
    if (operation.errors case final values?) {
      final missing = discovered.difference(values.toSet());
      if (missing.isNotEmpty) {
        throw FormatException(
          'Missing errors for ${operation.rpc}: ${missing.join(', ')}',
        );
      }
    } else if (operation.action == null || discovered.isNotEmpty) {
      published[operation.id] = discovered.toList()..sort();
    }
  }
  final orphans = [
    for (final (index, site) in failureSites.indexed)
      if (!linked.contains(index))
        '  ${_failureSiteName(site)} (line ${site['line']})',
  ];
  if (orphans.isNotEmpty) {
    throw FormatException(
      'Orphan failure sites. Link each site to an operation in failureSiteOperations:\n${orphans.join('\n')}',
    );
  }
}

String _failureSiteName(Json site) =>
    '${site['function']}: ${site['error'] ?? '*'}';

Map<String, Set<String>> _failureSiteLinks(
  Json snapshot,
  List<Json> sites,
  List<Operation> operations,
) {
  final knownSites = sites.map(_failureSiteName).toSet();
  final operationIds = operations.map((operation) => operation.id).toSet();
  final links = <String, Set<String>>{};
  for (final MapEntry(key: site, :value)
      in ((snapshot['failureSiteOperations'] as Json?) ?? const {}).entries) {
    if (!knownSites.contains(site)) {
      throw FormatException(
        'Unknown failure site $site in failureSiteOperations',
      );
    }
    if (value is! List ||
        value.isEmpty ||
        value.any((id) => !operationIds.contains(id))) {
      throw FormatException(
        'Expected known operation IDs for failure site $site',
      );
    }
    links[site] = value.cast<String>().toSet();
  }
  return links;
}
