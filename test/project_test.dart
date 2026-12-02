import 'dart:io';

import 'package:pg_dart_contract/project.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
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
      final source = project.file('lib/generated/example_contract.g.dart');
      await source.writeAsString('// drift\n');
      expect(await project.sync(files, update: false), isFalse);
      expect(await source.readAsString(), '// drift\n');
      snapshot.remove('responses');
      expect(() => project.artifacts(snapshot), throwsFormatException);
    },
  );
}
