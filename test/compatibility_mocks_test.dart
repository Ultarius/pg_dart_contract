import 'dart:io';
import 'dart:isolate';

import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:pg_dart_contract/project.dart'
    show generateDartCompatibilityMocks;
import 'package:pg_dart_contract/src/model.dart' show dartLiteral;
import 'package:test/test.dart';

import 'support.dart';

void main() {
  Map<String, dynamic> statuses(List<String> labels) =>
      contract({'type': 'string', 'enum': labels});
  final baseline = statuses(['open']);
  final candidate = statuses(['open', 'waitlisted']);

  String generate(Map<String, dynamic> snapshot) =>
      generateDartCompatibilityMocks(
        contractCompatibility(baseline, snapshot, options),
        snapshot,
        options,
        name: 'Example',
      );

  test(
    'the generated proof requires the exact mock response and a call',
    () async {
      final generated = generate(candidate);
      await analyzeDart(generated);
      final result = await runDart('''
$generated
Future<void> main() async {
  final before = jsonDecode(${dartLiteral(encodeSnapshot(baseline))}) as Map<String, dynamic>;
  final after = jsonDecode(${dartLiteral(encodeSnapshot(candidate))}) as Map<String, dynamic>;
  const options = ContractOptions(
    schema: 'example',
    callerRole: 'visitor',
  );
  final candidate = DbContract.fromJson(encodeSnapshot(after), options);
  final issues = contractCompatibility(before, after, options);
  ExampleCompatibilityMocks fixture(String body) => ExampleCompatibilityMocks(
    statusWaitlistedResponse: (_) async => http.Response(body, 200),
  );
  Future<void> exercise(ExampleCompatibilityCase proof, http.Client client) async {
    final response = await client.post(Uri.https('example.invalid', '/rpc/status'), body: '{}');
    print(response.body);
  }
  await fixture('"waitlisted"').verify(candidate, exercise, issues: issues);
  try {
    await fixture('"open"').verify(candidate, exercise, issues: issues);
  } on FormatException catch (error) {
    print(error.message);
  }
  try {
    await fixture('"waitlisted"').verify(candidate, (_, _) async {}, issues: issues);
  } on StateError catch (error) {
    print(error.message);
  }

  final expanded = jsonDecode(${dartLiteral(encodeSnapshot(statuses(['open', 'waitlisted', 'held'])))})
      as Map<String, dynamic>;
  try {
    await fixture('"waitlisted"').verify(
      candidate,
      exercise,
      issues: contractCompatibility(before, expanded, options),
    );
  } on StateError catch (error) {
    print(error.message.toString().startsWith('Missing compatibility proof: status:'));
  }
  try {
    await fixture('"waitlisted"').verify(candidate, exercise, issues: []);
  } on StateError catch (error) {
    print(error.message.toString().startsWith('Obsolete compatibility proof:'));
  }
}
''');
      expect(result.trim().split(RegExp(r'\r?\n')), [
        '"waitlisted"',
        'Mock for statusWaitlistedResponse must return waitlisted, got open',
        'The old client did not exercise the mock for statusWaitlistedResponse',
        'true',
        'true',
      ]);
    },
  );

  test('another enum label requires another named Dart stub', () async {
    final source = generate(statuses(['open', 'waitlisted', 'held']));
    final directory = await Directory.systemTemp.createTemp('compat-mocks-');
    addTearDown(() => directory.delete(recursive: true));
    final file = File.fromUri(directory.uri.resolve('missing_stub.dart'));
    await file.writeAsString('''
$source
void main() {
  ExampleCompatibilityMocks(
    statusWaitlistedResponse: (_) async => http.Response('"waitlisted"', 200),
  );
}
''');
    final packages = (await Isolate.packageConfig)!.toFilePath();
    final result = await Process.run(Platform.resolvedExecutable, [
      '--packages=$packages',
      file.path,
    ]);
    expect(result.exitCode, isNot(0));
    expect(
      result.stderr,
      contains("Required named parameter 'statusHeldResponse'"),
    );
  });

  test(
    'a valid candidate label cannot stand in for a different issue',
    () async {
      final expanded = statuses(['open', 'waitlisted', 'held']);
      final generated = generate(expanded);
      final result = await runDart('''
$generated
Future<void> main() async {
  final before = jsonDecode(${dartLiteral(encodeSnapshot(baseline))}) as Map<String, dynamic>;
  final after = jsonDecode(${dartLiteral(encodeSnapshot(expanded))}) as Map<String, dynamic>;
  const options = ContractOptions(schema: 'example', callerRole: 'visitor');
  final issues = contractCompatibility(before, after, options);
  final mocks = ExampleCompatibilityMocks(
    statusHeldResponse: (_) async => http.Response('"waitlisted"', 200),
    statusWaitlistedResponse: (_) async => http.Response('"waitlisted"', 200),
  );
  try {
    await mocks.verify(
      DbContract.fromJson(encodeSnapshot(after), options),
      (proof, client) async {
        await client.post(Uri.https('example.invalid', '/rpc/status'), body: '{}');
      },
      issues: issues,
    );
  } on FormatException catch (error) {
    print(error.message);
  }
}
''');
      expect(
        result.trim(),
        'Mock for statusHeldResponse must return held, got waitlisted',
      );
    },
  );
}
