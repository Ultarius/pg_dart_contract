import 'dart:io';
import 'dart:isolate';

import 'package:pg_dart_contract/compatibility_testing.dart';
import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:pg_dart_contract/project.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  test(
    'loads the configured baseline and isolates its package imports',
    () async {
      final workspace = await Directory.systemTemp.createTemp('proof-repo-');
      addTearDown(() => workspace.delete(recursive: true));

      Future<File> write(String name, String content) async {
        final file = File.fromUri(workspace.uri.resolve(name));
        await file.parent.create(recursive: true);
        return file.writeAsString(content);
      }

      Future<String> git(List<String> arguments) async {
        final result = await Process.run(
          'git',
          arguments,
          workingDirectory: workspace.path,
        );
        expect(result.exitCode, 0, reason: result.stderr.toString());
        return (result.stdout as String).trim();
      }

      const configSource = '''
api_schema: example
caller_role: visitor
out_dir: packages/fixture/lib
options:
  callImport: package:fixture_client/rpc_call.dart
''';
      const manifest = 'packages/fixture/pubspec.yaml';
      await write(manifest, 'name: fixture_client\n');
      final config = await write('pg_dart_contract.yaml', configSource);
      final previous = (await ContractProject.load(config.path)).single;
      Map<String, dynamic> statuses(List<String> values) =>
          contract({'type': 'string', 'enum': values})
            ..['operationErrors'] = {'status': <String>[]};

      final baseline = statuses(['open']);
      await write(previous.snapshot, encodeSnapshot(baseline));
      await write(
        previous.rpcArtifact,
        previous.artifacts(baseline)[previous.rpcArtifact]!,
      );
      await write('packages/fixture/lib/rpc_call.dart', '''
final class RpcCall<T> {
  const RpcCall(this.name, this.body, this.decode);
  final String name;
  final Map<String, dynamic> body;
  final T Function(Object?) decode;
}

const sourceRevision = 'baseline';
''');
      await git(['init', '-q']);
      await git(['add', '.']);
      await git([
        '-c',
        'user.name=Test',
        '-c',
        'user.email=test@example.invalid',
        '-c',
        'commit.gpgsign=false',
        'commit',
        '-qm',
        'Published contract',
      ]);
      final commit = await git(['rev-parse', 'HEAD']);
      await git(['tag', 'released']);

      await write(manifest, 'name: working_tree_client\n');
      await write(
        'packages/fixture/lib/rpc_call.dart',
        "const sourceRevision = 'working tree';\n",
      );
      await write(
        previous.rpcArtifact,
        "throw StateError('must never be used');\n",
      );
      await write(
        previous.snapshot,
        encodeSnapshot(statuses(['open', 'waitlisted'])),
      );
      await config.writeAsString('''$configSource
name: fixture_client
compatibility_baseline: released
''');
      final current = (await ContractProject.load(config.path)).single;
      final historical = await CompatibilityBaseline.load(current);
      expect(historical.commit, commit);
      final comparison = await historical.compareSaved();
      expect(comparison.issues.single.change!.after, ['waitlisted']);
      expect(historical.compare(baseline).issues, isEmpty);

      final result = await historical.withProbe('''
import 'dart:convert';
import 'baseline.dart';

void main(List<String> args) {
  final call = FixtureClientRpc.status();
  print(jsonEncode([sourceRevision, call.name, call.body, call.decode(args.single).name]));
}
''', (run) => run(['open']));
      expect(result, ['baseline', 'status', <String, Object?>{}, 'open']);

      await expectLater(
        CompatibilityBaseline.load(current, base: 'a-missing-release'),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            contains('Fetch it before running the proof'),
          ),
        ),
      );

      final packages = (await Isolate.packageConfig)!.toFilePath();
      final cli = await Process.run(Platform.resolvedExecutable, [
        '--packages=$packages',
        File('bin/pg_dart_contract.dart').absolute.path,
        'compat',
      ], workingDirectory: workspace.path);
      expect(cli.exitCode, 1);
      expect(cli.stderr, contains(comparison.issues.single.fingerprint));
      expect(cli.stderr, isNot(contains('target_removed:')));
    },
  );
}
