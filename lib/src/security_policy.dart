/// The default security checks of `generate` and `check`, over what capture records
/// under `apiRelations` and `security`. Each finding has a stable key, such as
/// `search_path:app.transfer(integer)`, that a project can waive under
/// `security_waivers` with a reviewed reason.
library;

typedef _Json = Map<String, dynamic>;

/// The findings for [contract] by key, each with why it is unsafe. [exposed] are the API
/// relations that the project serves on purpose; any other relation that an API role can
/// reach fails the exposure check instead.
Map<String, List<String>> securityFindings(
  Map<String, dynamic> contract, {
  required Set<String> exposed,
}) {
  final findings = <String, List<String>>{};
  void add(String key, String message) => (findings[key] ??= []).add(message);

  final relations = (contract['apiRelations'] as _Json?) ?? const {};
  for (final name in exposed.toList()..sort()) {
    if (relations[name] case final _Json details) {
      switch (details['kind']) {
        case 'materialized view':
          add(
            'definer_view:$name',
            '$name is a materialized view, so every caller sees all of its '
                'rows. Row-level security does not apply to it.',
          );
        case 'view' when details['securityInvoker'] != true:
          add(
            'definer_view:$name',
            "$name runs with its owner's rights, so row-level security checks "
                'the owner instead of the caller. Set security_invoker = on.',
          );
      }
      for (final inner
          in ((details['readsDefinerViews'] as List?) ?? const [])
              .cast<String>()) {
        add(
          'definer_view:$inner',
          "$name reads $inner, which runs with its owner's rights. Set "
              'security_invoker = on for $inner, or read the tables directly.',
        );
      }
    }
  }

  final security = (contract['security'] as _Json?) ?? const {};
  final writable = {
    for (final MapEntry(:key, :value)
        in ((security['writableSchemas'] as _Json?) ?? const {}).entries)
      key: (value as List).cast<String>(),
  };
  final definers = (security['definers'] as _Json?) ?? const {};
  for (final routine in definers.keys.toList()..sort()) {
    final details = definers[routine] as _Json;
    for (final problem in searchPathProblems(
      details['searchPath'] as String?,
      writable,
    )) {
      add('search_path:$routine', '$routine is SECURITY DEFINER and $problem');
    }
    if (details['superuserOwner'] == true) {
      add(
        'superuser_definer:$routine',
        '$routine is SECURITY DEFINER and owned by superuser '
            '${details['owner']}, so it runs with every privilege. Give it an '
            'owner that holds only the privileges it needs.',
      );
    }
    if (details['publicExecute'] == true) {
      add(
        'public_definer:$routine',
        '$routine is SECURITY DEFINER and PUBLIC may run it. Revoke EXECUTE '
            'from PUBLIC and grant it to the roles that need it.',
      );
    }
  }

  final privileged = (security['privilegedRoles'] as _Json?) ?? const {};
  for (final role in privileged.keys.toList()..sort()) {
    add(
      'privileged_role:$role',
      'API role $role is ${(privileged[role] as List).join(', ')}, so '
          'row-level security does not limit what it reads or writes.',
    );
  }
  return findings;
}

/// Why the `search_path` [setting] of a SECURITY DEFINER routine is unsafe, given the
/// schemas that untrusted roles may CREATE in, by schema. Empty when it is safe: an
/// empty path, or schemas that no untrusted role can write to, followed by `pg_temp`.
///
/// An empty path still searches `pg_temp` first for tables and types, so the
/// routine must qualify every name it uses, including catalog tables.
List<String> searchPathProblems(
  String? setting,
  Map<String, List<String>> writable,
) {
  if (setting == null) {
    return [
      "has no search_path, so it finds names in the caller's. Add SET "
          'search_path = pg_catalog, pg_temp, or the schemas it needs followed '
          'by pg_temp.',
    ];
  }
  final schemas = searchPathSchemas(setting);
  if (schemas.isEmpty) return const [];
  return [
    for (final schema in schemas.toSet())
      if (writable[schema] case final roles?)
        'its search_path includes $schema, where ${roles.join(', ')} may '
            'create objects that take the place of its own.'
      else if (schema == 'public')
        'its search_path includes public, which every role could write to '
            'before PostgreSQL 15 and still can wherever that grant was kept.',
    if (schemas.last != 'pg_temp')
      'its search_path does not end with pg_temp, so temporary tables a caller '
          'creates are searched ${schemas.contains('pg_temp') ? 'before the schemas after it' : 'first'}.',
  ];
}

/// The schemas that a `search_path` [setting] names, as PostgreSQL reads them:
/// unquoted names fold to lower case, and `""` within a quoted name is one quote.
/// An empty quoted name, as in an empty path, names no schema.
List<String> searchPathSchemas(String setting) => [
  for (final match in _searchPathItem.allMatches(setting))
    switch (match[1]) {
      final quoted? => quoted.replaceAll('""', '"'),
      null => match[2]!.toLowerCase(),
    },
]..removeWhere((schema) => schema.isEmpty);

final _searchPathItem = RegExp(r'"((?:[^"]|"")*)"|([^",\s]+)');

/// The waiver keys a project may use under `security_waivers`.
final securityWaiverKey = RegExp(
  r'^(definer_view|search_path|superuser_definer|public_definer|privileged_role):\S',
);
