import 'dart:convert';
import 'dart:io';

import 'package:pg_dart_contract/pg_dart_contract.dart';

import 'package:pg_dart_contract/project.dart';
import 'package:pg_dart_contract/src/verification_report.dart' show sha256Text;
import 'package:pg_dart_contract/src/waivers.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  setUpAll(() => compileTool('pg_dart_contract'));

  test(
    'coverage files require reviewed waivers before artifacts are written',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'contract-waiver-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final project = ContractProject.parse('''
name: example
api_schema: example
caller_role: visitor
coverage_file: reviewed.json
require_waiver_review: true
''', configPath: '${directory.path}/pg_dart_contract.yaml').single;
      final snapshot = contract({'type': 'string'})
        ..['actors'] = ['anonymous']
        ..['operationErrors'] = {'status': <String>[]};
      final artifacts = project.artifacts(snapshot);
      expect(await project.sync(artifacts, update: true), isFalse);
      expect(await project.file(project.snapshot).exists(), isFalse);
      final gap = contractGaps(snapshot, project.options)['status']!['traits']!;
      final waiver = project.file('reviewed.json');
      Future<void> writeWaiver(Map<String, Object?> review) async {
        await waiver.writeAsString(
          encodeSnapshot({
            'aspects': ['errors', 'input', 'output', 'scenarios', 'traits'],
            'gaps': {
              'status': {
                'traits': {
                  'gap': gap,
                  'reason': 'Covered through the shared login fixture.',
                  ...review,
                },
              },
            },
          }),
        );
      }

      await writeWaiver({});
      expect(await project.sync(artifacts, update: true), isFalse);
      await writeWaiver({'owner': 'test-team', 'expires': '2000-01-01'});
      expect(await project.sync(artifacts, update: true), isFalse);
      for (final invalid in [
        '2026-02-29',
        '2026-2-01',
        '12/31/2099',
        '2099-12-31T00:00:00Z',
        20991231,
        null,
      ]) {
        await writeWaiver({'owner': 'test-team', 'expires': invalid});
        expect(
          await project.sync(artifacts, update: true),
          isFalse,
          reason: 'Rejected expiry $invalid',
        );
      }
      await writeWaiver({'review': 'OPS-83'});
      expect(await project.sync(artifacts, update: true), isTrue);
      expect(await project.sync(artifacts, update: false), isTrue);
      await waiver.writeAsString(
        (await waiver.readAsString()).replaceFirst(gap, 'A stale gap'),
      );
      expect(await project.sync(artifacts, update: true), isFalse);
    },
  );

  test('waivers need review fields unless a project turns that off, and expire either way', () async {
    final directory = await Directory.systemTemp.createTemp('contract-review-');
    addTearDown(() => directory.delete(recursive: true));
    final snapshot = contract({'type': 'string'})
      ..['actors'] = ['anonymous']
      ..['operationErrors'] = {'status': <String>[]};

    Future<bool> syncWith(
      String review, [
      Map<String, Object?> fields = const {},
    ]) async {
      final project = ContractProject.parse('''
name: example
api_schema: example
caller_role: visitor
coverage_file: reviewed.json
$review
''', configPath: '${directory.path}/pg_dart_contract.yaml').single;
      final gap = contractGaps(snapshot, project.options)['status']!['traits']!;
      await project
          .file('reviewed.json')
          .writeAsString(
            encodeSnapshot({
              'aspects': ['errors', 'input', 'output', 'scenarios', 'traits'],
              'gaps': {
                'status': {
                  'traits': {
                    'gap': gap,
                    'reason': 'Covered by the login test.',
                    ...fields,
                  },
                },
              },
            }),
          );
      return project.sync(project.artifacts(snapshot), update: true);
    }

    expect(await syncWith(''), isFalse);
    expect(await syncWith('require_waiver_review: false'), isTrue);
    // A date that someone wrote down still ends the waiver.
    expect(
      await syncWith('require_waiver_review: false', {'expires': '2000-01-01'}),
      isFalse,
    );
    expect(
      await syncWith('require_all_waiver_fields: true', {'owner': 'platform'}),
      isFalse,
    );
    expect(
      await syncWith('require_all_waiver_fields: true', {
        'owner': 'platform',
        'review': 'SEC-12',
        'expires': '2999-12-31',
      }),
      isTrue,
    );
  });

  test('waiver expiry includes the named UTC day across offsets', () {
    const waiver = {'reason': 'Reviewed.', 'expires': '2028-02-29'};
    expect(
      waiverReviewProblem(waiver, DateTime.parse('2028-03-01T09:59:59+10:00')),
      isNull,
    );
    expect(
      waiverReviewProblem(waiver, DateTime.parse('2028-02-29T16:00:00-08:00')),
      'expired on 2028-02-29',
    );
  });

  test(
    'compat requires an exact waiver and rejects expired or obsolete waivers',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'contract-break-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final config = File('${directory.path}/pg_dart_contract.yaml');
      await config.writeAsString('''
name: example
api_schema: example
caller_role: visitor
snapshot: current.json
accepted_breaks: accepted_breaks.json
''');
      Map<String, dynamic> snapshot(List<String> values) =>
          contract({'type': 'string', 'enum': values})
            ..['operationErrors'] = {'status': <String>[]};
      final previous = snapshot(['open']);
      final current = snapshot(['open', 'waitlisted']);
      final baseline = File('${directory.path}/release.json');
      final candidate = File('${directory.path}/current.json');
      await baseline.writeAsString(encodeSnapshot(previous));
      await candidate.writeAsString(encodeSnapshot(current));
      final project = (await ContractProject.load(config.path)).single;
      final issues = contractCompatibility(previous, current, options);
      final issue = issues.single;
      final waiver = File('${directory.path}/accepted_breaks.json');
      Future<void> writeWaivers(List<Map<String, Object?>> breaks) async {
        await waiver.writeAsString(
          encodeSnapshot({'base': 'release.json', 'breaks': breaks}),
        );
      }

      Future<ProcessResult> compat([String? report]) =>
          runTool('pg_dart_contract', [
            'compat',
            '--base',
            'release.json',
            if (report != null) ...['--report', report],
          ], workingDirectory: directory.path);
      Future<Map<String, dynamic>> readReport(String name) async =>
          jsonDecode(await File('${directory.path}/$name').readAsString())
              as Map<String, dynamic>;

      final entry = {
        'fingerprint': issue.fingerprint,
        'reason': 'The released client handles waitlisted.',
        'owner': 'mobile-team',
      };
      await writeWaivers([]);
      expect(await project.checkCompatibility('release.json', issues), isFalse);
      final unapproved = await compat('reports/refused.json');
      expect(unapproved.exitCode, 1);
      expect(unapproved.stderr, contains('fingerprint: ${issue.fingerprint}'));
      final refused = await readReport('reports/refused.json');
      expect(refused['command'], 'compat');
      expect(refused['passed'], isFalse);
      expect(refused['targets'], [
        {
          'name': 'example',
          'base': 'release.json',
          'baselineSha256': sha256Text(await baseline.readAsString()),
          'snapshot': {
            'path': 'current.json',
            'sha256': sha256Text(encodeSnapshot(current)),
          },
          'issues': [
            {'issue': '$issue', 'fingerprint': issue.fingerprint},
          ],
          'waivers': {'compatibility': []},
          'passed': false,
          'problems': [
            'example: $issue',
            '  fingerprint: ${issue.fingerprint}',
          ],
        },
      ]);
      await writeWaivers([
        {...entry, 'operation': issue.operation, 'message': issue.message}
          ..remove('fingerprint'),
      ]);
      await expectLater(
        project.checkCompatibility('release.json', issues),
        throwsFormatException,
      );
      await writeWaivers([
        {...entry, 'expires': '2000-01-01'},
      ]);
      expect(await project.checkCompatibility('release.json', issues), isFalse);
      await writeWaivers([
        {...entry, 'fingerprint': 'v1:${'0' * 64}'},
      ]);
      expect(await project.checkCompatibility('release.json', issues), isFalse);
      await writeWaivers([entry]);
      final result = await compat('reports/waived.json');
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(result.stdout, contains('waived $issue'));
      final waived = await readReport('reports/waived.json');
      expect(waived['passed'], isTrue);
      expect(waived['targets'][0]['waivers'], {
        'compatibility': [entry],
      });
      expect(waived['targets'][0]['problems'], isEmpty);

      final strict = ContractProject.parse(
        '${await config.readAsString()}require_all_waiver_fields: true\n',
        configPath: config.path,
      ).single;
      expect(await strict.checkCompatibility('release.json', issues), isFalse);
      await writeWaivers([
        {...entry, 'review': 'API-214', 'expires': '2999-12-31'},
      ]);
      expect(await strict.checkCompatibility('release.json', issues), isTrue);

      await candidate.writeAsString(
        encodeSnapshot(snapshot(['open', 'waitlisted', 'held'])),
      );
      final expanded = await compat();
      expect(expanded.exitCode, 1);
      expect(expanded.stdout, contains('waived $issue'));
      expect(expanded.stderr, contains('does not accept "held"'));
      expect(expanded.stderr, isNot(contains('does not accept "waitlisted"')));

      expect(await project.checkCompatibility('release.json', []), isFalse);
      await expectLater(
        project.checkCompatibility('different-release.json', issues),
        throwsFormatException,
      );
    },
  );

  test(
    'compat checks targets removed from the current configuration',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'contract-targets-',
      );
      addTearDown(() => directory.delete(recursive: true));
      Future<void> git(List<String> args) async {
        final result = await Process.run(
          'git',
          args,
          workingDirectory: directory.path,
        );
        expect(result.exitCode, 0, reason: '${result.stderr}');
      }

      final config = File('${directory.path}/pg_dart_contract.yaml');
      const current = '''
api_schema: example
caller_role: visitor
targets:
  kept:
    snapshot: kept.json
''';
      await config.writeAsString('''$current  dropped:
    snapshot: dropped.json
''');
      final snapshot = encodeSnapshot(
        contract({'type': 'string'})
          ..['operationErrors'] = {'status': <String>[]},
      );
      await File('${directory.path}/kept.json').writeAsString(snapshot);
      final dropped = File('${directory.path}/dropped.json');
      await dropped.writeAsString(snapshot);
      await git(['init', '-q']);
      await git(['add', '.']);
      await git([
        '-c',
        'user.name=Contract test',
        '-c',
        'user.email=test@example.invalid',
        '-c',
        'commit.gpgsign=false',
        'commit',
        '-qm',
        'Baseline',
      ]);
      await config.writeAsString(current);
      await dropped.delete();
      final result = await runTool('pg_dart_contract', [
        '--target',
        'kept',
        'compat',
        '--base',
        'HEAD',
      ], workingDirectory: directory.path);
      expect(result.exitCode, 1);
      expect(result.stderr, contains('target_removed:dropped'));
    },
  );

  test('request integers are bounded by their PostgreSQL widths', () {
    final snapshot = contract({'type': 'string'});
    final rpc = (snapshot['rpcs'] as Map).values.single as Map;
    rpc['parameters'] = [
      {'name': 'small', 'type': 'smallint'},
      {'name': 'ints', 'type': 'integer[]'},
    ];
    final db = DbContract.fromJson(encodeSnapshot(snapshot), options);
    db.validateRequest('status', {
      'small': -32768,
      'ints': [-2147483648, 2147483647],
    });
    expect(
      () => db.validateRequest('status', {'small': 32768}),
      throwsFormatException,
    );
    expect(
      () => db.validateRequest('status', {
        'ints': [2147483648],
      }),
      throwsFormatException,
    );
  });

  test(
    'table null filters escape enum names and reject unsupported tables',
    () async {
      final snapshot = {
        'tables': {
          'app.rows': {
            'key': ['id'],
            'columns': [
              {'name': 'id', 'type': 'integer'},
              for (final name in ['index', 'sql', 'name', 'hash_code'])
                {'name': name, 'type': 'text', 'nullable': true},
            ],
          },
        },
      };
      final source = generateDartTables(snapshot, options);
      expect(source, contains('indexValue'));
      expect(source, contains('sqlValue'));
      await runDart('$source\nvoid main() {}');
      final unsupported = {
        'tables': {
          'app.raw': {
            'key': [],
            'columns': [
              {'name': 'data', 'type': 'bytea'},
            ],
          },
        },
      };
      expect(
        () => generateDartTables(unsupported, options),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            contains('app.raw'),
          ),
        ),
      );
    },
  );

  test(
    'fixture commands can share the canonical RPC import from test code',
    () {
      final project = ContractProject.parse('''
name: example
api_schema: example
caller_role: visitor
table_writes: true
coverage_file: gaps.json
tables_output: test/generated/tables.g.dart
tables_rpc_import: package:example/generated/example_contract.g.dart
''', configPath: 'pg_dart_contract.yaml').single;
      final snapshot = contract({'type': 'string'});
      ((snapshot['rpcs'] as Map).values.single as Map)['parameters'] = [];
      snapshot['tables'] = {
        'app.entries': {
          'kind': 'table',
          'key': ['id'],
          'columns': [
            {'name': 'id', 'type': 'bigint'},
            {
              'name': 'note',
              'type': 'text',
              'nullable': true,
              'hasDefault': true,
            },
          ],
        },
      };
      final files = project.artifacts(snapshot);
      final fixtures = files[project.tablesArtifact];
      expect(
        fixtures,
        contains("import 'package:example/generated/example_contract.g.dart'"),
      );
      expect(fixtures, contains('pg_rpc.RpcArgument<String>? note'));
      expect(
        files[project.rpcArtifact],
        contains('final class RpcArgument<T>'),
      );
    },
  );

  test('a name supplies the generated types and paths by default', () {
    final project = ContractProject.parse('''
name: box_office
api_schema: api
caller_role: authenticated
audit_roles: [web_anon]
''', configPath: 'pg_dart_contract.yaml').single;
    expect(project.name, 'box_office');
    expect(project.outputPrefix, 'box_office');
    expect(project.snapshot, 'db/contract.snapshot.json');
    expect(project.outputDirectory, 'lib/generated');
    expect(project.options.rpcClass, 'BoxOfficeRpc');
    expect(project.options.tablesClass, 'BoxOfficeTables');
    expect(project.options.actorEnum, 'BoxOfficeActor');
    expect(project.options.errors?.enumName, 'BoxOfficeError');
    expect(project.options.errors?.requireDeclared, isTrue);
    expect(project.options.strictNumbers, isTrue);
    expect(project.options.unknownResponseEnums, isFalse);
    expect(project.options.roles, ['web_anon']);
  });

  test(
    'default names and imports use the package owning the RPC file',
    () async {
      final workspace = await Directory.systemTemp.createTemp(
        'contract-owner-',
      );
      addTearDown(() => workspace.delete(recursive: true));
      await File.fromUri(workspace.uri.resolve('pubspec.yaml'))
          .writeAsString('name: workspace_root\n');
      final manifest = File.fromUri(
        workspace.uri.resolve('packages/client/pubspec.yaml'),
      );
      await manifest.parent.create(recursive: true);
      await manifest.writeAsString('name: owned_client\n');

      ContractProject project(String destination, {String extra = ''}) =>
          ContractProject.parse(
            '''
api_schema: example
caller_role: visitor
out_dir: $destination
coverage_file: gaps.json
table_writes: true
testing: true
$extra
''',
            configPath: workspace.uri
                .resolve('pg_dart_contract.yaml')
                .toFilePath(),
          ).single;

      final snapshot = contract({'type': 'string'})
        ..['actors'] = ['visitor']
        ..['tables'] = {
          'app.entries': {
            'kind': 'table',
            'key': ['id'],
            'columns': [
              {'name': 'id', 'type': 'bigint'},
            ],
          },
        };
      final library = project('packages/client/lib/rpc');
      expect(library.name, 'owned_client');
      expect(library.options.rpcClass, 'OwnedClientRpc');
      expect(
        library.file(library.tablesArtifact).uri.path,
        endsWith('/test/generated/owned_client_tables.g.dart'),
      );
      expect(
        library.file(library.testingArtifact!).uri.path,
        endsWith('/test/generated/owned_client_testing.g.dart'),
      );
      final files = library.artifacts(snapshot);
      for (final path in [library.tablesArtifact, library.testingArtifact]) {
        expect(
          files[path],
          contains(
            "import 'package:owned_client/rpc/owned_client_contract.g.dart'",
          ),
        );
      }

      final tool = project('packages/client/tool');
      final toolFiles = tool.artifacts(snapshot);
      expect(
        toolFiles[tool.tablesArtifact],
        contains(
          "import '../../packages/client/tool/owned_client_contract.g.dart'",
        ),
      );
      expect(
        toolFiles[tool.testingArtifact],
        contains(
          "import '../../packages/client/tool/owned_client_contract.g.dart'",
        ),
      );

      final override = project(
        'packages/client/lib/rpc',
        extra: '''
testing_output: test/custom.dart
testing_rpc_import: package:shim/rpc.dart
''',
      );
      expect(override.testingArtifact, 'test/custom.dart');
      expect(
        override.artifacts(snapshot)[override.testingArtifact],
        contains("import 'package:shim/rpc.dart'"),
      );
    },
  );

  test('legacy naming overrides take precedence over the output prefix', () {
    final project = ContractProject.parse('''
output_prefix: project_client
api_schema: api
caller_role: authenticated
options: {rpcClass: ExistingRpc, tablesClass: ExistingTables, actorEnum: ExistingActor, errors: {enumName: ExistingError}}
''', configPath: 'pg_dart_contract.yaml').single;
    expect(project.outputPrefix, 'project_client');
    expect(project.options.rpcClass, 'ExistingRpc');
    expect(project.options.tablesClass, 'ExistingTables');
    expect(project.options.actorEnum, 'ExistingActor');
    expect(project.options.errors?.enumName, 'ExistingError');
  });

  test(
    'targets share defaults and scope output paths to the config directory',
    () {
      final projects = ContractProject.parse('''
caller_role: visitor
strict_numbers: true
targets:
  first:
    api_schema: example
    snapshot: db/first.json
    database_url_env: FIRST_DATABASE_URL
  second:
    api_schema: another
    snapshot: db/second.json
''', configPath: 'conf/pg_dart_contract.yaml');
      expect(projects.map((project) => project.name), ['first', 'second']);
      expect(projects.map((project) => project.options.strictNumbers), [
        true,
        true,
      ]);
      expect(projects.first.databaseUrlEnvironment, 'FIRST_DATABASE_URL');
      expect(projects.last.databaseUrlEnvironment, 'SECOND_DATABASE_URL');
      expect(
        projects.first.file(projects.first.snapshot).absolute.uri.path,
        endsWith('/conf/db/first.json'),
      );
    },
  );

  test('each target reads its own database variable by default', () {
    String variable(String targets, {String root = ''}) =>
        ContractProject.parse('''
api_schema: api
caller_role: visitor
$root
targets:
$targets
''', configPath: 'pg_dart_contract.yaml').first.databaseUrlEnvironment;

    expect(variable('  plantera: {}'), 'PLANTERA_DATABASE_URL');
    expect(variable('  boxOffice: {}'), 'BOX_OFFICE_DATABASE_URL');
    expect(
      variable('  box-office: {output_prefix: box_office}'),
      'BOX_OFFICE_DATABASE_URL',
    );
    expect(variable('  v2Api: {}'), 'V2_API_DATABASE_URL');
    expect(
      variable('  plantera: {}', root: 'database_url_env: SHARED_URL'),
      'SHARED_URL',
    );
    expect(
      variable(
        '  plantera: {database_url_env: OWN_URL}',
        root: 'database_url_env: SHARED_URL',
      ),
      'OWN_URL',
    );
    expect(
      ContractProject.parse('''
name: single
api_schema: api
caller_role: visitor
''', configPath: 'pg_dart_contract.yaml').single.databaseUrlEnvironment,
      'DATABASE_URL',
    );
  });

  test('class_prefix names the Dart types apart from the file names', () {
    final project = ContractProject.parse('''
api_schema: api
caller_role: visitor
targets:
  tradeproof:
    output_prefix: api
    class_prefix: TradeProof
    coverage_file: gaps.json
    options: {tablesClass: LedgerTables}
''', configPath: 'pg_dart_contract.yaml').single;
    expect(project.outputPrefix, 'api');
    expect(project.classPrefix, 'TradeProof');
    expect(project.rpcArtifact, endsWith('api_contract.g.dart'));
    expect(project.options.rpcClass, 'TradeProofRpc');
    expect(project.options.actorEnum, 'TradeProofActor');
    expect(project.options.errors?.enumName, 'TradeProofError');
    expect(project.options.tablesClass, 'LedgerTables');

    final source = project.artifacts(
      contract({'type': 'string'})..['actors'] = ['visitor'],
    )[project.rpcArtifact];
    expect(source, contains('enum TradeProofOperation'));
    expect(source, isNot(contains('ApiOperation')));

    for (final invalid in ['tradeProof', 'Trade_Proof', '', '1Trade']) {
      expect(
        () => ContractProject.parse('''
name: example
api_schema: api
caller_role: visitor
class_prefix: "$invalid"
''', configPath: 'pg_dart_contract.yaml'),
        throwsFormatException,
        reason: 'Rejected class_prefix $invalid',
      );
    }
  });

  test('a dispatcher input class follows the prefix unless named', () {
    ContractOptions options(String dispatcher, {String root = ''}) =>
        ContractProject.parse('''
name: box_office
$root
api_schema: api
caller_role: visitor
options:
  dispatcher: {rpc: submit, key: p_action, input: p_input$dispatcher}
''', configPath: 'pg_dart_contract.yaml').single.options;

    expect(options('').dispatcher?.inputClass, 'BoxOfficeAction');
    expect(
      options('', root: 'class_prefix: TradeProof').dispatcher?.inputClass,
      'TradeProofAction',
    );
    expect(
      options(', inputClass: OrderAction').dispatcher?.inputClass,
      'OrderAction',
    );
  });

  test('API relations that roles can reach must be listed', () {
    ContractProject project(String extra) => ContractProject.parse('''
name: example
api_schema: example
caller_role: visitor
coverage_file: gaps.json
$extra
''', configPath: 'pg_dart_contract.yaml').single;
    final snapshot = contract({'type': 'string'})
      ..['actors'] = ['visitor']
      ..['apiRelations'] = {
        'example.prices': {
          'kind': 'view',
          'access': {
            'visitor': ['SELECT'],
            'PUBLIC': ['SELECT', 'INSERT'],
          },
          'securityInvoker': true,
        },
        'example.internal': {
          'kind': 'table',
          'access': <String, Object?>{},
          'rowSecurity': false,
        },
      };

    expect(
      () => project('').artifacts(snapshot),
      throwsA(
        isA<FormatException>()
            .having(
              (error) => error.message,
              'message',
              contains(
                'example.prices is served by PostgREST to visitor (SELECT), '
                'PUBLIC (SELECT, INSERT).',
              ),
            )
            .having(
              (error) => error.message,
              'message',
              isNot(contains('example.internal')),
            ),
      ),
    );

    final listed = project('exposed_relations: [example.prices]');
    expect(listed.exposedRelations, {'example.prices'});
    expect(
      listed.artifacts(snapshot)[listed.snapshot],
      contains('"example.prices"'),
    );

    for (final stale in ['example.internal', 'example.gone']) {
      expect(
        () =>
            project('exposed_relations: [example.prices, $stale]')
                .artifacts(snapshot),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            contains(
              '$stale is listed in exposed_relations, but no API role can reach it',
            ),
          ),
        ),
      );
    }

    for (final invalid in ['prices', '[prices]', '[""]', '[example.a.b]']) {
      expect(
        () => project('exposed_relations: $invalid'),
        throwsFormatException,
        reason: 'Rejected exposed_relations $invalid',
      );
    }

    final without = contract({'type': 'string'})..['actors'] = ['visitor'];
    expect(project('').artifacts(without), isNotEmpty);
  });

  test('targets add to shared options instead of replacing them', () {
    final [first, second, third] = ContractProject.parse('''
api_schema: api
caller_role: visitor
audit_roles: [visitor]
options:
  strictRowChanges: true
  dispatcher: {rpc: submit, key: p_action, input: p_input}
  nestedNodes:
    declaredIn: screenNodes
    response: resolve_route
    list: body
    recurse: {panel: children}
targets:
  first:
    options:
      dispatcher: {inputClass: FirstAction}
  second:
    audit_roles: [visitor, authenticator]
    options:
      dispatcher: {inputClass: SecondAction, decoder: decodeSecond}
      nestedNodes: {recurse: {grid: cells}, nodeClass: ScreenNode}
  third:
    options:
      dispatcher: null
      nestedNodes: {recurse: null}
''', configPath: 'pg_dart_contract.yaml');

    expect(first.options.strictRowChanges, isTrue);
    expect(first.options.dispatcher?.rpc, 'submit');
    expect(first.options.dispatcher?.inputClass, 'FirstAction');
    expect(first.options.dispatcher?.decoder, isNull);
    expect(first.options.nestedNodes?.recurse, {
      'panel': ['children'],
    });

    expect(second.options.strictRowChanges, isTrue);
    expect(second.options.dispatcher?.key, 'p_action');
    expect(second.options.dispatcher?.inputClass, 'SecondAction');
    expect(second.options.dispatcher?.decoder, 'decodeSecond');
    expect(second.options.nestedNodes?.response, 'resolve_route');
    expect(second.options.nestedNodes?.nodeClass, 'ScreenNode');
    expect(second.options.nestedNodes?.recurse, {
      'panel': ['children'],
      'grid': ['cells'],
    });
    expect(second.options.roles, ['visitor', 'authenticator']);
    expect(first.options.roles, ['visitor']);

    expect(third.options.dispatcher, isNull);
    expect(third.options.nestedNodes?.list, 'body');
    expect(third.options.nestedNodes?.recurse, isEmpty);
  });

  test(
    'offline compilation detects drift and checks make no file changes',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'contract-project-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final project = ContractProject.parse('''
name: example
api_schema: example
caller_role: visitor
snapshot: db/contract.json
''', configPath: '${directory.path}/pg_dart_contract.yaml').single;
      final snapshot = contract({'type': 'string'})
        ..['operationErrors'] = {'status': <String>[]};
      final files = project.artifacts(snapshot);
      expect(files.length, 2);
      expect(await project.sync(files, update: true), isTrue);
      expect(
        await project.sync(
          project.artifacts(await project.readSaved()),
          update: false,
        ),
        isTrue,
      );
      final obsolete = project.file(project.tablesArtifact);
      await obsolete.parent.create(recursive: true);
      await obsolete.writeAsString('// obsolete\n');
      expect(await project.sync(files, update: false), isFalse);
      expect(await obsolete.exists(), isTrue);
      expect(await project.sync(files, update: true), isTrue);
      expect(await obsolete.exists(), isFalse);
      final source = project.file('lib/generated/example_contract.g.dart');
      await source.writeAsString('// drift\n');
      expect(await project.sync(files, update: false), isFalse);
      expect(await source.readAsString(), '// drift\n');
      snapshot.remove('responses');
      expect(() => project.artifacts(snapshot), throwsFormatException);
    },
  );

  test(
    'full offline checks flag orphaned generated Dart across targets',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'contract-orphans-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final config = File.fromUri(
        directory.uri.resolve('pg_dart_contract.yaml'),
      );
      const yaml = '''
api_schema: example
caller_role: visitor
targets:
  first:
    snapshot: db/first.json
    testing_output: test/first_testing.g.dart
  second:
    snapshot: db/second.json
    testing_output: test/second_testing.g.dart
''';
      await config.writeAsString(yaml);
      final targets = await ContractProject.load(config.path);
      final snapshot = contract({'type': 'string'})
        ..['actors'] = ['visitor']
        ..['operationErrors'] = {'status': <String>[]}
        ..['traits'] = {
          'status': {
            'roles': ['visitor'],
            'idempotent': true,
          },
        };
      for (final target in targets) {
        expect(
          await target.sync(target.artifacts(snapshot), update: true),
          isTrue,
        );
      }
      final obsolete = {
        'test/old_testing.g.dart': targets.first.file(
          targets.first.testingArtifact!,
        ),
        'packages/legacy/lib/old_contract.g.dart': targets.first.file(
          targets.first.rpcArtifact,
        ),
      };
      for (final entry in obsolete.entries) {
        final file = File.fromUri(directory.uri.resolve(entry.key));
        await file.parent.create(recursive: true);
        await entry.value.copy(file.path);
      }
      await File.fromUri(directory.uri.resolve('test/unrelated.g.dart'))
          .writeAsString('// Generated by another tool. Do not edit.\n');
      await File.fromUri(directory.uri.resolve('test/empty.g.dart')).create();
      Future<ProcessResult> check([String? target]) =>
          runTool('pg_dart_contract', [
            '--config',
            config.path,
            if (target != null) ...['--target', target],
            'check',
            '--offline',
            '--report',
            'report.json',
          ], workingDirectory: directory.path);
      Future<Map<String, dynamic>> report() async =>
          jsonDecode(await File('${directory.path}/report.json').readAsString())
              as Map<String, dynamic>;
      final selected = await check('first');
      expect(selected.exitCode, 0, reason: selected.stderr as String);
      final first = (await report())['targets'] as List;
      expect(first.single['name'], 'first');
      expect(first.single['snapshot'], {
        'path': 'db/first.json',
        'source': 'saved',
        'sha256': sha256Text(
          await File('${directory.path}/db/first.json').readAsString(),
        ),
      });
      expect(first.single['artifacts'], {
        'lib/generated/first_contract.g.dart': sha256Text(
          await File('${directory.path}/lib/generated/first_contract.g.dart')
              .readAsString(),
        ),
        'test/first_testing.g.dart': sha256Text(
          await File('${directory.path}/test/first_testing.g.dart')
              .readAsString(),
        ),
      });
      expect(first.single['passed'], isTrue);
      final all = await check();
      expect(all.exitCode, 1);
      final errors = (all.stderr as String).replaceAll('\\', '/');
      final failed = await report();
      expect(failed['passed'], isFalse);
      expect((failed['targets'] as List).map((target) => target['passed']), [
        true,
        true,
      ]);
      expect(
        (failed['problems'] as List).map(
          (problem) => (problem as String).replaceAll('\\', '/'),
        ),
        [
          for (final name in obsolete.keys.toList()..sort())
            'Orphaned pg_dart_contract artifact: $name',
        ],
      );
      for (final name in obsolete.keys) {
        expect(errors, contains('Orphaned pg_dart_contract artifact: $name'));
        final file = File.fromUri(directory.uri.resolve(name));
        expect(await file.exists(), isTrue);
        await file.delete();
      }
      expect(errors, isNot(contains('second_testing.g.dart')));
      final clean = await check();
      expect(clean.exitCode, 0, reason: clean.stderr as String);
      expect((await report())['passed'], isTrue);
    },
  );
}
