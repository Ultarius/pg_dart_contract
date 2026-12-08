import 'dart:convert';
import 'dart:io';

import 'model.dart';
import 'operations.dart';
import 'options.dart';
import 'scenarios.dart';
import 'snapshot.dart';
import 'traits.dart';
import 'waivers.dart';

/// What the contract does not declare, as `{operation: {aspect: why}}`. The aspects are
/// `input` and `output`, `errors` for a project that declares its errors, `traits` for one
/// that names its actors, and `scenarios` for one that publishes those.
Map<String, Map<String, String>> contractGaps(
  Json contract,
  ContractOptions options,
) {
  final operations = readOperations(contract, options);
  final rpcs = {
    for (final rpc in callableRpcs(contract, options))
      rpc['name'] as String: rpc,
  };
  final responses = (contract['responses'] as Json?) ?? const {};
  final gaps = <String, Map<String, String>>{};
  final declared = readTraits(contract, options);
  final hasActors = readActors(contract).isNotEmpty;
  final scenarios = contract.containsKey('scenarios')
      ? readScenarios(contract, options)
      : null;
  for (final operation in operations) {
    final rpc = rpcs[operation.rpc]!;
    final input = operation.action == null
        ? _argumentGap(rpc)
        : inputGap(
            operation,
            validateOnly: options.validateOnly.contains(operation.id),
          );
    final output =
        rpc['mediaType'] != null ||
            responses.containsKey(operation.id) ||
            responses.containsKey(operation.rpc)
        ? null
        : 'No response is declared.';
    final errors = options.errors == null || operation.errors != null
        ? null
        : 'No errors are declared.';
    final traits = hasActors
        ? _traitGap(
            declared[operation.id],
            writes: !const {'s', 'i'}.contains(rpc['volatility']),
          )
        : null;
    final scenario = scenarios == null
        ? null
        : _scenarioGap(operation, declared[operation.id], scenarios);
    if ([input, output, errors, traits, scenario].any((gap) => gap != null)) {
      gaps[operation.id] = {
        'input': ?input,
        'output': ?output,
        'errors': ?errors,
        'traits': ?traits,
        'scenarios': ?scenario,
      };
    }
  }
  return gaps;
}

/// Why the input of an action has no Dart class, or only a loose one. Each is read by
/// itself, because only generating them decides which classes meet in one library.
String? inputGap(Operation operation, {bool validateOnly = false}) {
  final schema = operation.inputSchema;
  if (schema == null) return 'No input schema is published.';
  if (validateOnly) return 'The input is only validated.';
  final name = operation.inputName;
  final model = ResponseModel()..planNames({name: schema}, const []);
  try {
    final gap = model.readInput(name, schema).gap;
    if (gap != null) return gap;
  } on FormatException catch (error) {
    return '${error.message}.';
  }
  return schema['additionalProperties'] == false
      ? null
      : 'The input accepts undeclared fields.';
}

String? _scenarioGap(Operation operation, Traits? traits, Scenarios scenarios) {
  final reached = {
    ...traitErrors(traits),
    for (final failure in scenarios.failures)
      if (failure.operation == operation.id) failure.error,
  };
  final missing = {...?operation.errors}.difference(reached).toList()..sort();
  return [
    if (traits != null)
      if (scenarios.example(operation.id) == null)
        'No fixture calls it.'
      else if (!scenarios.fixtures.values.any(
        (fixture) =>
            fixture.operation == operation.id && fixture.stored != null,
      ))
        'Nothing says what it stores.',
    if (missing.isNotEmpty) 'Nothing causes ${missing.join(', ')}.',
  ].where((gap) => gap.isNotEmpty).join(' ').nullIfEmpty;
}

String? _traitGap(Traits? traits, {required bool writes}) => [
  if (traits?.roles == null) 'Nobody declared who may call it.',
  if (writes && traits?.repeat == null)
    'Nobody declared whether repeating it is safe.',
].join(' ').nullIfEmpty;

extension on String {
  String? get nullIfEmpty => isEmpty ? null : this;
}

String? _argumentGap(Json rpc) {
  final untyped = [
    for (final parameter in (rpc['parameters'] as List).cast<Json>())
      if (const {
        'json',
        'jsonb',
        'json[]',
        'jsonb[]',
      }.contains(parameter['type']))
        parameter['name'],
  ];
  return untyped.isEmpty ? null : 'Untyped JSON in ${untyped.join(', ')}.';
}

/// Compares [gaps] with the gaps [file] allows. A new operation needs a declaration, or a
/// line with a reason that somebody adds by hand. Waivers pin the exact gap as well as a human reason. [update] only removes lines that are no
/// longer needed. It records the gaps of an aspect once, when the project starts with it.
///
/// [requireReviewMetadata] and [requireAllFields] choose what a waiver must say, as in
/// `waiverProblem`. An `expires` date that a waiver gives is enforced either way.
Future<bool> syncCoverageFile(
  File file,
  Map<String, Map<String, String>> gaps, {
  required bool update,
  Set<String> aspects = const {'input', 'output'},
  bool reviewedOnly = false,
  bool requireReviewMetadata = false,
  bool requireAllFields = false,
}) async {
  final saved = await file.exists()
      ? jsonDecode(await file.readAsString()) as Json
      : const <String, dynamic>{
          'aspects': <String>[],
          'gaps': <String, dynamic>{},
        };
  final started = (saved['aspects'] as List).cast<String>().toSet();
  final fresh = aspects.difference(started);
  final allowed = {
    for (final entry in (saved['gaps'] as Json).entries)
      entry.key: (entry.value as Json),
  };
  if (fresh.isNotEmpty && !update) {
    stderr.writeln('  ${file.path} does not cover ${fresh.join(', ')} yet.');
    return false;
  }
  final kept = <String, Json>{};
  final missing = <String>[];
  final unexplained = <String>[];
  final changed = <String>[];
  final reviewProblems = <String>[];
  final now = DateTime.now();
  var listed = 0;
  for (final entry in gaps.entries) {
    for (final aspect in entry.value.entries) {
      if (!aspects.contains(aspect.key)) continue;
      final waived = allowed[entry.key]?[aspect.key];
      final issue = aspect.value;
      final isFresh = fresh.contains(aspect.key);
      if ((reviewedOnly || !isFresh) && waived == null) {
        missing.add('${entry.key} ${aspect.key}: $issue');
        continue;
      }
      final (expected, reason) = switch (waived) {
        {'gap': final String gap, 'reason': final String why} => (gap, why),
        final String legacy => (legacy, legacy),
        null when isFresh => (issue, issue),
        _ => ('', ''),
      };
      if (!isFresh) listed++;
      if (expected != issue) {
        changed.add(
          '${entry.key} ${aspect.key}: expected "$expected", found "$issue"',
        );
      }
      if (reason.trim().isEmpty) unexplained.add('${entry.key} ${aspect.key}');
      final problem = requireReviewMetadata || requireAllFields
          ? waiverProblem(waived, now, complete: requireAllFields)
          : waiverExpiryProblem(waived, now);
      if (problem != null) {
        reviewProblems.add('${entry.key} ${aspect.key} $problem');
      }
      (kept[entry.key] ??= {})[aspect.key] =
          waived ?? {'gap': issue, 'reason': reason};
    }
  }
  final stale =
      allowed.values.fold(0, (total, aspects) => total + aspects.length) -
      listed;
  final valid =
      missing.isEmpty &&
      unexplained.isEmpty &&
      changed.isEmpty &&
      reviewProblems.isEmpty;
  if (update && valid && (stale > 0 || fresh.isNotEmpty)) {
    await file.writeAsString(
      encodeSnapshot({'aspects': aspects.toList()..sort(), 'gaps': kept}),
    );
    stdout.writeln('  Updated ${file.path}.');
  } else if (stale > 0) {
    stderr.writeln('  ${file.path} lists $stale gaps that are closed.');
  }
  for (final gap in missing) {
    stderr.writeln('  Undeclared: $gap');
  }
  for (final gap in unexplained) {
    stderr.writeln('  No reason is given for $gap in ${file.path}.');
  }
  for (final gap in changed) {
    stderr.writeln('  Coverage gap changed in ${file.path}: $gap');
  }
  for (final problem in reviewProblems) {
    stderr.writeln('  Waiver in ${file.path}: $problem.');
  }
  return valid && (stale == 0 || update);
}
