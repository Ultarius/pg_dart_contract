/// PostgREST integration fixtures for a migrated, disposable PostgreSQL database.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:postgres/postgres.dart' as pg;

import 'pg_dart_contract.dart';
import 'postgres.dart';
import 'src/contract_project.dart';

export 'src/contract_project.dart' show ContractProject;

/// Drives generated behavior checks over HTTP. Returning null from [claims]
/// sends an anonymous request. The contract caller role is the default claim.
final class PostgrestBehaviourDriver<A extends Object>
    implements BehaviourDriver<A>, StructuralOmissionDriver {
  PostgrestBehaviourDriver({
    required Uri baseUrl,
    required DbContract contract,
    required this._jwt,
    required this._claims,
    required this._state,
    ContractCoverage? coverage,
    http.Client? client,
    this._timeout = const Duration(seconds: 15),
  }) : _baseUrl = _checkedBaseUrl(baseUrl),
       _contract = contract,
       _raw = client ?? http.Client() {
    _live = ContractTransport(
      contract,
      _raw,
      origin: Uri.parse(_baseUrl.origin),
      basePath: _baseUrl.path,
      requireProfile: true,
      coverage: coverage,
    );
  }

  final Uri _baseUrl;
  final DbContract _contract;
  final PostgrestJwt _jwt;
  final Map<String, Object?>? Function(A actor) _claims;
  final Future<Object?> Function(String operation, Map<String, dynamic> input)
  _state;
  final Duration _timeout;
  final http.Client _raw;
  late final ContractTransport _live;

  @override
  Future<String?> credentials(A actor) async => switch (_claims(actor)) {
    final claims? => _jwt.sign({
      'role': _contract.options.callerRole,
      ...claims,
    }),
    null => null,
  };

  @override
  Future<Object?> state(String operation, Map<String, dynamic> input) =>
      _state(operation, input);

  @override
  Future<CallResult> call(
    String? credentials,
    String rpc,
    Map<String, dynamic> body,
  ) => _post(_live, credentials, rpc, body);

  @override
  Future<CallResult> callWithOmittedArgument(
    String? credentials,
    String rpc,
    Map<String, dynamic> body,
  ) {
    try {
      _contract.validateRequest(rpc, body);
    } on FormatException {
      return rawCall(credentials, rpc, body);
    }
    return call(credentials, rpc, body);
  }

  /// Sends a negative fixture without crediting its outcome to contract coverage.
  Future<CallResult> rawCall(
    String? credentials,
    String rpc,
    Map<String, dynamic> body,
  ) => _post(_raw, credentials, rpc, body);

  void verify() => _live.verify();
  void close() => _live.close();

  Future<CallResult> _post(
    http.Client client,
    String? credentials,
    String rpc,
    Map<String, dynamic> body,
  ) async {
    final segments = _baseUrl.pathSegments;
    final prefix = segments.isNotEmpty && segments.last.isEmpty
        ? segments.take(segments.length - 1)
        : segments;
    final request =
        http.Request(
            'POST',
            _baseUrl.replace(pathSegments: [...prefix, 'rpc', rpc]),
          )
          ..followRedirects = false
          ..headers.addAll({
            if (credentials != null) 'Authorization': 'Bearer $credentials',
            'Content-Type': 'application/json',
            'Content-Profile': _contract.options.schema,
          })
          ..body = jsonEncode(body);
    final response = await client
        .send(request)
        .then(http.Response.fromStream)
        .timeout(_timeout);
    return (
      status: response.statusCode,
      body: response.bodyBytes.isEmpty
          ? null
          : jsonDecode(utf8.decode(response.bodyBytes)),
    );
  }

  static Uri _checkedBaseUrl(Uri uri) {
    if (!const {'http', 'https'}.contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw ArgumentError.value(
        uri,
        'baseUrl',
        'Expected a PostgREST HTTP(S) URL',
      );
    }
    return uri;
  }
}

/// Seeds a fresh challenge via [session] and returns what was read back through
/// the actual HTTP target. Use [driver]'s raw call to keep bootstrap probes out
/// of live coverage. The callback owns fixture cleanup.
typedef PostgrestTargetHandshake<A extends Object> = Future<String?> Function(
  PostgresTestSession session,
  PostgrestBehaviourDriver<A> driver,
  String challenge,
);

/// Owns the client, database session, and live coverage for a test suite. The
/// caller controls fixture setup, calls, and assertions and closes it in teardown.
final class PostgrestTestHarness<A extends Object> {
  PostgrestTestHarness._(
    this.snapshot,
    this.contract,
    this.session,
    this.driver,
    this.coverage,
    this._databaseUrl,
  );

  final Map<String, dynamic> snapshot;
  final DbContract contract;
  final PostgresTestSession session;
  final PostgrestBehaviourDriver<A> driver;
  final ContractCoverage coverage;
  final String _databaseUrl;

  /// Opens the database and the HTTP driver. [targetHandshake] proves that the
  /// PostgREST server at [baseUrl] serves the database that [databaseUrl] opens,
  /// so a suite that resets tables cannot reset one database while it calls
  /// another. It is required unless [allowUnverifiedTarget] says that this suite
  /// may run without that proof.
  static Future<PostgrestTestHarness<A>> open<A extends Object>({
    required Uri baseUrl,
    required PostgrestJwt jwt,
    required Map<String, Object?>? Function(A actor) claims,
    String? databaseUrl,
    ContractProject? project,
    List<String>? stateSchemas,
    ContractCoverage? coverage,
    PostgrestTargetHandshake<A>? targetHandshake,
    bool allowUnverifiedTarget = false,
  }) async {
    if (targetHandshake == null && !allowUnverifiedTarget) {
      throw ArgumentError(
        'Supply targetHandshake, so the harness proves that $baseUrl serves '
            'the test database, or pass allowUnverifiedTarget: true.',
        'targetHandshake',
      );
    }
    final config = project ?? (await ContractProject.load()).single;
    final url =
        databaseUrl ?? Platform.environment[config.databaseUrlEnvironment];
    if (url == null) {
      throw StateError(
        'Set ${config.databaseUrlEnvironment} for the test database',
      );
    }
    final snapshot = await config.readSaved();
    final contract = DbContract.fromJson(
      encodeSnapshot(snapshot),
      config.optionsFor(snapshot),
    );
    final db = await pg.Connection.openFromUrl(url);
    PostgrestBehaviourDriver<A>? driver;
    try {
      final session = PostgresTestSession(db, snapshot: snapshot);
      await session.requireDisposable();
      final schemas =
          stateSchemas ??
          session.trackedTables
              .map((table) => table.split('.').first)
              .toSet()
              .toList();
      final exercised = coverage ?? ContractCoverage();
      driver = PostgrestBehaviourDriver<A>(
        baseUrl: baseUrl,
        contract: contract,
        jwt: jwt,
        claims: claims,
        state: (_, _) async {
          if (schemas.isEmpty) {
            throw StateError(
              'State checks need tracked tables or stateSchemas',
            );
          }
          final state = await session.state(schemas);
          if (state is Map && state.isEmpty) {
            throw StateError(
              'No tables matched stateSchemas: ${schemas.join(', ')}',
            );
          }
          return state;
        },
        coverage: exercised,
      );
      if (targetHandshake != null) {
        final challenge = (await session.queryValue(
          'select pg_catalog.gen_random_uuid()::text',
        )) as String;
        if (await targetHandshake(session, driver, challenge) != challenge) {
          throw StateError(
            'PostgREST did not return the challenge seeded through the test database connection',
          );
        }
      }
      return PostgrestTestHarness._(
        snapshot,
        contract,
        session,
        driver,
        exercised,
        url,
      );
    } catch (_) {
      driver?.close();
      await db.close();
      rethrow;
    }
  }

  Set<String> get unexercised => contract.unexercised(coverage.exercised);

  /// Uses the same default state scope as behaviour checks when [schemas] is omitted.
  Future<Object?> state({List<String>? schemas}) =>
      schemas == null ? driver.state('', const {}) : session.state(schemas);

  Future<CallResult> call(
    A actor,
    String rpc,
    Map<String, dynamic> body,
  ) async => driver.call(await driver.credentials(actor), rpc, body);

  Future<CallResult> rawCall(
    A actor,
    String rpc,
    Map<String, dynamic> body,
  ) async => driver.rawCall(await driver.credentials(actor), rpc, body);

  Future<T> rpc<T>(
    A actor,
    String name,
    Map<String, dynamic> body,
    T Function(Object?) decode,
  ) async {
    final result = await call(actor, name, body);
    if (result.status != 200 && result.status != 204) {
      throw StateError('$name returned ${result.status}: ${result.body}');
    }
    return decode(result.body);
  }

  /// The behaviour checks of the saved contract, with [scenarios] added. An
  /// idempotent operation also races its stored fixtures through [raceOnTables].
  /// [afterCheck] runs after each check that passes.
  List<BehaviourCheck> checks({
    required List<A> actors,
    required String Function(A) named,
    Map<String, dynamic> scenarios = const {},
    Map<String, BehaviourFixture> fixtures = const {},
    Map<String, FixtureOutput> resolvers = const {},
    Future<Object> Function(A)? callerId,
    Future<void> Function(BehaviourCheck check)? afterCheck,
  }) => behaviourChecks(
    mergeScenarioLayers(snapshot, scenarios),
    contract.options,
    actors: actors,
    named: named,
    driver: driver,
    fixtures: fixtures,
    resolvers: resolvers,
    callerId: callerId,
    query: session.queryValue,
    race: (tables, calls) => raceOnTables(tables, calls: calls),
    afterCheck: afterCheck,
  );

  /// Starts each competing call under a separately held row lock. Releases the
  /// lock after the observer sees all competing calls in its waiter chain.
  Future<List<T>> raceOnRow<T>(
    String relation,
    Map<String, Object?> where, {
    required List<Future<T> Function()> calls,
    String? queryContains,
    bool exact = false,
  }) => _race(
    calls,
    queryContains,
    (lock) => lock.lockRow(relation, where, exact: exact),
  );

  /// Starts each competing call while a separate transaction holds SHARE locks
  /// on [relations], so reads go on and writes to them wait. Releases the locks
  /// after the observer sees every call waiting, on them or behind another call.
  Future<List<T>> raceOnTables<T>(
    Iterable<String> relations, {
    required List<Future<T> Function()> calls,
    String? queryContains,
  }) => _race(calls, queryContains, (lock) => lock.lockTables(relations));

  Future<List<T>> _race<T>(
    List<Future<T> Function()> calls,
    String? queryContains,
    Future<void> Function(PostgresTestSession lock) acquire,
  ) async {
    if (calls.isEmpty) throw ArgumentError('Supply competing calls');
    final blocker = await pg.Connection.openFromUrl(_databaseUrl);
    try {
      final locked = Completer<void>();
      // Capture failure immediately so either side can release its resources.
      final attempts = Future.wait([
        for (final call in calls) locked.future.then((_) => call()),
      ]);
      Future<void> hold() async {
        try {
          await blocker.runTx((tx) async {
            final lock = PostgresTestSession(tx);
            final pid = await lock.backendId();
            await acquire(lock);
            locked.complete();
            await session.waitForLockWaiters(
              pid,
              count: calls.length,
              queryContains: queryContains,
            );
          });
        } catch (error, stack) {
          if (!locked.isCompleted) locked.completeError(error, stack);
          rethrow;
        }
      }

      late List<T> results;
      await Future.wait<void>([
        attempts.then((value) {
          results = value;
        }),
        hold(),
      ]);
      return results;
    } finally {
      await blocker.close();
    }
  }

  Future<void> close() async {
    try {
      driver.verify();
    } finally {
      driver.close();
      await (session.db as pg.Connection).close();
    }
  }
}
