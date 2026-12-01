import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:test/test.dart';

const options = ContractOptions(
  schema: 'example',
  callerRole: 'visitor',
  rpcClass: 'ExampleRpc',
);
const metadata = {
  'rpcs': {
    'example.status(uuid)': {
      'name': 'status',
      'effectiveExecute': {'visitor': true},
      'kind': 'f',
      'returns': 'jsonb',
      'parameters': [
        {'name': 'p-class', 'type': 'uuid', 'required': false},
      ],
    },
  },
};

Map<String, dynamic> contract(Map<String, dynamic> schema) => mergeSnapshot([
  metadata,
  {
    'responses': {'status': 'StatusResult'},
    'schemas': {'StatusResult': schema},
  },
]);

/// Compiles and runs generated Dart together with [program].
Future<String> runGenerated(
  Map<String, dynamic> snapshot,
  String program, [
  ContractOptions generatorOptions = options,
]) => runDart('${generateDartContract(snapshot, generatorOptions)}\n$program');

/// Runs [source] with the packages of this workspace, such as postgres, and returns what
/// it prints.
Future<String> runDart(String source) async {
  final directory = await Directory.systemTemp.createTemp(
    'dart-contract-test-',
  );
  addTearDown(() => directory.delete(recursive: true));
  final file = File('${directory.path}/probe.dart');
  await file.writeAsString(source);
  final packages = (await Isolate.packageConfig)!.toFilePath();
  final result = await Process.run(Platform.resolvedExecutable, [
    '--packages=$packages',
    file.path,
  ]);
  expect(result.exitCode, 0, reason: '${result.stderr}${result.stdout}');
  return result.stdout as String;
}

/// Fails when [source] does not pass the recommended lints without any remark.
Future<void> analyzeDart(String source) async {
  final directory = await Directory.systemTemp.createTemp(
    'dart-contract-lints-',
  );
  addTearDown(() => directory.delete(recursive: true));
  // The analyzer looks for packages beside the code, so give it this workspace's.
  final configUri = (await Isolate.packageConfig)!;
  final config = jsonDecode(
    await File.fromUri(configUri).readAsString(),
  ) as Map<String, dynamic>;
  for (final package
      in (config['packages'] as List).cast<Map<String, dynamic>>()) {
    package['rootUri'] = '${configUri.resolve(package['rootUri'] as String)}';
  }
  final packages = File('${directory.path}/.dart_tool/package_config.json');
  await packages.create(recursive: true);
  await packages.writeAsString(jsonEncode(config));
  await File('${directory.path}/analysis_options.yaml')
      .writeAsString('include: package:lints/recommended.yaml\n');
  await File('${directory.path}/generated.dart').writeAsString(source);
  final result = await Process.run(Platform.resolvedExecutable, [
    'analyze',
    '--fatal-infos',
    directory.path,
  ]);
  expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
}
