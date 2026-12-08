# Operations

An operation is anything a caller can do: an RPC, or one action of a dispatcher RPC. Types, errors, behaviour checks and coverage all work from that list, whatever kind of project publishes it. Everything here is optional, and a configuration without it generates the same code as before.

## Publish actions

Set `dispatcher`, or `dispatchers` for several, and read their actions into the snapshot:

```dart
actionSnapshotSql(const ActionSource.table('ui.contracts', errors: 'errors', traits: 'traits'));
actionSnapshotSql(const ActionSource.function('ui.form_schema', relation: 'ui.forms'), section: 'forms');
errorSnapshotSql('ui.errors');
```

Any other SQL or committed file can supply the same section: `{"actions": {"pay": {"schema": {}, "errors": [], "traits": {}}}}`.

## Generate types

- **`inputClass`** of a dispatcher generates an input for every action, as variants of one sealed class. A required constant is filled in. One with a boolean stays an argument, because that usually records consent. `inputPrefix` keeps two dispatchers with the same action apart.
- **Enums** that have the same values in every input are shared and named after their property. Otherwise each is named after its own input.
- **`typedCalls`** gives every `RpcCall` the type of its declared response: `call.decode(json)`. For several contracts in one app, `callImport` names the library with their shared `RpcCall<T>`. `rpcCallSource` is that class, so an app does not depend on this package. A dispatcher RPC decodes the response of the action it is given, and is a `RpcCall<Object>` when those differ.
- **`nestedNodes.nodeClass`** generates a sealed class of the declared nodes, and a function that lists every node of a response.

## Errors

With `errors: {"enumName": "ShopError"}`, a failure carries a stable code beside the message for people:

```sql
raise exception using errcode = 'PT409', message = 'This room was just taken.', hint = 'room_taken';
```

Declare each code with its HTTP status in `errors`, and the codes of an operation in `operationErrors`. `*` lists the codes any operation may answer with. `ContractTransport` refuses other failures of an operation that declares its errors, and with `requireDeclared` of any operation. `DbContract.unexercised` lists what no test has reached.

Declare native errors by top-level PostgREST `code` and permitted statuses, independent of the configured application field. For example, `ErrorOptions(enumName: 'ShopError', infrastructure: {'42501': {401, 403}})` lets a role check observe a native permission denial through `ContractTransport`. These errors do not count as exercised application errors. A known application code still gets its own operation and status checks.

`enforcedResponses` compares independently published response schemas with the declared schemas during generation. The desk live fixture tests SQL-side input enforcement by sending malformed `p_with` values directly to PostgREST.

## Traits

Traits state what holds beyond shapes. Name the `actors` a project tests with. `actorEnum` generates an enum of them. `roleSnapshotSql` reads the roles of the database from a CHECK constraint, an enum type or a table:

```dart
roleSnapshotSql(const RoleSource.check('auth.members', 'member_role'));
```

With `"anonymousActor": "anonymous"` in place of `actors`, they are that one and the roles. A schema that says `{"$databaseRoles": true}` gets them as its values.

A constraint has to list the roles, such as `role in ('a', 'b')`, and several allow what they have in common. Any other condition on that column is refused, and a view can list the roles instead. Every role then needs an actor, and one actor can be without a role. `roleFields`, such as `["SignIn.role"]`, lists responses that must allow the same roles. Declare for each operation:

| Trait | Example | Checks |
|---|---|---|
| `roles` | `["clerk"]` | Each actor may call it, or is refused with 403 and changes nothing. Without credentials it may also be 401 |
| `idempotent` | `true`, `false`, `{"key": "payment_id", "conflict": "used_key"}`, `{"replay": "identical"}`, `{"replay": "refused", "error": "gone"}` | Repeating a call changes nothing. Its key, an argument or input field, cannot be used for something else |
| `confirms` | `{"token": "review_token", "error": "stale_preview"}` | A current preview is accepted. An outdated one, no token and another token are refused |

`false` records that repeating a call does its work again, and is not checked. `replay` says how the repeat is answered: `accepted`, the default, with any success; `identical`, with the same status and body as the first call, compared as JSON; or `refused`, with the declared `error`.

A repeat that arrives while the first call is still running is the one that slips past a check made before a write. Pass `race` to `behaviourChecks`, as `PostgrestTestHarness.checks` and the generated harness do, and each scenario fixture of an idempotent operation that says what it `stored` also gets a check that sends the call twice at once. `raceOnTables` holds both requests with SHARE locks on the tables the fixture writes, and releases them once both wait, at the lock or behind each other. The rows must change exactly as the fixture says, once. Both calls must be accepted, with the same answer for `identical`, or one must be accepted and the other refused for `refused`. Use `raceOnTables` directly for other races, such as a duplicate request that a test builds itself.

`afterCheck` runs after each check that passes, for what must hold whatever was called, such as a ledger whose entries sum to zero. Throw from it to fail that check.

```dart
for (final check in behaviourChecks(
  contract,
  options,
  actors: ShopActor.values,
  named: (actor) => actor.wireValue,
  driver: driver,
  fixtures: fixtures,
)) {
  test(check.name, check.run);
}
```

A project writes one `BehaviourDriver` and a fixture for each operation. Its `credentials` switches over the actor enum, so a new actor does not compile until it is handled. It is called before any state is compared, so signing in may write. Missing, borrowed and expired credentials fail, because each would look like a refusal. A missing fixture fails. `stateSnapshotSql` compares whole tables of a disposable database. Excluding a partitioned table also excludes its descendant partitions.

## Scenarios

Shapes and traits do not say how to cause an error, or what a call leaves behind. A project declares that as data, and gets a check for each:

```sql
create temp view fixtures as select name, operation, input::jsonb, outputs::jsonb, vary::jsonb, stored::jsonb from (values
  ('lot', 'submit.receive_lot', '{"code":{"$unique":"L"},"quantity":20}', '{"id":{"table":"stock.lots","where":{"code":{"$input":"code"}},"column":"id"}}',
    null, '{"stock.lots":[{"id":{"$output":"id"},"code":{"$input":"code"},"quantity":20}]}'),
  ('reservation', 'submit.reserve', '{"key":{"$uuid":true},"lot_id":{"$ref":"lot.id"},"quantity":6}', null,
    '{"quantity":5}', '{"stock.reservations":[{"id":{"$input":"key"},"quantity":6}]}')
) as f(name, operation, input, outputs, vary, stored);
create temp view failures as select operation, error, name, actor, input::jsonb, after from (values
  ('submit.reserve', 'insufficient_stock', null, null, '{"quantity":21}', null),
  ('submit.reserve', 'lot_reserved', null, null, '{}', array['reservation'])
) as f(operation, error, name, actor, input, after);
```

```dart
scenarioSnapshotSql(fixtures: 'fixtures', failures: 'failures');
```

- **A fixture** is a call that succeeds. `behaviourChecks` uses it for the traits of its operation, with `vary` for other values under the same key. Of several, it takes the first by name.
- **`stored`** gives the rows that the call adds, by table, and `{}` says that it changes nothing. `{"changed": [...], "removed": [...], "added": [...]}` tells them apart by primary key. Each fixture with `stored` gets a check of its own, which reads those tables before and after the call through `query` and expects exactly these rows. No other table may change when `state` is a map by table, such as of `stateSnapshotSql`.
- **A failure** gives the values that differ from that fixture, and `{"$omit": true}` leaves one out. `name` keeps several ways apart, and `actor` is who calls it when that is not the one that may. Its check expects the error and its status, and that nothing changed.
- **`{"$ref": "lot.id"}`** calls the fixture `lot` first. `lot.input.code` is what it was called with. `lot#other.id` makes a second one, with records of its own. `after` names fixtures that only have to exist.
- **`outputs`** read the `column` of the one row of `table` that has the values of `where`. A test view can serve as the table.
- **`{"$unique": "L"}`** and **`{"$uuid": true}`** are new every time, so checks share no records.

Everything is set up through the API itself, so a database needs no functions for tests. Read temporary views in one session, such as a transaction that is rolled back, and no database keeps them either.

Scenarios never declare an error. Each belongs to the list of its operation, or to the shared `*`, and stays there when its last scenario goes. `contractGaps` then reports it as `scenarios`, and the check of a declared error fails when it cannot be caused. With `requireDeclared`, any other error fails. `unexercised` holds a shared error once, as `*!sign_in_required`, whichever operation answers with it. Race conditions and calculations over several steps still need tests of their own.

`nodeSnapshotSql` reads the nodes of nested responses from a view with a `type`, `name` and `schema`.

### Failures that nobody declared

A list can leave out a failure that the database has. Use three checks together.

1. Configure `failure_function` for live discovery. The scanner follows schema-qualified calls and catalog-recorded dependencies and finds literal calls it can attribute to RPCs. A detected orphan or a detected site with a dynamic code needs explicit resolution. PL/pgSQL routing can still contain paths the scan cannot see.
2. Link triggers, unqualified helpers, or dynamic sites to operations with `failureSiteOperations`. For periodic coverage, run `traceFailuresSql` on a marked disposable database. `failureSiteOf` reads the caller from the error's `details`, and `unreachedFailures` lists discovered sites the suite did not reach. A site waiver requires a reason and becomes stale once the site is reached or removed.
3. Keep the trigger, RLS policy, and constraint inventory in the consuming suite. `PostgresTestSession.databaseRules` and `constraints` provide inventory reads. Exercise the rules through the HTTP role and tenant matrix and assert the stored result.

An RPC that validates its input keeps passing when a migration drops the table constraint behind it. `constraints` returns CHECK, UNIQUE, FOREIGN KEY, and EXCLUDE constraints, domain CHECKs, and unique indexes that back no constraint, such as a partial unique index, each with PostgreSQL's rendering of its definition. A constraint added `NOT VALID` keeps that suffix until it is validated, and a unique index whose concurrent build failed ends in `INVALID`. Copies that partitions inherit are left out, so adding a partition keeps a fixed inventory. `checkConstraints` still returns only CHECK constraint names.

A fixed `databaseRules` list does not notice a new table created without RLS. Assert that `tablesWithoutRls(schemas)` is empty, or lists only the tables meant to go without, and pass `requireForced: true` when RLS must also bind table owners. Partitions are checked individually, because a query that names a partition uses that partition's RLS. `PostgresPrivilegeAudit.definersOwnedBySuperuser` finds SECURITY DEFINER functions left owned by a superuser, such as after a migration run as `postgres`. Check it alongside `definersWithoutSearchPath`.

`generate` and `check` refuse unsafe definers, definer views and privileged roles that the API reaches (see the [README](../README.md#project-runner)). `PostgresPrivilegeAudit` has opt-in checks for the rest. None of them runs unless a suite calls it.

| Method | What it returns |
|---|---|
| `unsafeDefinerSearchPaths(schemas, roles: [...])` | SECURITY DEFINER routines in the schemas whose `search_path` fails the default rule, with the reasons, including routines that no API role can run yet. |
| `privilegedRoles(roles)` | Roles that are superusers or bypass row-level security, themselves or through a role they belong to. |
| `defaultPrivileges(grantees: [...])` | What ALTER DEFAULT PRIVILEGES grants to other roles, such as `app_owner grants INSERT, SELECT on tables in app to web_anon`. A table that a later migration creates gets these grants without any GRANT in that migration. |
| `appendOnlyProblems(table, roles: [...])` | Why a ledger is not append-only: a role or PUBLIC may UPDATE, DELETE or TRUNCATE it, no enabled trigger fires on one of those, a foreign key cascades into it, or someone can log in as its owner. A trigger counts whatever it does, so prove that it refuses with `probeAs`. |
| `wallClockReads(schemas, allow: {...})` | Routines, column defaults, CHECK constraints, policies and views that read `now()`, `CURRENT_TIMESTAMP` and the like instead of an injectable clock. Allow the clock itself, and columns that should record real time, by the names the lines give. |
| `plpgsqlCheck(schemas)` | Problems that the plpgsql_check extension finds in PL/pgSQL functions, with each trigger checked against its table. It throws when the database lacks the extension. Nothing installs it, and nothing requires it. |

## Coverage

`contractGaps` lists what is not declared, and `syncCoverageFile` compares it with a committed file. A new operation needs its declarations, or a line with a reason that somebody adds by hand. Updating only removes lines. The gaps of an aspect are recorded once, when a project starts with it.

## Live database tests in Dart

Use `dart test` as the runner for wire, database state, and concurrency assertions against real PostgreSQL and PostgREST. The [booking suite](../tool/live_booking_test.dart) and its [SQL fixture](../test/fixtures/booking/setup.sql) run in the disposable stack started by `dart run tool/check_live.dart`.

| Check | How the fixtures exercise it |
|---|---|
| Wire contracts, defaults, and errors | Use `ContractTransport` and `verify()`. The notes probe asserts the actual returned values for omitted, explicit `NULL`, and supplied arguments. The booking suite feeds only live response and error IDs into `unexercised`. |
| Role gating, retries, stale previews, and tenant isolation | Pass real per-actor JWTs to `BehaviourDriver`. Exercise successful calls and native permission denials through the same transport. Change the quote to test rejection of a stale preview. Give two tenants the same database role, assert each can read its own slot, then assert the foreign slot stays invisible and unchanged. |
| Direct SQL enforcement | Send a valid outer RPC body with deliberately malformed `p_with` through plain HTTP. In the desk fixture the server returns the expected database error. Malformed outer JSON exercises PostgREST’s parser. Use `package:postgres` to assert a constraint's SQLSTATE and confirm the rejected row was never stored. |
| Contention and committed effects | Call `PostgrestTestHarness.raceOnRow`. It holds a row lock on an independent PostgreSQL connection and uses the harness connection to confirm both HTTP requests are blocked before releasing it. Assert one success and one conflict, then assert the winning reservation and its trigger-generated outbox event. |
| Time-driven business rules | Call the internal worker with an explicit cutoff and scoped tenant through `package:postgres`. Assert the cutoff, tenant boundary, and safe repeat. A separate scheduler test can register the job in `pg_cron` and observe execution under its configured role. |

PostgREST commits each successful request by default. Seed fresh tenant and entity IDs and read fixture-scoped state through a separate SQL connection. Cast exact decimals to `text` in the assertion query or compare them in PostgreSQL. The booking race checks `20.01` both on the wire and in the committed reservation and outbox rows.

Schema and exercise coverage show which declarations exist and which cases reached the wire. Assertions on values, persisted rows, and observed interleavings supply the evidence for the business rules exercised by the suite.

### Disposable database and HTTP target

Put the marker in the Compose or Kiri bootstrap after creating the test database. Set it only on databases the test stack owns and destroys.

```sql
COMMENT ON DATABASE booking_test IS 'pg_dart_contract:disposable';
```

The harness requires this exact database comment at startup. Typed fixture mutations, arbitrary function calls, lock acquisition, privilege probes, failure tracing, clock overrides, and response wrappers require it before writes or DDL. It is checked once per supplied PostgreSQL session. A separately opened lock connection runs its own check. The generated failure-tracing SQL also checks the comment when run directly. Live catalog capture runs in a read-only transaction and works on an unmarked database. `queryValue` uses a read-only transaction on a standalone connection. Use the guarded mutation helpers or an explicitly guarded fixture connection for setup SQL.

`PostgrestTestHarness.open` and the generated harness require `targetHandshake`. A suite that has no way to read a value back, such as one against a stub server, passes `allowUnverifiedTarget: true` instead, and says so where a reviewer sees it. The callback receives a fresh UUID after the SQL marker check. Insert it through the supplied session, then read it back through a read-only RPC using `driver.rawCall`. Return the value from HTTP and remove the temporary row in `finally`. Startup fails if the returned value differs. This works when the database and HTTP URLs have unrelated hosts and when two databases share a host. The bootstrap call stays out of coverage when sent through `rawCall`. The [booking suite](../tool/live_booking_test.dart) checks both a matching target and a second marked database on the same PostgreSQL server.

### Consumer release gates

Plantera in `flutter_tree_nursery` is the first reference consumer. TradeProof follows after migrating its legacy declaration JSON and porting its remaining standalone SQL assertions to the Dart suite.

| Gate | Required result |
|---|---|
| Schema and artifact drift | Run `dart run pg_dart_contract check` against migrated PostgreSQL and `dart run pg_dart_contract check --offline` against checked-in artifacts. Both must pass, with no drift or unwaived gaps. Live discovery must also resolve every detected orphan failure site. |
| Wire compatibility | Run `dart run pg_dart_contract compat --base RELEASE_TAG` against the oldest client release the API still accepts. Every reported change needs a matching current waiver. Run consumer `dart analyze` and `flutter test` separately to catch Dart source changes. |
| Live database authority | Run `dart test` against an isolated, marked PostgreSQL database and real PostgREST through the deployment proxy. Require a successful target handshake before destructive tests and an empty `unexercised` set built from live calls. Use `options: {strictRowChanges: true}` for write fixtures, send invalid input directly to PostgREST, and use `raceOnRow` on contended writes. Assert the real proxy's expected error behavior explicitly. |
| Waiver hygiene | Commit `coverage_file`, `accepted_breaks.json` and the `security_waivers` in the project file. Every waiver needs the exact reported gap, compatibility fingerprint or security key, a human reason, and an `owner`, `review` tag, or `expires` date. Set `require_all_waiver_fields: true` to require all three. CI rejects expired or obsolete waivers, and an `expires` date holds even where `require_waiver_review: false` relaxes coverage waivers. |
| Sign-off record | Run `check --report FILE` and `compat --report FILE`, and keep both JSON files with the build. Each names the snapshot and the generated files it compared by SHA-256, and lists the waivers in force, each problem, and whether each target passed. |
| Least-privilege capture | Capture with a role made by [capture_role.sql](capture_role.sql), so the database secret in CI can only read. Add a USAGE grant for each schema that the configuration names objects in. |

```yaml
coverage_file: coverage.json
accepted_breaks: accepted_breaks.json
unknown_response_enums: true
options:
  strictRowChanges: true
```

The coverage file keeps its `aspects` list and its `gaps` map indexed by operation and aspect. Each gap waiver holds `gap`, `reason`, and review metadata. The compatibility file names the exact value passed as `--base`. Each entry uses the versioned `fingerprint` printed by `compat`. The fingerprint identifies the operation, change kind, structured path, and before and after values. A second enum label gets a separate fingerprint even when both labels change the same field.

```json
{
  "base": "mobile-v2.4.0",
  "breaks": [
    {
      "fingerprint": "<fingerprint printed by compat>",
      "reason": "The shipped client displays its unknown-status fallback for this label.",
      "review": "API-214",
      "expires": "2027-03-31"
    }
  ]
}
```

Use an empty `breaks` array when there are no waivers. Review any existing message-only entries against the exact changes before recording fingerprints. Expiry is inclusive through the named UTC day. Remove a compatibility waiver when its change is resolved or the oldest supported client moves to a new baseline. A target removed from the project config fails compatibility.

For Dart response proofs, set `compatibility_baseline` to the oldest supported Git ref and fetch it in CI. Load it with `CompatibilityBaseline.load(project)` and pass the issues from `compareSaved()` to the generated mock verifier. Synthetic tests can use `compare(candidate)` with an in-memory change. Keep that fixture separate from the release gate, which reads the checked-in candidate from disk. The isolated probe covers generated calls and decoding. Use consumer UI tests for the screens and widgets that display unknown values.

### Consumer adoption and 1.0

- **Declaration ownership.** The PostgreSQL catalog and deployed `meta.*` relations own wire shapes, enum labels, and runtime error codes. Apply a consumer-owned `contract_meta.sql` only in the disposable test bootstrap for synthetic actors and behaviour traits. Store fixture inputs and expected row deltas in Dart `FixtureSpec` and `FailureSpec` definitions. Use declaration JSON for legacy contracts or metadata that has no SQL source.
- **Role and routing policy.** Bind the transport's `origin` when sharing an HTTP client. For a multi-schema PostgREST server, require an explicit matching profile. Keep tenant and RLS matrices in each consumer's live suite.
- **Mobile baseline.** Enable `unknown_response_enums` for mobile-facing targets. Compatibility uses the options and snapshot at the older Git tag, so today's option cannot change the decoder already shipped to users.
- **Fixture scale.** Use whole-schema hashes for small, isolated databases. As fixture data grows, keep strict row-change checks and use scoped SQL state projections keyed by fresh test IDs. Parallel mutable suites each need their own disposable database.
- **Platform and release policy.** The package's live stack pins PostgreSQL 19.0 and PostgREST 16.6. Treat those versions as the tested package baseline and record each consumer's deployed stack in its gate. PostgREST 16 adopted RFC 9535 JSONPath for `jwt-role-claim-key`, with paths such as `$.roles.read`. Version 16.2 restored the old syntax as deprecated compatibility. Version 16.5 added `PGRST129` for overlong `Prefer: timezone` values on specified unpatched PostgreSQL releases. [PostgREST changelog](https://github.com/PostgREST/postgrest/blob/main/CHANGELOG.md#165---2026-10-18) and [authentication configuration](https://docs.postgrest.org/en/v16/references/auth.html#jwt-role-extraction).

Pin the package to a release tag, or to a commit whose CI passed, with `publish_to: none`, until both consumers pass these gates and complete their migrations. Before 1.0 each minor version may break, and the [changelog](../CHANGELOG.md) says what changed and what to do. Freeze the YAML keys, `meta.*` conventions, and snapshot format at 1.0.
