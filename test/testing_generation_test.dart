import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:pg_dart_contract/project.dart';
import 'package:test/test.dart';

void main() {
  test(
    'test-only dispatcher wiring checks calls and preserves scenarios',
    () async {
      final temp = await Directory.systemTemp.createTemp('contract-testing-');
      addTearDown(() => temp.delete(recursive: true));
      final project = ContractProject.parse('''
name: desk
api_schema: api
caller_role: visitor
coverage_file: gaps.json
testing_output: test/desk_testing.g.dart
options:
  dispatcher: {rpc: submit, key: p_do, input: p_with}
''', configPath: '${temp.path}/pg_dart_contract.yaml').single;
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
      final testProgram =
          '''
void main() {
  final ship = RpcCall<String>('submit', {'p_do': 'ship', 'p_with': {'id': 42}}, (json) => json as String);
  print(_inputFor(DeskOperation.submitShip, ship));
  try { _inputFor(DeskOperation.submitReturn, ship); } on ArgumentError { print('wrong action'); }
  final failures = DeskFailures(
    submitShip: SubmitShipFailures(denied: FailureCase.call(ship)),
    submitReturn: SubmitReturnFailures(denied: const FailureCase.spec(pg_contract.FailureSpec(after: ['example']))),
  )._specs();
  try { SubmitReturnFailures(denied: FailureCase.call(ship))._specs(); }
  on ArgumentError { print('wrong failure action'); }
  final merged = pg_contract.mergeScenarioLayers(${jsonEncode(snapshot)}, {
    'scenarios': {'fixtures': {'example': {'operation': 'submit.ship', 'input': <String, dynamic>{}}}, 'failures': {'submit.ship!denied#other': {'input': <String, dynamic>{}}}},
  }, failures: failures);
  const options = pg_contract.ContractOptions(
    schema: 'api', callerRole: 'visitor',
    dispatcher: pg_contract.DispatcherOptions(rpc: 'submit', key: 'p_do', input: 'p_with'),
  );
  final scenarios = pg_contract.readScenarios(merged, options);
  final checks = DeskTestHarness.checksFor(
    snapshot: ${jsonEncode(snapshot)}, options: options, driver: _NeverDriver(),
    database: () => throw StateError('Database requested during registration'),
  );
  print(checks.length);
  print(scenarios.fixtures.keys.toList());
  for (final failure in scenarios.failures) {
    print([failure.id, failure.input, failure.after]);
  }
  print(DeskError.tryFromWire('denied')?.status);
  print(DeskOperation.tryFromWire('submit.return')?.rpc);
  final native = DeskCallResult._(ship, (status: 403, body: {'code': '42501'}));
  print([native.nativeCode, native.error]);
  final good = DeskCallResult._(ship, (status: 200, body: {'code': 'plant'}));
  print(good.nativeCode);
}

final class _NeverDriver implements pg_contract.BehaviourDriver<DeskActor> {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
''';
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
        'wrong failure action',
        '2',
        '[example]',
        '[submit.ship!denied#other, {}, []]',
        '[submit.return!denied, {}, [example]]',
        '[submit.ship!denied, {id: 42}, []]',
        '409',
        'submit',
        '[42501, null]',
        'null',
      ]);
      await probe.writeAsString('''
void invalidFailureCases() {
  SubmitShipFailures(denied: 'not a failure case');
  SubmitShipFailures(denied: FailureCase<int>.call(RpcCall<int>('submit', {}, (json) => 0)));
}
''', mode: FileMode.append);
      final rejected = await Process.run(Platform.resolvedExecutable, [
        '--packages=$packages',
        probe.path,
      ]);
      expect(rejected.exitCode, isNot(0));
      expect(
        rejected.stderr,
        allOf(
          contains('FailureCase<String>'),
          contains('FailureCase<int>'),
          contains('not a failure case'),
        ),
      );
    },
  );
}
