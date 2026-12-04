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
