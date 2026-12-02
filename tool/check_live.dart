// Generates code for the notes fixture from a real PostgreSQL catalog, calls the generated
// RPCs over PostgREST, and checks every response against the same contract:
//
//   dart run tool/check_live.dart [--engine=docker|kiri|podman]
//
// The stack is removed afterwards, also after a failure.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:pg_dart_contract/pg_dart_contract.dart';

const _options = ContractOptions(
  schema: 'notes_api',
  callerRole: 'notes_guest',
  rpcClass: 'NotesRpc',
);

final _root = File.fromUri(Platform.script).parent.parent;

Future<void> main(List<String> args) async {
  var engine = 'docker';
  for (final arg in args) {
    if (!RegExp(r'^--engine=(docker|kiri|podman)$').hasMatch(arg)) {
      stderr.writeln(
        'Usage: dart run tool/check_live.dart [--engine=docker|kiri|podman]',
      );
      exitCode = 64;
      return;
    }
    engine = arg.substring('--engine='.length);
  }
  final stack = _Stack(engine);
  final temp = await Directory.systemTemp.createTemp('contract-live-');
  try {
    await _check(stack, temp);
  } on FormatException catch (error) {
    stderr.writeln(error.message);
    exitCode = 1;
  } on StateError catch (error) {
    stderr.writeln(error.message);
    exitCode = 1;
  } on ProcessException catch (error) {
    stderr.writeln('Could not start ${error.executable}: ${error.message}');
    exitCode = 1;
  } finally {
    await stack.remove();
    await temp.delete(recursive: true);
  }
}

Future<void> _check(_Stack stack, Directory temp) async {
  await stack.compose(['up', '-d', '--wait', 'db']);
  await stack.sql(
    'postgres',
    "create role authenticator login noinherit password '${stack.apiPassword}'",
  );
  await stack.sql('postgres', 'create database notes');
  await stack.sql('notes', await _fixture('setup.sql'));

  final metadata = _json(
    await stack.sql('notes', catalogSnapshotSql(_options)),
  );
  final snapshot = mergeSnapshot([
    metadata,
    _json(await _fixture('responses.json')),
  ]);
  _checkCatalog(metadata);
  final generated = generateDartContract(snapshot, _options);
  if (RegExp('private_?note', caseSensitive: false).hasMatch(generated)) {
    throw StateError('The generated API exposed an ungranted RPC.');
  }

  final deskContract = await _checkAdapters(stack);
  await stack.sql('notes', await _fixture('setup.sql', 'booking'));
  await stack.compose(['up', '-d', '--wait', 'api']);
  final address = await stack.compose(['port', 'api', '3000']);
  await _checkDispatcherHttp(address, deskContract);
  final probe = File('${temp.path}/probe.dart');
  await probe.writeAsString(
    "import 'dart:io';\nimport 'dart:convert';\n$generated\n${await _fixture('live_probe.txt')}\n",
  );
  final result = await Process.run(Platform.resolvedExecutable, [
    probe.path,
    'http://$address',
  ]);
  if (result.exitCode != 0) {
    throw StateError('${result.stderr}${result.stdout}');
  }

  // The same calls, with the response type of each.
  final typed = File('${temp.path}/typed_probe.dart');
  const typedOptions = ContractOptions(
    schema: 'notes_api',
    callerRole: 'notes_guest',
    rpcClass: 'NotesRpc',
    typedCalls: true,
  );
  await typed.writeAsString(
    "import 'dart:io';\nimport 'dart:convert';\n${generateDartContract(snapshot, typedOptions)}\n${await _fixture('typed_probe.txt')}\n",
  );
  final typedResult = await Process.run(Platform.resolvedExecutable, [
    typed.path,
    'http://$address',
  ]);
  if (typedResult.exitCode != 0) {
    throw StateError('${typedResult.stderr}${typedResult.stdout}');
  }

  final calls = (jsonDecode(result.stdout as String) as List)
      .cast<Map<String, dynamic>>();
  final contract = DbContract.fromJson(encodeSnapshot(snapshot), _options);
  contract.validateRequest(
    'note_image',
    contract.queryArguments('note_image', {'p_id': '7', 'p_digest': '12'}),
  );
  final exercised = <String>{};
  for (final call in calls) {
    final rpc = call['rpc'] as String;
    final request = call['request'] as Map<String, dynamic>;
    contract.validateRequest(rpc, request);
    if (contract.validateResponse(rpc, request, call['response'])
        case final String name) {
      exercised.add(name);
    }
  }
  final missed = contract.declaredResponses.difference(exercised);
  if (missed.isNotEmpty) {
    throw StateError(
      'No live response was validated for ${missed.join(', ')}.',
    );
  }
  stdout.writeln(
    'Generated and validated ${calls.length} calls across ${exercised.length} live RPCs.',
  );
  await stack.checkBooking(address);
}

Future<void> _checkFailureSites(_Stack stack, String database) async {
  const function = 'desk_private.fail';
  final sites = readFailureSites(
    await stack.sql(database, failureSitesSql(function)),
  );
  if ('$sites' !=
      '[desk_private.refuse line 3: closed_day, desk_private.refuse line 7: room_taken]') {
    throw StateError('Other failure sites were read: $sites');
  }
  Future<String> definition() => stack.sql(
    database,
    "select pg_get_functiondef('$function'::regproc), proacl, oid from pg_proc where oid = '$function'::regproc",
  );
  // A refusal as PostgREST would answer it.
  Future<Map<String, dynamic>> refusal(bool second) async => _json(
    await stack.sql(database, '''
create temp table answer (body jsonb);
do \$body\$
declare hint text; detail text; message text; state text;
begin
  perform desk_private.refuse($second);
exception when others then
  get stacked diagnostics hint = pg_exception_hint, detail = pg_exception_detail, message = message_text, state = returned_sqlstate;
  insert into answer values (jsonb_build_object('code', state, 'hint', hint, 'details', detail, 'message', message));
end \$body\$;
select body from answer;
'''),
  );
  final before = await definition();
  await stack.sql(database, traceFailuresSql(function));
  await stack.sql(database, traceFailuresSql(function));
  for (final (second, site) in [(false, sites.first), (true, sites.last)]) {
    final body = await refusal(second);
    if (failureSiteOf(body, function) != '${site.function} line ${site.line}' ||
        body['hint'] != site.error ||
        body['code'] != 'PT409') {
      throw StateError('A traced refusal answered $body');
    }
  }
  await stack.sql(database, traceFailuresSql(function, on: false));
  await stack.sql(database, traceFailuresSql(function, on: false));
  if (await definition() != before ||
      failureSiteOf(await refusal(true), function) != null) {
    throw StateError('The trace was not taken back.');
  }
}

/// A database that publishes its actions in a table and through a function.
Future<DbContract> _checkAdapters(_Stack stack) async {
  const database = 'notes';
  await stack.sql(database, await _fixture('setup.sql', 'desk'));
  await stack.sql(database, 'grant desk_visitor to notes_guest');
  final options = ContractOptions.fromJson(
    _json(await _fixture('options.json', 'desk')),
  );
  final snapshot = mergeSnapshot([
    _json(await stack.sql(database, catalogSnapshotSql(options))),
    _json(
      await stack.sql(
        database,
        actionSnapshotSql(
          const ActionSource.table(
            'desk_private.writes',
            errors: 'errors',
            traits: 'traits',
          ),
        ),
      ),
    ),
    _json(await stack.sql(database, errorSnapshotSql('desk_private.errors'))),
    _json(
      await stack.sql(
        database,
        actionSnapshotSql(
          const ActionSource.function(
            'desk_private.question_schema',
            relation: 'desk_private.questions',
            key: 'name',
          ),
          section: 'questions',
        ),
      ),
    ),
  ]);
  final expected = _json(await _fixture('snapshot.json', 'desk'));
  final responses = _json(await _fixture('responses.json', 'desk'));
  for (final section in ['actions', 'errors', 'questions']) {
    if (encodeSnapshot({'value': snapshot[section]}) !=
        encodeSnapshot({'value': expected[section]})) {
      throw StateError(
        'The adapter read other $section:\n${encodeSnapshot({'value': snapshot[section]})}',
      );
    }
  }
  if (generateDartContract({...snapshot, ...responses}, options) !=
      generateDartContract({...expected, ...responses}, options)) {
    throw StateError('The live desk generates other code than its fixture.');
  }
  await _checkFailureSites(stack, database);
  final published = [
    for (final sql in [
      scenarioSnapshotSql(
        fixtures: 'desk_private.fixtures',
        failures: 'desk_private.failures',
      ),
      nodeSnapshotSql('desk_private.nodes'),
    ])
      encodeSnapshot(_json(await stack.sql(database, sql))),
  ];
  for (final (read, wanted) in [
    (
      published.first,
      {
        'scenarios': {
          'fixtures': {
            'booking': {
              'operation': 'act.book_room',
              'input': {'guests': 1, 'room': null},
              'outputs': {
                'id': {
                  'table': 'desk_private.bookings',
                  'where': {
                    'room': {r'$input': 'room'},
                  },
                  'column': 'id',
                },
              },
              'stored': {
                'desk_private.bookings': [
                  {'note': null},
                ],
              },
            },
            'closing': {'operation': 'act.close_desk', 'input': {}},
          },
          'failures': {
            'act.book_room!room_taken': {
              'after': ['booking'],
            },
            'act.book_room!sign_in#guest': {
              'actor': 'visitor',
              'input': {'guests': 2},
            },
          },
        },
      },
    ),
    (
      published.last,
      {
        'nodes': {'text': 'TextNode'},
        'schemas': {
          'TextNode': {'type': 'object'},
        },
      },
    ),
  ]) {
    if (read != encodeSnapshot(_json(jsonEncode(wanted)))) {
      throw StateError('The adapter read other scenarios or nodes:\n$read');
    }
  }
  for (final (source, roles) in [
    (
      const RoleSource.check('desk_private.accounts', 'role'),
      '["guest", "it\'s", "keeper"]',
    ),
    (const RoleSource.check('desk_private.accounts', 'code'), '["a", "b"]'),
    (const RoleSource.check('desk_private.accounts', 'single'), '["staff"]'),
    (
      const RoleSource.check('desk_private.accounts', 'kind'),
      '["guest", "keeper"]',
    ),
    (const RoleSource.check('desk_private.accounts', 'restored'), '["a", "b"]'),
    (const RoleSource.check('desk_private.accounts', 'narrowed'), '["b"]'),
    for (final column in ['level', 'shift', 'negated', 'partly', 'unchecked'])
      (RoleSource.check('desk_private.accounts', column), 'unsupported'),
    (const RoleSource.check('desk_private.writes', 'action'), 'null'),
    (const RoleSource.enumType('desk_private.staff'), '["guest", "keeper"]'),
    (
      const RoleSource.table('desk_private.questions', 'name'),
      '["close_desk", "free_rooms"]',
    ),
  ]) {
    final read = (await stack.sql(database, roleSnapshotSql(source))).trim();
    final matches = roles == 'unsupported'
        ? read.startsWith('{"databaseRoles": {"unsupported": ["CHECK (')
        : read == '{"databaseRoles": $roles}';
    if (!matches) {
      throw StateError('Roles of ${source.relation} ${source.column}: $read');
    }
  }
  final state = stateSnapshotSql(
    ['desk_private'],
    except: ['desk_private.errors', 'desk_private.audit_log'],
  );
  final before = await stack.sql(database, state);
  if (!before.contains('desk_private.writes') ||
      before.contains('desk_private.errors') ||
      before.contains('desk_private.audit_leaf') ||
      before != await stack.sql(database, state)) {
    throw StateError('The state of the desk is not stable: $before');
  }
  await stack.sql(database, 'insert into desk_private.audit_log values (3)');
  if (before != await stack.sql(database, state) ||
      !(await stack.sql(
        database,
        stateSnapshotSql(['desk_private']),
      )).contains('desk_private.audit_leaf')) {
    throw StateError('The audit partition did not inherit its exclusion.');
  }
  await stack.sql(
    database,
    "insert into desk_private.questions values ('new')",
  );
  if (before == await stack.sql(database, state)) {
    throw StateError('A written row did not change the state.');
  }
  await stack.sql(
    database,
    "delete from desk_private.questions where name = 'new'",
  );
  if (before != await stack.sql(database, state)) {
    throw StateError('The same rows have another state.');
  }
  var refused = false;
  try {
    await stack.sql(
      database,
      "insert into desk_private.writes select action || '', schema from desk_private.writes limit 1;\n"
      '${actionSnapshotSql(const ActionSource.table('desk_private.writes'))}',
    );
  } on StateError {
    refused = true;
  }
  if (!refused) throw StateError('An action published twice was accepted.');
  return DbContract.fromJson(
    encodeSnapshot({...snapshot, ...responses}),
    options,
  );
}

Future<void> _checkDispatcherHttp(String address, DbContract contract) async {
  const valid = {
    'version': 'v1',
    'room': '6f1c1d2e-3a4b-4c5d-8e9f-0a1b2c3d4e5f',
    'guests': 2,
    'mood': 'calm',
  };
  final origin = Uri.parse('http://$address');
  final rpc = origin.resolve('/rpc/act');
  final transport = ContractTransport(contract, http.Client(), origin: origin);
  final client = HttpClient();
  try {
    final success = await transport.post(
      rpc,
      headers: {
        'Content-Type': 'application/json',
        'Content-Profile': 'desk_api',
      },
      body: jsonEncode({'p_do': 'book_room', 'p_with': valid}),
    );
    final denied = await transport.post(
      rpc,
      headers: {
        'Content-Type': 'application/json',
        'Content-Profile': 'desk_api',
      },
      body: jsonEncode({'p_do': 'close_desk', 'p_with': <String, Object>{}}),
    );
    transport.verify();
    if (success.statusCode != 200 ||
        denied.statusCode != 401 ||
        _json(denied.body)['code'] != '42501' ||
        transport.exercised.length != 1 ||
        !transport.exercised.contains('act.book_room')) {
      throw StateError(
        'The live dispatcher did not preserve the permission denial or its coverage.',
      );
    }
    for (final (payload, expectedStatus) in [
      (valid, 200),
      ({...valid, 'room': 'invalid'}, 400),
      ({...valid, 'guests': 0}, 400),
      ({...valid}..remove('mood'), 400),
    ]) {
      // Send directly so the database, rather than a Dart preflight, sees each input.
      final request = await client.postUrl(rpc);
      request.headers.contentType = ContentType.json;
      request.headers.set('Content-Profile', 'desk_api');
      request.write(jsonEncode({'p_do': 'book_room', 'p_with': payload}));
      final response = await request.close();
      final body = _json(await utf8.decoder.bind(response).join());
      if (response.statusCode != expectedStatus ||
          (expectedStatus == 400 && body['code'] != 'PT400') ||
          (expectedStatus == 200 && body['guests'] != 2)) {
        throw StateError(
          'Live dispatcher returned ${response.statusCode}: $body',
        );
      }
    }
  } finally {
    transport.close();
    client.close(force: true);
  }
}

/// What only a real catalog can show about the arguments of a function.
void _checkCatalog(Map<String, dynamic> metadata) {
  final rpcs = {
    for (final rpc
        in (metadata['rpcs'] as Map).values.cast<Map<String, dynamic>>())
      rpc['name'] as String: rpc,
  };
  void expect(String rpc, bool condition, String message) {
    if (!condition) throw StateError('$message: ${rpcs[rpc]}');
  }

  List<Map<String, dynamic>> parameters(String rpc) =>
      (rpcs[rpc]!['parameters'] as List).cast<Map<String, dynamic>>();
  expect(
    'note_count',
    parameters('note_count')
            .map((p) => '${p['name']} ${p['required']}')
            .join(', ') ==
        'p_open true, p_max false',
    'The catalog included an OUT parameter or dropped an input default',
  );
  expect(
    'variadic_note',
    parameters('variadic_note').single['variadic'] == true,
    'The catalog did not mark a VARIADIC argument',
  );
  expect(
    'note_image',
    rpcs['note_image']!['mediaType'] == 'image/png' &&
        !rpcs['note_count']!.containsKey('mediaType'),
    'The catalog did not mark the media type function',
  );
}

Map<String, dynamic> _json(String source) =>
    jsonDecode(source) as Map<String, dynamic>;

Future<String> _fixture(String name, [String project = 'notes']) =>
    File('${_root.path}/test/fixtures/$project/$name').readAsString();

final class _Stack {
  _Stack(this.engine);

  final String engine;
  final apiPassword = _password();
  final _dbPassword = _password();
  final _jwtSecret = _password();
  late final _project = 'contract-live-${_password().substring(0, 16)}';
  late final _environment = {
    'CONTRACT_DB_PASSWORD': _dbPassword,
    'CONTRACT_API_PASSWORD': apiPassword,
    'CONTRACT_JWT_SECRET': _jwtSecret,
  };

  static String _password() {
    final random = Random.secure();
    return List.generate(
      32,
      (_) => random.nextInt(16).toRadixString(16),
    ).join();
  }

  Future<String> compose(List<String> args) async {
    final result = await Process.run(
      engine,
      ['compose', '-f', '${_root.path}/compose.yaml', '-p', _project, ...args],
      environment: _environment,
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    if (result.exitCode != 0) {
      throw StateError(
        '$engine compose ${args.first} failed:\n${result.stderr}',
      );
    }
    return (result.stdout as String).trim();
  }

  Future<String> sql(String database, String statements) => compose([
    'exec',
    '-T',
    'db',
    'psql',
    '-X',
    '-q',
    '-A',
    '-t',
    '-v',
    'ON_ERROR_STOP=1',
    '-U',
    'postgres',
    '-d',
    database,
    '-c',
    statements,
  ]);

  Future<void> checkBooking(String address) async {
    final postgres = await compose(['port', 'db', '5432']);
    final result = await Process.run(
      Platform.resolvedExecutable,
      [
        'test',
        '--reporter',
        'expanded',
        '--concurrency=1',
        'tool/live_booking_test.dart',
        'tool/live_postgres_test.dart',
      ],
      workingDirectory: _root.path,
      environment: {
        'CONTRACT_TEST_POSTGREST': 'http://$address',
        'CONTRACT_TEST_POSTGRES': postgres,
        'CONTRACT_TEST_DB_PASSWORD': _dbPassword,
        'CONTRACT_TEST_JWT_SECRET': _jwtSecret,
      },
      stdoutEncoding: utf8,
      stderrEncoding: utf8,
    );
    if (result.exitCode != 0) {
      throw StateError('${result.stdout}${result.stderr}');
    }
    stdout.write(result.stdout);
  }

  Future<void> remove() async {
    try {
      await compose(['down', '--volumes']);
    } on Exception catch (error) {
      stderr.writeln('Could not remove $_project: $error');
    } on StateError catch (error) {
      stderr.writeln('Could not remove $_project: ${error.message}');
    }
  }
}
