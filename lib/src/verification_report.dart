import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:yaml/yaml.dart';

import 'contract_project.dart';

/// What one run of `check` or `compat` verified, for CI to keep as the record
/// of a change: the snapshot and files it compared, by SHA-256, the waivers in
/// force, and each problem it found. [format] changes only when a reader of
/// the old format would misread the new one.
final class VerificationReport {
  VerificationReport(this.command, this.arguments)
    : startedAt = DateTime.now().toUtc();

  static const format = 1;

  final String command;
  final List<String> arguments;
  final DateTime startedAt;
  final _targets = <ReportTarget>[];

  /// Problems that belong to no one target, such as an orphaned artifact.
  final problems = <String>[];

  /// The error that a target recorded, so the command doesn't record it twice.
  Object? _attributed;

  ReportTarget target(String name) {
    final target = ReportTarget._(this, name);
    _targets.add(target);
    return target;
  }

  /// Records [error], which stopped the command, unless a target did.
  void stoppedBy(Object error) {
    if (!identical(error, _attributed)) problems.add(_message(error));
  }

  Future<void> write(String location, {required bool passed}) async {
    final file = File(location);
    await file.parent.create(recursive: true);
    await file.writeAsString(
      '${const JsonEncoder.withIndent('  ').convert({
        'format': format,
        'command': command,
        'arguments': arguments,
        'passed': passed,
        'startedAt': startedAt.toIso8601String(),
        'finishedAt': DateTime.now().toUtc().toIso8601String(),
        'dart': Platform.version,
        'pgDartContract': await _packageVersion(),
        'targets': [for (final target in _targets) target._json],
        'problems': problems,
      })}\n',
    );
  }
}

/// What a report says about one target.
final class ReportTarget {
  ReportTarget._(this._report, this.name);

  final VerificationReport _report;
  final String name;
  final facts = <String, Object?>{};
  final problems = <String>[];
  bool? passed;

  /// Runs [body], keeping each line it writes to stderr as a problem of this
  /// target, and the error that ends it.
  Future<T> capture<T>(FutureOr<T> Function() body) async {
    // One for the whole run: the zone asks for stderr at every use.
    final kept = _KeptLines(stderr, problems);
    try {
      return await IOOverrides.runZoned(
        () async => await body(),
        stderr: () => kept,
      );
    } catch (error) {
      kept.end();
      problems.add(_message(error));
      passed = false;
      _report._attributed = error;
      rethrow;
    } finally {
      kept.end();
    }
  }

  Map<String, Object?> get _json => {
    'name': name,
    ...facts,
    'passed': passed ?? problems.isEmpty,
    'problems': problems,
  };
}

/// The SHA-256 of [text], as UTF-8.
String sha256Text(String text) => '${sha256.convert(utf8.encode(text))}';

/// The waivers in force for [project]: its security waivers, the reviewed gaps
/// of its coverage file and, with [compatibility], its accepted breaks.
Future<Map<String, Object?>> projectWaivers(
  ContractProject project, {
  bool compatibility = false,
}) async {
  Future<Object?> read(String? location, String key) async {
    if (location == null) return null;
    final file = project.file(location);
    if (!await file.exists()) return null;
    return (jsonDecode(await file.readAsString()) as Map)[key];
  }

  return {
    if (project.securityWaivers.isNotEmpty) 'security': project.securityWaivers,
    'coverage': ?await read(project.coverageFile, 'gaps'),
    if (compatibility)
      'compatibility': ?await read(project.acceptedBreaks, 'breaks'),
  };
}

String _message(Object error) => switch (error) {
  FormatException(:final message) => message,
  StateError(:final message) => message,
  _ => '$error',
};

/// The version of this package, from its pubspec, wherever pub put it.
Future<String?> _packageVersion() async {
  final library = await Isolate.resolvePackageUri(
    Uri.parse('package:pg_dart_contract/pg_dart_contract.dart'),
  );
  if (library == null || library.scheme != 'file') return null;
  final pubspec = File.fromUri(library.resolve('../pubspec.yaml'));
  if (!await pubspec.exists()) return null;
  final version = (loadYaml(await pubspec.readAsString()) as Map?)?['version'];
  return version is String ? version : null;
}

/// Shows what is written, as stderr would, and keeps each whole line.
final class _KeptLines implements Stdout {
  _KeptLines(this._shown, this._lines);

  final Stdout _shown;
  final List<String> _lines;
  final _partial = StringBuffer();

  void _keep(String text) {
    _partial.write(text);
    final lines = _partial.toString().split('\n');
    _partial
      ..clear()
      ..write(lines.removeLast());
    _lines.addAll(lines.where((line) => line.trim().isNotEmpty));
  }

  /// Keeps a last line that ended without a line break.
  void end() => _keep('\n');

  @override
  void write(Object? object) {
    _shown.write(object);
    _keep('$object');
  }

  @override
  void writeln([Object? object = '']) {
    _shown.writeln(object);
    _keep('$object\n');
  }

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      write(objects.join(separator));

  @override
  void writeCharCode(int charCode) => write(String.fromCharCode(charCode));

  @override
  void add(List<int> data) {
    _shown.add(data);
    _keep(encoding.decode(data));
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _shown.addError(error, stackTrace);

  @override
  Future<void> addStream(Stream<List<int>> stream) => stream.forEach(add);

  @override
  Future<void> close() => _shown.close();

  @override
  Future<void> get done => _shown.done;

  @override
  Future<void> flush() => _shown.flush();

  @override
  Encoding get encoding => _shown.encoding;

  @override
  set encoding(Encoding encoding) => _shown.encoding = encoding;

  @override
  bool get hasTerminal => _shown.hasTerminal;

  @override
  int get terminalColumns => _shown.terminalColumns;

  @override
  int get terminalLines => _shown.terminalLines;

  @override
  bool get supportsAnsiEscapes => _shown.supportsAnsiEscapes;

  @override
  IOSink get nonBlocking => _shown.nonBlocking;

  @override
  String get lineTerminator => _shown.lineTerminator;

  @override
  set lineTerminator(String lineTerminator) =>
      _shown.lineTerminator = lineTerminator;
}
