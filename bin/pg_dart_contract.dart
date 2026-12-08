import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as path;
import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:pg_dart_contract/project.dart';
import 'package:pg_dart_contract/src/compatibility_git.dart';
import 'package:pg_dart_contract/src/verification_report.dart';

Future<void> main(List<String> arguments) async {
  final parser = ArgParser()
    ..addOption('config', defaultsTo: 'pg_dart_contract.yaml')
    ..addOption('target')
    ..addFlag('help', abbr: 'h', negatable: false)
    ..addCommand('generate')
    ..addCommand(
      'check',
      ArgParser()
        ..addFlag('offline', negatable: false)
        ..addOption('report'),
    )
    ..addCommand(
      'compat',
      ArgParser()
        ..addOption('base')
        ..addOption('report'),
    );
  VerificationReport? report;
  String? reportFile;
  try {
    final args = parser.parse(arguments);
    if (args.flag('help') || (args.command == null && arguments.isEmpty)) {
      stdout.writeln(
        'dart run pg_dart_contract [--config FILE] [--target NAME] '
        'generate | check [--offline] [--report FILE] '
        '| compat [--base REF_OR_FILE] [--report FILE]',
      );
      return;
    }
    final command = args.command;
    if (command == null || args.rest.isNotEmpty || command.rest.isNotEmpty) {
      throw const FormatException(
        'Use generate, check, or compat (see --help)',
      );
    }
    if (command.options.contains('report')) {
      reportFile = command.option('report');
      if (reportFile != null) {
        report = VerificationReport(command.name!, arguments);
      }
    }
    final config = args.option('config')!;
    final target = args.option('target');
    final configured = await ContractProject.load(config);
    final projects = configured.where(
      (project) => target == null || project.name == target,
    );
    if (command.name == 'compat') {
      if (command.option('base') case final base?) {
        await _compat(configured, projects, base, report);
        if (projects.isEmpty && exitCode == 0) {
          throw FormatException('Unknown target $target');
        }
      } else {
        if (projects.isEmpty) throw FormatException('Unknown target $target');
        final byBase = <String, List<ContractProject>>{};
        for (final project in projects) {
          final base = project.compatibilityBaseline;
          if (base == null) {
            throw FormatException(
              'Set compatibility_baseline or pass --base for ${project.name}',
            );
          }
          (byBase[base] ??= []).add(project);
        }
        for (final entry in byBase.entries) {
          await _compat(configured, entry.value, entry.key, report);
        }
      }
      return;
    }
    if (projects.isEmpty) throw FormatException('Unknown target $target');

    final offline = command.name == 'check' && command.flag('offline');
    final update = command.name == 'generate';
    final plans = <ContractProject, Map<String, String>>{};
    final records = <ContractProject, ReportTarget?>{};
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
      final record = records[project] = report?.target(project.name);
      final artifacts = await _run(record, () async {
        final snapshot = offline
            ? await project.readSaved()
            : await project.readLive(_url(project));
        return project.artifacts(snapshot);
      });
      plans[project] = artifacts;
      record?.facts.addAll({
        'snapshot': {
          'path': _portable(project.snapshot),
          'source': offline ? 'saved' : 'live',
          'sha256': sha256Text(artifacts[project.snapshot]!),
        },
        'artifacts': {
          for (final MapEntry(:key, :value) in artifacts.entries)
            if (key != project.snapshot) _portable(key): sha256Text(value),
        },
        'waivers': await projectWaivers(project),
      });
    }
    for (final MapEntry(key: project, value: artifacts) in plans.entries) {
      final record = records[project];
      final synced = await _run(
        record,
        () => project.sync(artifacts, update: update),
      );
      record?.passed = synced;
      if (synced) {
        final result = project.coverageFile == null
            ? 'zero contract gaps'
            : 'coverage checked';
        stdout.writeln('${project.name}: $result');
      } else {
        exitCode = 1;
      }
    }
    if (!update && target == null && !await _checkOrphanedDart(plans, report)) {
      exitCode = 1;
    }
  } on Exception catch (error) {
    report?.stoppedBy(error);
    stderr.writeln(error);
    exitCode = 1;
  } catch (error) {
    // A bug, which still fails the report before it ends the command.
    report?.stoppedBy(error);
    exitCode = 1;
    rethrow;
  } finally {
    if (report != null) {
      await report.write(reportFile!, passed: exitCode == 0);
    }
  }
}

/// Runs [body], recorded under [target] when the command writes a report.
Future<T> _run<T>(ReportTarget? target, Future<T> Function() body) =>
    target == null ? body() : target.capture(body);

Future<bool> _checkOrphanedDart(
  Map<ContractProject, Map<String, String>> plans,
  VerificationReport? report,
) async {
  final expected = {
    for (final entry in plans.entries)
      for (final name in entry.value.keys)
        if (name.endsWith('.g.dart'))
          path.canonicalize(entry.key.file(name).path),
  };
  final headers = {
    '// Generated by pg_dart_contract. Do not edit.',
    for (final project in plans.keys)
      '// Generated by ${project.options.generatorPath}. Do not edit.',
  };
  final prefixLength =
      headers
          .map((header) => utf8.encode(header).length)
          .reduce((a, b) => a > b ? a : b) +
      2;
  final root = Directory(plans.keys.first.directory);
  final orphans = <String>[];
  await for (final file in _generatedDartCandidates(root)) {
    if (expected.contains(path.canonicalize(file.path))) continue;
    final lines = file
        .openRead(0, prefixLength)
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter());
    final first = await lines.firstWhere((_) => true, orElse: () => '');
    if (headers.contains(first)) {
      orphans.add(path.relative(file.path, from: root.path));
    }
  }
  for (final name in orphans..sort()) {
    stderr.writeln('Orphaned pg_dart_contract artifact: $name');
    report?.problems.add('Orphaned pg_dart_contract artifact: $name');
  }
  return orphans.isEmpty;
}

Stream<File> _generatedDartCandidates(Directory root) async* {
  const ignored = {'.git', '.dart_tool', '.fvm', 'build', 'node_modules'};
  await for (final entry in root.list(followLinks: false)) {
    if (entry is Directory && !ignored.contains(path.basename(entry.path))) {
      yield* _generatedDartCandidates(entry);
    } else if (entry is File && entry.path.endsWith('.g.dart')) {
      yield entry;
    }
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
  VerificationReport? report,
) async {
  final local = File(base);
  if (await local.exists()) {
    final baseline = await local.readAsString();
    for (final project in selected) {
      await _compare(project, baseline, project, base, report);
    }
    return;
  }
  final anchor = configured.first;
  final tree = await CompatibilityGitTree.resolve(anchor, base);
  final previous = {
    for (final project in await tree.projects(anchor.configPath))
      project.name: project,
  };
  final removed = previous.keys.toSet().difference(
    configured.map((project) => project.name).toSet(),
  );
  for (final name in removed.toList()..sort()) {
    stderr.writeln('target_removed:$name: Target was removed from the config');
    report?.problems.add(
      'target_removed:$name: Target was removed from the config',
    );
    exitCode = 1;
  }
  for (final project in selected) {
    final baselineProject = previous[project.name] ?? project;
    final baseline = await tree.read(
      baselineProject.file(baselineProject.snapshot).path,
    );
    await _compare(project, baseline, baselineProject, base, report);
  }
}

Future<void> _compare(
  ContractProject project,
  String baseline,
  ContractProject baselineProject,
  String base,
  VerificationReport? report,
) async {
  final record = report?.target(project.name);
  final passed = await _run(record, () async {
    final candidate = await project.readSaved();
    final previous = jsonDecode(baseline) as Map<String, dynamic>;
    final issues = contractCompatibility(
      previous,
      candidate,
      project.optionsFor(candidate),
      previousOptions: baselineProject.optionsFor(previous),
    );
    record?.facts.addAll({
      'base': base,
      'baselineSha256': sha256Text(baseline),
      'snapshot': {
        'path': _portable(project.snapshot),
        'sha256': sha256Text(encodeSnapshot(candidate)),
      },
      'issues': [
        for (final issue in issues)
          {'issue': '$issue', 'fingerprint': ?issue.fingerprint},
      ],
      'waivers': await projectWaivers(project, compatibility: true),
    });
    if (!await project.checkCompatibility(base, issues)) return false;
    project.artifacts(candidate);
    return project.checkCoverage(candidate, update: false);
  });
  record?.passed = passed;
  if (!passed) exitCode = 1;
}

/// [name] with forward slashes, so a report reads the same from any system.
String _portable(String name) => path.posix.joinAll(path.split(name));
