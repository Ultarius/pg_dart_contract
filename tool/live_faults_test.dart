/// Six faults planted in real PostgreSQL, from the Go/No-Go gate. Each once got
/// through one of pg_dart_contract's gates. Each must now fail by default, and
/// pass only by the explicit way out that its gate offers: a fix in SQL, a
/// reviewed waiver, or an opt-out that names what it gives up.
///
/// Like the other suites in tool/, it runs in the live stack of
/// `dart run tool/check_live.dart`, because `dart test` runs test/ without a
/// database.
library;

import 'dart:convert';
import 'dart:io';

import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:pg_dart_contract/postgres.dart';
import 'package:pg_dart_contract/postgrest_testing.dart';
import 'package:pg_dart_contract/project.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

String _environment(String name) =>
    Platform.environment[name] ??
    (throw StateError(
      'Run the live fixture with dart run tool/check_live.dart',
    ));

void main() {
  final address = Uri.parse(
    'postgres://${_environment('CONTRACT_TEST_POSTGRES')}',
  );
  final url = Uri(
    scheme: 'postgresql',
    userInfo:
        'postgres:${Uri.encodeComponent(_environment('CONTRACT_TEST_DB_PASSWORD'))}',
    host: '127.0.0.1',
    port: address.port,
    path: '/notes',
    queryParameters: {'sslmode': 'disable'},
  ).toString();
  late pg.Connection db;
  late Directory work;

  Future<void> sql(String statements) =>
      db.execute(statements, queryMode: pg.QueryMode.simple);

  setUpAll(() async {
    db = await pg.Connection.openFromUrl(url);
    try {
      await PostgresTestSession(db).requireDisposable();
      await sql(
        'create role fault_guest nologin; create role fault_owner nologin',
      );
    } catch (_) {
      await db.close();
      rethrow;
    }
    work = await Directory.systemTemp.createTemp('contract-faults-');
  });
  tearDownAll(() async {
    await sql('drop role fault_guest; drop role fault_owner');
    await db.close();
    await work.delete(recursive: true);
  });

  /// A schema of its own for one fault, dropped after its test.
  Future<void> plant(String schema, String statements) async {
    addTearDown(() => sql('drop schema if exists $schema cascade'));
    await sql(
      'create schema $schema; grant usage on schema $schema to fault_guest;',
    );
    await sql(statements);
  }

  ContractProject project(String schema, [String extra = '']) {
    final directory = Directory('${work.path}/$schema')
      ..createSync(recursive: true);
    return ContractProject.parse('''
name: $schema
api_schema: $schema
caller_role: fault_guest
coverage_file: gaps.json
$extra
''', configPath: '${directory.path}/pg_dart_contract.yaml').single;
  }

  Matcher refused(Object message) => throwsA(
    isA<FormatException>().having((error) => error.message, 'message', message),
  );

  test("(a) a listed view that runs with its owner's rights is refused", () async {
    await plant('fault_a', r'''
      create table fault_a.ledger (id int primary key, owner_id int, amount_cents bigint);
      alter table fault_a.ledger enable row level security;
      create view fault_a.ledger_view as select id, owner_id from fault_a.ledger;
      grant select on fault_a.ledger_view to fault_guest;
      create function fault_a.status() returns jsonb language sql
        as $$ select '{"ok":true}'::jsonb $$;
    ''');
    final snapshot = await project('fault_a').readLive(url);
    expect(
      () => project('fault_a').artifacts(snapshot),
      refused(
        contains(
          'fault_a.ledger_view is served by PostgREST to fault_guest (SELECT)',
        ),
      ),
    );
    // Listing the view in exposed_relations was enough, until the gate
    // looked at what the view does.
    const listed = 'exposed_relations: [fault_a.ledger_view]';
    expect(
      () => project('fault_a', listed).artifacts(snapshot),
      refused(
        contains(
          "definer_view:fault_a.ledger_view: fault_a.ledger_view runs with its owner's rights",
        ),
      ),
    );
    final waived = project('fault_a', '''
$listed
security_waivers:
  definer_view:fault_a.ledger_view: {reason: Planted fault., review: GO-NO-GO-A}
''');
    expect(waived.artifacts(snapshot), contains(waived.rpcArtifact));
  });

  test(
    '(b) a SECURITY DEFINER routine that searches public is refused',
    () async {
      await plant('fault_b', r'''
      grant usage, create on schema fault_b to fault_owner;
      create function fault_b.transfer() returns jsonb language sql security definer
        set search_path = public as $$ select '{"ok":true}'::jsonb $$;
      alter function fault_b.transfer() owner to fault_owner;
      create function fault_b.transfer_by_postgres() returns jsonb language sql
        security definer set search_path = public as $$ select '{"ok":true}'::jsonb $$;
    ''');
      // The audit that once missed it, now that it reads what search_path says.
      final audit = await PostgresPrivilegeAudit(db)
          .unsafeDefinerSearchPaths(['fault_b'], roles: ['fault_guest']);
      expect(audit.keys, [
        'fault_b.transfer()',
        'fault_b.transfer_by_postgres()',
      ]);
      expect(
        audit['fault_b.transfer()'],
        contains(contains('its search_path includes public')),
      );

      final snapshot = await project('fault_b').readLive(url);
      expect(
        () => project('fault_b').artifacts(snapshot),
        refused(
          allOf([
            contains(
              'search_path:fault_b.transfer(): fault_b.transfer() is SECURITY '
              'DEFINER and its search_path includes public',
            ),
            contains('\n  public_definer:fault_b.transfer(): '),
            contains('\n  search_path:fault_b.transfer_by_postgres(): '),
            contains('\n  superuser_definer:fault_b.transfer_by_postgres(): '),
            contains('\n  public_definer:fault_b.transfer_by_postgres(): '),
          ]),
        ),
      );

      // The fix is in SQL.
      await sql('''
      drop function fault_b.transfer_by_postgres();
      alter function fault_b.transfer() set search_path = pg_catalog, pg_temp;
      revoke execute on function fault_b.transfer() from public;
      grant execute on function fault_b.transfer() to fault_guest;
    ''');
      final fixed = await project('fault_b').readLive(url);
      expect(project('fault_b').artifacts(fixed), isNotEmpty);
    },
  );

  test('(c) a bigint inside a composite result is refused', () async {
    await plant('fault_c', r'''
      create type fault_c.amount as (value bigint, currency text);
      create function fault_c.balance() returns fault_c.amount language sql
        as $$ select row(9007199254740993, 'EUR')::fault_c.amount $$;
      create function fault_c.balances() returns table (account int, amount fault_c.amount)
        language sql as $$ select 1, row(9007199254740993, 'EUR')::fault_c.amount $$;
      revoke execute on function fault_c.balances() from public;
    ''');
    final snapshot = await project('fault_c').readLive(url);
    expect(
      () => project('fault_c').artifacts(snapshot),
      refused(
        'schema Amount/properties/value needs safe integer bounds or a string '
        'type with strictNumbers',
      ),
    );
    // Only turning strict numbers off lets it through.
    expect(
      project('fault_c', 'strict_numbers: false').artifacts(snapshot),
      isNotEmpty,
    );

    // The same type as a column of RETURNS TABLE.
    await sql('''
      revoke execute on function fault_c.balance() from public;
      grant execute on function fault_c.balances() to public;
    ''');
    expect(
      () => project('fault_c').readLive(url),
      refused(
        contains('Unsupported SQL type fault_c.amount in balances.amount'),
      ),
    );
  });

  test('(d) an expired coverage waiver is refused, even without review '
      'metadata required', () async {
    await plant('fault_d', r'''
      create function fault_d.status() returns jsonb language sql
        as $$ select '{"ok":true}'::jsonb $$;
    ''');
    final snapshot = await project('fault_d').readLive(url);
    String day(DateTime value) => value.toIso8601String().split('T').first;
    Future<bool> covered(String expires, [String extra = '']) async {
      final target = project('fault_d', extra);
      final gaps = contractGaps(snapshot, target.optionsFor(snapshot));
      expect(gaps, isNotEmpty);
      await target
          .file('gaps.json')
          .writeAsString(
            jsonEncode({
              'aspects': ['input', 'output', 'errors', 'traits', 'scenarios'],
              'gaps': {
                for (final MapEntry(key: operation, value: aspects)
                    in gaps.entries)
                  operation: {
                    for (final MapEntry(key: aspect, value: gap)
                        in aspects.entries)
                      aspect: {
                        'gap': gap,
                        'reason': 'Planted fault.',
                        'expires': expires,
                      },
                  },
              },
            }),
          );
      return target.checkCoverage(snapshot, update: false);
    }

    final now = DateTime.now().toUtc();
    final yesterday = day(now.subtract(const Duration(days: 1)));
    expect(await covered(yesterday), isFalse);
    expect(await covered(day(now)), isTrue);
    // Turning review metadata off once turned the expiry check off too.
    expect(await covered(yesterday, 'require_waiver_review: false'), isFalse);
  });

  test('(e) renaming an enum label that callers send is refused', () async {
    await plant('fault_e', r'''
      create type fault_e.phase as enum ('open', 'closed');
      create function fault_e.set_phase(p fault_e.phase) returns jsonb language sql
        as $$ select jsonb_build_object('phase', p) $$;
    ''');
    final target = project('fault_e');
    final before = await target.readLive(url);
    await sql("alter type fault_e.phase rename value 'closed' to 'shut'");
    final after = await target.readLive(url);
    final renamed = contractCompatibility(
      before,
      after,
      target.optionsFor(after),
    );
    expect(renamed.map((issue) => '$issue'), [
      'set_phase: request argument p no longer accepts enum value "closed"',
    ]);
    expect(await target.checkCompatibility('main', renamed), isFalse);

    final accepted = project('fault_e', 'accepted_breaks: breaks.json');
    await accepted
        .file('breaks.json')
        .writeAsString(
          jsonEncode({
            'base': 'main',
            'breaks': [
              {
                'fingerprint': renamed.single.fingerprint,
                'reason': 'Planted fault.',
                'review': 'GO-NO-GO-E',
              },
            ],
          }),
        );
    expect(await accepted.checkCompatibility('main', renamed), isTrue);

    // Accepting one more value is no break.
    await sql("alter type fault_e.phase add value 'held'");
    expect(
      contractCompatibility(
        after,
        await target.readLive(url),
        target.optionsFor(after),
      ),
      isEmpty,
    );
  });

  test('(f) a harness that cannot tell which database PostgREST serves is '
      'refused', () async {
    await plant('fault_f', r'''
      create table fault_f.flags (id int primary key);
      create function fault_f.status() returns jsonb language sql
        as $$ select '{"ok":true}'::jsonb $$;
    ''');
    final target = project('fault_f');
    final saved = target.file(target.snapshot);
    await saved.parent.create(recursive: true);
    await saved.writeAsString(encodeSnapshot(await target.readLive(url)));
    Future<void> open({
      PostgrestTargetHandshake<String>? handshake,
      bool allowUnverifiedTarget = false,
    }) async {
      final harness = await PostgrestTestHarness.open<String>(
        // Nothing listens here, so nothing could prove which database it is.
        baseUrl: Uri.parse('http://127.0.0.1:9/'),
        jwt: PostgrestJwt.hs256('a' * 32),
        claims: (actor) => {'role': actor},
        databaseUrl: url,
        project: target,
        stateSchemas: const ['fault_f'],
        targetHandshake: handshake,
        allowUnverifiedTarget: allowUnverifiedTarget,
      );
      await harness.close();
    }

    await expectLater(
      open(),
      throwsA(
        isA<ArgumentError>().having(
          (error) => error.name,
          'name',
          'targetHandshake',
        ),
      ),
    );
    await expectLater(
      open(handshake: (session, driver, challenge) async => 'another database'),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('PostgREST did not return the challenge'),
        ),
      ),
    );
    // The opt-out, for a stub server, says what it gives up.
    await open(allowUnverifiedTarget: true);
  });
}
