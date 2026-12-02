import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:test/test.dart';

void main() {
  test('nested empty Dart maps reach the compiler as JSON objects', () {
    final snapshot = scenarioSnapshot(
      fixtures: {
        'row': FixtureSpec(
          'save',
          input: {},
          outputs: {
            'id': {'column': 'id', 'table': 'data.rows', 'where': {}},
          },
        ),
      },
      failures: {},
    );
    expect(
      snapshot['scenarios']['fixtures']['row']['outputs']['id']['where'],
      isA<Map<String, dynamic>>(),
    );
  });
  test(
    'Dart scenarios preserve optional and explicitly empty expectations',
    () {
      final snapshot = scenarioSnapshot(
        fixtures: {
          'read': const FixtureSpec('list', input: {}, stored: {}),
          'create': const FixtureSpec('save', input: {'name': 'Oak'}),
        },
        failures: {
          'save!missing': const FailureSpec(
            input: {'name': ''},
            after: ['read'],
          ),
        },
      );
      expect(snapshot['scenarios'], {
        'fixtures': {
          'read': {'operation': 'list', 'input': {}, 'stored': {}},
          'create': {
            'operation': 'save',
            'input': {'name': 'Oak'},
          },
        },
        'failures': {
          'save!missing': {
            'input': {'name': ''},
            'after': ['read'],
          },
        },
      });
    },
  );
}
