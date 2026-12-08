import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:yaml/yaml.dart';

import 'contract_project.dart';

/// Resolves historical contract paths and package names against one commit.
final class CompatibilityGitTree {
  const CompatibilityGitTree._(this.root, this.commit);

  static Future<CompatibilityGitTree> resolve(
    ContractProject project,
    String ref,
  ) async {
    final root = (await _git(project.directory, [
      'rev-parse',
      '--show-toplevel',
    ])).trim();
    final resolved = await Process.run('git', [
      'rev-parse',
      '--verify',
      '--end-of-options',
      '$ref^{commit}',
    ], workingDirectory: root);
    if (resolved.exitCode != 0) {
      throw FormatException(
        'Cannot resolve compatibility baseline $ref. Fetch it before running the proof.',
      );
    }
    return CompatibilityGitTree._(root, (resolved.stdout as String).trim());
  }

  final String root;
  final String commit;

  List<String> segments(String original) {
    if (path.equals(root, original)) return const [];
    if (!path.isWithin(root, original)) {
      throw FormatException(
        'Baseline file is outside the Git repository: $original',
      );
    }
    return path.split(path.relative(original, from: root));
  }

  Future<String> read(String original) =>
      _git(root, ['show', '$commit:${segments(original).join('/')}']);

  Future<List<ContractProject>> projects(String configPath) async {
    final object = '$commit:${segments(configPath).join('/')}';
    final exists = await Process.run('git', [
      'cat-file',
      '-e',
      object,
    ], workingDirectory: root);
    if (exists.exitCode != 0) return const [];
    return ContractProject.parse(
      await read(configPath),
      configPath: configPath,
      packageNameAt: (directory) => packageAt(directory)?.name,
    );
  }

  ({String name, String directory})? packageAt(String directory) {
    if (!path.equals(root, directory) && !path.isWithin(root, directory)) {
      return null;
    }
    for (var current = directory; ; current = path.dirname(current)) {
      final manifest = [...segments(current), 'pubspec.yaml'].join('/');
      final listed = Process.runSync('git', [
        '--literal-pathspecs',
        'ls-tree',
        '--name-only',
        commit,
        '--',
        manifest,
      ], workingDirectory: root);
      if (listed.exitCode != 0) {
        throw FormatException(
          'Cannot locate $commit:$manifest: ${listed.stderr}',
        );
      }
      if ((listed.stdout as String).trim().isNotEmpty) {
        final source = Process.runSync(
          'git',
          ['show', '$commit:$manifest'],
          workingDirectory: root,
          stdoutEncoding: utf8,
        );
        if (source.exitCode != 0) {
          throw FormatException(
            'Cannot read $commit:$manifest: ${source.stderr}',
          );
        }
        if (loadYaml(source.stdout as String) case {
          'name': final String name,
        }) {
          return (name: name, directory: current);
        }
        throw FormatException('Expected a package name in $commit:$manifest');
      }
      if (path.equals(current, root)) return null;
    }
  }
}

Future<String> _git(String directory, List<String> arguments) async {
  final result = await Process.run(
    'git',
    arguments,
    workingDirectory: directory,
    stdoutEncoding: utf8,
    stderrEncoding: utf8,
  );
  if (result.exitCode != 0) {
    throw FormatException(
      'git ${arguments.join(' ')}: ${(result.stderr as String).trim()}',
    );
  }
  return result.stdout as String;
}
