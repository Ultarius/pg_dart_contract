/// PostgreSQL helpers for Dart tests against a disposable database.
library;

import 'dart:convert';

import 'package:postgres/postgres.dart' as pg;

import 'src/behaviour.dart' show stateSnapshotSql;

/// Uses the supplied session, including its open transaction and locks.
final class PostgresTestSession {
  const PostgresTestSession(this.db);

  final pg.Session db;

  /// Executes a SQL expression produced by the contract package.
  Future<Object?> queryValue(String sql) async =>
      (await db.execute(sql, queryMode: pg.QueryMode.simple)).single.single;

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
    Future<Object?> run(pg.Session tx) async {
      await tx.execute(
        r"select set_config('request.headers', $1, true)",
        parameters: [jsonEncode(headers)],
      );
      return PostgresTestSession(tx).call(function, args);
    }

    final session = db;
    return session is pg.Connection ? session.runTx(run) : run(session);
  }

  /// Complete matching rows in a deterministic order, for before/after checks.
  Future<List<Object?>> rows(
    String relation, {
    required Map<String, Object?> where,
  }) async {
    final result = await db.execute(
      'select to_jsonb(t) from ${_relation(relation)} t where to_jsonb(t) @> \$1::jsonb order by to_jsonb(t)',
      parameters: [pg.TypedValue(pg.Type.jsonb, where)],
    );
    return [for (final row in result) row.single];
  }

  /// Changes matching fixture rows using their own PostgreSQL column types.
  Future<int> update(
    String relation, {
    required Map<String, Object?> where,
    required Map<String, Object?> values,
  }) async {
    if (where.isEmpty || values.isEmpty) {
      throw ArgumentError('Supply a filter and the fields to update.');
    }
    final table = _relation(relation);
    final assignments = [
      for (final key in values.keys) '${_name(key)} = updated.${_name(key)}',
    ].join(', ');
    final result = await db.execute(
      'update $table t set $assignments from jsonb_populate_record(null::$table, \$1::jsonb) updated where to_jsonb(t) @> \$2::jsonb',
      parameters: [
        pg.TypedValue(pg.Type.jsonb, values),
        pg.TypedValue(pg.Type.jsonb, where),
      ],
    );
    return result.affectedRows;
  }

  /// The identity of this PostgreSQL backend and whether it is blocked on a lock.
  Future<int> backendId() async =>
      (await call('pg_catalog.pg_backend_pid')) as int;
  Future<bool> waitingForLock(int pid) async =>
      (await db.execute(
            r'select exists (select from pg_locks where pid = $1 and not granted)',
            parameters: [pid],
          )).single.single
          as bool;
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
