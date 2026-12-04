import 'dart:io';
import 'dart:isolate';

import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:pg_dart_contract/project.dart';
import 'package:test/test.dart';

void main() {
  test(
    'test-only dispatcher wiring checks calls and preserves scenarios',
    () async {
      final project = ContractProject.parse('''
name: desk
api_schema: api
caller_role: visitor
coverage_file: gaps.json
testing_output: test/desk_testing.g.dart
options:
  dispatcher: {rpc: submit, key: p_do, input: p_with}
''', configPath: 'pg_dart_contract.yaml').single;
      final snapshot = mergeSnapshot([
        {
          'actors': ['visitor'],
          'rpcs': {
            'api.submit(text,jsonb)': {
              'name': 'submit',
              'kind': 'f',
              'returns': 'jsonb',
              'effectiveExecute': {'visitor': true},
              'parameters': [
                {'name': 'p_do', 'type': 'text', 'required': true},
                {'name': 'p_with', 'type': 'jsonb', 'required': true},
              ],
            },
          },
          'actions': {
            for (final name in ['ship', 'return'])
              name: {
                'schema': {'type': 'object', 'additionalProperties': true},
                'errors': ['denied'],
                'traits': {
                  'roles': ['visitor'],
                },
              },
          },
          'errors': {
            'denied': {'status': 409},
          },
          'responses': {'submit': 'SubmitResult'},
          'schemas': {
            'SubmitResult': {'type': 'string'},
          },
        },
      ]);
      final artifacts = project.artifacts(snapshot);
      final runtime = artifacts[project.rpcArtifact]!;
      expect(runtime, contains('enum DeskOperation'));
      expect(runtime, contains('enum DeskError'));
      expect(runtime, isNot(contains("import 'package:")));
      final testProgram = '''
void main() {
  final ship = RpcCall<String>('submit', {'p_do': 'ship', 'p_with': {'id': 42}}, (json) => json as String);
  print(_inputFor(DeskOperation.submitShip, ship));
  try { _inputFor(DeskOperation.submitReturn, ship); } on ArgumentError { print('wrong action'); }
  final failures = DeskFailures(
    submitShip: SubmitShipFailures(denied: ship),
    submitReturn: SubmitReturnFailures(denied: const _contract.FailureSpec(after: ['example'])),
  )._specs();
  final merged = _withFailures({}, {
    'scenarios': {'fixtures': {'example': {'input': {}}}, 'failures': {'submit.ship!denied#other': {'input': {}}}},
  }, failures);
  print(merged['scenarios']['fixtures'].keys.toList());
  print(merged['scenarios']['failures']);
  print(DeskError.tryFromWire('denied')?.status);
  print(DeskOperation.tryFromWire('submit.return')?.rpc);
}
''';
      final temp = await Directory.systemTemp.createTemp('contract-testing-');
      addTearDown(() => temp.delete(recursive: true));
      for (final entry in artifacts.entries) {
        final file = File.fromUri(
          temp.uri.resolve(entry.key.replaceAll('\\', '/')),
        );
        await file.parent.create(recursive: true);
        await file.writeAsString(entry.value);
      }
      final probe = File.fromUri(temp.uri.resolve(project.testingArtifact!));
      await probe.writeAsString(testProgram, mode: FileMode.append);
      final packages = (await Isolate.packageConfig)!.toFilePath();
      final result = await Process.run(Platform.resolvedExecutable, [
        '--packages=$packages',
        probe.path,
      ]);
      expect(result.exitCode, 0, reason: '${result.stderr}${result.stdout}');
      expect(result.stdout.toString().trim().split(RegExp(r'\r?\n')), [
        '{id: 42}',
        'wrong action',
        '[example]',
        '{submit.ship!denied#other: {input: {}}, submit.return!denied: {input: {}, after: [example]}, submit.ship!denied: {input: {id: 42}}}',
        '409',
        'submit',
      ]);
    },
  );
}
