import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  test('row classes avoid names the generated reader uses', () async {
    final source = generateDartTestReads({
      'testReads': {
        for (final view in [
          'session',
          'map',
          'string',
          'state_error',
          'test_harness_db',
          'map_row',
          'pg',
          'class',
          r'odd"name$',
          'line\nbreak',
          'order_lines',
        ])
          view: [
            {'name': 'order_id', 'type': 'uuid', 'nullable': false},
            {'name': 'column\nname', 'type': 'integer', 'nullable': true},
          ],
      },
    }, options);
    expect(source, contains('Future<Session> session()'));
    expect(source, contains('Future<MapRow> map()'));
    expect(source, contains('Future<MapRowRow> mapRow()'));
    expect(source, contains('Future<Pg2> pg2()'));
    expect(source, contains('Future<OrderLines> orderLines()'));

    // Run each method against a session that only reports the SQL it was given.
    await runDart('''
import 'dart:async';
$source
final class _Recorder implements pg.Session {
  final statements = <String>[];

  @override
  Object? noSuchMethod(Invocation invocation) {
    statements.add('\${invocation.positionalArguments.first}');
    throw const _Stopped();
  }
}

final class _Stopped implements Exception {
  const _Stopped();
}

Future<void> main() async {
  final session = _Recorder();
  final db = TestHarnessDb(session);
  for (final read in <Future<Object> Function()>[
    db.session, db.map, db.string, db.stateError, db.testHarnessDb,
    db.mapRow, db.pg2, db.classValue, db.oddName, db.lineBreak, db.orderLines,
  ]) {
    try {
      await read();
    } on _Stopped {
      continue;
    }
    throw StateError('The read did not reach the session.');
  }
  for (final name in ['session', 'map', 'string', 'state_error', 'test_harness_db',
      'map_row', 'pg', 'class', r'odd""name\$', 'line\\nbreak', 'order_lines']) {
    if (!session.statements.any((sql) => sql.contains('from test_harness."\$name"'))) {
      throw StateError('The SQL name \$name changed: \${session.statements}');
    }
  }
  if (!session.statements.every((sql) => sql.contains('"column\\nname"'))) {
    throw StateError('The SQL column name changed.');
  }
}
''');
  });
}
