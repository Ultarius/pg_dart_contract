import 'operations.dart';
import 'options.dart';

/// What holds for an operation beyond the shape of its input and output. Traits state an
/// intent, so people declare them, and behaviourChecks holds the database to them.
final class Traits {
  const Traits({this.roles, this.repeat, this.confirms});

  /// The actors that may call it. Every other declared actor must be refused.
  final Set<String>? roles;

  /// What happens when the same call arrives twice.
  final Repeat? repeat;

  /// The preview its input confirms.
  final Confirms? confirms;
}

final class Repeat {
  const Repeat({
    required this.safe,
    this.refused = false,
    this.identical = false,
    this.error,
    this.key,
    this.conflict,
  });

  /// False records that repeating the call does its work again.
  final bool safe;

  /// Whether the second call is refused, rather than answered without doing anything.
  final bool refused;

  /// Whether the second call gets the same answer as the first, status and body.
  final bool identical;

  /// The declared error of the second call.
  final String? error;

  /// The input field that identifies the call. Using it for another input is refused.
  final String? key;

  /// The declared error for that.
  final String? conflict;
}

final class Confirms {
  const Confirms({required this.token, this.error});

  /// The input field that names what the caller has seen.
  final String token;

  /// The declared error when that is no longer current.
  final String? error;
}

/// The actors a project tests with, such as its roles and `anonymous`.
List<String> readActors(Json contract) {
  final actors = ((contract['actors'] as List?) ?? const []).cast<String>();
  if (actors.toSet().length != actors.length) {
    throw const FormatException('An actor is declared twice');
  }
  if (!contract.containsKey('databaseRoles')) return actors;
  final published = contract['databaseRoles'];
  if (published case {'unsupported': final List conditions}) {
    throw FormatException(
      'The roles of the database cannot be read from ${conditions.join(', ')}',
    );
  }
  final roles = (published as List?)?.cast<String>().toSet();
  if (roles == null || roles.isEmpty) {
    throw const FormatException('The database publishes no roles');
  }
  final missing = roles.difference(actors.toSet());
  if (missing.isNotEmpty) {
    throw FormatException('No actor is declared for role ${missing.first}');
  }
  if (actors.length > roles.length + 1) {
    throw FormatException(
      'Only one of the actors ${actors.where((a) => !roles.contains(a)).join(', ')} can be without a role',
    );
  }
  for (final field in ((contract['roleFields'] as List?) ?? const [])) {
    final values = _enumAt(contract, field as String);
    if (values == null || !_same(values, roles)) {
      throw FormatException(
        '$field allows ${values?.join(', ') ?? 'no listed values'}, '
        'and the database ${(roles.toList()..sort()).join(', ')}',
      );
    }
  }
  return actors;
}

/// The actor that calls without credentials.
String? readAnonymous(Json contract) {
  final actors = readActors(contract);
  final roles = (contract['databaseRoles'] as List?)?.toSet();
  for (final actor in actors) {
    if (roles == null ? actor == 'anonymous' : !roles.contains(actor)) {
      return actor;
    }
  }
  return null;
}

bool _same(Set<Object?> a, Set<Object?> b) =>
    a.length == b.length && a.containsAll(b);

/// The enum of a response field, such as `SignIn.role`.
Set<Object?>? _enumAt(Json contract, String path) {
  final [name, ...fields] = path.split('.');
  final root = (contract['schemas'] as Json?)?[name];
  Object? schema = root;
  for (final field in fields) {
    schema = _target(schema, root);
    final properties = schema is Json ? schema['properties'] : null;
    schema = properties is Json ? properties[field] : null;
  }
  final target = _target(schema, root);
  return target is Json ? (target['enum'] as List?)?.toSet() : null;
}

/// Follows the references of [schema] within [root], also from one to the next.
Object? _target(Object? schema, Object? root) {
  final followed = <String>{};
  var target = schema;
  while (target is Json && target[r'$ref'] is String) {
    final reference = target[r'$ref'] as String;
    if (!reference.startsWith('#') || !followed.add(reference)) return null;
    target = root;
    for (final part in reference.split('/').skip(1)) {
      final key = part.replaceAll('~1', '/').replaceAll('~0', '~');
      target = target is Json ? target[key] : null;
    }
  }
  return target;
}

/// The declared traits of every operation, once they agree with the rest of the contract.
Map<String, Traits> readTraits(Json contract, ContractOptions options) {
  final actors = readActors(contract).toSet();
  final section = (contract['traits'] as Json?) ?? const {};
  final operations = {
    for (final operation in readOperations(contract, options))
      operation.id: operation,
  };
  for (final id in section.keys) {
    if (!operations.containsKey(id)) {
      throw FormatException('Traits are declared for an unknown operation $id');
    }
  }
  final traits = <String, Traits>{};
  for (final operation in operations.values) {
    final id = operation.id;
    final own = operation.traits;
    if (own != null && section.containsKey(id)) {
      throw FormatException('The traits of $id are declared twice');
    }
    final declared = own ?? section[id];
    if (declared == null) continue;
    if (declared is! Json) throw FormatException('Unsupported traits of $id');
    for (final name in declared.keys) {
      if (!const {'roles', 'idempotent', 'confirms'}.contains(name)) {
        throw FormatException('Unknown trait $name of $id');
      }
    }
    traits[id] = Traits(
      roles: _roles(declared['roles'], actors, id),
      repeat: _repeat(declared['idempotent'], operation, contract),
      confirms: _confirms(declared['confirms'], operation, contract),
    );
  }
  return traits;
}

Set<String>? _roles(Object? declared, Set<String> actors, String id) {
  if (declared == null) return null;
  if (declared is! List || declared.isEmpty) {
    throw FormatException('$id needs at least one role');
  }
  if (actors.isEmpty) {
    throw FormatException('$id declares roles but no actors are declared');
  }
  final roles = declared.cast<String>().toSet();
  final unknown = roles.difference(actors);
  if (unknown.isNotEmpty) {
    throw FormatException('Unknown actor ${unknown.first} in $id');
  }
  return roles;
}

Repeat? _repeat(Object? declared, Operation operation, Json contract) {
  switch (declared) {
    case null:
      return null;
    case final bool safe:
      return Repeat(safe: safe);
    case final Json config:
      _known(config, const {'replay', 'error', 'key', 'conflict'}, operation);
      final replay = config['replay'] ?? 'accepted';
      if (!const {'accepted', 'identical', 'refused'}.contains(replay)) {
        throw FormatException('Unknown replay $replay of ${operation.id}');
      }
      return Repeat(
        safe: true,
        refused: replay == 'refused',
        identical: replay == 'identical',
        error: _error(config['error'], operation, contract),
        key: _field(config['key'], operation),
        conflict: _error(config['conflict'], operation, contract),
      );
    default:
      throw FormatException('Unsupported idempotent trait of ${operation.id}');
  }
}

Confirms? _confirms(Object? declared, Operation operation, Json contract) {
  if (declared == null) return null;
  if (declared is! Json || declared['token'] == null) {
    throw FormatException(
      'The confirms trait of ${operation.id} needs a token',
    );
  }
  _known(declared, const {'token', 'error'}, operation);
  return Confirms(
    token: _field(declared['token'], operation)!,
    error: _error(declared['error'], operation, contract),
  );
}

void _known(Json config, Set<String> names, Operation operation) {
  for (final name in config.keys) {
    if (!names.contains(name)) {
      throw FormatException('Unknown setting $name in ${operation.id}');
    }
  }
}

String? _field(Object? name, Operation operation) {
  if (name == null) return null;
  final properties = operation.inputSchema?['properties'] as Json?;
  final fields = operation.action == null
      ? operation.arguments
      : properties?.keys ?? const <String>[];
  if (!fields.contains(name)) {
    throw FormatException('${operation.id} has no input $name');
  }
  return name as String;
}

String? _error(Object? error, Operation operation, Json contract) {
  if (error == null) return null;
  if (!(operation.errors ?? const []).contains(error) &&
      !commonErrors(contract).contains(error)) {
    throw FormatException('${operation.id} does not declare the error $error');
  }
  return error as String;
}
