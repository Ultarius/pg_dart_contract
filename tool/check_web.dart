/// Proves two promises the README makes about generated client code: it
/// compiles in a package with no dependencies, and it reads numbers and writes
/// times the same when compiled to JavaScript as on the Dart VM.
///
/// It generates a contract the way `generate` does, with `strict_numbers` on
/// as by default, into an empty package. It analyzes that package, then runs
/// one probe on the VM and, compiled by `dart compile js`, under Node.js. Both
/// must print the lines in [_expected].
///
///     dart run tool/check_web.dart [--keep]
///
/// `--keep` leaves the package in the system temp folder for a closer look.
library;

import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:pg_dart_contract/pg_dart_contract.dart' show mergeSnapshot;
import 'package:pg_dart_contract/project.dart';
import 'package:yaml/yaml.dart';

Future<void> main(List<String> arguments) async {
  final keep = arguments.contains('--keep');
  final unknown = arguments.where((argument) => argument != '--keep');
  if (unknown.isNotEmpty) {
    stderr.writeln('Unknown arguments: ${unknown.join(' ')}');
    stderr.writeln('Usage: dart run tool/check_web.dart [--keep]');
    exit(64);
  }
  final node = await _version('node', ['--version']);
  final root = await Directory.systemTemp.createTemp('pg_dart_contract_web_');
  try {
    await _writePackage(root.path);
    print('Generated client code in ${root.path}');
    await _run(Platform.resolvedExecutable, [
      'pub',
      'get',
      '--offline',
    ], root.path);
    await _run(Platform.resolvedExecutable, [
      'analyze',
      '--fatal-infos',
    ], root.path);
    final vm = await _run(Platform.resolvedExecutable, [
      'run',
      path.join('bin', 'probe.dart'),
    ], root.path);
    await _run(Platform.resolvedExecutable, [
      'compile',
      'js',
      // The optimization level of a release build of a Flutter web app.
      '-O4',
      '-o',
      path.join('build', 'probe.js'),
      path.join('bin', 'probe.dart'),
    ], root.path);
    // Code from dart compile js expects a browser, which names its global
    // object self.
    await File(
      path.join(root.path, 'build', 'run.cjs'),
    ).writeAsString("globalThis.self = globalThis;\nrequire('./probe.js');\n");
    final web = await _run('node', [path.join('build', 'run.cjs')], root.path);
    final problems = [
      ..._compare('Dart VM', _lines(vm)),
      ..._compare('JavaScript (Node.js $node)', _lines(web)),
    ];
    if (problems.isNotEmpty) {
      stderr.writeln(problems.join('\n'));
      exitCode = 1;
      return;
    }
    print(
      'The generated client compiled with no dependencies, and printed the '
      '${_expected.length} expected lines on the Dart VM and under Node.js $node.',
    );
  } on _Failed catch (failure) {
    stderr.writeln(failure);
    exitCode = 1;
  } finally {
    if (keep) {
      print('Kept ${root.path}');
    } else {
      await root.delete(recursive: true);
    }
  }
}

/// What the probe prints, on every platform.
const _expected = [
  'safe maximum: 9007199254740991',
  'safe minimum: -9007199254740991',
  'two to the 53: Expected Entry.amount_cents to be an integer from '
      '-9007199254740991 to 9007199254740991',
  'minus two to the 53: Expected Entry.amount_cents to be an integer from '
      '-9007199254740991 to 9007199254740991',
  'two to the 53 plus one: Expected Entry.amount_cents to be an integer from '
      '-9007199254740991 to 9007199254740991',
  '1e300: Expected Entry.amount_cents to be an integer from '
      '-9007199254740991 to 9007199254740991',
  'a fraction: Expected Entry.amount_cents to be an integer from '
      '-9007199254740991 to 9007199254740991',
  'a whole number written 12.0: 12',
  'a number in a string: Expected Entry.amount_cents to be an integer from '
      '-9007199254740991 to 9007199254740991',
  'no balance: null',
  'a balance: -9007199254740991',
  'a balance of two to the 53: Expected Entry.balance_cents to be an integer '
      'from -9007199254740991 to 9007199254740991',
  'decimal: 12345678901234567890.123456789012345678',
  'decimal sent back: {"amount_cents":1,"at":"2026-03-28T23:30:00Z",'
      '"exact":"12345678901234567890.123456789012345678"}',
  'decimal written as a number: Expected Entry.exact to be String',
  'time with an offset: {"p_amount":1,"p_at":"2026-03-28T23:30:00.000Z",'
      '"p_exact":"0.10"}',
  'time in UTC: {"p_amount":-2147483648,"p_at":"1999-12-31T23:59:59.999Z",'
      '"p_exact":"-0.00"}',
  'time at the epoch: {"p_amount":2147483647,"p_at":"1970-01-01T00:00:00.000Z",'
      '"p_exact":"1"}',
  'time from milliseconds: {"p_amount":0,"p_at":"2026-03-29T01:30:00.000Z",'
      '"p_exact":"0"}',
];

const _probe = r'''
import 'dart:convert';

import 'package:web_probe/generated/ledger_contract.g.dart';

void main() {
  void read(String label, String json, Object? Function(Entry entry) show) {
    try {
      final entry = Entry.fromJson(jsonDecode(json) as Map<String, dynamic>);
      print('$label: ${show(entry)}');
    } on FormatException catch (error) {
      print('$label: ${error.message}');
    }
  }

  String entry(String amount, {String exact = '"1"', String balance = ''}) =>
      '{"amount_cents": $amount, "exact": $exact, '
      '"at": "2026-03-28T23:30:00Z"$balance}';
  int amount(Entry entry) => entry.amountCents;

  read('safe maximum', entry('9007199254740991'), amount);
  read('safe minimum', entry('-9007199254740991'), amount);
  read('two to the 53', entry('9007199254740992'), amount);
  read('minus two to the 53', entry('-9007199254740992'), amount);
  read('two to the 53 plus one', entry('9007199254740993'), amount);
  read('1e300', entry('1e300'), amount);
  read('a fraction', entry('1.5'), amount);
  read('a whole number written 12.0', entry('12.0'), amount);
  read('a number in a string', entry('"12"'), amount);
  read('no balance', entry('1'), (entry) => entry.balanceCents);
  read(
    'a balance',
    entry('1', balance: ', "balance_cents": -9007199254740991'),
    (entry) => entry.balanceCents,
  );
  read(
    'a balance of two to the 53',
    entry('1', balance: ', "balance_cents": 9007199254740992'),
    (entry) => entry.balanceCents,
  );
  const decimal = '"12345678901234567890.123456789012345678"';
  read('decimal', entry('1', exact: decimal), (entry) => entry.exact);
  read(
    'decimal sent back',
    entry('1', exact: decimal),
    (entry) => jsonEncode(entry.toJson()),
  );
  read('decimal written as a number', entry('1', exact: '0.1'), amount);

  String send(RpcCall call) => jsonEncode(call.body);
  print('time with an offset: ${send(LedgerRpc.postEntry(
    amount: 1,
    at: DateTime.parse('2026-03-29T01:30:00+02:00'),
    exact: '0.10',
  ))}');
  print('time in UTC: ${send(LedgerRpc.postEntry(
    amount: -2147483648,
    at: DateTime.utc(1999, 12, 31, 23, 59, 59, 999),
    exact: '-0.00',
  ))}');
  print('time at the epoch: ${send(LedgerRpc.postEntry(
    amount: 2147483647,
    at: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
    exact: '1',
  ))}');
  // A local time: whatever the time zone of the machine, it is one instant.
  print('time from milliseconds: ${send(LedgerRpc.postEntry(
    amount: 0,
    at: DateTime.fromMillisecondsSinceEpoch(1774747800000),
    exact: '0',
  ))}');
}
''';

/// One RPC whose answer holds a JavaScript-safe integer, a decimal kept as text
/// and a time, as strict numbers requires them to be declared.
Map<String, dynamic> _snapshot() => mergeSnapshot([
  {
    'rpcs': {
      'ledger.post_entry(integer,timestamp with time zone,text)': {
        'name': 'post_entry',
        'effectiveExecute': {'clerk': true},
        'kind': 'f',
        'returns': 'jsonb',
        'parameters': [
          {'name': 'p_amount', 'type': 'integer', 'required': true},
          {
            'name': 'p_at',
            'type': 'timestamp with time zone',
            'required': true,
          },
          {'name': 'p_exact', 'type': 'text', 'required': true},
        ],
      },
    },
    'errors': {
      'unbalanced': {'status': 422},
    },
    'operationErrors': {
      'post_entry': ['unbalanced'],
    },
    'responses': {'post_entry': 'Entry'},
    'schemas': {
      'Entry': {
        'type': 'object',
        'additionalProperties': false,
        'required': ['amount_cents', 'exact', 'at'],
        'properties': {
          'amount_cents': {
            'type': 'integer',
            'minimum': -9007199254740991,
            'maximum': 9007199254740991,
          },
          'balance_cents': {
            'type': ['integer', 'null'],
            'minimum': -9007199254740991,
            'maximum': 9007199254740991,
          },
          'exact': {'type': 'string', 'pattern': r'^-?[0-9]+(\.[0-9]+)?$'},
          'at': {'type': 'string', 'format': 'date-time'},
        },
      },
    },
  },
]);

/// An empty package, as an app that depends on nothing would start, with the
/// generated contract in it.
Future<void> _writePackage(String root) async {
  final sdk =
      (loadYaml(await File('pubspec.yaml').readAsString())
              as YamlMap)['environment']['sdk']
          as String;
  final config = path.join(root, 'pg_dart_contract.yaml');
  final project = ContractProject.parse('''
name: ledger
api_schema: ledger
caller_role: clerk
''', configPath: config).single;
  final files = {
    'pubspec.yaml':
        'name: web_probe\n'
        'publish_to: none\n'
        'environment:\n'
        '  sdk: ${_yamlString(sdk)}\n',
    ...project.artifacts(_snapshot()),
    'bin/probe.dart': _probe,
  };
  for (final MapEntry(key: name, value: content) in files.entries) {
    final file = File(path.join(root, name));
    await file.parent.create(recursive: true);
    await file.writeAsString(content);
  }
  final sources = files.keys.where((name) => name.endsWith('.g.dart'));
  if (sources.isEmpty) throw const _Failed('No Dart file was generated.');
}

String _yamlString(String value) => "'${value.replaceAll("'", "''")}'";

List<String> _lines(String output) => [
  for (final line in output.split(RegExp(r'\r?\n')))
    if (line.isNotEmpty) line,
];

Iterable<String> _compare(String platform, List<String> actual) sync* {
  for (var i = 0; i < _expected.length || i < actual.length; i++) {
    final want = i < _expected.length ? _expected[i] : null;
    final got = i < actual.length ? actual[i] : null;
    if (want == got) continue;
    yield '$platform, line ${i + 1}:\n'
        '  expected: ${want ?? '(nothing)'}\n'
        '  printed:  ${got ?? '(nothing)'}';
  }
}

Future<String> _version(String executable, List<String> arguments) async {
  try {
    final result = await Process.run(executable, arguments, runInShell: true);
    if (result.exitCode == 0) return (result.stdout as String).trim();
  } on ProcessException {
    // Reported below.
  }
  stderr.writeln(
    '$executable is needed to run the compiled JavaScript. Install Node.js.',
  );
  exit(1);
}

Future<String> _run(
  String executable,
  List<String> arguments,
  String directory,
) async {
  final result = await Process.run(
    executable,
    arguments,
    workingDirectory: directory,
    runInShell: executable == 'node',
  );
  if (result.exitCode != 0) {
    throw _Failed(
      '${[path.basename(executable), ...arguments].join(' ')} failed '
      'with exit code ${result.exitCode}:\n${result.stdout}${result.stderr}',
    );
  }
  return result.stdout as String;
}

final class _Failed implements Exception {
  const _Failed(this.message);

  final String message;

  @override
  String toString() => message;
}
