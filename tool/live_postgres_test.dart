import 'dart:convert';
import 'dart:io';

import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:pg_dart_contract/postgres.dart';
import 'package:pg_dart_contract/postgrest_testing.dart';
import 'package:pg_dart_contract/project.dart';
import 'package:pg_dart_contract/src/row_changes.dart'
    show readTableRows, tableRowsSql;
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

  Future<pg.Connection> open({String database = 'notes'}) => pg.Connection.open(
    pg.Endpoint(
      host: '127.0.0.1',
      port: address.port,
      database: database,
      username: 'postgres',
      password: _environment('CONTRACT_TEST_DB_PASSWORD'),
    ),
    settings: const pg.ConnectionSettings(sslMode: pg.SslMode.disable),
  );

  setUpAll(() async {
    db = await open();
    try {
      session = PostgresTestSession(db);
      await session.requireDisposable();
    } catch (_) {
      await db.close();
      rethrow;
    }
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

  test('publishes SQL response envelopes and preserves operation error lists', () async {
    await db.execute(r'''
      create schema helper_publish;
      create schema helper_publish_meta;
      grant usage on schema helper_publish to helper_reader;
      create function helper_publish.status() returns jsonb language sql stable as $$
        select '{"ok":true}'::jsonb
      $$;
      create function helper_publish.submit(p_action text, p_input jsonb)
      returns jsonb language sql stable as $$ select '{"ok":true}'::jsonb $$;
      create table helper_publish_meta.schemas (name text, schema jsonb);
      insert into helper_publish_meta.schemas values ('Envelope',
        '{"type":"object","properties":{"ok":{"type":"boolean"}},"required":["ok"]}');
      create view helper_publish_meta.responses as
        select * from (values ('status', 'Envelope'), ('submit.run', 'Envelope')) v(operation, schema_name);
      create view helper_publish_meta.actions as
        select 'run'::text as action, '{"type":"object","additionalProperties":false}'::jsonb as schema;
      create view helper_publish_meta.errors as select 'gone'::text as code, 404 as http_status;
      create view helper_publish_meta.operation_errors as
        select * from (values ('*', array['gone']), ('status', array[]::text[]),
          ('submit.run', array[]::text[])) v(operation, errors);
    ''', queryMode: pg.QueryMode.simple);
    addTearDown(
      () => db.execute(
        'drop schema helper_publish cascade; drop schema helper_publish_meta cascade',
        queryMode: pg.QueryMode.simple,
      ),
    );
    final project = ContractProject.parse('''
api_schema: helper_publish
caller_role: helper_reader
meta_schema: helper_publish_meta
options:
  dispatcher: {rpc: submit, key: p_action, input: p_input, inputClass: PublishAction}
''', configPath: 'pg_dart_contract.yaml').single;
    final url = Uri(
      scheme: 'postgresql',
      userInfo:
          'postgres:${Uri.encodeComponent(_environment('CONTRACT_TEST_DB_PASSWORD'))}',
      host: '127.0.0.1',
      port: address.port,
      path: '/notes',
      queryParameters: {'sslmode': 'disable'},
    ).toString();
    final snapshot = await project.readLive(url);
    expect(snapshot['responses'], {
      'status': 'Envelope',
      'submit.run': 'Envelope',
    });
    expect(snapshot['operationErrors'], {
      '*': ['gone'],
      'status': [],
      'submit.run': [],
    });
    expect(
      readOperations(
        snapshot,
        project.options,
      ).map((operation) => operation.errors),
      [[], []],
    );
    expect(
      project.artifacts(snapshot)[project.rpcArtifact],
      contains('class Envelope'),
    );
    await db.execute(
      'insert into helper_publish_meta.schemas select * from helper_publish_meta.schemas',
    );
    await expectLater(
      project.readLive(url),
      throwsA(isA<pg.ServerException>()),
    );
  });

  test('the project runner discovers typed responses, tables and helper errors', () async {
    await db.execute(r'''
      create schema helper_cli;
      create schema helper_meta;
      create role helper_cli_auditor nologin;
      create role helper_cli_execute nologin;
      create role helper_cli_no_grants nologin;
      create table helper_meta.errors (code text primary key, http_status int not null);
      insert into helper_meta.errors values ('gone',404);
      create type helper.cli_state as enum ('ready', 'done');
      create table helper.cli_items (id integer primary key, title text, state helper.cli_state not null);
      create table helper.cli_hidden (id integer primary key);
      create view helper.cli_view as select id from helper.cli_items;
      create view helper.cli_hidden_view as select id from helper.cli_hidden;
      create materialized view helper.cli_materialized as select id from helper.cli_items;
      create domain helper_cli.required_id as integer not null;
      create domain helper_cli.nested_id as helper_cli.required_id;
      create domain helper_cli.required_state as helper.cli_state not null;
      create type helper_cli.item_result as (id helper_cli.nested_id, title text, state helper_cli.required_state);
      create function helper.contract_fail(code text) returns void language plpgsql as $$
      begin raise exception using errcode = 'PT404', message = code, hint = code; end $$;
      create function helper.need_item() returns void language plpgsql as $$
      begin
        /* helper.contract_fail('old_code'); /* nested comment */ */
        -- helper.contract_fail('old_line');
        perform $body$helper.contract_fail('inside_string')$body$;
        perform '-- helper.contract_fail(''quoted'')';
        perform length('execute');
        perform helper.contract_fail
          /* comment between tokens */ (
          'gone'
        );
      end $$;
      create function helper_cli.get_item() returns helper_cli.item_result language plpgsql stable as $$
      begin perform helper.need_item(); return null; end $$;
      create function helper_cli.preview_item() returns helper_cli.item_result language sql stable as $$
      /* Retired lookup: /* preserve the sample */ helper.need_item() */
      select row(42, null, 'ready'::helper.cli_state)::helper_cli.item_result $$;
      create function helper_cli.find_item() returns helper_cli.item_result language sql stable as $$
      select null::helper_cli.item_result $$;
      create function helper_cli.list_items() returns table (id integer, title text)
      language sql stable as $$ select id, title from helper.cli_items $$;
      grant usage on schema helper_cli to helper_reader, helper_cli_auditor;
      revoke execute on function helper_cli.get_item() from public;
      grant execute on function helper_cli.get_item() to helper_reader, helper_cli_execute;
      create table helper_meta.actors (name text primary key);
      insert into helper_meta.actors values ('viewer'), ('clerk');
      create table helper_meta.traits (operation text primary key, traits jsonb not null);
      insert into helper_meta.traits values ('get_item','{"roles":["clerk"]}'),
        ('list_items','{"roles":["clerk"]}'), ('preview_item','{"roles":["clerk"]}'),
        ('find_item','{"roles":["clerk"]}');
        create table helper_meta.actions (action text primary key, schema jsonb not null);
        insert into helper_meta.actions values ('example','{"type":"object"}');
        create table helper_meta.nodes (type text primary key, name text not null, schema jsonb not null);
    ''', queryMode: pg.QueryMode.simple);
    addTearDown(
      () => db.execute('''
      drop schema helper_cli cascade;
      drop schema helper_meta cascade;
      drop role helper_cli_auditor, helper_cli_execute, helper_cli_no_grants;
      drop function helper.need_item();
      drop table if exists helper.orphan_source;
      drop function if exists helper.trigger_gone();
      drop function if exists helper.unqualified_gone();
      drop function helper.contract_fail(text);
      drop materialized view helper.cli_materialized;
      drop view helper.cli_view, helper.cli_hidden_view;
      drop table helper.cli_items, helper.cli_hidden;
        drop table if exists helper.cli_added;
      drop type helper.cli_state;
    ''', queryMode: pg.QueryMode.simple),
    );

    const config = '''
name: helper_cli
api_schema: helper_cli
caller_role: helper_reader
audit_roles: [helper_cli_no_grants]
table_schemas: [helper]
exclude_tables: [helper.parts, helper.cli_hidden, helper.cli_hidden_view]
meta_schema: helper_meta
failure_function: helper.contract_fail
nullable_rows: [find_item]
snapshot: db/contract.json
strict_numbers: true
require_declared_errors: true
''';
    final project = ContractProject.parse(
      config,
      configPath: 'pg_dart_contract.yaml',
    ).single;
    final url = Uri(
      scheme: 'postgresql',
      userInfo:
          'postgres:${Uri.encodeComponent(_environment('CONTRACT_TEST_DB_PASSWORD'))}',
      host: '127.0.0.1',
      port: address.port,
      path: '/notes',
      queryParameters: {'sslmode': 'disable'},
    ).toString();
    final snapshot = await project.readLive(url);
    expect(snapshot['operationErrors'], {
      'find_item': [],
      'get_item': ['gone'],
      'list_items': [],
      'preview_item': [],
    });
    expect((snapshot['tables'] as Map).keys, ['helper.cli_items']);
    final withViews = await ContractProject.parse('''$config
include_views: true
tables: [helper.cli_hidden]
''', configPath: 'pg_dart_contract.yaml').single.readLive(url);
    expect((withViews['tables'] as Map).keys, [
      'helper.cli_hidden',
      'helper.cli_items',
      'helper.cli_view',
    ]);
    expect(withViews['tables']['helper.cli_view']['kind'], 'view');
    expect(snapshot['actors'], ['clerk', 'viewer']);
    expect(
      snapshot['rpcs']['helper_cli.find_item()']['effectiveExecute'],
      containsPair('helper_cli_auditor', true),
    );
    final privileges =
        snapshot['rpcs']['helper_cli.get_item()']['effectiveExecute'];
    expect(privileges, containsPair('helper_cli_execute', true));
    expect(privileges, containsPair('helper_cli_no_grants', false));
    expect(privileges, isNot(contains('pg_read_all_data')));
    expect(
      snapshot['apiUsageGrants'],
      isNot(contains(containsPair('role', 'helper_cli_execute'))),
    );
    expect(snapshot['traits']['get_item'], {
      'roles': ['clerk'],
    });
    expect(snapshot['responses']['get_item'], 'ItemResult');
    expect(snapshot['responses']['preview_item'], 'ItemResult');
    expect(snapshot['actions'], {
      'example': {
        'schema': {'type': 'object'},
      },
    });
    expect(snapshot['nodes'], isEmpty);
    final artifacts = project.artifacts(snapshot);
    expect(
      artifacts.values.firstWhere(
        (value) => value.contains('class HelperCliRpc'),
      ),
      allOf(
        contains('RpcCall<ItemResult>'),
        contains('RpcCall<FindItemLookupResult?>'),
        contains('final int id;'),
        contains('final CliState state;'),
      ),
    );
    expect(
      artifacts.values.any(
        (value) => value.contains('final pg_rpc.CliState state;'),
      ),
      isTrue,
    );
    expect(
      project.artifacts(
        jsonDecode(encodeSnapshot(snapshot)) as Map<String, dynamic>,
      ),
      artifacts,
    );
    final contract = DbContract.fromJson(
      encodeSnapshot(snapshot),
      project.options,
    );
    expect(
      contract.validateResponse('list_items', {}, [
        {'id': 42, 'title': null},
      ]),
      'list_items',
    );
    expect(
      () => contract.validateResponse('list_items', {}, [
        {'id': '42', 'title': null},
      ]),
      throwsFormatException,
    );
    expect(
      contract.validateResponse('preview_item', {}, {
        'id': 42,
        'title': null,
        'state': 'ready',
      }),
      'preview_item',
    );
    expect(
      () => contract.validateResponse('preview_item', {}, {
        'id': null,
        'title': null,
        'state': 'ready',
      }),
      throwsFormatException,
    );
    expect(
      () => contract.validateResponse('preview_item', {}, {
        'id': 42,
        'title': null,
        'state': null,
      }),
      throwsFormatException,
    );
    final empty = {'id': null, 'title': null, 'state': null};
    expect(contract.validateResponse('find_item', {}, empty), 'find_item');
    expect(
      () => contract.validateResponse('preview_item', {}, empty),
      throwsFormatException,
    );
    expect(
      () => contract.validateResponse('find_item', {}, {
        ...empty,
        'title': 'partial',
      }),
      throwsFormatException,
    );
    expect(
      await runDart('''
${artifacts[project.rpcArtifact]}
void main() {
  final call = HelperCliRpc.findItem();
  print(call.decode({'id': null, 'title': null, 'state': null}));
  print(call.decode({'id': 42, 'title': null, 'state': 'ready'})!.id);
}
''').then((output) => const LineSplitter().convert(output)),
      ['null', '42'],
    );

    await db.execute('revoke usage on schema helper_cli from helper_reader');
    try {
      final denied = await project.readLive(url);
      expect(
        (denied['rpcs'] as Map)
            .values
            .first['effectiveExecute']['helper_reader'],
        isTrue,
      );
      expect(readOperations(denied, project.options), isEmpty);
      expect(
        contractCompatibility(
          snapshot,
          denied,
          project.options,
        ).map((issue) => issue.operation),
        unorderedEquals([
          'find_item',
          'get_item',
          'list_items',
          'preview_item',
        ]),
      );
      expect(() => project.artifacts(denied), throwsFormatException);
    } finally {
      await db.execute('grant usage on schema helper_cli to helper_reader');
    }
    await db.execute('create table helper.cli_added (id integer primary key)');
    expect(
      (await project.readLive(url))['tables'].keys,
      unorderedEquals(['helper.cli_items', 'helper.cli_added']),
    );
    await db.execute(r'''
      create function helper.unqualified_gone() returns void language plpgsql as $$
      begin
        /* helper.contract_fail('old_code'); /* nested comment */ */
        -- helper.contract_fail('old_line');
        perform $body$helper.contract_fail('inside_string')$body$;
        perform '-- helper.contract_fail(''quoted'')';
        perform helper.contract_fail
          /* comment between tokens */ (
          'gone'
        );
      end $$;
      create function helper_cli.unqualified_item() returns helper_cli.item_result language plpgsql
      set search_path = pg_catalog, helper as $$
      begin perform unqualified_gone(); return null; end $$;
      create table helper.orphan_source (id integer);
      create function helper.trigger_gone() returns trigger language plpgsql as $$
      begin perform helper.contract_fail('gone'); return new; end $$;
      create trigger reject_item before insert on helper.orphan_source
      for each row execute function helper.trigger_gone();
      create function helper_cli.trigger_item() returns helper_cli.item_result language plpgsql as $$
      begin insert into helper.orphan_source values (1); return null; end $$;
    ''', queryMode: pg.QueryMode.simple);
    await expectLater(
      project.readLive(url),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          allOf(
            contains('Orphan failure sites'),
            contains('helper.trigger_gone: gone'),
            contains('helper.unqualified_gone: gone'),
          ),
        ),
      ),
    );
    final dir = await Directory.systemTemp.createTemp('contract-links-');
    addTearDown(() => dir.delete(recursive: true));
    await File('${dir.path}/links.json').writeAsString(
      jsonEncode({
        'failureSiteOperations': {
          'helper.trigger_gone: gone': ['trigger_item'],
          'helper.unqualified_gone: gone': ['unqualified_item'],
        },
      }),
    );
    final linked = ContractProject.parse(
      '${config}declarations: links.json\n',
      configPath: '${dir.path}/pg_dart_contract.yaml',
    ).single;
    final linkedSnapshot = await linked.readLive(url);
    expect(
      linkedSnapshot['operationErrors'],
      containsPair('trigger_item', ['gone']),
    );
    expect(
      linkedSnapshot['operationErrors'],
      containsPair('unqualified_item', ['gone']),
    );
    await db.execute(r'''
        create function helper_cli.dynamic_item() returns helper.cli_items language plpgsql as $$
        begin execute 'select helper.need_item()'; return null; end $$;
      ''');
    await expectLater(
      linked.readLive(url),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          contains('dynamic SQL'),
        ),
      ),
    );
  });

  test(
    'fixture snapshots keep null input keys and ignore included key columns',
    () async {
      await db.execute(r'''
      create table helper.included_key (
        a integer, b integer, value text, primary key (b, a) include (value)
      );
      create table helper.fixture_inputs (
        name text, operation text, input jsonb, outputs jsonb, vary jsonb, stored jsonb
      );
      create table helper.failure_inputs (
        operation text, error text, name text, actor text, input jsonb, after text[]
      );
      insert into helper.failure_inputs(operation, error, input)
        values ('example', 'bad', '{"title":null}');
    ''', queryMode: pg.QueryMode.simple);
      addTearDown(
        () => db.execute(
          'drop table helper.included_key, helper.fixture_inputs, helper.failure_inputs',
        ),
      );
      final rows = await session.queryValue(
        tableRowsSql('helper.included_key'),
      );
      final snapshot = await session.queryValue(
        tableSnapshotSql(['helper.included_key']),
      ) as Map;
      expect(snapshot['tables']['helper.included_key']['key'], ['b', 'a']);
      expect(readTableRows(rows).key, ['b', 'a']);
      final cases = await session.queryValue(
        scenarioSnapshotSql(
          fixtures: 'helper.fixture_inputs',
          failures: 'helper.failure_inputs',
        ),
      ) as Map;
      expect(cases['scenarios']['failures']['example!bad']['input'], {
        'title': null,
      });
    },
  );

  test('a typed void call accepts 204 and an unobserved state fails', () async {
    final directory = await Directory.systemTemp.createTemp(
      'contract-harness-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final project = ContractProject.parse('''
name: example
api_schema: example
caller_role: visitor
snapshot: contract.json
''', configPath: '${directory.path}/pg_dart_contract.yaml').single;
    final snapshot = contract({'type': 'null'});
    final rpc = (snapshot['rpcs'] as Map).values.single as Map;
    rpc['returns'] = 'void';
    await project
        .file(project.snapshot)
        .writeAsString(encodeSnapshot(snapshot));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      await request.drain<void>();
      request.response.statusCode = HttpStatus.noContent;
      await request.response.close();
    });
    final url = Uri(
      scheme: 'postgresql',
      userInfo:
          'postgres:${Uri.encodeComponent(_environment('CONTRACT_TEST_DB_PASSWORD'))}',
      host: '127.0.0.1',
      port: address.port,
      path: '/notes',
      queryParameters: {'sslmode': 'disable'},
    ).toString();
    final harness = await PostgrestTestHarness.open<String>(
      baseUrl: Uri.parse('http://127.0.0.1:${server.port}'),
      jwt: PostgrestJwt.hs256('local-only-harness-test-signing-key'),
      claims: (_) => null,
      project: project,
      databaseUrl: url,
    );
    addTearDown(harness.close);
    expect(await harness.rpc('visitor', 'status', {}, (body) => body), isNull);
    await expectLater(harness.driver.state('status', {}), throwsStateError);
  });

  test(
    'reset skips views in current and legacy snapshots and restarts identities',
    () async {
      await db.execute('''
      create table helper.reset_root (id integer generated always as identity primary key);
      create table helper.reset_detail (id integer references helper.reset_root);
      create view helper.reset_view as select id from helper.reset_root;
      create materialized view helper.reset_summary as select count(*) from helper.reset_root;
      insert into helper.reset_root default values;
      insert into helper.reset_detail values (1);
    ''', queryMode: pg.QueryMode.simple);
      addTearDown(
        () => db.execute(
          'drop materialized view helper.reset_summary; drop view helper.reset_view; '
          'drop table helper.reset_detail, helper.reset_root',
          queryMode: pg.QueryMode.simple,
        ),
      );
      const tracked = [
        'helper.reset_root',
        'helper.reset_view',
        'helper.reset_summary',
      ];
      final live = await session.queryValue(
        tableSnapshotSql(tracked),
      ) as Map<String, dynamic>;
      expect(
        live['tables'].map(
          (String name, dynamic table) => MapEntry(name, table['kind']),
        ),
        {
          'helper.reset_root': 'table',
          'helper.reset_summary': 'view',
          'helper.reset_view': 'view',
        },
      );
      for (final snapshot in [
        live,
        {
          'tables': {for (final name in tracked) name: {}},
        },
      ]) {
        final fixture = PostgresTestSession(db, snapshot: snapshot);
        await fixture.truncateTrackedTables();
        expect(
          await fixture.queryValue('select count(*) from helper.reset_detail'),
          0,
        );
        expect(
          await fixture.queryValue('select count(*) from helper.reset_view'),
          0,
        );
        expect(
          (await db.execute(
            'insert into helper.reset_root default values returning id',
          )).single.single,
          1,
        );
        await db.execute('insert into helper.reset_detail values (1)');
      }
    },
  );

  test(
    'unmarked databases permit discovery and refuse mutating helpers',
    () async {
      final unmarked = await open(database: 'postgres');
      addTearDown(unmarked.close);
      final fixture = PostgresTestSession(
        unmarked,
        snapshot: {
          'tables': {'public.missing': {}},
        },
      );
      expect(await fixture.queryValue('select current_database()'), 'postgres');
      expect(await fixture.relationExists('public.missing'), isFalse);
      final markerRequired = throwsA(
        isStateError.having(
          (error) => error.message,
          'message',
          contains('disposable'),
        ),
      );
      for (final mutate in [
        fixture.truncateTrackedTables,
        () => fixture.insert('public.missing', {'id': 1}),
        () => fixture.update(
          'public.missing',
          where: {'id': 1},
          values: {'id': 2},
        ),
        () => fixture.delete('public.missing', where: {'id': 1}),
        () => fixture.analyzeRelation('public.missing'),
        () => fixture.traceFailures('public.missing'),
        () => fixture.clock('public.missing'),
        () => fixture.call('public.missing'),
        () => fixture.rpc('public.missing', [], headers: {}),
        () => DisposableJsonResponder.create(
          unmarked,
          original: 'public.missing',
          role: 'postgres',
        ),
        () => PostgresPrivilegeAudit(unmarked)
            .probeAs('postgres', (_) async => fail('The probe must not run')),
        () => unmarked.runTx(
          (tx) => PostgresTestSession(tx).lockRow('public.missing', {'id': 1}),
        ),
      ]) {
        await expectLater(mutate(), markerRequired);
      }
      await expectLater(
        fixture.queryValue('create table public.marker_guard_probe (id int)'),
        throwsA(
          isA<pg.ServerException>().having(
            (error) => error.code,
            'SQLSTATE',
            '25006',
          ),
        ),
      );
      await expectLater(
        unmarked.execute(traceFailuresSql('public.missing')),
        throwsA(
          isA<pg.ServerException>().having(
            (error) => error.message,
            'message',
            contains('disposable'),
          ),
        ),
      );
      expect(
        await fixture.relationExists('public.marker_guard_probe'),
        isFalse,
      );
    },
  );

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

  test(
    'fixture deletes use typed equality and SQL null and report counts',
    () async {
      const table = 'helper.parts';
      final row = await session.insert(table, {
        'code': "it's exact",
        'kind': 'nut',
        'price': '1.50',
        'data': {
          'nested': {'a': 1},
        },
      });
      await session.insert(table, {
        'code': 'extended',
        'kind': 'nut',
        'data': {
          'nested': {'a': 1, 'b': 2},
        },
      });
      await session.insert(table, {'code': 'null', 'kind': 'nut'});

      await expectLater(session.delete(table, where: {}), throwsArgumentError);
      expect(await session.delete(table, where: {'data': {}}), 0);
      expect(
        await session.delete(
          table,
          where: {
            'id': row['id'],
            'code': "it's exact",
            'price': '1.5',
            'data': {
              'nested': {'a': 1},
            },
          },
        ),
        1,
      );
      expect(await session.delete(table, where: {'data': null}), 1);
      expect((await session.rows(table, where: {})).single['code'], 'extended');
      expect(
        await session.delete(
          table,
          where: {
            'data': {
              'nested': {'a': 1},
            },
          },
        ),
        0,
      );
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

  test('integrity inventories see what a migration can weaken silently', () async {
    const schema = ['helper_integrity'];
    await db.execute(r'''
      create schema helper_integrity;
      create domain helper_integrity.code as text check (value ~ '^[a-z]+$');
      create table helper_integrity.events (
        id integer primary key, code helper_integrity.code not null, ref integer not null,
        capacity integer not null, sold integer not null default 0,
        constraint events_sold_check check (sold <= capacity),
        deleted_at timestamptz, during tstzrange,
        unique (code), exclude using gist (during with &&));
      create unique index events_active_code on helper_integrity.events (lower(code)) where deleted_at is null;
      create unique index events_ref on helper_integrity.events (ref);
      create table helper_integrity.bookings (
        id integer primary key,
        event_id integer not null references helper_integrity.events on delete cascade deferrable initially deferred,
        event_ref integer);
      alter table helper_integrity.bookings add constraint bookings_event_ref_fkey
        foreign key (event_ref) references helper_integrity.events (ref) not valid;
      create table helper_integrity.ledger (
        id integer not null, at date not null, amount integer check (amount <> 0), unique (id, at))
        partition by range (at);
      create table helper_integrity.ledger_2026 partition of helper_integrity.ledger
        for values from ('2026-01-01') to ('2027-01-01');
      create table helper_integrity.imports (digest text);
      insert into helper_integrity.imports values ('same'), ('same');
      create function helper_integrity.definer() returns integer language sql
        security definer set search_path = pg_catalog as 'select 1';
    ''', queryMode: pg.QueryMode.simple);
    addTearDown(() => db.execute('drop schema helper_integrity cascade'));
    // A concurrent build that fails leaves an index that enforces nothing.
    await expectLater(
      db.execute(
        'create unique index concurrently imports_digest on helper_integrity.imports (digest)',
      ),
      throwsA(isA<pg.ServerException>()),
    );

    const unchanged = {
      'constraint helper_integrity.events.events_sold_check CHECK (sold <= capacity)',
      'constraint helper_integrity.events.events_code_key UNIQUE (code)',
      'constraint helper_integrity.events.events_during_excl EXCLUDE USING gist (during WITH &&)',
      'constraint helper_integrity.bookings.bookings_event_id_fkey FOREIGN KEY (event_id) REFERENCES helper_integrity.events(id) ON DELETE CASCADE DEFERRABLE INITIALLY DEFERRED',
      'constraint helper_integrity.ledger.ledger_amount_check CHECK (amount <> 0)',
      'constraint helper_integrity.ledger.ledger_id_at_key UNIQUE (id, at)',
      "domain helper_integrity.code.code_check CHECK (VALUE ~ '^[a-z]+\$'::text)",
      'index helper_integrity.events.events_active_code CREATE UNIQUE INDEX events_active_code ON helper_integrity.events USING btree (lower((code)::text)) WHERE (deleted_at IS NULL)',
      // A foreign key refers to this index, and it still backs no constraint.
      'index helper_integrity.events.events_ref CREATE UNIQUE INDEX events_ref ON helper_integrity.events USING btree (ref)',
    };
    const referenced =
        'constraint helper_integrity.bookings.bookings_event_ref_fkey FOREIGN KEY (event_ref) REFERENCES helper_integrity.events(ref)';
    expect(await session.constraints(schema), {
      ...unchanged,
      '$referenced NOT VALID',
      'index helper_integrity.imports.imports_digest CREATE UNIQUE INDEX imports_digest ON helper_integrity.imports USING btree (digest) INVALID',
    });
    await db.execute('''
      create table helper_integrity.ledger_2027 partition of helper_integrity.ledger
        for values from ('2027-01-01') to ('2028-01-01');
      alter table helper_integrity.bookings validate constraint bookings_event_ref_fkey;
      drop index helper_integrity.imports_digest;
      alter table helper_integrity.events drop constraint events_sold_check;
    ''', queryMode: pg.QueryMode.simple);
    expect(await session.constraints(schema), {
      ...unchanged.where((line) => !line.contains('events_sold_check')),
      referenced,
    });

    final everyTable = [
      'helper_integrity.bookings',
      'helper_integrity.events',
      'helper_integrity.imports',
      'helper_integrity.ledger',
      'helper_integrity.ledger_2026',
      'helper_integrity.ledger_2027',
    ];
    expect(await session.tablesWithoutRls(schema), everyTable);
    await db.execute(
      'alter table helper_integrity.events enable row level security',
    );
    final others = [
      for (final name in everyTable)
        if (!name.endsWith('.events')) name,
    ];
    expect(await session.tablesWithoutRls(schema), others);
    expect(
      await session.tablesWithoutRls(schema, requireForced: true),
      everyTable,
    );
    await db.execute(
      'alter table helper_integrity.events force row level security',
    );
    expect(await session.tablesWithoutRls(schema, requireForced: true), others);

    final audit = PostgresPrivilegeAudit(db);
    expect(await audit.definersOwnedBySuperuser(schema), [
      'helper_integrity.definer()',
    ]);
    expect(await audit.definersWithoutSearchPath(schema), isEmpty);
    await db.execute(
      'alter function helper_integrity.definer() owner to helper_reader',
    );
    expect(await audit.definersOwnedBySuperuser(schema), isEmpty);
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

  test(
    'generated fixture commands round-trip defaults, NULL, and exact values',
    () async {
      await db.execute('''
      create table helper.fixture_writes (
        id uuid primary key default gen_random_uuid(),
        serial bigint generated by default as identity,
        amount numeric(35,12) not null,
        mood helper.mood not null,
        qty integer not null default 3,
        double_qty integer generated always as (qty * 2) stored,
        note text default 'standard',
        closed_at timestamptz
      );
      create table helper.fixture_identity (id integer generated always as identity primary key);
      create view helper.fixture_view as select id, amount from helper.fixture_writes;
    ''', queryMode: pg.QueryMode.simple);
      addTearDown(
        () => db.execute(
          'drop view helper.fixture_view; drop table helper.fixture_writes, helper.fixture_identity',
          queryMode: pg.QueryMode.simple,
        ),
      );
      final snapshot = await session.queryValue(
        tableSnapshotSql([
          'helper.fixture_writes',
          'helper.fixture_identity',
          'helper.fixture_view',
          'helper.parts',
        ]),
      ) as Map<String, dynamic>;
      final generated = generateDartTables(
        snapshot,
        const ContractOptions(schema: 'helper', callerRole: 'x'),
        tableWrites: true,
      );
      expect('insert('.allMatches(generated), hasLength(4));
      expect('deleteWhere('.allMatches(generated), hasLength(2));
      final output = await runDart('''
$generated
Future<void> main() async {
  final db = await pg.Connection.open(
    pg.Endpoint(host: '127.0.0.1', port: ${address.port}, database: 'notes', username: 'postgres', password: '${_environment('CONTRACT_TEST_DB_PASSWORD')}'),
    settings: const pg.ConnectionSettings(sslMode: pg.SslMode.disable));
  final tables = TestTables(pg_fixtures.PostgresTestSession(db));
  try {
    final table = tables.fixtureWrites;
    final row = await table.insert(amount: '12345678901234567890123.000000000001', mood: FixtureWritesMood.busy);
    print([row.amount, row.note, row.doubleQty, row.serial]);
    final explicit = await table.insert(amount: '1.00', mood: FixtureWritesMood.calm, note: const RpcArgument(null), serial: 91, closedAt: DateTime.utc(2026));
    print([explicit.note, explicit.serial, explicit.closedAt!.toUtc()]);
    print(await table.updateById(row.id.toUpperCase(), note: const RpcArgument(null), qty: 4));
    print((await table.oneWhere(id: row.id)).doubleQty);
    print(await tables.fixtureView.countWhere());
    print((await tables.fixtureIdentity.insert()).id);
    try { await table.deleteWhere(); } on ArgumentError { print('empty filter'); }
    try { await table.deleteWhere(note: 'text', whereNull: {FixtureWritesColumn.note}); } on ArgumentError { print('conflicting filter'); }
    print(await table.deleteWhere(id: row.id, whereNull: {FixtureWritesColumn.note}));
    print(await table.countWhere());
  } finally { await db.close(); }
}
''');
      expect(output.trim().split(RegExp(r'\r?\n')), [
        '[12345678901234567890123.000000000001, standard, 6, 1]',
        '[null, 91, 2026-01-01 00:00:00.000Z]',
        '1',
        '8',
        '2',
        '1',
        'empty filter',
        'conflicting filter',
        '1',
        '1',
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
