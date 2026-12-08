import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:postgres/postgres.dart' as pg;
import 'package:yaml/yaml.dart';

import '../pg_dart_contract.dart';
import 'generator.dart' show compileDartArtifacts;
import 'model.dart' show dartName;
import 'project_snapshot.dart';
import 'security_policy.dart';
import 'tables.dart' show compileDartTables;
import 'testing_generator.dart';
import 'waivers.dart';

typedef _Json = Map<String, dynamic>;

/// A checked-in generation configuration. Connection credentials are supplied
/// separately, by DATABASE_URL or, for each of several targets, by
/// `<TARGET>_DATABASE_URL`.
final class ContractProject {
  ContractProject._(this.name, File configFile, this._config)
    : configPath = configFile.path,
      directory = configFile.parent.path,
      snapshot = _config['snapshot'] as String? ?? 'db/contract.snapshot.json',
      outputDirectory = _outputDirectory(_config),
      outputPrefix = _outputPrefix(_config, name),
      classPrefix = _classPrefix(_config, name),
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
    String? Function(String directory)? packageNameAt,
  }) {
    final file = File(configPath).absolute;
    final config = _object(loadYaml(source), file.path);
    final targets = config.remove('targets');
    if (targets == null) {
      return [
        _target(
          config['name'] as String? ??
              _defaultName(file, config, packageNameAt),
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
          // Each target reads its own database unless the file says otherwise,
          // so a missing variable fails rather than reaching another target's.
          'database_url_env': '${_environmentName(entry.key)}_DATABASE_URL',
          ..._withDefaults(config, _object(entry.value, entry.key)),
        }),
    ];
  }

  static ContractProject _target(String name, File file, _Json config) {
    try {
      final project = ContractProject._(name, file, config);
      if (!RegExp(r'^[A-Za-z0-9_]+$').hasMatch(project.outputPrefix)) {
        throw const FormatException('Expected an identifier in output_prefix');
      }
      for (final key in [
        'require_waiver_review',
        'require_all_waiver_fields',
        'table_writes',
        'testing',
        'include_views',
      ]) {
        if (config[key] case final value? when value is! bool) {
          throw FormatException('Expected a boolean in $key');
        }
      }
      if (config['tables_rpc_import'] case final value?
          when value is! String || value.trim().isEmpty) {
        throw const FormatException(
          'Expected a Dart import in tables_rpc_import',
        );
      }
      for (final key in [
        'testing_output',
        'testing_rpc_import',
        'testing_tables_import',
      ]) {
        if (config[key] case final value?
            when value is! String || value.trim().isEmpty) {
          throw FormatException('Expected a path in $key');
        }
      }
      if (project.testingArtifact case final output?
          when path.split(path.normalize(output)).contains('lib')) {
        throw const FormatException('testing_output must stay outside lib/');
      }
      if (config['exposed_relations'] case final value?
          when value is! List ||
              value.any(
                (item) =>
                    item is! String ||
                    !RegExp(r'^[^.\s]+\.[^.\s]+$').hasMatch(item),
              )) {
        throw const FormatException(
          'Expected qualified relations such as api.prices in exposed_relations',
        );
      }
      if (config['security_waivers'] case final value?
          when value is! Map ||
              value.entries.any(
                (entry) =>
                    entry.key is! String ||
                    !securityWaiverKey.hasMatch(entry.key as String) ||
                    entry.value is! Map,
              )) {
        throw const FormatException(
          'Expected security_waivers to map finding keys, such as '
          'search_path:app.transfer(integer), to waivers with a reason',
        );
      }
      if (project.acceptedBreaks case final file? when file.trim().isEmpty) {
        throw const FormatException('Expected a path in accepted_breaks');
      }
      if (project.compatibilityBaseline case final base?
          when base.trim().isEmpty) {
        throw const FormatException(
          'Expected a Git ref in compatibility_baseline',
        );
      }
      return project;
    } on TypeError {
      throw FormatException('Invalid configuration for $name in ${file.path}');
    }
  }

  final String name;
  final String configPath;
  final String directory;
  final String snapshot;
  final String outputDirectory;
  final String outputPrefix;

  /// Begins the generated Dart names, such as `BoxOfficeRpc`. It follows
  /// [outputPrefix] unless `class_prefix` sets it apart from the file names.
  final String classPrefix;
  String get rpcArtifact =>
      path.join(outputDirectory, '${outputPrefix}_contract.g.dart');
  String get tablesArtifact =>
      _config['tables_output'] as String? ??
      path.join('test', 'generated', '${outputPrefix}_tables.g.dart');
  String? get readsArtifact => _config['test_reads_output'] as String?;
  String? get testingArtifact =>
      _config['testing_output'] as String? ??
      (_config['testing'] == true
          ? path.join('test', 'generated', '${outputPrefix}_testing.g.dart')
          : null);
  String? get coverageFile => _config['coverage_file'] as String?;
  String? get acceptedBreaks => _config['accepted_breaks'] as String?;
  String? get compatibilityBaseline =>
      _config['compatibility_baseline'] as String?;

  /// Tables and views in the API schema that API roles may reach through
  /// PostgREST on purpose. Any other reachable relation stops generation.
  Set<String> get exposedRelations => {
    ...?(_config['exposed_relations'] as List?)?.cast<String>(),
  };

  /// Reviewed exceptions to the default security checks, by finding key, such
  /// as `definer_view:api.daily_totals`. Like compatibility waivers, each needs
  /// a reason and an owner, review tag or expiry, whatever
  /// `require_waiver_review` says: that setting relaxes coverage waivers only.
  Map<String, Object?> get securityWaivers => {
    ...?(_config['security_waivers'] as Map?)?.cast<String, Object?>(),
  };

  /// Whether every coverage, compatibility and security waiver needs an owner,
  /// a review tag and an expiry date, besides its reason.
  bool get requireAllWaiverFields =>
      _config['require_all_waiver_fields'] == true;

  Iterable<String> get artifactPaths => [
    snapshot,
    rpcArtifact,
    tablesArtifact,
    ?readsArtifact,
    ?testingArtifact,
    ?coverageFile,
    ?acceptedBreaks,
  ];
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
  /// gap checks are used by live and offline checks. [format] formats the Dart
  /// written to a destination unless the project sets `format_dart: false`.
  ///
  /// `artifacts` from `package:pg_dart_contract/project.dart` passes
  /// dart_style. It lives there because dart_style brings in the analyzer,
  /// which code that only runs tests should not have to compile.
  Map<String, String> compileArtifacts(
    Map<String, dynamic> contract, {
    required String Function(String source, Uri destination) format,
  }) {
    final options = optionsFor(contract);
    if (contract['apiUsable'] == false) {
      throw FormatException(
        '${options.callerRole} lacks USAGE on ${options.schema}',
      );
    }
    _checkExposure(contract, options.schema);
    _checkSecurity(contract);
    final json = encodeSnapshot(contract);
    final canonical = jsonDecode(json) as _Json;
    DbContract.fromJson(json, options);
    final gaps = contractGaps(canonical, options);
    if (coverageFile == null && gaps.isNotEmpty) {
      throw FormatException('Contract gaps for $name\n${encodeSnapshot(gaps)}');
    }
    final rpc = rpcArtifact;
    final tables = tablesArtifact;
    final paths = <String>[];
    for (final artifact in artifactPaths) {
      final destination = file(artifact).path;
      if (paths.any((existing) => path.equals(existing, destination))) {
        throw FormatException('Multiple artifacts use $destination');
      }
      paths.add(destination);
    }
    final compiled = compileDartArtifacts(
      canonical,
      options,
      prefix: classPrefix,
      allowEmptyActors: true,
      includeRpcArgument: _config['table_writes'] == true,
    );
    String dart(String source, String output) => _config['format_dart'] == false
        ? source
        : format(source, file(output).uri);
    String importFrom(String artifact, String output) => path.posix.joinAll(
      path.split(
        path.relative(file(artifact).path, from: file(output).parent.path),
      ),
    );
    late final rpcPackageImport = _packageImport(file(rpc));
    final tableArtifacts = (canonical['tables'] as Map?)?.isNotEmpty == true
        ? compileDartTables(
            canonical,
            options,
            responseEnums: compiled.responseEnums,
            responseEnumImport:
                _config['tables_rpc_import'] as String? ??
                rpcPackageImport ??
                importFrom(rpc, tables),
            tableWrites: _config['table_writes'] == true,
          )
        : null;
    final artifacts = {
      snapshot: json,
      rpc: dart(compiled.source, rpc),
      if (tableArtifacts != null) tables: dart(tableArtifacts.source, tables),
    };
    if (testingArtifact case final output?) {
      artifacts[output] = dart(
        generateDartTesting(
          canonical,
          options,
          compiled,
          target: name,
          rpcImport:
              _config['testing_rpc_import'] as String? ??
              _config['tables_rpc_import'] as String? ??
              rpcPackageImport ??
              importFrom(rpc, output),
          tablesImport:
              _config['testing_tables_import'] as String? ??
              importFrom(tables, output),
          tables: tableArtifacts,
        ),
        output,
      );
    }
    if (readsArtifact case final output?) {
      artifacts[output] = dart(
        generateDartTestReads(canonical, options),
        output,
      );
    }
    return artifacts;
  }

  /// PostgREST serves every table and view in the API schema, so one that an API
  /// role can reach is part of the API whether the contract describes it or not.
  void _checkExposure(Map<String, dynamic> contract, String schema) {
    final relations = (contract['apiRelations'] as Map?) ?? const {};
    String reach(Map access) => [
      for (final MapEntry(:key, :value) in access.entries)
        '$key (${(value as List).join(', ')})',
    ].join(', ');
    final problems = [
      for (final MapEntry(key: name, value: details as Map)
          in relations.entries)
        if ((details['access'] as Map).isNotEmpty &&
            !exposedRelations.contains(name))
          '$name is served by PostgREST to ${reach(details['access'] as Map)}. '
              'Revoke those privileges, move it out of $schema, or list it in exposed_relations.',
      for (final name in exposedRelations)
        if (((relations[name] as Map?)?['access'] as Map?)?.isNotEmpty != true)
          '$name is listed in exposed_relations, but no API role can reach it in $schema.',
    ];
    if (problems.isNotEmpty) {
      throw FormatException(
        'API relations of $name\n  ${problems.join('\n  ')}',
      );
    }
  }

  /// Refuses what capture found unsafe, unless `security_waivers` names the
  /// finding with a reviewed waiver. A waiver that no finding needs is refused
  /// too, so it can't outlive the problem and cover a new one.
  void _checkSecurity(Map<String, dynamic> contract) {
    final findings = securityFindings(contract, exposed: exposedRelations);
    final waivers = securityWaivers;
    final now = DateTime.now();
    final problems = <String>[];
    for (final MapEntry(:key, value: reasons) in findings.entries) {
      final explanation = reasons.join(' ');
      if (!waivers.containsKey(key)) {
        problems.add('$key: $explanation');
      } else if (waiverProblem(
            waivers[key],
            now,
            complete: requireAllWaiverFields,
          )
          case final problem?) {
        problems.add('$key: the waiver $problem. $explanation');
      }
    }
    for (final key in waivers.keys) {
      if (!findings.containsKey(key)) {
        problems.add('$key: the waiver is obsolete because nothing needs it.');
      }
    }
    if (problems.isNotEmpty) {
      throw FormatException(
        'Security checks of $name\n  ${problems.join('\n  ')}\n'
        '  Fix these in SQL, or waive one under security_waivers with its key '
        'and a reviewed reason.',
      );
    }
  }

  /// Applies the configured reviewed gap policy without syncing generated Dart.
  Future<bool> checkCoverage(
    Map<String, dynamic> contract, {
    required bool update,
  }) async {
    final location = coverageFile;
    if (location == null) return true;
    final target = file(location);
    if (update) await target.parent.create(recursive: true);
    return syncCoverageFile(
      target,
      contractGaps(contract, optionsFor(contract)),
      update: update,
      reviewedOnly: true,
      requireReviewMetadata: _config['require_waiver_review'] != false,
      requireAllFields: requireAllWaiverFields,
      aspects: const {'input', 'output', 'errors', 'traits', 'scenarios'},
    );
  }

  /// Requires exact waivers for [issues] and rejects entries that are resolved
  /// or expired. Waivers belong to the baseline named in the file.
  Future<bool> checkCompatibility(
    String base,
    List<CompatibilityIssue> issues,
  ) async {
    final location = acceptedBreaks;
    final waivers = <String, bool>{};
    var valid = true;
    if (location != null) {
      final saved = await _readObject(file(location));
      if (saved['base'] != base || saved['breaks'] is! List) {
        throw FormatException('$location must name base $base and list breaks');
      }
      final now = DateTime.now();
      for (final entry in saved['breaks'] as List) {
        if (entry case {'fingerprint': final String fingerprint}
            when RegExp(r'^v1:[0-9a-f]{64}$').hasMatch(fingerprint)) {
          if (waivers.containsKey(fingerprint)) {
            throw FormatException(
              'Duplicate compatibility waiver in $location: $fingerprint',
            );
          }
          final problem = waiverProblem(
            entry,
            now,
            complete: requireAllWaiverFields,
          );
          waivers[fingerprint] = problem == null;
          if (problem != null) {
            stderr.writeln('$location: $fingerprint $problem.');
            valid = false;
          }
        } else {
          throw FormatException(
            'Expected a compatibility fingerprint in $location. Run compat to see the fingerprint for each issue.',
          );
        }
      }
    }
    final present = {for (final issue in issues) ?issue.fingerprint};
    for (final fingerprint in waivers.keys.toSet().difference(present)) {
      stderr.writeln(
        '$location: compatibility waiver is obsolete for $fingerprint',
      );
      valid = false;
    }
    for (final issue in issues) {
      final fingerprint = issue.fingerprint;
      if (waivers[fingerprint] == true) {
        stdout.writeln('$name: waived $issue');
      } else {
        stderr.writeln('$name: $issue');
        if (fingerprint != null) stderr.writeln('  fingerprint: $fingerprint');
        valid = false;
      }
    }
    return valid;
  }

  Future<bool> sync(
    Map<String, String> artifacts, {
    required bool update,
  }) async {
    if (coverageFile != null &&
        !await checkCoverage(
          jsonDecode(artifacts[snapshot]!) as _Json,
          update: update,
        )) {
      return false;
    }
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

String _outputDirectory(_Json config) =>
    config['out_dir'] as String? ?? 'lib/generated';

String _outputPrefix(_Json config, String name) =>
    config['output_prefix'] as String? ?? config['name'] as String? ?? name;

String _classPrefix(_Json config, String name) =>
    switch (config['class_prefix']) {
      null => dartName(_outputPrefix(config, name), upper: true),
      final String prefix
          when RegExp(r'^[A-Z][A-Za-z0-9]*$').hasMatch(prefix) =>
        prefix,
      _ => throw const FormatException(
        'Expected an UpperCamelCase Dart name in class_prefix',
      ),
    };

/// `plantera` becomes `PLANTERA` and `boxOffice` or `box-office` `BOX_OFFICE`.
String _environmentName(String target) => target
    .replaceAllMapped(
      RegExp(r'([a-z0-9])([A-Z])'),
      (match) => '${match[1]}_${match[2]}',
    )
    .replaceAll(RegExp(r'[^A-Za-z0-9]+'), '_')
    .replaceAll(RegExp(r'^_+|_+$'), '')
    .toUpperCase();

String _defaultName(
  File configFile,
  _Json config,
  String? Function(String directory)? packageNameAt,
) {
  final directory = configFile.parent.path;
  final lookup = packageNameAt ?? _localPackageName;
  final name =
      lookup(path.normalize(path.join(directory, _outputDirectory(config)))) ??
      lookup(directory);
  if (name == null) {
    throw FormatException(
      'Set name or add a pubspec.yaml for ${configFile.path}',
    );
  }
  return name;
}

String? _localPackageName(String directory) {
  final pubspec = _owningPubspec(directory);
  return pubspec == null ? null : _packageName(pubspec);
}

File? _owningPubspec(String directory) {
  var current = Directory(directory);
  while (true) {
    final pubspec = File(path.join(current.path, 'pubspec.yaml'));
    if (pubspec.existsSync()) return pubspec;
    final parent = current.parent;
    if (path.equals(parent.path, current.path)) return null;
    current = parent;
  }
}

String _packageName(File pubspec) {
  final yaml = loadYaml(pubspec.readAsStringSync());
  if (yaml case {'name': final String name}
      when RegExp(r'^[a-z_][a-z0-9_]*$').hasMatch(name)) {
    return name;
  }
  throw FormatException('Expected a Dart package name in ${pubspec.path}');
}

String? _packageImport(File artifact) {
  final pubspec = _owningPubspec(artifact.parent.path);
  if (pubspec == null) return null;
  final lib = path.join(pubspec.parent.path, 'lib');
  if (!path.isWithin(lib, artifact.path)) return null;
  return Uri(
    scheme: 'package',
    pathSegments: [
      _packageName(pubspec),
      ...path.split(path.relative(artifact.path, from: lib)),
    ],
  ).toString();
}

_Json _object(Object? value, String context) {
  if (value is! Map || value.keys.any((key) => key is! String)) {
    throw FormatException('Expected a mapping in $context');
  }
  return {
    for (final entry in value.entries)
      entry.key as String: _plain(entry.value, context),
  };
}

/// Applies a target over the root defaults. Mappings merge key by key, so a
/// target names only what differs, such as one field of a shared dispatcher.
/// Lists and other values replace the default, and `null` removes it.
_Json _withDefaults(_Json defaults, _Json target) {
  final merged = {...defaults};
  for (final MapEntry(:key, :value) in target.entries) {
    switch ((defaults[key], value)) {
      case (_, null):
        merged.remove(key);
      case (final _Json shared, final _Json own):
        merged[key] = _withDefaults(shared, own);
      default:
        merged[key] = value;
    }
  }
  return merged;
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
  final prefix = _classPrefix(config, name);
  final requireErrors =
      config['require_declared_errors'] as bool? ??
      errors?['requireDeclared'] as bool? ??
      true;
  return ContractOptions.fromJson({
    'rpcClass': '${prefix}Rpc',
    'tablesClass': '${prefix}Tables',
    'actorEnum': '${prefix}Actor',
    ...explicit,
    if (explicit['dispatcher'] case final _Json dispatcher)
      'dispatcher': {'inputClass': '${prefix}Action', ...dispatcher},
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
