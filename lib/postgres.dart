/// PostgreSQL helpers for Dart tests against a disposable database.
library;

import 'dart:convert';

import 'package:postgres/postgres.dart' as pg;

import 'src/behaviour.dart' show stateSnapshotSql;
import 'src/disposable_database.dart';
import 'src/failure_sites.dart';
import 'src/fixture_projection.dart';
import 'src/security_policy.dart' show searchPathProblems;
import 'src/snapshot.dart' show privilegedRoleReasonsSql;

export 'src/fixture_projection.dart' show FixtureProjection;

part 'src/postgres_privileges.dart';

/// Uses the supplied session, including its open transaction and locks.
final class PostgresTestSession {
  const PostgresTestSession(this.db, {this._snapshot});

  final pg.Session db;
  final Map<String, dynamic>? _snapshot;
  static final _disposable = Expando<Future<void>>();

  /// Requires the exact database comment `pg_dart_contract:disposable`.
  /// The result is cached for the supplied session.
  Future<void> requireDisposable() => _disposable[db] ??= _verifyDisposable();

  Future<void> _verifyDisposable() async {
    final result = await db.execute(disposableDatabaseSql);
    if (result.single.single != true) {
      throw StateError(disposableDatabaseRequired);
    }
  }

  List<String> get trackedTables =>
      (_snapshot?['tables'] as Map<String, dynamic>?)?.keys.toList() ??
      const [];

  /// Clears the tracked base tables and their dependents in a disposable database.
  Future<void> truncateTrackedTables() async {
    final tracked = (_snapshot?['tables'] as Map<String, dynamic>?) ?? const {};
    if (tracked.isEmpty) throw StateError('The snapshot has no tracked tables');
    await requireDisposable();
    final tables = <String>[];
    final legacy = <String>[];
    for (final entry in tracked.entries) {
      switch ((entry.value as Map)['kind']) {
        case 'table':
          tables.add(_relation(entry.key));
        case null:
          legacy.add(_relation(entry.key));
      }
    }
    if (legacy.isNotEmpty) {
      final rows = await db.execute(
        r'''
        select name from pg_catalog.unnest($1::text[]) with ordinality as tracked(name, position)
        left join pg_catalog.pg_class c on c.oid = pg_catalog.to_regclass(name)
        where c.relkind in ('r', 'p') or c.oid is null order by position
        ''',
        parameters: [pg.TypedValue(pg.Type.textArray, legacy)],
      );
      tables.addAll(rows.map((row) => row.single as String));
    }
    if (tables.isNotEmpty) {
      await db.execute(
        'truncate ${tables.join(', ')} restart identity cascade',
      );
    }
  }

  /// Locks one matching row until the supplied transaction completes.
  Future<void> lockRow(
    String relation,
    Map<String, Object?> where, {
    bool exact = false,
  }) async {
    if (db is! pg.TxSession) {
      throw StateError('A row lock requires an open transaction');
    }
    if (where.isEmpty) throw ArgumentError('Supply the row filter');
    await requireDisposable();
    final table = _relation(relation);
    final rows = await db.execute(
      exact
          ? 'select 1 from $table t cross join pg_catalog.jsonb_populate_record(null::$table, \$1::jsonb) matched where ${_fixturePredicates(where)} limit 2 for update of t'
          : 'select 1 from $table t where to_jsonb(t) @> \$1::jsonb limit 2 for update',
      parameters: [pg.TypedValue(pg.Type.jsonb, where)],
    );
    if (rows.length != 1) {
      throw StateError(
        'Expected one row to lock in $relation, got ${rows.length}',
      );
    }
  }

  /// Holds SHARE locks on [relations] until the supplied transaction completes.
  /// Reads go on, and every insert, update and delete of those tables waits.
  Future<void> lockTables(Iterable<String> relations) async {
    if (db is! pg.TxSession) {
      throw StateError('A table lock requires an open transaction');
    }
    final names = relations.map(_relation).toList();
    if (names.isEmpty) throw ArgumentError('Supply the tables to lock');
    await requireDisposable();
    await db.execute('lock table ${names.join(', ')} in share mode');
  }

  /// Reads one SQL value. A caller-owned writable transaction requires the
  /// disposable marker, since only its caller can choose its access mode.
  Future<Object?> queryValue(String sql) async {
    Future<Object?> read(pg.Session session) async => (await session.execute(
      sql,
      queryMode: pg.QueryMode.extended,
    )).single.single;

    final session = db;
    if (session is pg.Connection) {
      return session.runTx(
        read,
        settings: pg.TransactionSettings(accessMode: pg.AccessMode.readOnly),
      );
    }
    if ((await session.execute('show transaction_read_only')).single.single !=
        'on') {
      await requireDisposable();
    }
    return read(session);
  }

  Future<void> traceFailures(String function, {bool on = true}) async {
    await requireDisposable();
    await db.execute(
      traceFailuresSql(function, on: on),
      queryMode: pg.QueryMode.simple,
    );
  }

  Future<List<FailureSite>> failureSites(String function) async =>
      readFailureSites(await queryValue(failureSitesSql(function)));

  Future<Object?> state(
    List<String> schemas, {
    List<String> except = const [],
  }) async {
    final value = await queryValue(stateSnapshotSql(schemas, except: except));
    return value is String ? jsonDecode(value) : value;
  }

  /// Calls a schema-qualified PostgreSQL function with bound arguments.
  /// Maps and lists are sent as JSONB. Use a typed value for other wire types.
  Future<Object?> call(String function, [List<Object?> args = const []]) async {
    await requireDisposable();
    return _call(function, args);
  }

  Future<Object?> _call(String function, List<Object?> args) async {
    final params = [
      for (final value in args)
        if (value is Map || value is List)
          pg.TypedValue(pg.Type.jsonb, value)
        else
          value,
    ];
    final arguments = [for (var i = 1; i <= params.length; i++) '\$$i']
        .join(', ');
    return (await db.execute(
      'select ${_relation(function)}($arguments)',
      parameters: params,
    )).single.single;
  }

  /// Calls an RPC with PostgREST request headers scoped to its transaction.
  Future<Object?> rpc(
    String function,
    List<Object?> args, {
    required Map<String, String> headers,
  }) async {
    await requireDisposable();
    Future<Object?> run(pg.Session tx) async {
      await tx.execute(
        r"select set_config('request.headers', $1, true)",
        parameters: [jsonEncode(headers)],
      );
      return PostgresTestSession(tx)._call(function, args);
    }

    final session = db;
    return session is pg.Connection ? session.runTx(run) : run(session);
  }

  /// Complete matching rows in a deterministic order, for before/after checks.
  Future<List<Map<String, dynamic>>> rows(
    String relation, {
    required Map<String, Object?> where,
  }) async {
    final result = await db.execute(
      'select to_jsonb(t) from ${_relation(relation)} t where to_jsonb(t) @> \$1::jsonb order by to_jsonb(t)',
      parameters: [pg.TypedValue(pg.Type.jsonb, where)],
    );
    return [for (final row in result) row.single as Map<String, dynamic>];
  }

  /// Sequential scans started by this transaction on the named relations.
  Future<int> sequentialScans(List<String> relations) async =>
      (await db.execute(
            r"select coalesce(sum(seq_scan), 0)::bigint from pg_catalog.pg_stat_xact_user_tables where schemaname || '.' || relname = any($1::text[])",
            parameters: [pg.TypedValue(pg.Type.textArray, relations)],
          )).single.single
          as int;

  /// Refreshes planner statistics on a fixture relation.
  Future<void> analyzeRelation(String relation) async {
    await requireDisposable();
    await db.execute('analyze ${_relation(relation)}');
  }

  /// Trigger and RLS identities published by a migrated database.
  Future<Set<String>> databaseRules(List<String> schemas) async => {
    for (final row in await db.execute(
      r'''
      select 'trigger ' || n.nspname || '.' || c.relname || '.' || t.tgname || ' ' || t.tgenabled::text
      from pg_catalog.pg_trigger t
      join pg_catalog.pg_class c on c.oid = t.tgrelid
      join pg_catalog.pg_namespace n on n.oid = c.relnamespace
      where not t.tgisinternal and n.nspname = any($1::text[])
      union all
      select 'policy ' || n.nspname || '.' || c.relname || '.' || p.polname
      from pg_catalog.pg_policy p
      join pg_catalog.pg_class c on c.oid = p.polrelid
      join pg_catalog.pg_namespace n on n.oid = c.relnamespace
      where n.nspname = any($1::text[])
      union all
      select 'rls ' || n.nspname || '.' || c.relname || case when c.relforcerowsecurity then ' forced' else '' end
      from pg_catalog.pg_class c
      join pg_catalog.pg_namespace n on n.oid = c.relnamespace
      where c.relrowsecurity and n.nspname = any($1::text[])
      ''',
      parameters: [pg.TypedValue(pg.Type.textArray, schemas)],
    ))
      row.single as String,
  };

  /// CHECK, UNIQUE, FOREIGN KEY and EXCLUDE constraints, domain CHECK
  /// constraints, and unique indexes that back no constraint, such as a
  /// partial unique index, in the requested schemas.
  ///
  /// Each line is `constraint schema.table.name DEFINITION`,
  /// `domain schema.domain.name DEFINITION` or
  /// `index schema.table.name DEFINITION`, with PostgreSQL's own rendering of
  /// the definition. A constraint that is not validated ends in `NOT VALID`,
  /// and a unique index that failed to build ends in `INVALID`. Constraints and
  /// indexes that partitions inherit from their partitioned table are left out,
  /// so adding a partition keeps the inventory. Primary keys are left out, and
  /// so are relations owned by an extension. A table that a foreign key names
  /// is qualified with its schema when that schema is not on the search_path.
  Future<Set<String>> constraints(List<String> schemas) async => {
    for (final row in await db.execute(
      r'''
      select 'constraint ' || n.nspname || '.' || r.relname || '.' || c.conname || ' ' || pg_catalog.pg_get_constraintdef(c.oid, true)
      from pg_catalog.pg_constraint c
      join pg_catalog.pg_class r on r.oid = c.conrelid
      join pg_catalog.pg_namespace n on n.oid = r.relnamespace
      where c.contype in ('c', 'u', 'f', 'x') and c.conislocal and c.conparentid = 0
        and n.nspname = any($1::text[])
        and not exists (select from pg_catalog.pg_depend d
          where d.classid = 'pg_catalog.pg_class'::regclass and d.objid = r.oid and d.deptype = 'e')
      union all
      select 'domain ' || n.nspname || '.' || t.typname || '.' || c.conname || ' ' || pg_catalog.pg_get_constraintdef(c.oid, true)
      from pg_catalog.pg_constraint c
      join pg_catalog.pg_type t on t.oid = c.contypid
      join pg_catalog.pg_namespace n on n.oid = t.typnamespace
      where c.contype = 'c' and n.nspname = any($1::text[])
        and not exists (select from pg_catalog.pg_depend d
          where d.classid = 'pg_catalog.pg_type'::regclass and d.objid = t.oid and d.deptype = 'e')
      union all
      select 'index ' || n.nspname || '.' || r.relname || '.' || x.relname || ' ' || pg_catalog.pg_get_indexdef(i.indexrelid)
        || case when i.indisvalid then '' else ' INVALID' end
      from pg_catalog.pg_index i
      join pg_catalog.pg_class x on x.oid = i.indexrelid
      join pg_catalog.pg_class r on r.oid = i.indrelid
      join pg_catalog.pg_namespace n on n.oid = r.relnamespace
      where i.indisunique and not i.indisprimary and n.nspname = any($1::text[])
        -- A foreign key also records the referenced index in conindid.
        and not exists (select from pg_catalog.pg_constraint k
          where k.conindid = i.indexrelid and k.conrelid = i.indrelid and k.contype in ('p', 'u', 'x'))
        and not exists (select from pg_catalog.pg_inherits h where h.inhrelid = i.indexrelid)
        and not exists (select from pg_catalog.pg_depend d
          where d.classid = 'pg_catalog.pg_class'::regclass and d.objid = r.oid and d.deptype = 'e')
      ''',
      parameters: [pg.TypedValue(pg.Type.textArray, schemas)],
    ))
      row.single as String,
  };

  /// Tables and partitioned tables in [schemas] without row level security,
  /// in name order. With [requireForced], tables whose RLS does not also bind
  /// their owner are listed too. Each partition is checked on its own, since a
  /// query that names a partition uses that partition's RLS. Tables owned by
  /// an extension are left out.
  Future<List<String>> tablesWithoutRls(
    List<String> schemas, {
    bool requireForced = false,
  }) async => [
    for (final row in await db.execute(
      r'''
      select n.nspname || '.' || c.relname
      from pg_catalog.pg_class c
      join pg_catalog.pg_namespace n on n.oid = c.relnamespace
      where c.relkind in ('r', 'p') and n.nspname = any($1::text[])
        and not (c.relrowsecurity and (c.relforcerowsecurity or not $2::boolean))
        and not exists (select from pg_catalog.pg_depend d
          where d.classid = 'pg_catalog.pg_class'::regclass and d.objid = c.oid and d.deptype = 'e')
      order by 1
      ''',
      parameters: [pg.TypedValue(pg.Type.textArray, schemas), requireForced],
    ))
      row.single as String,
  ];

  /// Names of CHECK constraints belonging to the requested schemas.
  Future<Set<String>> checkConstraints(List<String> schemas) async => {
    for (final row in await db.execute(
      r"select c.conname from pg_catalog.pg_constraint c join pg_catalog.pg_namespace n on n.oid = c.connamespace where c.contype = 'c' and n.nspname = any($1::text[])",
      parameters: [pg.TypedValue(pg.Type.textArray, schemas)],
    ))
      row.single as String,
  };

  /// Validates a batch with the pg_jsonschema extension in input order.
  Future<List<bool>> matchesJsonSchema(
    Map<String, dynamic> schema,
    List<Object?> inputs,
  ) async => [
    for (final row in await db.execute(
      r'select jsonb_matches_schema($1::json, item) from jsonb_array_elements($2::jsonb) with ordinality as items(item, position) order by position',
      parameters: [jsonEncode(schema), pg.TypedValue(pg.Type.jsonb, inputs)],
    ))
      row.single as bool,
  ];

  /// Inserts a fixture row with bound values, preserving defaults for omitted columns.
  /// With [returning], projections preserve exact decimals and driver-native types.
  Future<Map<String, dynamic>> insert(
    String relation,
    Map<String, Object?> values, {
    Map<String, FixtureProjection>? returning,
  }) async {
    final table = _relation(relation);
    if (returning?.isEmpty == true) {
      throw ArgumentError('Supply the columns to return.');
    }
    final columns = values.keys.map(_name).join(', ');
    final input = values.isEmpty
        ? 'default values'
        : '($columns) select $columns from pg_catalog.jsonb_populate_record(null::$table, \$1::jsonb)';
    final output = returning == null
        ? 'to_jsonb(inserted)'
        : returning.entries
              .map((column) => column.value.select(_name(column.key)))
              .join(', ');
    await requireDisposable();
    final result = await db.execute(
      'insert into $table as inserted $input returning $output',
      parameters: [if (values.isNotEmpty) pg.TypedValue(pg.Type.jsonb, values)],
    );
    return returning == null
        ? result.single.single as Map<String, dynamic>
        : result.single.toColumnMap();
  }

  /// Changes matching fixture rows using their own PostgreSQL column types.
  Future<int> update(
    String relation, {
    required Map<String, Object?> where,
    required Map<String, Object?> values,
    bool exact = false,
  }) async {
    if (where.isEmpty || values.isEmpty) {
      throw ArgumentError('Supply a filter and the fields to update.');
    }
    final table = _relation(relation);
    await requireDisposable();
    final assignments = [
      for (final key in values.keys) '${_name(key)} = updated.${_name(key)}',
    ].join(', ');
    final matched = exact
        ? ', pg_catalog.jsonb_populate_record(null::$table, \$2::jsonb) matched'
        : '';
    final predicates = exact
        ? _fixturePredicates(where)
        : r'to_jsonb(t) @> $2::jsonb';
    final result = await db.execute(
      'update $table t set $assignments '
      'from pg_catalog.jsonb_populate_record(null::$table, \$1::jsonb) updated$matched '
      'where $predicates',
      parameters: [
        pg.TypedValue(pg.Type.jsonb, values),
        pg.TypedValue(pg.Type.jsonb, where),
      ],
    );
    return result.affectedRows;
  }

  /// Deletes fixture rows matching every filter column and returns the count.
  /// Non-null filter values use equality in the column's PostgreSQL type.
  Future<int> delete(
    String relation, {
    required Map<String, Object?> where,
  }) async {
    if (where.isEmpty) throw ArgumentError('Supply the row filter.');
    final table = _relation(relation);
    final filter = Map<String, Object?>.of(where);
    await requireDisposable();
    final result = await db.execute(
      'delete from $table t '
      'using pg_catalog.jsonb_populate_record(null::$table, \$1::jsonb) matched '
      'where ${_fixturePredicates(filter)}',
      parameters: [pg.TypedValue(pg.Type.jsonb, filter)],
    );
    return result.affectedRows;
  }

  /// The identity of this PostgreSQL backend and whether it is blocked on a lock.
  Future<int> backendId() async =>
      (await queryValue('select pg_catalog.pg_backend_pid()')) as int;
  Future<bool> waitingForLock(int pid) async =>
      (await db.execute(
            r'select exists (select from pg_locks where pid = $1 and not granted)',
            parameters: [pid],
          )).single.single
          as bool;

  /// Waits for at least [count] matching sessions blocked directly or indirectly
  /// by [blockerPid]. Poll from an independent observer connection.
  Future<void> waitForLockWaiters(
    int blockerPid, {
    required int count,
    String? queryContains,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    if (count < 1) {
      throw ArgumentError.value(count, 'count', 'Must be positive');
    }
    final clock = Stopwatch()..start();
    do {
      final result = await db.execute(
        r'''
        with recursive waiters(pid) as (
          select $1::integer
          union
          select activity.pid from pg_stat_activity activity
          join waiters on waiters.pid = any(pg_blocking_pids(activity.pid))
          where activity.datname = current_database() and activity.wait_event_type = 'Lock'
        )
        select count(*) from waiters join pg_stat_activity using (pid)
        where pid <> $1 and ($2::text is null or position($2 in query) > 0)
        ''',
        parameters: [blockerPid, pg.TypedValue(pg.Type.text, queryContains)],
      );
      if ((result.single.single as int) >= count) return;
      await Future<void>.delayed(const Duration(milliseconds: 25));
    } while (clock.elapsed < timeout);
    throw StateError(
      'Expected $count lock waiters for PostgreSQL backend $blockerPid',
    );
  }

  Future<void> setLockTimeout(Duration timeout) async {
    await db.execute(
      r"select set_config('lock_timeout', $1, false)",
      parameters: ['${timeout.inMilliseconds}ms'],
    );
  }

  Future<bool> relationExists(String relation) async =>
      (await db.execute(
            r'select to_regclass($1) is not null',
            parameters: [_relation(relation)],
          )).single.single
          as bool;

  /// Saves the definition so the caller can restore the clock in teardown.
  Future<DisposableClock> clock(String function) async {
    await requireDisposable();
    final name = _relation(function);
    final original =
        (await db.execute(
              r'select pg_get_functiondef($1::regprocedure)',
              parameters: ['$name()'],
            )).single.single
            as String;
    return DisposableClock._(db, name, original);
  }
}

/// Overrides a no-argument timestamptz clock in a disposable database.
final class DisposableClock {
  const DisposableClock._(this._db, this._name, this._original);
  final pg.Session _db;
  final String _name;
  final String _original;

  Future<void> set(DateTime instant) async {
    final value = instant.toUtc().toIso8601String();
    await _db.execute(
      "create or replace function $_name() returns timestamptz language sql stable parallel safe set search_path to pg_catalog as \$clock\$ select timestamptz '$value' \$clock\$",
    );
  }

  Future<void> restore() async {
    await _db.execute(_original);
  }
}

/// A disposable JSONB wrapper that runs a real writer and substitutes a given
/// response in the same transaction. The wrapper has a private temporary schema.
final class DisposableJsonResponder {
  const DisposableJsonResponder._(this.db, this._schema, this._original);
  final pg.Connection db;
  final String _schema;
  final String _original;

  String get function => '$_schema.respond';

  static Future<DisposableJsonResponder> create(
    pg.Connection db, {
    required String original,
    required String role,
  }) async {
    final id = (await PostgresTestSession(
      db,
    ).call('pg_catalog.gen_random_uuid')) as String;
    final result = DisposableJsonResponder._(
      db,
      'fixture_${id.replaceAll('-', '')}',
      _relation(original),
    );
    await db.runTx((tx) async {
      await tx.execute('create schema ${_name(result._schema)}');
      await result._set(tx, null);
      await tx.execute(
        'revoke all on function ${_relation(result.function)}(jsonb) from public',
      );
      await tx.execute(
        'grant usage on schema ${_name(result._schema)} to ${_name(role)}',
      );
      await tx.execute(
        'grant execute on function ${_relation(result.function)}(jsonb) to ${_name(role)}',
      );
    });
    return result;
  }

  /// With [sqlNull] the handler returns SQL NULL. Otherwise null is JSON null.
  Future<void> respondWith(Object? value, {bool sqlNull = false}) =>
      _set(db, sqlNull ? null : jsonEncode(value));

  Future<void> _set(pg.Session session, String? json) async {
    final body =
        (await session.execute(
              r"select format('begin perform %s($1); return %L::jsonb; end', $1::text, $2::text)",
              parameters: [_original, json],
            )).single.single
            as String;
    final ddl =
        (await session.execute(
              r"select format('create or replace function %s(jsonb) returns jsonb language plpgsql set search_path = pg_catalog as %L', $1::text, $2::text)",
              parameters: [_relation(function), body],
            )).single.single
            as String;
    await session.execute(ddl);
  }

  Future<void> close() => db.runTx((tx) async {
    await tx.execute('drop function ${_relation(function)}(jsonb)');
    await tx.execute('drop schema ${_name(_schema)}');
  });
}

String _fixturePredicates(Map<String, Object?> filter) => [
  for (final MapEntry(key: name, :value) in filter.entries)
    value == null
        ? 't.${_name(name)} is null'
        : 't.${_name(name)} = matched.${_name(name)}',
].join(' and ');

String _name(String value) {
  if (value.isEmpty || value.contains('\u0000')) {
    throw ArgumentError.value(value, 'identifier');
  }
  return '"${value.replaceAll('"', '""')}"';
}

String _relation(String value) {
  final parts = value.split('.');
  if (parts.length != 2) {
    throw ArgumentError.value(value, 'schema-qualified name');
  }
  return parts.map(_name).join('.');
}
