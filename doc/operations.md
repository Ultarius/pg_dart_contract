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
| `idempotent` | `true`, `false`, `{"key": "payment_id", "conflict": "used_key"}`, `{"replay": "refused", "error": "gone"}` | Repeating a call changes nothing. Its key, an argument or input field, cannot be used for something else |
| `confirms` | `{"token": "review_token", "error": "stale_preview"}` | A current preview is accepted. An outdated one, no token and another token are refused |

`false` records that repeating a call does its work again, and is not checked.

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

A list can leave out a failure that the database has. `failureSitesSql('ui.fail')` lists every call of the function that refuses requests. On a disposable database, `traceFailuresSql` makes that function name its caller in the `details` of an answer, which `failureSiteOf` reads. `unreachedFailures` then lists the calls that no check has reached. An accepted one needs a reason, and is listed again once it was reached or is gone.

## Coverage

`contractGaps` lists what is not declared, and `syncCoverageFile` compares it with a committed file. A new operation needs its declarations, or a line with a reason that somebody adds by hand. Updating only removes lines. The gaps of an aspect are recorded once, when a project starts with it.

## Live database tests in Dart

Use `dart test` as the runner for wire, database state, and concurrency assertions against real PostgreSQL and PostgREST. The [booking suite](../tool/live_booking_test.dart) and its [SQL fixture](../test/fixtures/booking/setup.sql) run in the disposable stack started by `dart run tool/check_live.dart`.

| Check | How the fixtures exercise it |
|---|---|
| Wire contracts, defaults, and errors | Use `ContractTransport` and `verify()`. The notes probe asserts the actual returned values for omitted, explicit `NULL`, and supplied arguments. The booking suite feeds only live response and error IDs into `unexercised`. |
| Role gating, retries, stale previews, and tenant isolation | Pass real per-actor JWTs to `BehaviourDriver`. Exercise successful calls and native permission denials through the same transport. Change the quote to test rejection of a stale preview. Give two tenants the same database role, assert each can read its own slot, then assert the foreign slot stays invisible and unchanged. |
| Direct SQL enforcement | Send a valid outer RPC body with deliberately malformed `p_with` through plain HTTP. In the desk fixture the server returns the expected database error. Malformed outer JSON exercises PostgREST’s parser. Use `package:postgres` to assert a constraint's SQLSTATE and confirm the rejected row was never stored. |
| Contention and committed effects | Hold a row lock on an independent PostgreSQL connection. Use a second database connection to confirm both HTTP requests are waiting before releasing the lock. Assert one success and one conflict, then assert the winning reservation and its trigger-generated outbox event. |
| Time-driven business rules | Call the internal worker with an explicit cutoff and scoped tenant through `package:postgres`. Assert the cutoff, tenant boundary, and safe repeat. A separate scheduler test can register the job in `pg_cron` and observe execution under its configured role. |

PostgREST commits each successful request by default. Seed fresh tenant and entity IDs and read fixture-scoped state through a separate SQL connection. Cast exact decimals to `text` in the assertion query or compare them in PostgreSQL. The booking race checks `20.01` both on the wire and in the committed reservation and outbox rows.

Schema and exercise coverage show which declarations exist and which cases reached the wire. Assertions on values, persisted rows, and observed interleavings supply the evidence for the business rules exercised by the suite.
