part of '../postgres.dart';

/// Catalog inspection and rollback-only privilege probes in a disposable database.
final class PostgresPrivilegeAudit {
  const PostgresPrivilegeAudit(this.db);
  final pg.Connection db;

  Future<List<String>> _names(
    String sql, [
    List<Object?> args = const [],
  ]) async => [
    for (final row in await db.execute(sql, parameters: args))
      row.single as String,
  ];

  Future<List<String>> executableFunctions(String role) => _names(
    r'''
    select p.oid::regprocedure::text from pg_catalog.pg_proc p join pg_catalog.pg_namespace n on n.oid = p.pronamespace
    where n.nspname !~ '^pg_' and n.nspname <> 'information_schema'
      and has_function_privilege($1::name, p.oid, 'execute')
      and not exists (select from pg_catalog.pg_depend d where d.classid = 'pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e')
    order by 1''',
    [role],
  );

  Future<List<String>> settings(String role) => _names(
    r'''
    select unnest(setconfig) from pg_catalog.pg_db_role_setting s join pg_catalog.pg_roles r on r.oid = s.setrole
    where r.rolname = $1 order by 1''',
    [role],
  );

  Future<List<String>> usableSchemas(String role) => _names(
    r'''
    select nspname from pg_catalog.pg_namespace where nspname !~ '^pg_' and nspname <> 'information_schema'
      and has_schema_privilege($1::name, oid, 'usage') order by 1''',
    [role],
  );

  Future<List<String>> memberships(String role) => _names(
    r'''
    select r.rolname from pg_catalog.pg_auth_members m join pg_catalog.pg_roles r on r.oid = m.roleid
    join pg_catalog.pg_roles a on a.oid = m.member where a.rolname = $1 order by 1''',
    [role],
  );

  Future<List<String>> publiclyExecutableFunctions(List<String> schemas) =>
      _names(
        r'''
    select p.oid::regprocedure::text from pg_catalog.pg_proc p join pg_catalog.pg_namespace n on n.oid = p.pronamespace
    cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) acl
    where n.nspname = any($1::text[]) and acl.grantee = 0 and acl.privilege_type = 'EXECUTE' order by 1''',
        [pg.TypedValue(pg.Type.textArray, schemas)],
      );

  Future<List<String>> definersWithoutSearchPath(List<String> schemas) =>
      _names(
        r'''
    select p.oid::regprocedure::text from pg_catalog.pg_proc p join pg_catalog.pg_namespace n on n.oid = p.pronamespace
    where n.nspname = any($1::text[]) and p.prosecdef and not exists
      (select from unnest(p.proconfig) c where c like 'search_path=%') order by 1''',
        [pg.TypedValue(pg.Type.textArray, schemas)],
      );

  /// SECURITY DEFINER functions owned by a superuser, which run with every
  /// privilege. A migration run as `postgres` leaves these behind. Functions
  /// owned by an extension are left out.
  Future<List<String>> definersOwnedBySuperuser(List<String> schemas) => _names(
    r'''
    select p.oid::regprocedure::text from pg_catalog.pg_proc p join pg_catalog.pg_namespace n on n.oid = p.pronamespace
    join pg_catalog.pg_roles r on r.oid = p.proowner
    where n.nspname = any($1::text[]) and p.prosecdef and r.rolsuper and not exists
      (select from pg_catalog.pg_depend d where d.classid = 'pg_catalog.pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e')
    order by 1''',
    [pg.TypedValue(pg.Type.textArray, schemas)],
  );

  Future<Object?> _json(String sql, [List<Object?> args = const []]) async =>
      switch ((await db.execute(sql, parameters: args)).single.single) {
        final String text => jsonDecode(text),
        final value => value,
      };

  static pg.TypedValue<List<String>> _texts(Iterable<String> values) =>
      pg.TypedValue(pg.Type.textArray, values.toList());

  /// SECURITY DEFINER routines in [schemas] whose `search_path` lets a caller put
  /// objects in their way, with the reasons, by routine. A path is safe when it is
  /// empty, or names schemas that neither [roles] nor PUBLIC may create objects in,
  /// followed by `pg_temp`. `generate` and `check` apply the same rule to every
  /// routine an API role may run; this also covers routines nobody can run yet.
  Future<Map<String, List<String>>> unsafeDefinerSearchPaths(
    List<String> schemas, {
    List<String> roles = const [],
  }) async {
    final found = await _json(
      r'''
    select jsonb_build_object(
      'definers', coalesce((
        select jsonb_object_agg(p.oid::regprocedure::text,
          (select substr(c, 13) from unnest(p.proconfig) c where c like 'search_path=%'))
        from pg_catalog.pg_proc p join pg_catalog.pg_namespace n on n.oid = p.pronamespace
        where n.nspname = any($1::text[]) and p.prosecdef
          and not exists (select from pg_catalog.pg_depend d
            where d.classid = 'pg_catalog.pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e')
      ), '{}'),
      'writable', coalesce((
        select jsonb_object_agg(schema, names) from (
          select n.nspname as schema,
            jsonb_agg(r.name order by r.name = 'PUBLIC' desc, r.name collate "C") as names
          from pg_catalog.pg_namespace n
          cross join unnest($2::text[] || array['PUBLIC']) r(name)
          where n.nspname !~ '^pg_' and n.nspname <> 'information_schema'
            and pg_catalog.has_schema_privilege(
              case when r.name = 'PUBLIC' then 'public' else r.name end, n.oid, 'CREATE')
          group by n.nspname) w
      ), '{}'))::text''',
      [_texts(schemas), _texts(roles)],
    ) as Map<String, dynamic>;
    final writable = {
      for (final MapEntry(:key, :value)
          in (found['writable'] as Map<String, dynamic>).entries)
        key: (value as List).cast<String>(),
    };
    final definers = found['definers'] as Map<String, dynamic>;
    return {
      for (final routine in definers.keys.toList()..sort())
        if (searchPathProblems(definers[routine] as String?, writable)
            case final problems when problems.isNotEmpty)
          routine: problems,
    };
  }

  /// [roles] that row-level security does not limit, with the reasons, by role:
  /// `SUPERUSER`, `BYPASSRLS`, or membership of a role that is either, such as
  /// `member of admin (BYPASSRLS)`. Roles that do not exist are left out.
  Future<Map<String, List<String>>> privilegedRoles(List<String> roles) async {
    final found = await _json(
      '''
    select coalesce(jsonb_object_agg(name, reasons), '{}')::text from (
      select r.rolname::text as name,
        jsonb_agg(risk.reason order by risk.position, risk.reason collate "C") as reasons
      from pg_catalog.pg_roles r
      cross join $privilegedRoleReasonsSql
      where r.rolname = any(\$1::text[])
      group by r.rolname) privileged''',
      [_texts(roles)],
    ) as Map<String, dynamic>;
    return {
      for (final role in found.keys.toList()..sort())
        role: (found[role] as List).cast<String>(),
    };
  }

  /// What ALTER DEFAULT PRIVILEGES gives to roles other than the creator, one line
  /// per grantee, such as `app_owner grants INSERT, SELECT on tables in app to
  /// web_anon`. Whatever that creator makes later carries these grants, though no
  /// migration grants them. With [grantees], only grants that reach those roles,
  /// directly or through membership, or PUBLIC.
  Future<List<String>> defaultPrivileges({List<String>? grantees}) => _names(
    r'''
    select line from (
    select creator.rolname || ' grants '
      || string_agg(acl.privilege_type, ', ' order by acl.privilege_type collate "C")
      || ' on ' || case d.defaclobjtype when 'r' then 'tables' when 'S' then 'sequences'
        when 'f' then 'functions' when 'T' then 'types' when 'n' then 'schemas'
        else 'large objects' end
      || coalesce(' in ' || n.nspname, '')
      || ' to ' || case when acl.grantee = 0 then 'PUBLIC' else grantee.rolname end
      || case when bool_or(acl.is_grantable) then ' with grant option' else '' end as line
    from pg_catalog.pg_default_acl d
    join pg_catalog.pg_roles creator on creator.oid = d.defaclrole
    left join pg_catalog.pg_namespace n on n.oid = d.defaclnamespace
    cross join lateral pg_catalog.aclexplode(d.defaclacl) acl
    left join pg_catalog.pg_roles grantee on grantee.oid = acl.grantee
    where acl.grantee <> d.defaclrole
      and case when $1::text[] is null or acl.grantee = 0 then true
        else exists (select from unnest($1::text[]) audited(name)
          join pg_catalog.pg_roles a on a.rolname = audited.name
          where pg_catalog.pg_has_role(a.oid, acl.grantee, 'USAGE')) end
    group by d.oid, creator.rolname, d.defaclobjtype, n.nspname, acl.grantee, grantee.rolname
    ) granted
    order by line collate "C"''',
    [pg.TypedValue(pg.Type.textArray, grantees)],
  );

  /// Why [table] is not append-only, or nothing when it is. It is not when one of
  /// [roles] or PUBLIC may UPDATE, DELETE or TRUNCATE it, directly or through
  /// membership; when no enabled trigger fires on UPDATE, on DELETE or on TRUNCATE;
  /// when one of its foreign keys changes or removes its rows as the referenced row
  /// changes; or when its owner, or a role that may act as its owner, can log in.
  /// An owner may disable triggers and change rows whatever the grants say.
  ///
  /// A trigger counts whatever it does, so also check that it refuses the change,
  /// for example with [probeAs].
  Future<List<String>> appendOnlyProblems(
    String table, {
    List<String> roles = const [],
  }) => _names(
    r'''
    with target as (
      select c.oid, c.relowner from pg_catalog.pg_class c where c.oid = $1::text::regclass
    ), roles(name, checked) as (
      select r, case when r = 'PUBLIC' then 'public' else r end
      from unnest($2::text[] || array['PUBLIC']) r
    )
    select problem from (
      select 1 as position, role.name || ' may '
        || string_agg(p.privilege, ', ' order by p.position) as problem
      from target t cross join roles role
      cross join unnest(array['UPDATE', 'DELETE', 'TRUNCATE']) with ordinality as p(privilege, position)
      where case when p.privilege = 'UPDATE'
        then pg_catalog.has_any_column_privilege(role.checked, t.oid, 'UPDATE')
        else pg_catalog.has_table_privilege(role.checked, t.oid, p.privilege) end
      group by role.name
      union all
      select 2, 'no enabled trigger fires on ' || event.name
      from target t cross join (values ('UPDATE', 16), ('DELETE', 8), ('TRUNCATE', 32))
        as event(name, bit)
      where not exists (select from pg_catalog.pg_trigger g
        where g.tgrelid = t.oid and not g.tgisinternal and g.tgenabled in ('O', 'A')
          and (g.tgtype::integer & event.bit) <> 0)
      union all
      select 3, 'foreign key ' || k.conname || ' changes its rows when '
        || k.confrelid::regclass::text || ' changes: ' || pg_catalog.pg_get_constraintdef(k.oid, true)
      from target t join pg_catalog.pg_constraint k on k.conrelid = t.oid
      where k.contype = 'f' and (k.confdeltype in ('c', 'n', 'd') or k.confupdtype in ('c', 'n', 'd'))
      union all
      select 4, 'its owner ' || o.rolname || ' can log in'
      from target t join pg_catalog.pg_roles o on o.oid = t.relowner
      where o.rolcanlogin
      union all
      select 5, m.rolname || ' can log in and act as its owner ' || o.rolname
      from target t join pg_catalog.pg_roles o on o.oid = t.relowner
      join pg_catalog.pg_roles m on m.oid <> o.oid and m.rolcanlogin and not m.rolsuper
        and pg_catalog.pg_has_role(m.oid, o.oid, 'MEMBER')
    ) problems
    order by position, problem collate "C"''',
    [table, _texts(roles)],
  );

  /// Places in [schemas] that read the wall clock instead of an injectable clock,
  /// one line each: SQL and PL/pgSQL routines, column defaults, CHECK constraints,
  /// policies and views that call `now()`, `clock_timestamp()`,
  /// `statement_timestamp()`, `transaction_timestamp()` or `timeofday()`, or use
  /// `CURRENT_TIMESTAMP`, `CURRENT_DATE`, `CURRENT_TIME`, `LOCALTIMESTAMP` or
  /// `LOCALTIME`. A line reads `routine app.transfer line 12: now()`,
  /// `default app.ledger.created_at: now()`, `check app.ledger.not_future: now()`,
  /// `policy app.ledger.recent: now()` or `view app.today: current_date`.
  ///
  /// [allow] takes the names those lines give, such as `app.clock` for the clock
  /// itself or `app.ledger.created_at` for a column that records when a row was
  /// written. Comments and string literals in routines are skipped, and so is a
  /// call qualified with another schema, such as `app.now()`. The text input
  /// `'now'` is not seen.
  Future<List<String>> wallClockReads(
    List<String> schemas, {
    Set<String> allow = const {},
  }) => _names(
    r'''
    with reads(kind, name, line, captures) as (
      select 'routine', n.nspname || '.' || fn.proname,
        1 + regexp_count(left(source.body,
          regexp_instr(source.body, $re$_CLOCK_$re$, 1, hit.ord::integer, 0, 'i') - 1), E'\n'),
        hit.captures
      from pg_catalog.pg_proc fn
      join pg_catalog.pg_namespace n on n.oid = fn.pronamespace
      join pg_catalog.pg_language l on l.oid = fn.prolang
      cross join lateral (
        select case when fn.prosqlbody is null then fn.prosrc
          else pg_catalog.pg_get_function_sqlbody(fn.oid) end as prosrc
      ) p
      cross join lateral (
        _MASKED_ROUTINE_BODY_
      ) source
      cross join lateral regexp_matches(source.body, $re$_CLOCK_$re$, 'gi')
        with ordinality as hit(captures, ord)
      where l.lanname in ('sql', 'plpgsql') and n.nspname = any($1::text[])
        and not exists (select from pg_catalog.pg_depend d
          where d.classid = 'pg_catalog.pg_proc'::regclass and d.objid = fn.oid and d.deptype = 'e')
      union all
      select 'default', n.nspname || '.' || c.relname || '.' || a.attname, null, hit.captures
      from pg_catalog.pg_attrdef d
      join pg_catalog.pg_attribute a on a.attrelid = d.adrelid and a.attnum = d.adnum
      join pg_catalog.pg_class c on c.oid = d.adrelid
      join pg_catalog.pg_namespace n on n.oid = c.relnamespace
      cross join lateral regexp_matches(pg_catalog.pg_get_expr(d.adbin, d.adrelid), $re$_CLOCK_$re$, 'gi')
        as hit(captures)
      where n.nspname = any($1::text[]) and not a.attisdropped
      union all
      select 'check', n.nspname || '.' || c.relname || '.' || k.conname, null, hit.captures
      from pg_catalog.pg_constraint k
      join pg_catalog.pg_class c on c.oid = k.conrelid
      join pg_catalog.pg_namespace n on n.oid = c.relnamespace
      cross join lateral regexp_matches(pg_catalog.pg_get_constraintdef(k.oid), $re$_CLOCK_$re$, 'gi')
        as hit(captures)
      where k.contype = 'c' and n.nspname = any($1::text[])
      union all
      select 'policy', n.nspname || '.' || c.relname || '.' || pol.polname, null, hit.captures
      from pg_catalog.pg_policy pol
      join pg_catalog.pg_class c on c.oid = pol.polrelid
      join pg_catalog.pg_namespace n on n.oid = c.relnamespace
      cross join lateral regexp_matches(
        coalesce(pg_catalog.pg_get_expr(pol.polqual, pol.polrelid), '') || ' '
          || coalesce(pg_catalog.pg_get_expr(pol.polwithcheck, pol.polrelid), ''),
        $re$_CLOCK_$re$, 'gi') as hit(captures)
      where n.nspname = any($1::text[])
      union all
      select 'view', n.nspname || '.' || c.relname, null, hit.captures
      from pg_catalog.pg_class c
      join pg_catalog.pg_namespace n on n.oid = c.relnamespace
      cross join lateral regexp_matches(pg_catalog.pg_get_viewdef(c.oid), $re$_CLOCK_$re$, 'gi')
        as hit(captures)
      where c.relkind in ('v', 'm') and n.nspname = any($1::text[])
        and not exists (select from pg_catalog.pg_depend d
          where d.classid = 'pg_catalog.pg_class'::regclass and d.objid = c.oid and d.deptype = 'e')
    )
    select found from (
      select distinct kind || ' ' || name || coalesce(' line ' || line, '') || ': '
        || lower(regexp_replace(captures[2], '\s*\($', '()')) as found
      from reads
      where (captures[1] is null or lower(captures[1]) = 'pg_catalog')
        and not name = any($2::text[])
    ) clock_reads
    order by found collate "C"'''
        .replaceFirst('_MASKED_ROUTINE_BODY_', maskedRoutineBodySql())
        .replaceAll('_CLOCK_', _clockPattern),
    [_texts(schemas), _texts(allow)],
  );

  static const _clockPattern =
      r'(?:([a-z_][a-z0-9_$]*|\?)\s*\.\s*)?\m('
      r'now\s*\(|clock_timestamp\s*\(|statement_timestamp\s*\(|'
      r'transaction_timestamp\s*\(|timeofday\s*\(|current_timestamp\M|'
      r'current_date\M|current_time\M|localtimestamp\M|localtime\M)';

  /// Runs the plpgsql_check extension over the PL/pgSQL functions in [schemas], and
  /// over each trigger on a table in [schemas] with that table, so a trigger
  /// function is checked against the columns it really sees. Returns one line per
  /// problem, such as `error app.transfer(integer) line 12: column "amont" does
  /// not exist`, or nothing when the check passes. [performance], [security] and
  /// [extra] turn on those warnings of plpgsql_check.
  ///
  /// Nothing installs plpgsql_check. When the database lacks it, this throws a
  /// [StateError]: install it in the disposable test database first.
  Future<List<String>> plpgsqlCheck(
    List<String> schemas, {
    bool performance = false,
    bool security = false,
    bool extra = false,
  }) async {
    final installed = await _names(
      "select n.nspname::text from pg_catalog.pg_extension e join pg_catalog.pg_namespace n on n.oid = e.extnamespace where e.extname = 'plpgsql_check'",
    );
    if (installed.isEmpty) {
      throw StateError(
        'plpgsql_check is not installed in this database. Install it in the '
        'disposable test database with CREATE EXTENSION plpgsql_check, from a '
        'PostgreSQL image or package that ships it.',
      );
    }
    return _names(
      '''
    select problem from (
    select distinct c.level || ' ' || target.name || coalesce(' line ' || c.lineno, '')
      || ': ' || c.message || coalesce(' (' || c.detail || ')', '') as problem
    from (
      select fn.oid, 0::oid as relid, fn.oid::regprocedure::text as name
      from pg_catalog.pg_proc fn
      join pg_catalog.pg_namespace n on n.oid = fn.pronamespace
      join pg_catalog.pg_language l on l.oid = fn.prolang
      where l.lanname = 'plpgsql' and n.nspname = any(\$1::text[])
        and fn.prorettype not in ('pg_catalog.trigger'::regtype, 'pg_catalog.event_trigger'::regtype)
        and not exists (select from pg_catalog.pg_depend d
          where d.classid = 'pg_catalog.pg_proc'::regclass and d.objid = fn.oid and d.deptype = 'e')
      union all
      select t.tgfoid, t.tgrelid,
        t.tgfoid::regprocedure::text || ' on ' || t.tgrelid::regclass::text
      from pg_catalog.pg_trigger t
      join pg_catalog.pg_proc fn on fn.oid = t.tgfoid
      join pg_catalog.pg_language l on l.oid = fn.prolang
      join pg_catalog.pg_class c on c.oid = t.tgrelid
      join pg_catalog.pg_namespace n on n.oid = c.relnamespace
      where not t.tgisinternal and l.lanname = 'plpgsql' and n.nspname = any(\$1::text[])
    ) target
    cross join lateral ${_name(installed.single)}.plpgsql_check_function_tb(
      target.oid::regprocedure, target.relid::regclass, fatal_errors => false,
      performance_warnings => \$2::boolean, extra_warnings => \$3::boolean,
      security_warnings => \$4::boolean) c
    ) problems
    order by problem collate "C"''',
      [_texts(schemas), performance, extra, security],
    );
  }

  /// Returns a PostgreSQL error to the caller if the role cannot perform the operation.
  /// A successful operation is also rolled back.
  Future<void> probeAs(
    String role,
    Future<void> Function(RoleProbe probe) operation,
  ) async {
    await PostgresTestSession(db).requireDisposable();
    await db.runTx((tx) async {
      await tx.execute('set local role ${_name(role)}');
      await operation(RoleProbe._(tx));
      await tx.rollback();
    });
  }
}

/// Operations used by [PostgresPrivilegeAudit.probeAs].
final class RoleProbe {
  RoleProbe._(this._tx);
  final pg.Session _tx;

  Future<void> read(String table, {String? column}) async {
    await _tx.execute(
      'select ${column == null ? '*' : _name(column)} from ${_relation(table)} limit 1',
    );
  }

  Future<void> insert(String table, String column, String value) async {
    await _tx.execute(
      'insert into ${_relation(table)} (${_name(column)}) values (\$1)',
      parameters: [value],
    );
  }

  Future<void> change(String table, String column, String value) async {
    await _tx.execute(
      'update ${_relation(table)} set ${_name(column)} = \$1',
      parameters: [value],
    );
  }

  Future<void> delete(String table) async {
    await _tx.execute('delete from ${_relation(table)}');
  }

  Future<void> call(String function, List<Object?> args) async {
    await PostgresTestSession(_tx)._call(function, args);
  }

  Future<void> createTable(String table) async {
    await _tx.execute('create table ${_relation(table)} (id integer)');
  }

  Future<void> createSchema(String schema) async {
    await _tx.execute('create schema ${_name(schema)}');
  }
}
