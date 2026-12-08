import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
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

/// Runs `bin/[executable].dart` from [workingDirectory].
///
/// The command is compiled to kernel once per test file and kept in
/// `.dart_tool` until this package's sources change. Compiling the command for
/// every call made the command tests time out on two-CPU machines.
Future<ProcessResult> runTool(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
}) async => Process.run(Platform.resolvedExecutable, [
  '--packages=${(await Isolate.packageConfig)!.toFilePath()}',
  await compileTool(executable),
  ...arguments,
], workingDirectory: workingDirectory);

/// Compiles `bin/[executable].dart` for [runTool]. Call it from `setUpAll` so the
/// compile has its own time budget instead of using up the first test's.
Future<String> compileTool(String executable) =>
    _tools[executable] ??= _compileTool(executable);

final _tools = <String, Future<String>>{};

Future<String> _compileTool(String executable) async {
  final sources = [
    for (final directory in ['bin', 'lib'])
      ...Directory(directory)
          .listSync(recursive: true)
          .whereType<File>()
          .where((file) => file.path.endsWith('.dart')),
  ]..sort((a, b) => a.path.compareTo(b.path));
  final input = BytesBuilder(copy: false)
    ..add(utf8.encode('${Platform.version}\n'))
    ..add(await File.fromUri((await Isolate.packageConfig)!).readAsBytes());
  for (final file in sources) {
    input
      ..add(utf8.encode('\n${file.path}\n'))
      ..add(await file.readAsBytes());
  }
  final cache = Directory('.dart_tool/pg_dart_contract_test');
  await cache.create(recursive: true);
  final kernel = File(
    '${cache.absolute.path}/$executable-${sha256.convert(input.takeBytes())}.dill',
  );
  if (await kernel.exists()) return kernel.path;
  // Test files run at the same time and may compile the same command. Each one
  // writes its own file and renames it into place, so no reader sees half of it.
  final partial = '${kernel.path}.$pid-${Isolate.current.hashCode}';
  final result = await Process.run(Platform.resolvedExecutable, [
    'compile',
    'kernel',
    '--output=$partial',
    'bin/$executable.dart',
  ]);
  if (result.exitCode != 0) {
    throw StateError(
      'Cannot compile $executable:\n${result.stdout}${result.stderr}',
    );
  }
  try {
    await File(partial).rename(kernel.path);
  } on FileSystemException {
    // Windows refuses to replace a kernel another test file is running.
    if (!await kernel.exists()) rethrow;
    await File(partial).delete();
  }
  return kernel.path;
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
