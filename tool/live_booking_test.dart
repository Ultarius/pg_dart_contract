import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:pg_dart_contract/postgres.dart';
import 'package:pg_dart_contract/postgrest_testing.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

const _options = ContractOptions(
  schema: 'booking_api',
  callerRole: 'booking_member',
  errors: ErrorOptions(
    enumName: 'BookingError',
    infrastructure: {
      '42501': {403},
    },
  ),
);

const _declarations = {
  'actors': ['member', 'viewer'],
  'responses': {'book_slot': 'Booking', 'quote_slot': 'Quote'},
  'schemas': {
    'Booking': {
      'type': 'object',
      'additionalProperties': false,
      'required': ['reference', 'total'],
      'properties': {
        'reference': {'type': 'string', 'format': 'uuid'},
        'total': {'type': 'string'},
      },
    },
    'Quote': {
      'type': ['object', 'null'],
      'additionalProperties': false,
      'required': ['amount', 'preview'],
      'properties': {
        'amount': {'type': 'string'},
        'preview': {'type': 'string', 'format': 'uuid'},
      },
    },
  },
  'errors': {
    'slot_missing': {'status': 404},
    'slot_taken': {'status': 409},
    'stale_preview': {'status': 409},
  },
  'operationErrors': {
    'book_slot': ['slot_missing', 'slot_taken', 'stale_preview'],
  },
  'traits': {
    'book_slot': {
      'roles': ['member'],
      'idempotent': true,
      'confirms': {'token': 'p_preview', 'error': 'stale_preview'},
    },
  },
};

enum _Actor { member, viewer }

String _requiredEnvironment(String name) =>
    Platform.environment[name] ??
    (throw StateError(
      'Run the live fixture with dart run tool/check_live.dart',
    ));

void main() {
  final origin = Uri.parse(_requiredEnvironment('CONTRACT_TEST_POSTGREST'));
  final address = Uri.parse(
    'postgres://${_requiredEnvironment('CONTRACT_TEST_POSTGRES')}',
  );
  final jwtSecret = _requiredEnvironment('CONTRACT_TEST_JWT_SECRET');
  final databaseUrl = address.replace(
    scheme: 'postgresql',
    path: '/notes',
    userInfo:
        'postgres:${Uri.encodeComponent(_requiredEnvironment('CONTRACT_TEST_DB_PASSWORD'))}',
    queryParameters: {'sslmode': 'disable'},
  );
  final endpoint = pg.Endpoint(
    host: address.host,
    port: address.port,
    database: 'notes',
    username: 'postgres',
    password: _requiredEnvironment('CONTRACT_TEST_DB_PASSWORD'),
  );
  Future<pg.Connection> connect() => pg.Connection.open(
    endpoint,
    settings: const pg.ConnectionSettings(
      sslMode: pg.SslMode.disable,
      queryTimeout: Duration(seconds: 15),
    ),
  );

  late pg.Connection db;
  late Map<String, dynamic> snapshot;
  late ContractProject project;
  DbContract? validator;
  final liveCoverage = <String>{};

  setUpAll(() async {
    db = await connect();
    addTearDown(db.close);
    await PostgresTestSession(db).requireDisposable();
    final catalog = await db.execute(catalogSnapshotSql(_options));
    snapshot = mergeSnapshot([
      catalog.single.single as Map<String, dynamic>,
      _declarations,
    ]);
    validator = DbContract.fromJson(encodeSnapshot(snapshot), _options);
    final directory = await Directory.systemTemp.createTemp(
      'booking-contract-',
    );
    addTearDown(() => directory.delete(recursive: true));
    project = ContractProject.parse('''
name: booking_api
api_schema: booking_api
caller_role: booking_member
options:
  errors:
    infrastructure:
      '42501': [403]
''', configPath: '${directory.path}/pg_dart_contract.yaml').single;
    final saved = project.file(project.snapshot);
    await saved.parent.create(recursive: true);
    await saved.writeAsString(encodeSnapshot(snapshot));
  });

  tearDownAll(() {
    if (validator case final contract?) {
      expect(
        contract.unexercised(liveCoverage),
        isEmpty,
        reason: 'Every response and application error must come from the live service.',
      );
    }
  });

  ContractTransport transport() {
    final client = ContractTransport(
      validator!,
      http.Client(),
      origin: origin,
      requireProfile: true,
    );
    addTearDown(() {
      try {
        client.verify();
        liveCoverage.addAll(client.exercised);
      } finally {
        client.close();
      }
    });
    return client;
  }

  Future<PostgrestTestHarness<_Actor>> openHarness(
    String tenant, {
    Uri? database,
    PostgrestTargetHandshake<_Actor>? targetHandshake,
    ContractCoverage? coverage,
  }) => PostgrestTestHarness.open(
    project: project,
    baseUrl: origin,
    databaseUrl: (database ?? databaseUrl).toString(),
    jwt: PostgrestJwt.hs256(jwtSecret),
    claims: (actor) => {'role': 'booking_${actor.name}', 'tenant_id': tenant},
    targetHandshake: targetHandshake,
    coverage: coverage,
  );

  PostgrestTargetHandshake<_Actor> bookingHandshake(String tenant) =>
      (session, driver, challenge) async {
        final marker = await session.insert('booking_data.slots', {
          'tenant_id': tenant,
          'preview_token': challenge,
          'price': '19.99',
        });
        try {
          final token = await driver.credentials(_Actor.member);
          final result = await driver.rawCall(token, 'quote_slot', {
            'p_slot': marker['id'],
          });
          if (result case (
            status: 200,
            body: {'preview': final String nonce},
          )) {
            return nonce;
          }
          return null;
        } finally {
          await session.db.execute(
            r'delete from booking_data.slots where id = $1::uuid',
            parameters: [marker['id']],
          );
        }
      };

  test(
    'JWT roles, retries, and stale previews preserve fixture-scoped state',
    () async {
      final tenant = await _newId(db);
      final client = transport();
      final token = _token(jwtSecret, _Actor.member, tenant);
      final driver = _BookingDriver(client, db, origin, jwtSecret, tenant);
      for (final check in behaviourChecks(
        snapshot,
        _options,
        actors: _Actor.values,
        named: (actor) => actor.name,
        driver: driver,
        fixtures: {
          'book_slot': BehaviourFixture(
            () async {
              final slot = await _seedSlot(db, tenant);
              return {
                'p_slot': slot,
                'p_request': await _newId(db),
                'p_preview': await _preview(client, origin, token, slot),
              };
            },
            outdate: (input) async {
              await db.execute(
                pg.Sql.named('''
                update booking_data.slots set price = price + 0.01, preview_token = gen_random_uuid()
                where id = @slot::uuid
              '''),
                parameters: {'slot': input['p_slot']},
              );
            },
          ),
        },
      )) {
        await check.run();
      }
    },
  );

  test(
    'RLS hides foreign slots and prevents a cross-tenant reservation',
    () async {
      final tenantA = await _newId(db);
      final tenantB = await _newId(db);
      final slotA = await _seedSlot(db, tenantA);
      final slotB = await _seedSlot(db, tenantB);
      final tokenA = _token(jwtSecret, _Actor.member, tenantA);
      final tokenB = _token(jwtSecret, _Actor.member, tenantB);
      final client = transport();

      final previewA = await _preview(client, origin, tokenA, slotA);
      await _preview(client, origin, tokenB, slotB);
      final hidden = await _post(client, origin, 'quote_slot', tokenB, {
        'p_slot': slotA,
      });
      expect(hidden.statusCode, 200);
      expect(_body(hidden), isNull);

      final before = await _state(db, slotA);
      final denied = await _post(client, origin, 'book_slot', tokenB, {
        'p_slot': slotA,
        'p_request': await _newId(db),
        'p_preview': previewA,
      });
      expect(denied.statusCode, 404);
      expect(_body(denied), containsPair('hint', 'slot_missing'));
      expect(await _state(db, slotA), before);
    },
  );

  test('two blocked PostgREST sessions produce one booking and one exact outbox event', () async {
    final tenant = await _newId(db);
    final slot = await _seedSlot(db, tenant);
    final requestIds = [await _newId(db), await _newId(db)];
    final harness = await openHarness(
      tenant,
      targetHandshake: bookingHandshake(tenant),
    );
    addTearDown(() async {
      liveCoverage.addAll(harness.coverage.exercised);
      await harness.close();
    });
    expect(harness.coverage.exercised, isEmpty);
    final slots = await harness.session.rows(
      'booking_data.slots',
      where: {'tenant_id': tenant},
    );
    expect(slots.map((row) => row['id']), [slot]);
    final preview = await harness.rpc(_Actor.member, 'quote_slot', {
      'p_slot': slot,
    }, (body) => (body as Map)['preview'] as String);
    final responses = await harness.raceOnRow(
      'booking_data.slots',
      {'id': slot},
      queryContains: 'book_slot',
      calls: [
        for (final requestId in requestIds)
          () => harness.call(_Actor.member, 'book_slot', {
            'p_slot': slot,
            'p_request': requestId,
            'p_preview': preview,
          }),
      ],
    );
    expect(
      responses.map((response) => response.status),
      unorderedEquals([200, 409]),
    );
    final winner = responses.indexWhere((response) => response.status == 200);
    final book = responses[winner].body as Map<String, dynamic>;
    expect(book['total'], '20.01');
    expect(responses[1 - winner].body, containsPair('hint', 'slot_taken'));
    expect(await _state(db, slot), {
      'slot': {'price': '19.99', 'closed': false, 'preview': preview},
      'reservations': [
        {
          'id': book['reference'],
          'request': requestIds[winner],
          'total': '20.01',
        },
      ],
      'outbox': [
        {
          'reservation': book['reference'],
          'event': 'reservation_created',
          'total': '20.01',
        },
      ],
    });
  });

  test('a duplicate request held at a table lock books once', () async {
    final tenant = await _newId(db);
    final slot = await _seedSlot(db, tenant);
    final request = await _newId(db);
    final harness = await openHarness(
      tenant,
      targetHandshake: bookingHandshake(tenant),
    );
    addTearDown(() async {
      liveCoverage.addAll(harness.coverage.exercised);
      await harness.close();
    });
    final preview = await harness.rpc(_Actor.member, 'quote_slot', {
      'p_slot': slot,
    }, (body) => (body as Map)['preview'] as String);
    Future<CallResult> book() => harness.call(_Actor.member, 'book_slot', {
      'p_slot': slot,
      'p_request': request,
      'p_preview': preview,
    });
    // The first call waits at the reservations lock while it holds the slot,
    // and the second waits behind it. Both count before the lock goes.
    final responses = await harness.raceOnTables(
      ['booking_data.reservations'],
      calls: [book, book],
      queryContains: 'book_slot',
    );
    expect(responses.map((response) => response.status), [200, 200]);
    expect(responses[0].body, responses[1].body);
    final state = await _state(db, slot) as Map;
    expect(state['reservations'], [
      {
        'id': (responses[0].body as Map)['reference'],
        'request': request,
        'total': '20.01',
      },
    ]);
    expect(state['outbox'], hasLength(1));
  });

  test('harness refuses an unmarked database before the handshake', () async {
    await expectLater(
      openHarness(
        await _newId(db),
        database: databaseUrl.replace(path: '/postgres'),
        targetHandshake: (_, _, _) async => fail('The handshake must not run'),
      ),
      throwsStateError,
    );
  });

  test(
    'harness refuses a different marked database on the same server',
    () async {
      final coverage = ContractCoverage();
      final tenant = await _newId(db);
      await expectLater(
        openHarness(
          tenant,
          database: databaseUrl.replace(path: '/notes_other'),
          coverage: coverage,
          targetHandshake: bookingHandshake(tenant),
        ),
        throwsA(
          isStateError.having(
            (error) => error.message,
            'message',
            contains('challenge'),
          ),
        ),
      );
      expect(coverage.exercised, isEmpty);
    },
  );

  test('PostgreSQL rejects a negative price and leaves no row', () async {
    final tenant = await _newId(db);
    await expectLater(
      db.execute(
        pg.Sql.named('''
        insert into booking_data.slots (tenant_id, price) values (@tenant::uuid, -0.01)
      '''),
        parameters: {'tenant': tenant},
      ),
      throwsA(
        isA<pg.ServerException>()
            .having((error) => error.code, 'SQLSTATE', '23514')
            .having(
              (error) => error.constraintName,
              'constraint',
              'slot_price_nonnegative',
            ),
      ),
    );
    final rows = await db.execute(
      pg.Sql.named('''
      select id from booking_data.slots where tenant_id = @tenant::uuid
    '''),
      parameters: {'tenant': tenant},
    );
    expect(rows, isEmpty);
  });

  test('the internal worker expires only the selected tenant at the supplied cutoff', () async {
    final tenant = await _newId(db);
    final otherTenant = await _newId(db);
    final now = DateTime.utc(2040, 4, 17, 12);
    final due = await _seedSlot(db, tenant, expires: now);
    final future = await _seedSlot(
      db,
      tenant,
      expires: now.add(const Duration(seconds: 1)),
    );
    final other = await _seedSlot(db, otherTenant, expires: now);
    Future<Object?> run() async => (await db.execute(
      pg.Sql.named(
        'select booking_data.expire_slots(@tenant::uuid, @now::timestamptz)',
      ),
      parameters: {'tenant': tenant, 'now': now},
    )).single.single;

    expect(await run(), 1);
    expect(await run(), 0);
    final rows = await db.execute(
      pg.Sql.named('''
      select id::text, closed from booking_data.slots
      where id in (@due::uuid, @future::uuid, @other::uuid)
    '''),
      parameters: {'due': due, 'future': future, 'other': other},
    );
    expect(
      {for (final row in rows) row[0]: row[1]},
      {due: true, future: false, other: false},
    );
  });
}

final class _BookingDriver implements BehaviourDriver<_Actor> {
  _BookingDriver(this.client, this.db, this.origin, this.secret, this.tenant);

  final ContractTransport client;
  final pg.Connection db;
  final Uri origin;
  final String secret;
  final String tenant;

  @override
  Future<String> credentials(_Actor actor) async =>
      _token(secret, actor, tenant);

  @override
  Future<CallResult> call(
    String? credentials,
    String rpc,
    Map<String, dynamic> body,
  ) async {
    final response = await _post(client, origin, rpc, credentials!, body);
    return (status: response.statusCode, body: _body(response));
  }

  @override
  Future<Object?> state(String operation, Map<String, dynamic> input) =>
      _state(db, input['p_slot'] as String);
}

String _token(String secret, _Actor actor, String tenant) {
  String part(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');
  final header = part(utf8.encode(jsonEncode({'alg': 'HS256', 'typ': 'JWT'})));
  final claims = part(
    utf8.encode(
      jsonEncode({
        'role': 'booking_${actor.name}',
        'tenant_id': tenant,
        'exp':
            DateTime.now()
                .add(const Duration(minutes: 5))
                .millisecondsSinceEpoch ~/
            1000,
      }),
    ),
  );
  final signed = '$header.$claims';
  final signature = Hmac(
    sha256,
    utf8.encode(secret),
  ).convert(utf8.encode(signed));
  return '$signed.${part(signature.bytes)}';
}

Future<http.Response> _post(
  http.Client client,
  Uri origin,
  String rpc,
  String token,
  Map<String, dynamic> body,
) => client
    .post(
      origin.resolve('/rpc/$rpc'),
      headers: {
        'Authorization': 'Bearer $token',
        'Content-Profile': 'booking_api',
        'Content-Type': 'application/json',
      },
      body: jsonEncode(body),
    )
    .timeout(const Duration(seconds: 15));

Object? _body(http.Response response) => response.bodyBytes.isEmpty
    ? null
    : jsonDecode(utf8.decode(response.bodyBytes));

Future<String> _preview(
  http.Client client,
  Uri origin,
  String token,
  String slot,
) async {
  final quote = await _post(client, origin, 'quote_slot', token, {
    'p_slot': slot,
  });
  expect(quote.statusCode, 200);
  final body = _body(quote) as Map<String, dynamic>;
  expect(body['amount'], '19.99');
  return body['preview'] as String;
}

Future<String> _newId(pg.Session db) async =>
    (await db.execute('select gen_random_uuid()::text')).single.single
        as String;

Future<String> _seedSlot(
  pg.Session db,
  String tenant, {
  DateTime? expires,
}) async =>
    (await db.execute(
          pg.Sql.named('''
      insert into booking_data.slots (tenant_id, price, expires_at)
        values (@tenant::uuid, 19.99, @expires::timestamptz) returning id::text
    '''),
          parameters: {'tenant': tenant, 'expires': expires},
        )).single.single
        as String;

Future<Object?> _state(pg.Session db, String slot) async => (await db.execute(
  pg.Sql.named('''
  select jsonb_build_object(
    'slot', (select jsonb_build_object('price', price::text, 'closed', closed, 'preview', preview_token)
      from booking_data.slots where id = @slot::uuid),
    'reservations', coalesce((select jsonb_agg(jsonb_build_object(
      'id', id, 'request', request_id, 'total', total::text) order by id)
      from booking_data.reservations where slot_id = @slot::uuid), '[]'::jsonb),
    'outbox', coalesce((select jsonb_agg(jsonb_build_object(
      'reservation', o.reservation_id, 'event', o.event, 'total', o.total::text) order by o.reservation_id)
      from booking_data.outbox o join booking_data.reservations r on r.id = o.reservation_id
      where r.slot_id = @slot::uuid), '[]'::jsonb))
'''),
  parameters: {'slot': slot},
)).single.single;
