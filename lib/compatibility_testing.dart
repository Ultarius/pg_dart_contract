import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;

import 'src/compatibility.dart';
import 'src/compatibility_git.dart';
import 'src/contract_project.dart';
import 'src/model.dart' show dartLiteral;
import 'src/options.dart';
import 'src/snapshot.dart';
import 'src/validation.dart';

export 'src/contract_project.dart' show ContractProject;

typedef CompatibilityComparison = ({
  List<CompatibilityIssue> issues,
  DbContract previous,
  DbContract candidate,
});

typedef CompatibilityProbe = Future<Object?> Function([List<String> arguments]);

/// The immutable contract and generated client of a supported Git revision.
final class CompatibilityBaseline {
  CompatibilityBaseline._(
    this._project,
    this._previousProject,
    this._tree,
    this._snapshot,
  );

  /// Uses the project's configured baseline unless [base] is supplied.
  ///
  /// Fetch the ref in shallow clones before running this check.
  static Future<CompatibilityBaseline> load(
    ContractProject project, {
    String? base,
  }) async {
    final ref = base ?? project.compatibilityBaseline;
    if (ref == null || ref.trim().isEmpty) {
      throw const FormatException('Set compatibility_baseline to a Git ref');
    }
    final tree = await CompatibilityGitTree.resolve(project, ref);
    final previous = (await tree.projects(project.configPath)).singleWhere(
      (target) => target.name == project.name,
      orElse: () =>
          throw FormatException('Baseline $ref has no target ${project.name}'),
    );
    return CompatibilityBaseline._(
      project,
      previous,
      tree,
      await tree.read(previous.file(previous.snapshot).path),
    );
  }

  final ContractProject _project;
  final ContractProject _previousProject;
  final CompatibilityGitTree _tree;
  final String _snapshot;

  String get commit => _tree.commit;

  /// A release gate compares against the real candidate snapshot on disk.
  Future<CompatibilityComparison> compareSaved() async =>
      compare(await _project.readSaved());

  /// Compares an explicit snapshot, for example an in-memory test fixture.
  CompatibilityComparison compare(Json candidate) {
    final previous = jsonDecode(_snapshot) as Json;
    final previousOptions = _previousProject.optionsFor(previous);
    final candidateOptions = _project.optionsFor(candidate);
    return (
      issues: List.unmodifiable(
        contractCompatibility(
          previous,
          candidate,
          candidateOptions,
          previousOptions: previousOptions,
        ),
      ),
      previous: DbContract.fromJson(_snapshot, previousOptions),
      candidate: DbContract.fromJson(
        encodeSnapshot(candidate),
        candidateOptions,
      ),
    );
  }

  /// Runs [source] with the historical library available as `baseline.dart`.
  ///
  /// The probe prints one JSON value. A historical `callImport` from the
  /// contract's own package or a relative file is extracted from the same
  /// commit. The subprocess resolves packages with an isolated manifest.
  Future<T> withProbe<T>(
    String source,
    Future<T> Function(CompatibilityProbe run) exercise,
  ) async {
    final scratch = await Directory.systemTemp.createTemp('contract-baseline-');
    try {
      final artifact = _previousProject.file(_previousProject.rpcArtifact).path;
      final library = await _extract(scratch, artifact);
      final packages = <Json>[];
      if (_previousProject.options.callImport case final callImport?) {
        final uri = Uri.parse(callImport);
        final segments = uri.pathSegments;
        if (uri.hasAuthority ||
            uri.hasQuery ||
            uri.hasFragment ||
            segments.isEmpty) {
          throw FormatException('Unsupported baseline callImport $callImport');
        }
        if (uri.scheme == 'package' && segments.length > 1) {
          final owner = _tree.packageAt(path.dirname(artifact));
          if (owner == null || owner.name != segments.first) {
            throw FormatException(
              'Expected baseline callImport $callImport in the contract package',
            );
          }
          final lib = path.join(owner.directory, 'lib');
          final imported = path.normalize(
            path.joinAll([lib, ...segments.skip(1)]),
          );
          if (!path.isWithin(lib, imported)) {
            throw FormatException(
              'Unsupported baseline callImport $callImport',
            );
          }
          await _extract(scratch, imported);
          packages.add({
            'name': owner.name,
            'rootUri': Directory(_location(scratch, owner.directory)).uri
                .toString(),
            'packageUri': 'lib/',
          });
        } else if (uri.scheme.isEmpty && !uri.hasAbsolutePath) {
          await _extract(
            scratch,
            path.normalize(path.joinAll([path.dirname(artifact), ...segments])),
          );
        } else {
          throw FormatException('Unsupported baseline callImport $callImport');
        }
      }

      final exported = Uri(
        pathSegments: path.split(
          path.relative(library.path, from: scratch.path),
        ),
      );
      await File(path.join(scratch.path, 'baseline.dart'))
          .writeAsString('export ${dartLiteral(exported.toString())};\n');
      final packageConfig = File(
        path.join(scratch.path, '.dart_tool', 'package_config.json'),
      );
      await packageConfig.parent.create();
      await packageConfig.writeAsString(
        jsonEncode({'configVersion': 2, 'packages': packages}),
      );
      final probe = File(path.join(scratch.path, 'probe.dart'));
      await probe.writeAsString(source);
      return await exercise(([arguments = const []]) async {
        final result = await Process.run(
          Platform.resolvedExecutable,
          ['--packages=${packageConfig.path}', probe.path, ...arguments],
          workingDirectory: scratch.path,
          stdoutEncoding: utf8,
          stderrEncoding: utf8,
        );
        if (result.exitCode != 0) {
          throw StateError(
            'Baseline probe at $commit failed:\n${result.stderr}${result.stdout}',
          );
        }
        return jsonDecode(result.stdout as String);
      });
    } finally {
      await scratch.delete(recursive: true);
    }
  }

  String _location(Directory scratch, String original) =>
      path.joinAll([scratch.path, 'release', ..._tree.segments(original)]);

  Future<File> _extract(Directory scratch, String original) async {
    final source = await _tree.read(original);
    final file = File(_location(scratch, original));
    await file.parent.create(recursive: true);
    return file.writeAsString(source);
  }
}
