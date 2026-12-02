import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as path;
import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:pg_dart_contract/project.dart';

Future<void> main(List<String> arguments) async {
  final parser = ArgParser()
    ..addOption('config', defaultsTo: 'pg_dart_contract.yaml')
    ..addOption('target')
    ..addFlag('help', abbr: 'h', negatable: false)
    ..addCommand('generate')
    ..addCommand('check', ArgParser()..addFlag('offline', negatable: false))
    ..addCommand('compat', ArgParser()..addOption('base', mandatory: true));
  try {
    final args = parser.parse(arguments);
    if (args.flag('help') || (args.command == null && arguments.isEmpty)) {
      stdout.writeln(
        'dart run pg_dart_contract [--config FILE] [--target NAME] '
        'generate | check [--offline] | compat --base REF_OR_FILE',
      );
      return;
    }
    final command = args.command;
    if (command == null || args.rest.isNotEmpty || command.rest.isNotEmpty) {
      throw const FormatException(
        'Use generate, check, or compat (see --help)',
      );
    }
    final config = args.option('config')!;
    final target = args.option('target');
    final projects = (await ContractProject.load(config))
        .where((project) => target == null || project.name == target);
    if (projects.isEmpty) throw FormatException('Unknown target $target');
    if (command.name == 'compat') {
      for (final project in projects) {
        await _compat(project, command.option('base')!, config);
      }
      return;
    }

    final offline = command.name == 'check' && command.flag('offline');
    final update = command.name == 'generate';
    final plans = <ContractProject, Map<String, String>>{};
    final destinations = <String>{};
    for (final project in projects) {
      stdout.writeln(
        '${project.name} (${offline ? 'saved' : 'live'} snapshot)',
      );
      final artifacts = project.artifacts(
        offline
            ? await project.readSaved()
            : await project.readLive(_url(project)),
      );
      for (final name in artifacts.keys) {
        final destination = project.file(name).path;
        if (!destinations.add(destination)) {
          throw FormatException('Multiple artifacts write $destination');
        }
      }
      plans[project] = artifacts;
    }
    for (final MapEntry(key: project, value: artifacts) in plans.entries) {
      if (await project.sync(artifacts, update: update)) {
        stdout.writeln('${project.name}: zero contract gaps');
      } else {
        exitCode = 1;
      }
    }
  } on Exception catch (error) {
    stderr.writeln(error);
    exitCode = 1;
  }
}

String _url(ContractProject contract) =>
    Platform.environment[contract.databaseUrlEnvironment] ??
    (throw FormatException(
      'Set ${contract.databaseUrlEnvironment} for ${contract.name}',
    ));

Future<void> _compat(
  ContractProject project,
  String base,
  String config,
) async {
  final local = File(base);
  final String baseline;
  ContractProject? baselineProject;
  if (await local.exists()) {
    baseline = await local.readAsString();
  } else {
    final revision = (await _git(project, [
      'rev-parse',
      '--verify',
      '--end-of-options',
      '$base^{commit}',
    ])).trim();
    final prefix = (await _git(project, ['rev-parse', '--show-prefix'])).trim();
    final configObject = _object(revision, prefix, path.basename(config));
    final hasConfig = await Process.run('git', [
      'cat-file',
      '-e',
      configObject,
    ], workingDirectory: project.directory);
    var baselineSnapshot = project.snapshot;
    if (hasConfig.exitCode == 0) {
      baselineProject = ContractProject.parse(
        await _git(project, ['show', configObject]),
        configPath: config,
      ).where((candidate) => candidate.name == project.name).firstOrNull;
      baselineSnapshot = baselineProject?.snapshot ?? project.snapshot;
    }
    baseline = await _git(project, [
      'show',
      _object(revision, prefix, baselineSnapshot),
    ]);
  }
  final candidate = await project.readSaved();
  final previous = jsonDecode(baseline) as Map<String, dynamic>;
  project.artifacts(candidate);
  final issues = contractCompatibility(
    previous,
    candidate,
    project.optionsFor(candidate),
    previousOptions: (baselineProject ?? project).optionsFor(previous),
  );
  for (final issue in issues) {
    stderr.writeln('${project.name}: $issue');
  }
  if (issues.isNotEmpty) exitCode = 1;
}

String _object(String revision, String prefix, String file) {
  final relative = path.posix.normalize('$prefix${file.replaceAll(r'\', '/')}');
  return '$revision:$relative';
}

Future<String> _git(ContractProject project, List<String> args) async {
  final result = await Process.run(
    'git',
    args,
    workingDirectory: project.directory,
  );
  if (result.exitCode != 0) {
    throw FormatException((result.stderr as String).trim());
  }
  return result.stdout as String;
}
