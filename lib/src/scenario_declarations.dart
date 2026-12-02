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
