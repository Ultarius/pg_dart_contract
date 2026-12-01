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
- **`typedCalls`** gives every `RpcCall` the type of its declared response: `call.decode(json)`. A dispatcher RPC decodes the response of the action it is given, and is a `RpcCall<Object>` when those differ.
- **`nestedNodes.nodeClass`** generates a sealed class of the declared nodes, and a function that lists every node of a response.

## Errors

With `errors: {"enumName": "ShopError"}`, a failure carries a stable code beside the message for people:

```sql
raise exception using errcode = 'PT409', message = 'This room was just taken.', hint = 'room_taken';
```

Declare each code with its HTTP status in `errors`, and the codes of an operation in `operationErrors`. `*` lists the codes any operation may answer with. `ContractTransport` refuses other failures of an operation that declares its errors. `DbContract.unexercised` lists what no test has reached.

## Traits

Traits state what holds beyond shapes. Name the `actors` a project tests with. `actorEnum` generates an enum of them. `roleSnapshotSql` reads the roles of the database from a CHECK constraint, an enum type or a table:

```dart
roleSnapshotSql(const RoleSource.check('auth.members', 'member_role'));
```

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

A project writes one `BehaviourDriver` and a fixture for each operation. Its `credentials` switches over the actor enum, so a new actor does not compile until it is handled. It is called before any state is compared, so signing in may write. Missing, borrowed and expired credentials fail, because each would look like a refusal. A missing fixture fails. `stateSnapshotSql` compares whole tables of a disposable database.

## Coverage

`contractGaps` lists what is not declared, and `syncCoverageFile` compares it with a committed file. A new operation needs its declarations, or a line with a reason that somebody adds by hand. Updating only removes lines. The gaps of an aspect are recorded once, when a project starts with it.
