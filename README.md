# PostgreSQL contracts for Dart

Exports PostgreSQL API metadata, generates Dart RPC calls and response classes from a committed contract, and checks PostgREST requests and responses against it. It can also generate typed action inputs and stable error codes, test declared behaviour such as roles and repeated calls, and fail when a new operation is not declared.

It is a development dependency. The generated client code imports nothing. Generated test readers use the `postgres` package and belong in a test project.

```yaml
dev_dependencies:
  pg_dart_contract:
    git:
      url: <this repository>
      ref: <commit or tag>
```

## Project runner

Set `DATABASE_URL` to a PostgreSQL connection URL for an already migrated database. Put `pg_dart_contract.yaml` beside the consumer's `pubspec.yaml`.

```yaml
name: box_office
api_schema: api
caller_role: authenticated
table_schemas: [app]
failure_function: app.fail
audit_roles: [web_anon]
```

```sh
dart run pg_dart_contract generate
dart run pg_dart_contract check
dart run pg_dart_contract check --offline
dart run pg_dart_contract compat --base origin/main
```

`generate` discovers and validates the contract in a read-only database transaction, then writes the snapshot and Dart files. `check` performs the same compilation and exits nonzero on drift. `check --offline` recompiles from the saved snapshot and needs no database URL. `compat --base` accepts a saved JSON snapshot or a Git revision and compares it with the current saved snapshot. With no flag, `compat` uses each target's `compatibility_baseline` Git ref.

`check` and `compat` take `--report FILE` to write a JSON record of the run for CI to keep with the change. For each target it lists the SHA-256 of the snapshot and of each generated file it compared, the waivers in force, each problem found and whether the target passed. It also names the command, its arguments, the Dart and pg_dart_contract versions and the UTC start and end times. Its `format` is 1, and changes only when a reader of the old format would misread the new one.

The same catalog gives the same snapshot on any machine and for any role. Capture sets `search_path` to `pg_catalog, public`, the time zone to UTC and the date, interval and float formats to PostgreSQL's defaults for its own transaction, and it orders text by byte value. Write schema objects in the configuration with their schema, such as `app.fail`.

Capture needs no superuser. [doc/capture_role.sql](doc/capture_role.sql) creates a login role with the least it needs: USAGE on the schemas whose objects the configuration names, and read access to `meta_schema`. The API schema needs no grant, because capture reads it from the system catalogs. The live suite runs that file and checks that the role captures the same snapshot as a superuser, and gets the same results from the opt-in audits.

The snapshot's `version` is 1. It changes only when a reader of the old format would misread the new one. Every reader refuses a snapshot of another version, `generate` writes the new one, and the [changelog](CHANGELOG.md) says what to do. New sections don't change the version: an older snapshot reads as if the section were empty, and the next live `check` reports the difference until `generate` writes it.

Paths are relative to the YAML file. The snapshot defaults to `db/contract.snapshot.json`, and RPC bindings go to `lib/generated`. `output_prefix` or `name` supplies the filename prefix and derived Dart class names such as `BoxOfficeRpc`, `BoxOfficeTables`, `BoxOfficeActor`, `BoxOfficeError`, `BoxOfficeOperation`, and the dispatcher's `BoxOfficeAction`. Set `class_prefix`, such as `TradeProof`, to name the Dart types apart from the files; it is used as written. By default, a single target takes its name from the owning pubspec and multi-target projects use the target keys. Supply `name` for a standalone config without a pubspec. `strict_numbers` and `require_declared_errors` default to true. Projects can opt into tolerant response enum decoding with `unknown_response_enums: true`.

To opt a single named-composite lookup into an empty result, list the RPC in `nullable_rows: [find_item]`. PostgREST's complete all-null object decodes to Dart `null`. A populated row still has to satisfy the inferred schema. Leave ordinary composite returns unlisted to keep strict decoding, or use `SETOF` for a lookup that returns an empty list.

Live capture discovers direct API schema USAGE and routine EXECUTE grantees. Use `audit_roles` for identities whose access must be captured even when they have no grants, such as `web_anon`.

PostgREST serves tables and views in the API schema next to its functions, so a role that can reach one bypasses the contract. Live capture records each relation there under `apiRelations`, with the SELECT, INSERT, UPDATE and DELETE privileges that the caller, the audit roles, the grantees and `PUBLIC` hold through any grant or membership. It also records whether a view runs as its caller (`security_invoker`) and whether a table has row-level security. Generation stops while any API role can reach a relation that `exposed_relations` doesn't list, and also when a listed relation no longer exists or no API role can reach it. For a relation that is meant to be served, list it as `exposed_relations: [api.prices]`.

`generate` and `check` also refuse anything that gives an API role more rights than it holds. Capture records, under `security`, each SECURITY DEFINER routine that an API role may run, in any schema, with its owner and `search_path`. It also records the schemas where an API role may create objects, and the API roles that are superusers or bypass row-level security, themselves or through a role they belong to. Each finding has a key:

| Key | Refused when |
| --- | --- |
| `definer_view:api.prices` | A listed view runs with its owner's rights, or a listed relation is a materialized view. A listed view also fails for each view it reads, through any depth of views in any schema, that runs with its owner's rights; the key names that inner view. |
| `search_path:app.transfer(integer)` | A SECURITY DEFINER routine has no `search_path`, its path includes `public` or a schema where an API role may create objects, or the path doesn't end with `pg_temp`. |
| `superuser_definer:app.transfer(integer)` | A superuser owns a SECURITY DEFINER routine. |
| `public_definer:app.transfer(integer)` | PUBLIC may run a SECURITY DEFINER routine. |
| `privileged_role:authenticated` | An API role is a superuser or has BYPASSRLS, itself or through membership. |

Fix them in SQL: `security_invoker = on` for views, `SET search_path = pg_catalog, pg_temp` or the routine's own schemas followed by `pg_temp`, an owner without superuser rights, and `REVOKE EXECUTE ... FROM PUBLIC`. An empty `search_path` also passes, but PostgreSQL still searches `pg_temp` first for tables and types, so such a routine must qualify every name, catalog tables included. The owners of the API schema and its routines are not API roles. To keep a finding on purpose, waive it by its key:

```yaml
security_waivers:
  definer_view:api.leaderboard:
    reason: Lists public scores only. Reviewed with the data team.
    owner: platform
    expires: 2027-03-31
```

A security waiver needs a `reason`, and an `owner`, `review` tag or `expires` date, whatever `require_waiver_review` says. A waiver that no finding needs any more fails the check.

The optional metadata schema defaults to `meta`. The runner reads `errors(code, http_status)`, `actors(name)`, `traits(operation, traits)`, `actions(action, schema)` with optional `errors` and `traits`, and `nodes(type, name, schema)` when those relations exist. Use `errors`, `error_code_column`, and `error_status_column` for a legacy error catalog. The `options` map supports legacy class names and advanced `ContractOptions.fromJson` settings such as dispatcher configuration, nested node settings, and infrastructure errors.

The metadata schema can also publish `schemas(name, schema)`, `responses(operation, schema_name)`, and `operation_errors(operation, errors)`. Operation IDs may be RPCs or `rpc.action` keys. Use `*` for common errors and an empty array for an explicit empty declaration. Optional `roles(name)`, `enforced_responses(operation, schema)`, and `test_reads(name, columns)` views preserve role checks, SQL-enforced response schemas, and typed view reads. Set `test_reads_output` to emit the view reader. `format_dart: false` preserves emitter whitespace for legacy clients.

`table_schemas` discovers base and partitioned tables. Set `include_views: true` to include ordinary views in those schemas. Discovery skips partition children, extension-owned objects, and qualified relations from `exclude_tables`. Use `tables` to add explicit qualified relations, including relations excluded from discovery. Table readers default to `test/generated/<prefix>_tables.g.dart` and `tables_output` overrides the path.

Set `table_writes: true` and run `generate` against the migrated database to add typed fixture commands. Construct the generated `*Tables` with `harness.session`. Supported base tables expose `insert`, `deleteWhere`, and a primary-key updater when the key and changes can be typed. `insert` returns the stored row with exact decimals as strings. Generated and always-identity fields have no write parameter. Omitted values preserve database defaults. Use `RpcArgument(null)` for an explicit NULL on an insertable nullable column with a default, or on a nullable update field. Views and tables with unsupported types still use their generated readers and the generic fixture helpers remain available.

Generated table readers use the RPC contract's owning package URI when it is under that package's `lib/`. Other artifact locations use a relative URI. Override the import with `tables_rpc_import` when needed.

`truncateTrackedTables()` resets tracked base tables, skips views, and looks up relation kinds from PostgreSQL when using a snapshot saved before kinds were recorded.

When a behaviour fixture seeds values that its variations also need, use `BehaviourFixture.prepare`. Return a `PreparedBehaviourFixture` with the operation input and optional `vary` and `outdate` callbacks that capture the same seed. For a dispatcher action, the fixture supplies the action payload and the check engine builds the RPC envelope. Each check prepares its own fixture. Only the key-conflict check runs `vary`, and only the stale-preview check runs `outdate`.

Set `testing: true` to generate the typed test harness at `test/generated/<prefix>_testing.g.dart`. An explicit `testing_output` also enables generation and sets the path. The harness binds the generated actors, exposes typed call results and primary-key race helpers, and runs trait fixtures and grouped failure cases through the existing live checks. Use `testing_rpc_import` or `tables_rpc_import` to override the derived RPC import. `testing_tables_import` can select the canonical table reader URI when that reader is in a library package.

Dispatcher targets can pass their existing `scenarioSnapshot` overlay and supply typed fixture overrides for selected actions. The snapshot, overlay, and grouped cases share one merge and reject duplicate fixture or failure IDs. Use `FailureCase.call` for a typed RPC call or `FailureCase.spec` for custom input, actor, or prerequisites. Generated `checksFor` also accepts an existing `BehaviourDriver` for projects with their own authentication or failure tracing. Call results expose `nativeCode` for PostgreSQL and PostgREST error bodies. Operation enums expose both `wireValue`, which includes the action for a dispatcher, and `rpc`, which names the HTTP endpoint. For deliberately malformed wire payloads, use `harness.raw.rawCall(actor, operation.rpc, body)`.

An all-target `check` or `check --offline` reports orphaned `.g.dart` files that carry the package's generated header. Remove old files when moving or removing an output. A `--target` check handles only the selected artifacts.

Set `coverage_file` to check a reviewed waiver file on live and offline runs. Generation removes resolved waivers and requires an explicit reason for every remaining gap. Each waiver also needs an owner, issue/review tag, or expiry unless the project sets `require_waiver_review: false`. An `expires` date ends a waiver either way: from the next UTC day the check fails until someone renews or removes it. Set `require_all_waiver_fields: true` to require an `owner`, a `review` tag and an `expires` date on every coverage, compatibility and security waiver. Set `accepted_breaks` to a separate file for waivers keyed by the compatibility fingerprints printed by `compat` against the selected baseline. See the [release gates](doc/operations.md#consumer-release-gates).

`generateDartCompatibilityMocks` turns concrete response enum additions into a test-only Dart class with one required response stub per issue. Pass the current issues to the generated `verify` method. It rejects missing and obsolete fingerprints before it validates each stub against the candidate contract and checks the exact new label. The consumer exercises the mock with the old client and asserts its behavior.

Import `package:pg_dart_contract/compatibility_testing.dart` to load a Git baseline for Dart proofs. `CompatibilityBaseline.load(project)` resolves `compatibility_baseline`, `compareSaved()` reads the working-tree snapshot, and `withProbe(...)` executes the historical generated client in a temporary directory. When the client imports `RpcCall` from its package, the probe extracts that file from the same commit and gives Dart an isolated package config. Fetch the baseline commit in shallow CI checkouts.

The runner infers supported named composite and table return shapes from the catalog. It derives integer bounds from SQL types, unwraps domains for their base types and nullability, and shares generated response enums with table readers by PostgreSQL enum identity. An explicit `NOT NULL` domain makes a standalone composite field required and non-nullable in the inferred contract. Use optional `declarations` for dynamic JSON and extra wire assertions such as narrower bounds or regexes.

Error discovery follows schema-qualified calls and catalog-recorded dependencies and reads literal calls to `failure_function`. Live generation and checks fail if a discovered site has no associated operation. Link a trigger or an unqualified helper in the declarations file when the path is outside this traversal:

```json
{
  "failureSiteOperations": {
    "app.reserve_lot_trigger: sold_out": ["book_tickets"]
  }
}
```

The keys are `schema.function: code` and the values are operation IDs. A linked literal is inferred for the listed operation. An existing explicit error list must include it. Use `schema.function: *` for a detected call with an unreadable code and supply an explicit error list for its operation. Dispatcher branches continue to require per-action declarations where runtime routing cannot be inferred. Offline checks use the saved contract.

When `unknown_response_enums` is enabled, strict SQL argument enums use an `Input` suffix. Adding an argument of a type already used by a response preserves the response and table enum name.

To configure several products, put each one under `targets` with its own API schema and snapshot path. Root values serve as defaults. Mappings such as `options` merge key by key, so a target can add `inputClass` to a shared `dispatcher` without repeating it. Lists and other values replace the default, and `null` removes it. The runner processes all targets by default. `--target NAME` restricts the run. Each target reads its database URL from `<TARGET>_DATABASE_URL`, such as `BOX_OFFICE_DATABASE_URL` for `boxOffice`, and never falls back to `DATABASE_URL`. `database_url_env` names another variable, for one target or at the root for all of them.

## PostgREST integration tests

Use `package:pg_dart_contract/postgrest_testing.dart` to open a `PostgrestTestHarness` with a base URL, a `PostgrestJwt.hs256` signer, and a callback supplying each actor's claims. The harness reads the project and snapshot, uses `DATABASE_URL` for the disposable database, and shares `ContractCoverage` across calls. Provide `null` claims for an anonymous actor. Register `harness.close` in suite teardown to verify the transport and release HTTP and PostgreSQL resources.

Set the exact database comment `pg_dart_contract:disposable` in your disposable stack's provisioning script. The harness checks the comment before opening the HTTP driver. PostgreSQL mutation helpers check it on the session they use. Startup also requires `targetHandshake`, which verifies that a fresh value seeded through `DATABASE_URL` can be read through the configured PostgREST URL, so a suite cannot reset one database while it calls another. Pass `allowUnverifiedTarget: true` only for a target that cannot answer, such as a stub server. See the [database setup and handshake](doc/operations.md#disposable-database-and-http-target).

`harness.checks` runs the declared behavior checks with a `PostgrestBehaviourDriver`. Missing required arguments in generated omission probes are sent directly to PostgREST and excluded from live coverage. Use `harness.rawCall` for explicit negative HTTP cases and assert `harness.unexercised` after the live suite.

`harness.session.truncateTrackedTables()` clears snapshot tables and their dependents and restarts identities. Use it with disposable fixtures. `lockRow` acquires a row lock inside an open transaction, and `waitForLockWaiters` observes waiters from another session. `harness.raceOnRow` holds a row lock until the competing calls reach PostgreSQL and releases it before collecting their outcomes.

## Use the library directly

1. **Configure.** Build `ContractOptions`, in Dart or with `ContractOptions.fromJson`, with the API schema, the caller role and the generated class names.
2. **Snapshot.** Run `catalogSnapshotSql(options)` on the migrated database. Add the project's own sections and its declared response schemas with `mergeSnapshot`, where a repeated section is an error, and write `encodeSnapshot` to a committed file. The snapshot records grants, so the project's own policy tests can evaluate them.
3. **Generate.** Run `generateDartContract`, and `generateDartTestReads` for declared test views. Commit the output and compare it in CI with `syncContractFile`. This step needs no database.
4. **Verify.** Use `DbContract` through `ContractTransport` around real HTTP, and through `ContractMockTransport` around stubs. Check that the live tests exercised every one of `declaredResponses`, and of `declaredErrors` when errors are declared.
5. **Cover.** Compare `contractGaps` with a committed file through `syncCoverageFile` in CI, and run `behaviourChecks` for declared traits. [Operations](doc/operations.md) explains both.

```dart
const options = ContractOptions(
  schema: 'notes_api',
  callerRole: 'notes_guest',
  rpcClass: 'NotesRpc',
);
final snapshot = mergeSnapshot([catalog, declarations]);
final code = generateDartContract(snapshot, options);

final contract = DbContract.fromJson(encodeSnapshot(snapshot), options);
final transport = ContractTransport(contract, http.Client());
addTearDown(transport.verify);
```

The [notes fixture](test/fixtures/notes) and [tool/check_live.dart](tool/check_live.dart) are a complete example. The [desk fixture](test/fixtures/desk) adds two dispatchers, errors and nested nodes.

Use `ContractTransport` on a dedicated RPC client, and pass the path it is mounted on as `basePath`, such as `/rest/v1`. When using `PostgrestClient`, pass `params: call.body`, even for a call with no arguments. A transport passed to `Supabase.initialize(httpClient: ...)` also receives auth, storage and table traffic. To share the client deliberately, also set an HTTP(S) `origin` and `passThroughUnmatched: true`. Only requests outside that origin or RPC path skip contract checks. Matching RPCs still check the method, request and applicable schema profile header. Origin binding also disables redirects for matched requests.

## RPC arguments

| SQL type | Dart | JSON |
|---|---|---|
| `text`, `varchar`, `char`, `uuid` | `String` | string |
| `boolean` | `bool` | boolean |
| `smallint`, `integer`, `bigint` | `int` | integer |
| `numeric`, `real`, `double precision` | `num` | number |
| `json`, `jsonb` | `Map<String, dynamic>` | object |
| `date` | `String` | `YYYY-MM-DD` |
| `timestamptz` | `DateTime` | UTC with an offset; browsers keep milliseconds |
| `timestamp` | `String` | without an offset, which PostgreSQL would ignore |
| enum | Dart enum | its label |
| array of these | `List` | array without nulls |

- **Required** arguments are non-null, because PostgreSQL does not record whether a function accepts `NULL`. When omission is also valid, declare `default null` to allow it.
- **Optional** arguments are left out unless they are given, so PostgreSQL applies its default. `const RpcArgument<int>(null)` sends SQL `NULL` and `const RpcArgument(4)` sends a value.
- **`VARIADIC`** arguments are refused, because named calls cannot pass them reliably.

Set `strictNumbers: true` to reject raw SQL `bigint` and decimal or floating-point RPC types at the contract boundary, also as the columns of `RETURNS TABLE` and as `OUT` arguments. Declared JSON decimal fields must use strings. JSON integer fields need explicit bounds within JavaScript's safe integer range, or safe integer `const` or `enum` values. Declare exact money and large IDs as strings in both the SQL-facing API and JSON schema. Every declared field needs a type, and a result that is a domain or a row needs a declared response. Fields that an open object does not declare are not checked.

With `strictNumbers`, generated code also refuses any integer outside ±9,007,199,254,740,991 when it reads a response, on every platform. A web build would otherwise round 9,007,199,254,740,993 to 9,007,199,254,740,992 and accept `1e300` as a whole number.

## Responses

Declare the JSON that PostgREST sends for every function that does not return `json` or `jsonb`: an array for a table or set, and `null` for an empty `void` response.

- Classes are generated for primitives, nullable values, nested objects, arrays, string enums, and references to `definitions` or `$defs` at the root of the same schema.
- A nullable enum must list `null` among its values. An `anyOf` or `oneOf` of one shape and null is nullable.
- A union of scalars is an `Object` that the validator checks. Tuples are a `List<Object?>`.
- Alternatives of objects become a sealed class when each has a different string `const` in a shared required property, or when they are closed and each requires a key of its own.
- An inline object is named after its path, such as `ShopOrdersItem`. Put it under `definitions` to choose its name and keep it stable.
- A definition or SQL enum keeps its own name. When two would share one, each is qualified, such as `OrdersRow` and `InvoicesRow`.
- A function that returns a domain named after a media type, such as `"*/*"` or `"image/png"`, needs no declaration, and its bytes pass through unchanged.
- Schemas listed in `validateOnly` check responses without Dart classes.

A value that does not fit is a `FormatException` that names the field. Use JSON Schema for rules beyond Dart's type system. Unsupported shapes are refused with the RPC or field name. Generated code passes the recommended lints.

Set `typedCalls` to give every `RpcCall` the type of its declared response, and a `decode` for it.

Set `unknownVariants` in a client that must outlive its server. Every sealed class then gets an `Unknown` variant that keeps the JSON of a new or undecodable value, with the error, and the values around it still decode. Validation stays strict.

Set `unknownResponseEnums: true` to decode a new response enum label as `unknown`. `toJson()` of the response keeps the label it received, but the member itself has no wire value. `knownValues` lists the members without it. If the app must show or forward an unknown label, use a string field. Request enums and runtime contract validation remain strict.

## Validation

- **Violations** are `FormatException`s from the transport. A client that treats every transport error as being offline would hide them, so end each test with `verify`.
- **Failures:** set `errors` to identify application failures by a stable code in one response field. An operation that declares its errors must use those codes and statuses. Declare native errors separately with `ErrorOptions.infrastructure` or JSON such as `"infrastructure": {"42501": [401, 403]}`. These match the top-level `code` and HTTP status and leave application coverage unchanged. Set `requireDeclared` to refuse every other failure of an operation that declares no errors. With `field: 'code'`, one code cannot be both.
- **Dispatchers:** set `dispatcher` when one RPC runs named actions, or `dispatchers` for several. `actionSnapshotSql` reads their input schemas from a table or through a function, and any other source can supply the section. A response is declared as `rpc.action`. `inputClass` generates a typed input for every action, and defaults to `<Prefix>Action` for `dispatcher`. The caller role must be able to execute the RPC.
- **Nested nodes:** when a response schema does not describe its nodes, `nestedNodes` checks them. `recurse` takes paths such as `children`, `columns[].children` or `search`, `rejectUnknown` refuses undeclared types, and `requestPathField` names the request in errors. `nodeClass` generates a sealed class of the declared nodes.
- **GET** is accepted for functions marked stable or immutable, with scalar arguments. Repeated query keys fail. Use JSON POST for arrays, object arguments, and explicit SQL `NULL`.
- **Response representation.** Singular `Accept` is rejected before sending when the declared response cannot be an object. CSV and plan representations are refused for JSON RPCs. `Accept-Profile` for GET and `Content-Profile` for POST must match the configured schema if supplied. Set `requireProfile: true` when PostgREST exposes several schemas. The live harness always sends and requires `Content-Profile`.
- **Gateway errors.** On matched RPCs, HTTP 4xx/5xx must carry a PostgREST error object with string `code` and `message`. A proxy test can explicitly allow an unstructured response at an exact status such as `allowedGatewayStatuses: {502}`. That response is returned unchanged and earns zero coverage. A PostgREST-shaped error at an allowed status still goes through the declared error checks.

Schema declarations are checked at load time and before generation. The default dialect is Draft 7. Specify `$schema` for newer keywords such as `prefixItems`. Unknown keywords and unsupported formats are errors. Draft 7 asserts supported formats, including `uuid`. For newer drafts, use a `pattern` or Draft 7 if you need a format assertion, because the dependency can skip format checks inside composed schemas. Put schemas with runtime-only compositions such as `allOf` or `if`/`then`/`else` in `validateOnly`. Use the schema name for responses or `rpc.action` for dispatcher inputs, which `contractGaps` then lists as a gap.

`ContractTransport.exercised` is for live coverage. `ContractMockTransport` and a transport wrapping `MockClient` report stub hits in `mockExercised` and leave `exercised` empty. Use `ContractMockTransport` for custom stubs, or pass `mock: true` for a client that wraps one. Pass the union of live sets to `DbContract.unexercised`.

### Release compatibility

Commit the snapshot and options of the oldest client release you still support. Compare that baseline with a fresh candidate in CI:

```powershell
dart run pg_dart_contract:check_compatibility baseline.json candidate.json options.json
```

Pass the baseline options as a fourth file when they differ. The checker looks for requests the candidate would reject, responses and nested nodes the older client cannot accept, and changed error codes or statuses. A response without a declaration is compared by its SQL type. Complex schema changes are reported for review. Keep running the older client's live tests for business behaviour.

### Test views

`generateDartTestReads` is a single-row helper for `package:postgres`. It supports text and UUID strings, integers, bigints, and booleans. Cast values to text in a test view when a stable textual representation is useful, such as an exact decimal. Use tableSnapshotSql and generateDartTables for parameterized oneWhere, allWhere and countWhere methods on selected relations. Declare behavior fixtures in Dart with scenarioSnapshot, FixtureSpec and FailureSpec. The optional postgres.dart library runs test calls on an existing transaction and checks persisted rows. Set `strictRowChanges` to check the columns that actually changed. List their expected values and use `alsoChanges` for explicitly allowed fields whose values are assigned at runtime. Coverage waivers store the exact generated `gap` and an explanatory `reason`. Named fixture outputs can use `{'resolve': 'name'}`. Supply the matching Dart callback in `behaviourChecks(resolvers: ...)` to read a generated row or extract a value from the response. Each callback receives the resolved input and response for that fixture. A stored value of `{'$caller': true}` is whoever called the fixture, as `behaviourChecks(callerId: ...)` identifies that actor. `{'$concat': [...]}` joins texts and templates. Fixtures are held to the input schema of their operation, and to the columns of the tables that `tableSnapshotSql` published, when the contract is read.

## Develop

```powershell
dart pub get
dart analyze --fatal-infos
dart test
```

With Docker, Kiri or Podman, check the fixtures against real PostgreSQL 19 and PostgREST:

```powershell
dart run tool/check_live.dart
```

The live command also runs [a booking suite with `dart test`](tool/live_booking_test.dart), and [six faults](tool/live_faults_test.dart) that each once got through one of this package's gates. Each must fail by default. The live suites live in `tool/`, because `dart test` runs `test/` without a database. It checks real JWT roles, retries, stale previews, row-level tenant isolation, concurrent booking, exact totals and outbox writes, a database constraint, and a time-driven worker. See [the live testing workflow](doc/operations.md#live-database-tests-in-dart).

Generated client code must compile in a package with no dependencies, and read numbers and write times the same on the web as on the Dart VM. With Node.js installed, this generates a contract into an empty package, analyzes it, and runs one probe on the VM and compiled to JavaScript:

```powershell
dart run tool/check_web.dart
```

CI runs the analysis and tests, the live suites and the web check as separate jobs, so a failure in one never hides the others.
