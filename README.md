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

## Use it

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

## Validation

- **Violations** are `FormatException`s from the transport. A client that treats every transport error as being offline would hide them, so end each test with `verify`.
- **Failures:** set `errors` to identify a failure by a stable code in one field of its body. An operation that declares its errors may answer with no others, and each needs its declared status. `unexercised` lists what no test has reached.
- **Dispatchers:** set `dispatcher` when one RPC runs named actions, or `dispatchers` for several. `actionSnapshotSql` reads their input schemas from a table or through a function, and any other source can supply the section. A response is declared as `rpc.action`. `inputClass` generates a typed input for every action. The caller role must be able to execute the RPC.
- **Nested nodes:** when a response schema does not describe its nodes, `nestedNodes` checks them. `recurse` takes paths such as `children`, `columns[].children` or `search`, `rejectUnknown` refuses undeclared types, and `requestPathField` names the request in errors. `nodeClass` generates a sealed class of the declared nodes.
- **GET** is accepted for functions marked stable or immutable, with scalar arguments.
- **Mounted APIs:** pass the mount path as `basePath`, such as `/rest/v1`.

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
