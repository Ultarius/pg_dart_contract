import 'dart:io';
import 'dart:isolate';

import 'package:pg_dart_contract/pg_dart_contract.dart';

import 'package:pg_dart_contract/project.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  test(
    'coverage files require reviewed waivers before artifacts are written',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'contract-waiver-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final project = ContractProject.parse('''
api_schema: example
caller_role: visitor
coverage_file: reviewed.json
''', configPath: '${directory.path}/pg_dart_contract.yaml').single;
      final snapshot = contract({'type': 'string'})
        ..['actors'] = ['anonymous']
        ..['operationErrors'] = {'status': <String>[]};
      final artifacts = project.artifacts(snapshot);
      expect(await project.sync(artifacts, update: true), isFalse);
      expect(await project.file(project.snapshot).exists(), isFalse);
      final gap = contractGaps(snapshot, project.options)['status']!['traits']!;
      final waiver = project.file('reviewed.json');
      await waiver.writeAsString(
        encodeSnapshot({
          'aspects': ['errors', 'input', 'output', 'scenarios', 'traits'],
          'gaps': {
            'status': {
              'traits': {
                'gap': gap,
                'reason': 'Covered through the shared login fixture.',
              },
            },
          },
        }),
      );
      expect(await project.sync(artifacts, update: true), isTrue);
      expect(await project.sync(artifacts, update: false), isTrue);
      await waiver.writeAsString(
        (await waiver.readAsString()).replaceFirst(gap, 'A stale gap'),
      );
      expect(await project.sync(artifacts, update: true), isFalse);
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
      final packages = (await Isolate.packageConfig)!.toFilePath();
      final result = await Process.run(Platform.resolvedExecutable, [
        '--packages=$packages',
        File('bin/pg_dart_contract.dart').absolute.path,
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
      expect(projects.last.databaseUrlEnvironment, 'DATABASE_URL');
      expect(
        projects.first.file(projects.first.snapshot).absolute.uri.path,
        endsWith('/conf/db/first.json'),
      );
    },
  );

  test(
    'offline compilation detects drift and checks make no file changes',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'contract-project-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final project = ContractProject.parse('''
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
}
