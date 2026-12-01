import 'dart:convert';
import 'dart:io';

import 'package:pg_dart_contract/pg_dart_contract.dart';

Map<String, dynamic> _read(String path) {
  final Object? json;
  try {
    json = jsonDecode(File(path).readAsStringSync());
  } on FormatException catch (error) {
    throw FormatException('$path: ${error.message}');
  }
  return json is Map<String, dynamic>
      ? json
      : throw FormatException('$path: Expected a JSON object');
}

ContractOptions _options(String path) {
  final json = _read(path);
  try {
    return ContractOptions.fromJson(json);
  } on TypeError catch (error) {
    throw FormatException('$path: Invalid contract options ($error)');
  }
}

void main(List<String> args) {
  if (args.length < 3 || args.length > 4) {
    stderr.writeln(
      'Usage: dart run pg_dart_contract:check_compatibility baseline.json candidate.json options.json [baseline-options.json]',
    );
    exitCode = 64;
    return;
  }
  try {
    final previous = _read(args[0]);
    final candidate = _read(args[1]);
    final options = _options(args[2]);
    final previousOptions = args.length == 4 ? _options(args[3]) : null;
    final List<CompatibilityIssue> issues;
    try {
      issues = contractCompatibility(
        previous,
        candidate,
        options,
        previousOptions: previousOptions,
      );
    } on TypeError catch (error) {
      throw FormatException('Invalid contract snapshot ($error)');
    }
    for (final issue in issues) {
      stderr.writeln(issue);
    }
    if (issues.isNotEmpty) exitCode = 1;
  } on FormatException catch (error) {
    stderr.writeln(error.message);
    exitCode = 65;
  } on FileSystemException catch (error) {
    stderr.writeln(error);
    exitCode = 66;
  }
}
