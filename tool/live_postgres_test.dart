import 'dart:convert';
import 'dart:io';

import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:pg_dart_contract/postgres.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import '../test/support.dart';

String _environment(String name) =>
    Platform.environment[name] ??
    (throw StateError(
      'Run the live fixture with dart run tool/check_live.dart',
    ));

/// The helpers of postgres.dart and the generated reads, on real PostgreSQL.
void main() {
  final address = Uri.parse(
    'postgres://${_environment('CONTRACT_TEST_POSTGRES')}',
  );
  late pg.Connection db;
  late PostgresTestSession session;

  Future<pg.Connection> open() => pg.Connection.open(
    pg.Endpoint(
      host: '127.0.0.1',
      port: address.port,
      database: 'notes',
      username: 'postgres',
      password: _environment('CONTRACT_TEST_DB_PASSWORD'),
    ),
    settings: const pg.ConnectionSettings(sslMode: pg.SslMode.disable),
  );

  setUpAll(() async {
    db = await open();
    session = PostgresTestSession(db);
    await db.execute('''
create schema helper;
create role helper_reader nologin;
create type helper.mood as enum ('calm', 'busy');
create table helper.parts (
  id uuid primary key default gen_random_uuid(), code text not null unique,
  kind text not null check (kind in ('screw', 'nut', 'it''s')), mood helper.mood not null default 'calm',
  size integer, price numeric(8,2) not null default 0, made_on date not null default '2026-01-01',
  made_at timestamptz, data jsonb, tags text[] not null default '{}', bytes bytea,
  ledger_id bigint, exact_amount numeric(35,12));
create function helper.now() returns timestamptz language sql stable as 'select clock_timestamp()';
create function helper.add(p_input jsonb) returns jsonb language plpgsql as \$\$
begin
  insert into helper.parts (code, kind) values (p_input->>'code', 'nut');
  return jsonb_build_object('saved', true, 'caller', nullif(current_setting('request.headers', true), '')::jsonb->>'x-caller');
end \$\$;
grant usage on schema helper to helper_reader;
grant select (code) on helper.parts to helper_reader;
''', queryMode: pg.QueryMode.simple);
  });
  tearDownAll(() async {
    await db.execute(
      'drop schema helper cascade; drop role helper_reader',
      queryMode: pg.QueryMode.simple,
    );
    await db.close();
  });
  setUp(() => db.execute('truncate helper.parts'));

  test(
    'a call sends maps as JSON, and headers for its transaction only',
    () async {
      final answer = await session.rpc(
        'helper.add',
        [
          {'code': "it's"},
        ],
        headers: {'x-caller': 'clerk'},
      );
      expect(answer, {'saved': true, 'caller': 'clerk'});
      expect(
        await session.call('helper.add', [
          {'code': 'b'},
        ]),
        {'saved': true, 'caller': null},
      );
      // Inside a transaction, it belongs to that transaction.
      await db.runTx((tx) async {
        await PostgresTestSession(tx).rpc(
          'helper.add',
          [
            {'code': 'c'},
          ],
          headers: {'x-caller': 'clerk'},
        );
        await tx.rollback();
      });
      expect(
        (await session.rows(
          'helper.parts',
          where: {},
        )).map((row) => row['code']),
        unorderedEquals(["it's", 'b']),
      );
    },
  );

  test(
    'rows and updates match by value, and an update says how many',
    () async {
      for (final code in ['a', 'b']) {
        await session.call('helper.add', [
          {'code': code},
        ]);
      }
      Future<int> update(
        Map<String, Object?> where,
        Map<String, Object?> values,
      ) => session.update('helper.parts', where: where, values: values);
      expect(
        await update(
          {'code': 'a'},
          {
            'size': 3,
            'price': '1.50',
            'made_on': '2025-01-01',
            'data': {'a': 1},
            'mood': 'busy',
          },
        ),
        1,
      );
      expect(await update({'code': 'missing'}, {'size': 1}), 0);
      final row = (await session.rows(
        'helper.parts',
        where: {'size': 3},
      )).single;
      expect(
        [row['code'], row['price'], row['made_on'], row['data'], row['mood']],
        [
          'a',
          1.5,
          '2025-01-01',
          {'a': 1},
          'busy',
        ],
      );
      expect(() => update({}, {'size': 1}), throwsArgumentError);
      expect(
        update({'code': 'a'}, {'kind': 'bolt'}),
        throwsA(
          isA<pg.ServerException>().having((e) => e.code, 'code', '23514'),
        ),
      );
      expect(() => session.rows('parts', where: {}), throwsArgumentError);
    },
  );

  test(
    'fixture inserts keep database defaults and type their values',
    () async {
      final row = await session.insert('helper.parts', {
        'code': "new fixture's code",
        'kind': 'nut',
        'price': '12.30',
      });
      expect(row['id'], isA<String>());
      expect(row['mood'], 'calm');
      expect(row['price'], 12.30);
    },
  );

  test('a clock is put back as it was', () async {
    final clock = await session.clock('helper.now');
    final body = await _source(session, 'helper.now');
    await clock.set(DateTime.utc(2026, 1, 6, 23, 30));
    expect(
      (await session.call('helper.now') as DateTime).toUtc(),
      DateTime.utc(2026, 1, 6, 23, 30),
    );
    await clock.restore();
    expect(await _source(session, 'helper.now'), body);
  });

  test(
    'a responder runs the writer, answers as told and leaves nothing',
    () async {
      final responder = await DisposableJsonResponder.create(
        db,
        original: 'helper.add',
        role: 'helper_reader',
      );
      Future<Object?> answer(String code) => session.call(responder.function, [
        {'code': code},
      ]);
      await responder.respondWith({'text': "it's 100% \$1"});
      expect(await answer('a'), {'text': "it's 100% \$1"});
      await responder.respondWith(null, sqlNull: true);
      expect(await answer('b'), isNull);
      expect(await session.rows('helper.parts', where: {}), hasLength(2));
      final schema = responder.function.split('.').first;
      await responder.close();
      expect(
        await session.rows(
          'pg_catalog.pg_namespace',
          where: {'nspname': schema},
        ),
        isEmpty,
      );
    },
  );

  test('a probe runs as the role, and undoes what was allowed', () async {
    final audit = PostgresPrivilegeAudit(db);
    Matcher refused(String code) =>
        throwsA(isA<pg.ServerException>().having((e) => e.code, 'code', code));
    Future<void> probe(Future<void> Function(RoleProbe) run) =>
        audit.probeAs('helper_reader', run);
    await session.call('helper.add', [
      {'code': 'kept'},
    ]);
    await probe((p) => p.read('helper.parts', column: 'code'));
    for (final run in <Future<void> Function(RoleProbe)>[
      (p) => p.read('helper.parts'),
      (p) => p.insert('helper.parts', 'code', 'x'),
      (p) => p.change('helper.parts', 'code', 'x'),
      (p) => p.delete('helper.parts'),
      (p) => p.createTable('helper.more'),
      (p) => p.createSchema('more'),
    ]) {
      await expectLater(probe(run), refused('42501'));
    }
    // What the role may do is undone too, and the next statement is not the role's.
    await db.execute('grant delete, select on helper.parts to helper_reader');
    await probe((p) => p.delete('helper.parts'));
    expect(await session.rows('helper.parts', where: {}), hasLength(1));
    await db.execute(
      'revoke delete, select on helper.parts from helper_reader',
    );
    await db.execute('grant select (code) on helper.parts to helper_reader');
    expect(await audit.usableSchemas('helper_reader'), contains('helper'));
    expect(
      await audit.publiclyExecutableFunctions(['helper']),
      containsAll(['helper.now()', 'helper.add(jsonb)']),
    );
    expect(await audit.definersWithoutSearchPath(['helper']), isEmpty);
  });

  test('a session sees that another one waits for its lock', () async {
    await session.call('helper.add', [
      {'code': 'locked'},
    ]);
    final other = await open();
    addTearDown(other.close);
    final second = PostgresTestSession(other);
    final pid = await second.backendId();
    await second.setLockTimeout(const Duration(seconds: 5));
    late Future<int> waiting;
    await db.runTx((tx) async {
      final first = PostgresTestSession(tx);
      await first.update(
        'helper.parts',
        where: {'code': 'locked'},
        values: {'size': 1},
      );
      expect(await first.waitingForLock(pid), isFalse);
      waiting = second.update(
        'helper.parts',
        where: {'code': 'locked'},
        values: {'size': 2},
      );
      while (!await first.waitingForLock(pid)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    expect(await waiting, 1);
  });

  test(
    'generated reads follow the columns, and bind what they are given',
    () async {
      final published = await session.queryValue(
        tableSnapshotSql(['helper.parts']),
      );
      final snapshot =
          (published is String ? jsonDecode(published) : published)
              as Map<String, dynamic>;
      for (final code in ["it's", 'b']) {
        await session.call('helper.add', [
          {'code': code},
        ]);
      }
      await session.update(
        'helper.parts',
        where: {'code': 'b'},
        values: {
          'kind': "it's",
          'mood': 'busy',
          'size': 7,
          'price': '12.30',
          'made_at': '2026-01-01T12:00:00Z',
          'ledger_id': '9007199254740993',
          'exact_amount': '12345678901234567890123.000000000001',
          'data': {
            'a': [1],
          },
          'tags': ['x', 'y'],
        },
      );
      final output = await runDart('''
${generateDartTables(snapshot, const ContractOptions(schema: 'helper', callerRole: 'x'))}
Future<void> main() async {
  final db = await pg.Connection.open(
    pg.Endpoint(host: '127.0.0.1', port: ${address.port}, database: 'notes', username: 'postgres', password: '${_environment('CONTRACT_TEST_DB_PASSWORD')}'),
    settings: const pg.ConnectionSettings(sslMode: pg.SslMode.disable));
  final parts = TestTables(db).parts;
  final row = await parts.oneWhere(kind: PartsKind.itS, mood: PartsMood.busy, size: 7, price: '12.30',
    madeOn: '2026-01-01', madeAt: DateTime.utc(2026, 1, 1, 12));
  print([row.code, row.kind.name, row.mood.name, row.size, row.price, row.madeAt!.toUtc(), row.data, row.tags]);
  final exact = await parts.oneWhere(ledgerId: 9007199254740993);
  print([exact.ledgerId, exact.exactAmount]);
  print([await parts.countWhere(), await parts.countWhere(whereNull: {PartsColumn.size}), await parts.countWhere(code: "x' or true --")]);
  print(await parts.maybeOneWhere(code: 'none') == null);
  print((await parts.oneWhere(code: "it's")).data);
  try {
    await parts.oneWhere(madeOn: '2026-01-01');
  } on StateError catch (error) {
    print(error.message);
  }
  await db.close();
}
''');
      expect(output.trim().split(RegExp(r'\r?\n')), [
        '[b, itS, busy, 7, 12.30, 2026-01-01 12:00:00.000Z, {a: [1]}, [x, y]]',
        '[9007199254740993, 12345678901234567890123.000000000001]',
        '[2, 1, 0]',
        'true',
        'null',
        startsWith('Expected one row in "helper"."parts", got 2 for'),
      ]);
    },
  );
}

Future<Object?> _source(PostgresTestSession session, String function) async {
  final [schema, name] = function.split('.');
  final namespace = (await session.rows(
    'pg_catalog.pg_namespace',
    where: {'nspname': schema},
  )).single['oid'];
  return (await session.rows(
    'pg_catalog.pg_proc',
    where: {'proname': name, 'pronamespace': namespace},
  )).single;
}
