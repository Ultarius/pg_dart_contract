import 'dart:convert';
import 'dart:io';

import 'package:dart_style/dart_style.dart';
import 'package:path/path.dart' as path;
import 'package:postgres/postgres.dart' as pg;
import 'package:yaml/yaml.dart';

import 'pg_dart_contract.dart';
import 'src/model.dart' show dartName;
import 'src/project_snapshot.dart';

typedef _Json = Map<String, dynamic>;

/// A checked-in generation configuration. Connection credentials are supplied
/// separately, normally by DATABASE_URL.
final class ContractProject {
  ContractProject._(this.name, this.directory, this._config)
    : snapshot = _config['snapshot'] as String? ?? 'db/contract.snapshot.json',
      outputDirectory = _config['out_dir'] as String? ?? 'lib/generated',
      outputPrefix =
          _config['output_prefix'] as String? ??
          _config['name'] as String? ??
          name,
      options = _options(_config, name);

  /// Reads one project, or all entries in `targets`, in file order. Root fields
  /// provide defaults for each target in a multi-target file.
  static Future<List<ContractProject>> load([
    String configPath = 'pg_dart_contract.yaml',
  ]) async {
    final file = File(configPath).absolute;
    return parse(await file.readAsString(), configPath: file.path);
  }

  /// Parses the configuration from a saved revision or from disk.
  static List<ContractProject> parse(
    String source, {
    required String configPath,
  }) {
    final file = File(configPath).absolute;
    final config = _object(loadYaml(source), file.path);
    final targets = config.remove('targets');
    if (targets == null) {
      return [
        _target(
          config['name'] as String? ?? _required(config, 'api_schema'),
          file,
          config,
        ),
      ];
    }
    final entries = _object(targets, 'targets');
    if (entries.isEmpty) {
      throw const FormatException('No targets are configured');
    }
    return [
      for (final entry in entries.entries)
        _target(entry.key, file, {
          ...config,
          ..._object(entry.value, entry.key),
        }),
    ];
  }

  static ContractProject _target(String name, File file, _Json config) {
    try {
      final project = ContractProject._(name, file.parent.path, config);
      if (!RegExp(r'^[A-Za-z0-9_]+$').hasMatch(project.outputPrefix)) {
        throw const FormatException('Expected an identifier in output_prefix');
      }
      return project;
    } on TypeError {
      throw FormatException('Invalid configuration for $name in ${file.path}');
    }
  }

  final String name;
  final String directory;
  final String snapshot;
  final String outputDirectory;
  final String outputPrefix;
  String get rpcArtifact =>
      path.join(outputDirectory, '${outputPrefix}_contract.g.dart');
  String get tablesArtifact =>
      path.join(outputDirectory, '${outputPrefix}_tables.g.dart');
  final ContractOptions options;
  final _Json _config;

  String get databaseUrlEnvironment =>
      _config['database_url_env'] as String? ?? 'DATABASE_URL';

  File file(String name) => File(path.normalize(path.join(directory, name)));

  /// Takes a consistent read-only snapshot of a database that has already been
  /// migrated. Neither the runner nor the snapshot requires a patch to the DB.
  Future<Map<String, dynamic>> readLive(String databaseUrl) async {
    final declarations = switch (_config['declarations']) {
      final String location => await _readObject(file(location)),
      _ => <String, dynamic>{},
    };
    final pg.Connection connection;
    try {
      connection = await pg.Connection.openFromUrl(databaseUrl);
    } on FormatException catch (error) {
      throw FormatException(
        'Invalid $databaseUrlEnvironment: ${error.message}',
      );
    }
    try {
      return await connection.runTx(
        (session) =>
            readProjectSnapshot(session, options, _config, declarations),
        settings: pg.TransactionSettings(
          accessMode: pg.AccessMode.readOnly,
          isolationLevel: pg.IsolationLevel.repeatableRead,
        ),
      );
    } finally {
      await connection.close();
    }
  }

  Future<Map<String, dynamic>> readSaved() => _readObject(file(snapshot));

  /// Metadata discovery may enable application errors without an explicit
  /// error configuration. Explicit options always keep their meaning.
  ContractOptions optionsFor(Map<String, dynamic> contract) =>
      options.errors == null && (contract['errors'] as Map?)?.isNotEmpty == true
      ? _options(_config, name, discoveredErrors: true)
      : options;

  /// Computes every artifact before writing any file. The same compilation and
  /// gap checks are used by live and offline checks.
  Map<String, String> artifacts(Map<String, dynamic> contract) {
    final options = optionsFor(contract);
    if (contract['apiUsable'] == false) {
      throw FormatException(
        '${options.callerRole} lacks USAGE on ${options.schema}',
      );
    }
    final json = encodeSnapshot(contract);
    final canonical = jsonDecode(json) as _Json;
    DbContract.fromJson(json, options);
    final gaps = contractGaps(canonical, options);
    if (gaps.isNotEmpty) {
      throw FormatException('Contract gaps for $name\n${encodeSnapshot(gaps)}');
    }
    final rpc = rpcArtifact;
    final tables = tablesArtifact;
    if ([
      rpc,
      tables,
    ].any((name) => path.equals(file(name).path, file(snapshot).path))) {
      throw FormatException(
        'The snapshot for $name overlaps a generated Dart file',
      );
    }
    final compiled = compileDartContract(
      canonical,
      options,
      allowEmptyActors: true,
    );
    final formatter = DartFormatter(
      languageVersion: DartFormatter.latestLanguageVersion,
    );
    return {
      snapshot: json,
      rpc: formatter.format(compiled.source, uri: file(rpc).uri),
      if ((contract['tables'] as Map?)?.isNotEmpty ?? false)
        tables: formatter.format(
          generateDartTables(
            canonical,
            options,
            responseEnums: compiled.responseEnums,
            responseEnumImport: path.basename(rpc),
          ),
          uri: file(tables).uri,
        ),
    };
  }

  Future<bool> sync(
    Map<String, String> artifacts, {
    required bool update,
  }) async {
    var match = true;
    for (final MapEntry(key: name, value: content) in artifacts.entries) {
      final target = file(name);
      if (update) await target.parent.create(recursive: true);
      if (!await syncContractFile(target, content, update: update)) {
        match = false;
      }
    }
    final tables = file(tablesArtifact);
    if (!artifacts.containsKey(tablesArtifact) && await tables.exists()) {
      if (update) {
        await tables.delete();
        stdout.writeln('  Removed obsolete ${tables.path}.');
      } else {
        stderr.writeln('  ${tables.path} is obsolete.');
        match = false;
      }
    }
    return match;
  }
}

Future<_Json> _readObject(File file) async =>
    _object(jsonDecode(await file.readAsString()), file.path);

_Json _object(Object? value, String context) {
  if (value is! Map || value.keys.any((key) => key is! String)) {
    throw FormatException('Expected a mapping in $context');
  }
  return {
    for (final entry in value.entries)
      entry.key as String: _plain(entry.value, context),
  };
}

Object? _plain(Object? value, String context) => switch (value) {
  Map() => _object(value, context),
  List() => [for (final item in value) _plain(item, context)],
  _ => value,
};

String _required(_Json config, String key) => switch (config[key]) {
  final String value when value.isNotEmpty => value,
  _ => throw FormatException('Expected $key in the project configuration'),
};

ContractOptions _options(
  _Json config,
  String name, {
  bool discoveredErrors = false,
}) {
  final explicit = (config['options'] as _Json?) ?? const {};
  final errors = explicit['errors'] as _Json?;
  final prefix = dartName(
    config['output_prefix'] as String? ?? config['name'] as String? ?? name,
    upper: true,
  );
  final requireErrors =
      config['require_declared_errors'] as bool? ??
      errors?['requireDeclared'] as bool? ??
      true;
  return ContractOptions.fromJson({
    'rpcClass': '${prefix}Rpc',
    'tablesClass': '${prefix}Tables',
    'actorEnum': '${prefix}Actor',
    ...explicit,
    'schema': _required(config, 'api_schema'),
    'callerRole': _required(config, 'caller_role'),
    'typedCalls': true,
    'roles': {
      ...?(explicit['roles'] as List?),
      ...?(config['audit_roles'] as List?),
    }.toList(),
    'strictNumbers':
        config['strict_numbers'] ?? explicit['strictNumbers'] ?? true,
    if (config['unknown_response_enums'] case final bool value)
      'unknownResponseEnums': value,
    if (errors != null ||
        discoveredErrors ||
        requireErrors ||
        config['errors'] != null ||
        config['failure_function'] != null)
      'errors': {
        'enumName': '${prefix}Error',
        ...?errors,
        'requireDeclared': requireErrors,
      },
  });
}
