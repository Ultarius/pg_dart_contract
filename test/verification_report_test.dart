import 'dart:convert';
import 'dart:io';

import 'package:pg_dart_contract/src/verification_report.dart';
import 'package:test/test.dart';

void main() {
  test('a report keeps what each target wrote to stderr, and the error '
      'that stopped the command once', () async {
    final directory = await Directory.systemTemp.createTemp('contract-report-');
    addTearDown(() => directory.delete(recursive: true));
    final report = VerificationReport('check', ['check', '--report', 'r.json']);

    final first = report.target('first')..facts['snapshot'] = {'sha256': 'a'};
    expect(
      await first.capture(() async {
        stderr.writeln('  gaps.json lists 1 gaps that are closed.');
        stderr.write('  Undeclared: status ');
        stderr.writeln('output: No response is declared.');
        return false;
      }),
      isFalse,
    );
    first.passed = false;

    final second = report.target('second');
    final stop = const FormatException('Security checks of second\n  key: why');
    await expectLater(second.capture(() => throw stop), throwsA(same(stop)));
    report.stoppedBy(stop);
    report.stoppedBy(StateError('Set DATABASE_URL'));

    final file = '${directory.path}/nested/report.json';
    await report.write(file, passed: false);
    final json = jsonDecode(await File(file).readAsString()) as Map;
    expect(json['format'], 1);
    expect(json['command'], 'check');
    expect(json['arguments'], ['check', '--report', 'r.json']);
    expect(json['passed'], isFalse);
    expect(json['dart'], Platform.version);
    expect(json['pgDartContract'], matches(RegExp(r'^\d+\.\d+\.\d+')));
    expect(DateTime.parse(json['finishedAt'] as String).isUtc, isTrue);
    expect(json['targets'], [
      {
        'name': 'first',
        'snapshot': {'sha256': 'a'},
        'passed': false,
        'problems': [
          '  gaps.json lists 1 gaps that are closed.',
          '  Undeclared: status output: No response is declared.',
        ],
      },
      {
        'name': 'second',
        'passed': false,
        'problems': ['Security checks of second\n  key: why'],
      },
    ]);
    expect(json['problems'], ['Set DATABASE_URL']);
  });

  test(
    'a target that wrote nothing to stderr passes unless told otherwise',
    () async {
      final report = VerificationReport('compat', const []);
      final quiet = report.target('quiet');
      await quiet.capture(() => stdout.writeln('quiet: waived something'));
      final directory = await Directory.systemTemp.createTemp(
        'contract-report-',
      );
      addTearDown(() => directory.delete(recursive: true));
      await report.write('${directory.path}/report.json', passed: true);
      final json = jsonDecode(
        await File('${directory.path}/report.json').readAsString(),
      ) as Map;
      expect(json['targets'], [
        {'name': 'quiet', 'passed': true, 'problems': []},
      ]);
      expect(sha256Text(''), startsWith('e3b0c442'));
    },
  );
}
