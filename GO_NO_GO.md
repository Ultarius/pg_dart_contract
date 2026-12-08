# Go / No-Go gate for production adoption

Checked again on 2026-12-07 against pg_dart_contract `15ac06d` plus the 0.1.0 release work. Live checks ran on PostgreSQL 19.0 and PostgREST 16.6 in Kiri.

Verdicts:

- **Go:** it holds today, with evidence.
- **Go (opt-in):** a helper a suite calls holds it. By agreement these stay optional, because they need app context or an extension.
- **Go (local):** the CI job exists and its exact commands pass locally. It becomes Go after its first green run on GitHub Actions.
- **Partial:** some of it holds.
- **No-Go:** it's missing.
- **TradeProof:** it belongs in the consumer's repository, not in this package.

**Overall: No-Go today, for two things only the owner can do.** Of 27 questions, 11 are Go, 2 Go (opt-in), 4 Go (local) and 6 Partial, and 4 belong to TradeProof. All six planted faults now fail by default, as a committed live suite.

To reach Go:

1. Push, and see the `package`, `live` and `web` jobs pass on GitHub Actions (1.2, 1.4, 3.1, 7.3).
2. Tag the release that CI passes, such as `v0.1.0` (1.3).

The Partials left (5.1, 5.2, 5.3, 5.4, 6.4) are outside this round's scope and don't block adoption on their own.

## 1. Licensing, supply chain and CI evidence

| # | Question | Verdict | Evidence |
|---|---|---|---|
| 1.1 | LICENSE covers the package; emitted `.g.dart` carries no encumbrance | Go | [LICENSE](LICENSE) is MIT. Its last section says that generated Dart, snapshots, coverage files and reports aren't portions of the package, so neither the license nor its notice applies to them. |
| 1.2 | Live PostgreSQL and PostgREST tests run and pass on every CI run; timeouts not inflated | Go (local) | **Wiring:** [ci.yml](.github/workflows/ci.yml) runs `package`, `live` and `web` as separate jobs, so a unit-test failure can't skip the live tests. Each job has a time limit that only stops a hang. **Root cause fixed:** command tests compile the command to kernel once per file, and the main library no longer imports `dart_style`. **Evidence:** on a 2-CPU, 7 GB `dart:3.13.7` container the offline suite passed twice, 312 tests in 44 s each. The slowest test took 22 s, against the default 30 s timeout, which is unchanged: there's no `dart_test.yaml` and no `Timeout(...)`. The live suite passes on Kiri with 37 tests. |
| 1.3 | Tagged release or green pinned SHA, changelog of breaking config changes, snapshot upgrade policy | Partial | **Holds:** [CHANGELOG.md](CHANGELOG.md) lists, for the first release 0.1.0, what code pinned to an earlier commit must change, including the config changes of `15ac06d`. The README states the snapshot version policy. `pubspec.yaml` says `version: 0.1.0`. **Missing:** there's no tag yet. |
| 1.4 | Third-party packages known; generated code's zero-runtime-dependency verified in CI | Go (local) | [tool/check_web.dart](tool/check_web.dart) generates a contract into an empty package, runs `dart pub get --offline` and `dart analyze --fatal-infos`, then compiles and runs it. The `web` CI job runs it. Direct dependencies are args, crypto, dart_style, http, path, postgres, json_schema and yaml. |

## 2. Security and PostgreSQL privilege hardening

| # | Question | Verdict | Evidence |
|---|---|---|---|
| 2.1 | `security_invoker` check covers nested views, helper schemas, views without reloptions, materialized views | Go | `generate` and `check` refuse an exposed view without `security_invoker`, an exposed materialized view, and any such view that an exposed view reads. Capture follows `pg_rewrite` and `pg_depend` through views into any schema. A view with no reloptions counts as a definer view. Each finding has a key, such as `definer_view:api.totals`, and passes only with a reviewed waiver. Tested in [security_test.dart](test/security_test.dart), live in "the snapshot lists API relations that roles can reach" and in fault (a). |
| 2.2 | `search_path` audit rejects `public`, schemas others can CREATE in, and missing `pg_temp` protection | Go | By default, every `SECURITY DEFINER` routine that an API role or PUBLIC may run is refused when its `search_path` is missing, includes `public` or a schema that an API role or PUBLIC may create in, or doesn't end with `pg_temp`. A superuser owner and PUBLIC EXECUTE are refused as well. The opt-in audit `unsafeDefinerSearchPaths` reads the same settings. Tested live in "the snapshot records definers, writable schemas and privileged roles" and in fault (b). |
| 2.3 | Detects BYPASSRLS roles, unsafe default ACLs, non-API objects reachable through membership | Go | API roles that are superusers, have BYPASSRLS, or are members of such a role are refused by default (`privileged_role:`). Membership is followed with `pg_has_role`, and routine and relation access with the `has_*_privilege` functions. `defaultPrivileges` lists the grants in `pg_default_acl`, or only those that reach the roles a suite names and PUBLIC. It lists them for review rather than judging them, because whether a default grant is unsafe depends on the app. |
| 2.4 | Append-only tables: no UPDATE/DELETE by caller or definers; abort triggers present and enabled | Go (opt-in) | `appendOnlyProblems(table, roles:)` reports a role that may UPDATE, DELETE or TRUNCATE, including through membership, and an event with no enabled trigger, which also stops writes made by definers. It also reports a foreign key that changes the rows when its parent changes, and an owner that can log in, directly or through a member. Tested live. |
| 2.5 | Capture and audits tested with a low-privilege role; minimum GRANT script documented | Go | [doc/capture_role.sql](doc/capture_role.sql) grants USAGE on the schemas the configuration names objects in, and read access to `meta_schema`. A live test runs that file, captures as the role, and gets the same snapshot byte for byte as a superuser. The opt-in audits give the same results too. Each grant in the file was shown to be needed by leaving it out. |

## 3. Financial precision, temporal integrity and Flutter Web

| # | Question | Verdict | Evidence |
|---|---|---|---|
| 3.1 | Generated bindings compiled and run under JS in CI, with safe-integer and decimal edge cases | Go (local) | The web check compiles its probe with `dart compile js -O4` and runs it under Node.js, and on the VM. Both must print the same 19 lines. ±9,007,199,254,740,991 are read, and 2^53, -2^53, 2^53+1, `1e300`, `1.5` and a number in a string are refused. A decimal string round-trips unchanged, and a decimal sent as a JSON number is refused. Times with an offset, in UTC, at the epoch and from local milliseconds are sent as the same UTC instant. **Found and fixed on the way:** the generated decoder took 2^53+1 as 2^53 on the web, and `1e300` as a whole number. With `strict_numbers` it now refuses any integer outside the safe range. |
| 3.2 | Unsafe numeric types rejected inside composites, OUT parameters, arrays, domains and JSON Schema | Go | Unchanged, and now enforced at run time as well (3.1). `strict_numbers: false` still turns it off. |
| 3.3 | Static or catalog check for raw `now()`, `CURRENT_TIMESTAMP`, `CURRENT_DATE`, `clock_timestamp()` | Go (opt-in) | `wallClockReads(schemas, allow:)` reports each clock read in SQL and PL/pgSQL routine bodies, column defaults and generated columns, CHECK constraints, policies and views, with the line for routines. It reads bodies with strings and comments masked, so SQL built in a string isn't seen. Tested live. |

## 4. Concurrency, idempotency and accounting invariants

| # | Question | Verdict | Evidence |
|---|---|---|---|
| 4.1 | AB/BA deadlock tests and two-row write-skew tests supported | TradeProof | These tests belong in TradeProof's suite. The building blocks are here: `lockRow`, the new `lockTables`, `waitForLockWaiters` (recursive through `pg_blocking_pids`), `setLockTimeout` and `backendId`. |
| 4.2 | 40001/40P01 surfaced by PostgREST, declarable in the error contract, retry verified | TradeProof | `errors.infrastructure` can declare `40001` and `40P01`. Client retry policy lives in the app's adapter. |
| 4.3 | Replay returns the exact original result; concurrent duplicate; mutated key fails closed | Go | `replay: identical` requires the same status and body, compared as JSON. With `race`, which the harness and the generated harness pass, each stored fixture of an idempotent operation is also sent twice at once, held at SHARE table locks. It must change its rows once. A reused key with a different payload is refused, as before. Tested in [behaviour_test.dart](test/behaviour_test.dart) and [scenarios_test.dart](test/scenarios_test.dart), and live in "a duplicate request held at a table lock books once". |
| 4.4 | Post-step / post-scenario hook for a global accounting oracle | Go | `afterCheck` runs after each passing check, and a throw fails that check. |

## 5. Failure discovery, static SQL checks and test environment safety

| # | Question | Verdict | Evidence |
|---|---|---|---|
| 5.1 | Docs state what failure discovery covers and misses | Partial | Unchanged. The README doesn't mention dynamic SQL or errors raised by constraints. |
| 5.2 | Pairs with `plpgsql_check` inside the Dart suite | Partial | `plpgsqlCheck(schemas)` runs the extension over PL/pgSQL functions, checking each trigger against its table. Without the extension it throws, saying how to install it, and nothing requires it. The PostgreSQL 19 image doesn't ship the extension, so only the missing-extension path has run live. |
| 5.3 | `targetHandshake` mandatory for destructive harnesses; disposable cache keyed by connection and database; guard against a restored production copy | Partial | **Handshake:** required. Without one, `open` throws unless `allowUnverifiedTarget: true` says the target isn't verified (fault f). **Cache:** unchanged, per connection. **Production copy:** still only the database comment. |
| 5.4 | Raw HTTP probes against `/table`, `/view` and forged `Prefer`/`Accept` headers | Partial | Unchanged. |

## 6. Snapshot determinism, compatibility proofs and waiver governance

| # | Question | Verdict | Evidence |
|---|---|---|---|
| 6.1 | Capture pins `search_path`, locale and ordering; determinism across operating systems | Go | Capture sets `search_path`, the time zone, and the date, interval and float formats for its own transaction, and orders text by byte value. The same catalog gives the same snapshot for any client and for any role (2.5). |
| 6.2 | Historical proofs use the historical decoder under `unknown_response_enums` | Go | Unchanged. |
| 6.3 | Hard gate requiring expiry, owner and ticket on every waiver; expiry fails CI at UTC boundary | Go | `require_all_waiver_fields: true` requires an owner, a review tag and an expiry on every coverage, compatibility and security waiver. An `expires` date is enforced whatever `require_waiver_review` says (fault d), through the named UTC day. Security and compatibility waivers always need one of the three. |
| 6.4 | Several client baselines; many probes per Dart execution | Partial | Unchanged. |

## 7. Migrations, external boundaries and audit trail

| # | Question | Verdict | Evidence |
|---|---|---|---|
| 7.1 | Blessed pattern for migrations against seeded historical data | TradeProof | The package doesn't run migrations. Seeded migration tests belong in the app's CI. |
| 7.2 | Escape hatches support outbox, worker retries, duplicate and out-of-order webhooks | TradeProof | Raw calls, database readers and responders exist. Failure modes of the payment provider and the outbox belong in TradeProof's adapter and integration suite. |
| 7.3 | One verification bundle per CI run for change-management sign-off | Go (local) | `check --report FILE` and `compat --report FILE` write one JSON record per run. For each target it gives the SHA-256 of the snapshot and of each generated file compared, the waivers in force, each problem, and whether it passed. It also names the command, its arguments, the Dart and package versions and the UTC times. |

## Mutation check: six planted faults

The faults are now a permanent suite, [tool/live_faults_test.dart](tool/live_faults_test.dart), in the live CI job. It lives in `tool/` like the other live suites, because `dart test` runs `test/` without a database. Each test plants its fault in real PostgreSQL. It checks that the default refuses it, and that only the explicit way out lets it through: a fix in SQL, a reviewed waiver, or an opt-out that names what it gives up.

To check that the suite fails closed, three fixes were undone one at a time. With no security checks, tests (a) and (b) failed. With expiry skipped when review is off, test (d) failed. With the handshake optional, test (f) failed. No other test failed.

| Fault | Before | Now |
|---|---|---|
| (a) Exposed view missing `security_invoker` | Accepted once listed in `exposed_relations` | Refused while listed too: `definer_view:fault_a.ledger_view`. It passes only with a reviewed waiver. |
| (b) SECURITY DEFINER with `search_path = public` | Accepted | Refused for `search_path`, superuser owner and PUBLIC EXECUTE. It passes after the fix in SQL. `unsafeDefinerSearchPaths` reports both routines. |
| (c) `bigint` nested in a composite return | Refused by default | Still refused, as a composite return and as a `RETURNS TABLE` column. Only `strict_numbers: false` lets it through. |
| (d) Expired waiver | Accepted with `require_waiver_review: false` | Refused either way. A waiver expiring today still holds. |
| (e) Unmapped breaking enum change | Refused | Still refused. A waiver with the printed fingerprint and a review tag accepts it, and adding a label raises nothing. |
| (f) Missing `targetHandshake` | Opened against an unreachable PostgREST | Refused without a handshake. A wrong answer is refused, and only `allowUnverifiedTarget: true` opens it. |
