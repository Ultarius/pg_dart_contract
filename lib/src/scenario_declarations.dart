import 'dart:convert';

import 'options.dart';

/// Data for one successful example, before fixture references are resolved.
final class FixtureSpec {
  const FixtureSpec(
    this.operation, {
    required this.input,
    this.outputs,
    this.vary,
    this.stored,
  });

  final String operation;
  final Json input;
  final Map<String, Json>? outputs;
  final Json? vary;
  final Json? stored;
}

/// Input changes and prerequisites for one declared error.
final class FailureSpec {
  const FailureSpec({this.input = const {}, this.after, this.actor});

  final Json input;
  final List<String>? after;
  final String? actor;
}

/// Combines the declared scenarios and test cases without shadowing an ID.
Json mergeScenarioLayers(
  Json snapshot,
  Json overlay, {
  Map<String, FailureSpec> failures = const {},
}) {
  final saved = (snapshot['scenarios'] as Json?) ?? const <String, dynamic>{};
  final supplied = (overlay['scenarios'] as Json?) ?? const <String, dynamic>{};
  final generated = scenarioSnapshot(fixtures: const {}, failures: failures);
  return {
    ...snapshot,
    ...overlay,
    'scenarios': <String, dynamic>{
      ...saved,
      ...supplied,
      'fixtures': _uniqueCases('fixture', [
        saved['fixtures'],
        supplied['fixtures'],
      ]),
      'failures': _uniqueCases('failure', [
        saved['failures'],
        supplied['failures'],
        generated['scenarios']['failures'],
      ]),
    },
  };
}

Json _uniqueCases(String kind, List<Object?> sources) {
  final merged = <String, dynamic>{};
  for (final source in sources.whereType<Object>()) {
    if (source is! Json) {
      throw FormatException('Expected an object of scenario ${kind}s');
    }
    for (final entry in source.entries) {
      if (merged.containsKey(entry.key)) {
        throw FormatException('Duplicate scenario $kind ${entry.key}');
      }
      merged[entry.key] = entry.value;
    }
  }
  return merged;
}

/// Publishes Dart-authored scenarios in the same format as database-backed ones.
/// The normal contract compiler checks operations, error codes and references.
Json scenarioSnapshot({
  required Map<String, FixtureSpec> fixtures,
  required Map<String, FailureSpec> failures,
}) => jsonDecode(
  jsonEncode({
    'scenarios': {
      'fixtures': {
        for (final MapEntry(key: name, value: fixture) in fixtures.entries)
          name: {
            'operation': fixture.operation,
            'input': fixture.input,
            'outputs': ?fixture.outputs,
            'vary': ?fixture.vary,
            'stored': ?fixture.stored,
          },
      },
      'failures': {
        for (final MapEntry(key: name, value: failure) in failures.entries)
          name: {
            'input': failure.input,
            'after': ?failure.after,
            'actor': ?failure.actor,
          },
      },
    },
  }),
) as Json;
