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
    final configured = await ContractProject.load(config);
    final projects = configured.where(
      (project) => target == null || project.name == target,
    );
    if (command.name == 'compat') {
      await _compat(configured, projects, command.option('base')!, config);
      if (projects.isEmpty && exitCode == 0) {
        throw FormatException('Unknown target $target');
      }
      return;
    }
    if (projects.isEmpty) throw FormatException('Unknown target $target');

    final offline = command.name == 'check' && command.flag('offline');
    final update = command.name == 'generate';
    final plans = <ContractProject, Map<String, String>>{};
    final destinations = <String>{};
    for (final project in configured) {
      for (final name in project.artifactPaths) {
        final destination = project.file(name).path;
        if (!destinations.add(destination)) {
          throw FormatException('Multiple artifacts use $destination');
        }
      }
    }
    for (final project in projects) {
      stdout.writeln(
        '${project.name} (${offline ? 'saved' : 'live'} snapshot)',
      );
      final artifacts = project.artifacts(
        offline
            ? await project.readSaved()
            : await project.readLive(_url(project)),
      );
      plans[project] = artifacts;
    }
    for (final MapEntry(key: project, value: artifacts) in plans.entries) {
      if (await project.sync(artifacts, update: update)) {
        final result = project.coverageFile == null
            ? 'zero contract gaps'
            : 'coverage checked';
        stdout.writeln('${project.name}: $result');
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
  List<ContractProject> configured,
  Iterable<ContractProject> selected,
  String base,
  String config,
) async {
  final local = File(base);
  if (await local.exists()) {
    final baseline = await local.readAsString();
    for (final project in selected) {
      await _compare(project, baseline, project);
    }
    return;
  }
  final anchor = configured.first;
  final revision = (await _git(anchor, [
    'rev-parse',
    '--verify',
    '--end-of-options',
    '$base^{commit}',
  ])).trim();
  final prefix = (await _git(anchor, ['rev-parse', '--show-prefix'])).trim();
  final configObject = _object(revision, prefix, path.basename(config));
  final hasConfig = await Process.run('git', [
    'cat-file',
    '-e',
    configObject,
  ], workingDirectory: anchor.directory);
  final previous = {
    if (hasConfig.exitCode == 0)
      for (final project in ContractProject.parse(
        await _git(anchor, ['show', configObject]),
        configPath: config,
      ))
        project.name: project,
  };
  final removed = previous.keys.toSet().difference(
    configured.map((project) => project.name).toSet(),
  );
  for (final name in removed.toList()..sort()) {
    stderr.writeln('target_removed:$name: Target was removed from the config');
    exitCode = 1;
  }
  for (final project in selected) {
    final baselineProject = previous[project.name] ?? project;
    final baseline = await _git(project, [
      'show',
      _object(revision, prefix, baselineProject.snapshot),
    ]);
    await _compare(project, baseline, baselineProject);
  }
}

Future<void> _compare(
  ContractProject project,
  String baseline,
  ContractProject baselineProject,
) async {
  final candidate = await project.readSaved();
  final previous = jsonDecode(baseline) as Map<String, dynamic>;
  final issues = contractCompatibility(
    previous,
    candidate,
    project.optionsFor(candidate),
    previousOptions: baselineProject.optionsFor(previous),
  );
  for (final issue in issues) {
    stderr.writeln('${project.name}: $issue');
  }
  if (issues.isNotEmpty) {
    exitCode = 1;
  } else {
    project.artifacts(candidate);
    if (!await project.checkCoverage(candidate, update: false)) exitCode = 1;
  }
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
