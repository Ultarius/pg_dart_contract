import 'package:pg_dart_contract/pg_dart_contract.dart';
import 'package:test/test.dart';

import 'support.dart';

typedef _Json = Map<String, dynamic>;

_Json _column(
  String name,
  String type, {
  bool nullable = false,
  List<String>? values,
}) => {'name': name, 'type': type, 'nullable': nullable, 'values': ?values};

const _options = ContractOptions(
  schema: 'api',
  callerRole: 'web',
  tablesClass: 'ShopTables',
);

_Json _contract([_Json more = const {}]) => {
  'tables': {
    'shop.order_files': {
      'key': ['order_id', 'class'],
      'columns': [
        _column('order_id', 'uuid'),
        _column('class', 'text', values: ['photo', 'delivery note', "it's"]),
        _column('kind', 'shop.file_kind', values: ['a', 'b']),
        _column('size', 'bigint', nullable: true),
        _column('checked', 'boolean'),
        _column('price', 'numeric', nullable: true),
        _column('made_on', 'date'),
        _column('made_at', 'timestamp with time zone', nullable: true),
        _column('tags', 'text[]'),
        _column('data', 'jsonb', nullable: true),
        _column('bytes', 'bytea'),
        _column(r'odd"name$', 'character varying'),
        _column('line\nbreak', 'text', nullable: true),
      ],
    },
    ...more,
  },
};

void main() {
  test('reads bind every value, and follow the types of the columns', () async {
    final source = generateDartTables(_contract(), _options);
    await analyzeDart(source);
    final output = await runDart('''
import 'dart:async';
$source
final class _Session implements pg.Session {
  final calls = <String>[];

  @override
  Object? noSuchMethod(Invocation invocation) {
    final sql = invocation.positionalArguments.first as dynamic;
    calls.add('\${_text(sql)} <- \${invocation.namedArguments[#parameters]}');
    throw const _Stopped();
  }

  String _text(Object sql) => _sql[sql] ?? 'unknown';
}

final _sql = <Object, String>{};

final class _Stopped implements Exception {
  const _Stopped();
}

Future<void> main() async {
  final session = _Session();
  final db = ShopTables(session);
  Future<void> read(Future<Object?> Function() run) async {
    try {
      await run();
    } on _Stopped {
      return;
    }
    throw StateError('The read did not reach the session.');
  }

  await read(() => db.orderFiles.countWhere(
    orderId: "x'; drop table shop.order_files",
    classValue: OrderFilesClassValue.deliveryNote,
    size: 3,
    checked: true,
    madeAt: DateTime.utc(2026),
    whereNull: {OrderFilesColumn.price},
  ));
  await read(() => db.orderFiles.allWhere());
  await read(() => db.orderFiles.oneWhere(kind: OrderFilesKind.b));
  await read(() => db.orderFiles.maybeOneWhere(oddName: 'x', lineBreak: 'y'));
  for (final call in session.calls) {
    print(call);
  }
  print(OrderFilesClassValue.values.map((value) => value.wireValue).toList());
  final row = OrderFilesRow._({
    'order_id': 'o', 'class': "it's", 'kind': 'a', 'size': null, 'checked': false,
    'price': '1.50', 'made_on': '2026-01-01', 'made_at': null, 'tags': <Object?>['x'],
    'data': '{"a":[1]}', r'odd"name\$': 'n', 'line\\nbreak': 'y',
  });
  print([row.orderId, row.classValue, row.kind, row.size, row.price, row.tags, row.data, row.oddName, row.lineBreak]);
}
''');
    final lines = output.trim().split(RegExp(r'\r?\n'));
    expect(
      lines.first,
      endsWith(
        "<- [x'; drop table shop.order_files, delivery note, 3, true, 2026-01-01T00:00:00.000Z]",
      ),
    );
    expect(lines[1], endsWith('<- []'));
    expect(lines[2], endsWith('<- [b]'));
    expect(lines[3], endsWith('<- [x, y]'));
    expect(lines[4], "[photo, delivery note, it's]");
    expect(
      lines[5],
      "[o, OrderFilesClassValue.itS, OrderFilesKind.a, null, 1.50, [x], {a: [1]}, n, y]",
    );
    expect(
      source,
      allOf(
        contains(r'"order_id" = ?::uuid'),
        contains(r'"kind" = ?::shop.file_kind'),
        contains('order by "order_id", "class"'),
        contains(r'"odd""name\$"'),
        contains(r'"line\nbreak" = ?::text'),
        isNot(contains('bytes')),
        isNot(contains('? data,')),
      ),
    );
  });

  test('tables with one name in two schemas get names of their own', () async {
    final source = generateDartTables(
      _contract({
        for (final name in ['old.parts', 'shop.parts', 'shop.string'])
          name: {
            'key': <String>[],
            'columns': [_column('id', 'integer')],
          },
      }),
      _options,
    );
    expect(source, contains('OldPartsTable get oldParts'));
    expect(source, contains('ShopPartsTable get shopParts'));
    expect(source, contains('StringTable get string'));
    await analyzeDart(source);
  });

  test('refuses names that are not tables, and a contract without any', () {
    for (final names in [
      <String>[],
      ['orders'],
      ["shop.orders'; drop table x"],
    ]) {
      expect(() => tableSnapshotSql(names), throwsFormatException);
    }
    expect(() => generateDartTables(const {}, _options), throwsFormatException);
  });
}
