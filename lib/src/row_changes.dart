import 'dart:convert';

import 'options.dart';

/// The rows a call added, changed and removed in one table.
final class RowChanges {
  const RowChanges({
    this.added = const [],
    this.changed = const [],
    this.removed = const [],
    this.alsoChanges = const [],
  }) : _columnDeltas = null;

  const RowChanges._observed(
    this.added,
    this.changed,
    this.removed,
    this._columnDeltas,
  ) : alsoChanges = const [];

  /// Additional columns allowed to change when their values are runtime-generated.
  final List<String> alsoChanges;
  final Map<Json, Set<String>>? _columnDeltas;

  /// Rows as they are afterwards, and a removed one as it was.
  final List<Json> added;
  final List<Json> changed;
  final List<Json> removed;

  Map<String, List<Json>> get byKind => {
    'added': added,
    'changed': changed,
    'removed': removed,
  };

  /// Reads a list of added rows, or an object with any of the three.
  static RowChanges fromJson(Object? json, String user) {
    List<Json> rows(Object? value) => switch (value) {
      null => const [],
      final List list when list.every((row) => row is Json) =>
        list.cast<Json>(),
      _ => throw FormatException('$user needs a list of rows'),
    };
    if (json is! Json) return RowChanges(added: rows(json));
    for (final kind in json.keys) {
      if (!const {
        'added',
        'changed',
        'removed',
        'alsoChanges',
      }.contains(kind)) {
        throw FormatException('$user has unknown rows $kind');
      }
    }
    final columns = json['alsoChanges'] ?? const <String>[];
    if (columns is! List || columns.any((column) => column is! String)) {
      throw FormatException('$user needs a list of additional changed columns');
    }
    return RowChanges(
      alsoChanges: columns.cast<String>(),
      added: rows(json['added']),
      changed: rows(json['changed']),
      removed: rows(json['removed']),
    );
  }

  /// Compares two readings of a table by its primary [key]. Without one, a changed row is
  /// one that was removed and one that was added.
  static RowChanges between(
    List<Json> before,
    List<Json> after,
    List<String> key,
  ) {
    String id(Json row) =>
        jsonEncode(key.isEmpty ? row : [for (final column in key) row[column]]);
    final old = <String, List<Json>>{};
    for (final row in before) {
      (old[id(row)] ??= []).add(row);
    }
    final added = <Json>[];
    final changed = <Json>[];
    final columnDeltas = <Json, Set<String>>{};
    for (final row in after) {
      final known = old[id(row)];
      if (known == null || known.isEmpty) {
        added.add(row);
        continue;
      }
      final before = known.removeLast();
      final changedColumns = {
        for (final column in {...before.keys, ...row.keys})
          if (before.containsKey(column) != row.containsKey(column) ||
              !sameJson(before[column], row[column]))
            column,
      };
      if (changedColumns.isNotEmpty) {
        changed.add(row);
        columnDeltas[row] = changedColumns;
      }
    }
    return RowChanges._observed(added, changed, [
      for (final rows in old.values) ...rows,
    ], columnDeltas);
  }

  /// What differs from [expected], whose rows give some of the values, or null.
  String? differenceFrom(
    RowChanges expected,
    String table, {
    bool strictColumns = false,
  }) {
    if (strictColumns && changed.isNotEmpty && _columnDeltas == null) {
      throw StateError(
        'Strict column comparison requires before and after rows',
      );
    }
    for (final MapEntry(key: kind, value: rows) in byKind.entries) {
      final wanted = expected.byKind[kind]!;
      if (rows.length != wanted.length) {
        return '$kind ${rows.length} rows in $table instead of ${wanted.length}';
      }
      bool matches(Json row, Json values) {
        if (!_has(row, values)) return false;
        if (!strictColumns || kind != 'changed') return true;
        return _columnDeltas![row]!.difference({
          ...values.keys,
          ...expected.alsoChanges,
        }).isEmpty;
      }

      if (!_pairs(wanted, rows, matches)) {
        if (strictColumns && kind == 'changed' && _pairs(wanted, rows, _has)) {
          final extra = {
            for (final row in rows)
              for (final values in wanted.where((values) => _has(row, values)))
                ..._columnDeltas![row]!.difference({
                  ...values.keys,
                  ...expected.alsoChanges,
                }),
          };
          return 'changed undeclared columns in $table: ${extra.toList()..sort()}';
        }
        final missing = wanted.firstWhere(
          (row) => !rows.any((found) => _has(found, row)),
          orElse: () => wanted.first,
        );
        return '$kind no row in $table like ${jsonEncode(missing)}';
      }
    }
    return null;
  }

  /// Whether each wanted row has a found one of its own.
  static bool _pairs(
    List<Json> wanted,
    List<Json> found,
    bool Function(Json, Json) matches,
  ) {
    if (wanted.isEmpty) return true;
    final [first, ...rest] = wanted;
    for (var index = 0; index < found.length; index++) {
      if (matches(found[index], first) &&
          _pairs(rest, [...found]..removeAt(index), matches)) {
        return true;
      }
    }
    return false;
  }

  static bool _has(Json row, Json values) => values.entries.every(
    (entry) =>
        row.containsKey(entry.key) && sameJson(row[entry.key], entry.value),
  );
}

/// Whether two JSON values are equal, whatever the order of their keys.
bool sameJson(Object? a, Object? b) => switch ((a, b)) {
  (final Json a, final Json b) =>
    a.length == b.length &&
        a.entries.every(
          (entry) =>
              b.containsKey(entry.key) && sameJson(entry.value, b[entry.key]),
        ),
  (final List a, final List b) =>
    a.length == b.length &&
        Iterable<int>.generate(a.length).every((i) => sameJson(a[i], b[i])),
  _ => a == b,
};

/// Reads every row of [table] and the columns of its primary key, as one JSON value.
String tableRowsSql(String table) {
  if (!tableName.hasMatch(table)) {
    throw FormatException('Unsupported table $table');
  }
  return '''
select jsonb_build_object(
  'key', (select coalesce(jsonb_agg(a.attname order by k.ord), '[]') from pg_index i
    join unnest(i.indkey) with ordinality as k(attnum, ord) on k.ord <= i.indnkeyatts
    join pg_attribute a on a.attrelid = i.indrelid and a.attnum = k.attnum
    where i.indrelid = '$table'::regclass and i.indisprimary),
  'rows', (select coalesce(jsonb_agg(to_jsonb(stored)), '[]') from $table stored))::text
''';
}

/// The result of [tableRowsSql].
({List<String> key, List<Json> rows}) readTableRows(Object? value) {
  final json = (value is String ? jsonDecode(value) : value) as Json;
  return (
    key: (json['key'] as List).cast<String>(),
    rows: (json['rows'] as List).cast<Json>(),
  );
}

final tableName = RegExp(r'^[a-z_][a-z0-9_]*\.[a-z_][a-z0-9_]*$');
