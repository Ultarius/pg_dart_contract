# What is next

Updated 2026-12-07, after the 0.1.0 release work.

## Open from the config work

- [ ] Push flutter_tree_nursery `c0d4e6f` (trimmed `pg_dart_contract.yaml`, all four pins on `15ac06d`, `ApiOperation` renamed to `TradeProofOperation`). Committed locally, not pushed. The live-database CI jobs have not run against it yet. pg_dart_contract's own CI is red on `15ac06d` from two test timeouts. The fix is in the 0.1.0 release work (see the gate blockers below). The pinned code passes all 298 tests locally and on 16-CPU Linux.
- [ ] Repin flutter_box_office to `15ac06d` when convenient. No config change is needed: it has one target, no dispatcher and no coverage file.
- Deferred: describe dispatcher and node wire shape in `meta.*` instead of YAML. Revisit when a third dispatcher app appears; Dart names stay in YAML.
- Skipped on purpose: inferring dispatcher argument names from SQL signatures, `test_dir`, `waivers_dir`.

## Review of the two testing assessments

Most claims about pg_dart_contract hold. Three understate what exists (search_path, idempotency, scan counting), and both assessments miss one real gap: tables and views in the API schema. For TradeProof, several of the eight financial questions are already answered by existing code and tests. Two (outbox, effective-dated rates) don't apply to the current schema.

### pg_dart_contract

| Claim | Verdict | Evidence |
|---|---|---|
| Contract coverage is not SQL line or branch coverage | Correct | `contractGaps` tracks `input`, `output`, `errors`, `traits` and `scenarios` per operation (`lib/src/coverage.dart`). |
| `raceOnRow` covers single-row contention only | Correct | It locks one row and waits for blocked callers through `pg_blocking_pids` (`lib/postgrest_testing.dart`, `waitForLockWaiters` in `lib/postgres.dart`). No AB/BA deadlock or two-row write-skew helper. |
| Failure sites cover `fail(...)` calls only | Correct | `failure_sites.dart` scans `prosrc` for calls of the failure function. `constraints()` inventories CHECK, UNIQUE, FK and EXCLUDE constraints, but nothing checks that a test reached them. 40001 and 40P01 can be declared under `errors.infrastructure`, but nothing declares them by default. |
| Exact numbers enforced at the boundary; no JS-target test | Correct | With `strictNumbers`, `schema_policy.dart` rejects bigint, numeric, real and double responses unless they're declared as strings or safe-integer bounds. Neither the tests nor CI run on a browser or JS platform. |
| Idempotency needs hand-written attack cases | Partly wrong | An `idempotent` trait with a `key` already generates two checks: a repeated call changes nothing, and reusing the key with another payload is refused (`behaviour.dart`). The second check fails when the fixture supplies no `vary`. Missing: a concurrent in-flight duplicate, and a retry after a rollback. |
| Test clock can be overridden; nothing scans for raw `now()` | Correct | `DisposableClock` replaces a no-argument clock function. Nothing inspects routine bodies or column defaults. |
| Privilege audit misses `search_path`, `security_invoker` and mutable ledger tables | Partly wrong | `definersWithoutSearchPath` flags SECURITY DEFINER functions without a pinned `search_path`. Not covered: unsafe *contents* of `search_path`, views without `security_invoker`, and tables meant to be append-only that still allow UPDATE or DELETE. |
| No `plpgsql_check`, EXPLAIN or seeded-migration support | Mostly correct | None of the three exist. `sequentialScans()` and `analyzeRelation()` count sequential scans per transaction, but only on fixture-sized data. |
| No invariant oracle or randomized sequences | Correct | Scenarios assert the expected row changes of one call. |
| Compatibility is wire-only | Correct | `compat` compares argument names, types, whether they're required, volatility and response shape, but not `DEFAULT` expressions. A changed default fee shows up only as a snapshot diff. |
| *Not in either assessment* | Gap | The snapshot records function grants but not tables or views in the API schema. A view added to `api` would be exposed through PostgREST without `check` noticing. |

### TradeProof (flutter_tree_nursery) against the eight financial questions

These come from a static read of `db/init` and `db/migrations`, not a live catalog (Docker wasn't running). For wall-clock use, the latest definition of each of the 130 functions was rebuilt in apply order.

1. **Write skew.** Handled for the cases that exist. The schema uses advisory and row locks, and `concurrency_test.dart` covers two deliveries exceeding the ordered quantity together (an aggregate limit), double settlement and double-click imports. Nothing runs at SERIALIZABLE.
2. **40001 / 40P01.** Neither is handled or tested. Serialization failures are unlikely without SERIALIZABLE, but a deadlock between two calls that lock the same rows in opposite order isn't tested.
3. **Ledger immutability.** Partly enforced:
   - No financial table can be deleted from (only `import_drafts` and `auth.sessions`).
   - UPDATE grants are column-scoped: `invoices(voided_at)`, `settlements(reversed_at)` and `receipts(voided_at, acknowledgement, signature_ref)`.
   - Corrections mark existing rows as voided or reversed instead of appending offsetting rows.
   - ERP re-imports can update amount columns on `orders` and `order_lines` (migration 008).
   - Guard triggers cover two transitions (voiding a paid invoice, cancelling a paid order), but nothing makes posted rows append-only.
4. **Wall clock.** Mostly done. Business dates go through `app.yard_today()`, and none of the latest definitions use `current_date`. 13 functions still call `now()` or `statement_timestamp()` directly, so overriding `app.utc_now()` doesn't control them:
   - Stamping timestamps: `correct_entry`, `resolve_exception`, `reverse_invoice_payment`, `review_credit`, `withdraw_offer`, `confirm_reservation`, `sync_order_exceptions`, `preview_import`.
   - Session expiry: `api.sign_in`, `auth.actor`.
   - Capture timing: `record_receipt`, `ui.yard_receipt`, `ui.reporting_screen`.
   - Column defaults use `clock_timestamp()` for `recorded_at` and `approved_at`.
5. **Idempotency.** Partly covered. The contract declares `idempotent` traits, so the replay and key-reuse checks are generated, and `concurrency_test.dart` covers double-click races. A retry after a rolled-back first attempt isn't tested.
6. **Invariant oracle.** None. The `app.reconciliation` view is checked in `invoice_workflow_test.dart`, but not after every test.
7. **Outbox / webhooks.** Doesn't apply: the schema has no outbound payments or webhooks. The "inbox" matches are UI routes.
8. **Effective-dated rules.** Doesn't apply today: there are no VAT, fee or rate tables, and amounts are entered as integer cents.

## Next work, in priority order

### Blockers from the Go/No-Go gate

[GO_NO_GO.md](GO_NO_GO.md) has the verdicts. The gate is still No-Go, for two things only the owner can do. Of 27 questions, 11 are Go, 2 Go (opt-in), 4 Go (local) and 6 Partial, and 4 belong to TradeProof. All six planted faults fail by default, as a committed live suite.

- [ ] **Push, and see CI green** on GitHub Actions: the `package`, `live` and `web` jobs.
- [ ] **Tag the release** that CI passes, such as `v0.1.0`.
- [ ] **Repin the consumers to 0.1.0** and run `check` in each. Expect the default security checks to report findings, generated harness code to change, and suites without `targetHandshake` to stop. The [changelog](CHANGELOG.md) says what to do for each.
- [x] LICENSE: MIT, with generated output carved out.
- [x] Make CI green on two CPUs. Command tests compile once, and the main library no longer imports `dart_style`. The suite passes twice on a 2-CPU container, with the slowest test at 22 s.
- [x] Tags policy and a CHANGELOG, with the `15ac06d` config changes and the snapshot `version` policy.
- [x] `search_path` contents, listed views without `security_invoker` (with nested views), superuser definers, PUBLIC EXECUTE and privileged API roles, refused by default with reviewed `security_waivers`.
- [x] Handshake required for the harness, with `allowUnverifiedTarget` as the named opt-out.
- [x] BYPASSRLS roles by default, and `pg_default_acl` in the privilege audit.
- [x] Low-privilege capture: [doc/capture_role.sql](doc/capture_role.sql), with a live test that captures and audits as that role.
- [x] Capture pins `search_path`, the time zone and the output formats.
- [x] Strict waiver mode (`require_all_waiver_fields`), and expiry enforced whatever `require_waiver_review` says.
- [x] Verification record per run: `check --report` and `compat --report`.
- [x] Generated-code isolation and JS-target numbers: [tool/check_web.dart](tool/check_web.dart) and the `web` CI job.
- [x] The six planted faults as a live suite: [tool/live_faults_test.dart](tool/live_faults_test.dart).
- [ ] **Failure-discovery docs** listing what it misses, such as dynamic SQL and constraint errors (5.1).

### pg_dart_contract roadmap

The financial-assurance proposal (2026-12-07) suggests four contracts: interface, behaviour, integrity and historical. The first two are largely built, and integrity now has catalog audits. Historical correctness belongs to each consumer, apart from wire compatibility. Its split of responsibilities is the one to keep. **The package supplies mechanisms** (invariant runner, multi-transaction orchestration, catalog audits). **Each consuming application supplies the rules** (conservation equations, locking strategy, reference model, historical data, migrations). That keeps the package useful for booking, inventory and workflow apps that aren't financial.

Two rules apply to every phase:

- **Each new gate ships with a seeded-defect test** that plants the defect it claims to catch (an extra cent, a removed lock, a dropped unique index, a trigger turned off) and proves the gate fails. A safety net nobody has seen fail is not evidence.
- **Declarations live where their siblings live.** Facts about the database (invariants, append-only tables, the business clock) go in `meta.*` next to errors, actions, traits and actors, and are recorded in the snapshot. Dart names and file paths stay in YAML.

#### Phase 0: close the direct-access hole (built, not committed)

0. [x] **API-schema relations and their grants are recorded in the snapshot.** Generation is refused when an API role can reach a table or view there that the project hasn't listed in `exposed_relations`. A listed view must also run with the caller's rights. Tested offline and live. Neither box_office nor TradeProof has relations in its `api` schema.

#### Phase 1: invariants as first-class contract items (P0)

1. [ ] **`meta.invariants`** names views that return *violations* (rows), never a boolean. The snapshot records their names, and the generated harness runs them before and after every behaviour check in a read-only REPEATABLE READ transaction once all calls have settled. The report names the invariant and its violating rows, and keeps the original failure when both fail. Per-journal, per-currency conservation is the consumer's SQL; the runner doesn't know about money. Until then, `afterCheck` runs a suite's own oracle after each check.

#### Phase 2: transactional correctness (P0)

2. [x] **Deterministic races without checkpoints in production SQL.** `lockTables` and `raceOnTables` hold calls behind SHARE table locks, and the recursive waiter query counts calls queued behind each other. A `TransactionBarrier` is needed only for interleavings that locks can't force.
3. [ ] **Opposite-order calls and write skew** belong in TradeProof's suite, built on `lockRow`, `lockTables` and `waitForLockWaiters`. Add a two-barrier helper here only if consumers repeat the same setup.
4. [x] **Hostile idempotency from the trait.** `replay: identical` requires the original response, and a stored fixture of an idempotent operation also arrives twice at once. A retry after a rollback needs fault injection, which belongs to the consumer.

#### Phase 3: integrity and privilege audits (P0)

5. [x] **Append-only audit:** `appendOnlyProblems(table, roles:)` is opt-in. Still open: declaring append-only tables in `meta.*` so the snapshot records them, and generating negative probes from them.
6. [x] **Clock audit:** `wallClockReads(schemas, allow:)` with an allowlist, over routine bodies, defaults, generated columns, CHECK constraints, policies and views.
7. [x] **Definer views and definer `search_path`**, refused by default.
8. [x] **`plpgsql_check` helper**, opt-in. The live image lacks the extension, so its findings path hasn't run live yet.

#### Phase 4: sequences (P1)

9. [ ] **Seeded stateful sequence runner**: commands, a consumer's reference model in exact arithmetic (`BigInt` minor units, never the production SQL algorithm), invariants after every step, and seed recording with shrinking. Small seed sets on every PR, larger ones on a schedule, and every counterexample kept as a regression test.

#### Phase 5: historical correctness (P1)

10. [ ] **`compat` flags changed argument `DEFAULT` expressions** as a change that needs review.
11. [x] **JS-target round trip** of exact numbers.

Not planned: EXPLAIN-based plan assertions (they need production-sized data, so they belong to each project), automatic retries inside the package (PostgreSQL itself says only the application can retry a whole transaction safely), and migration runners (the package doesn't run migrations).

### TradeProof (flutter_tree_nursery)

1. [ ] Decide whether settlements, receipts, invoices and invoice payments are append-only. If they are, add `BEFORE UPDATE OR DELETE` guards (or narrow the grants further) and record corrections as offsetting rows. Check each with `appendOnlyProblems`.
2. [ ] Route timestamps that matter to the business through `app.utc_now()`. Start with the eight functions listed above that stamp `*_at` columns; session expiry and capture timing can stay on the wall clock. `wallClockReads` with an allowlist keeps the rest from coming back.
3. [ ] Publish `app.reconciliation` mismatches as a violation view, and run it from `afterCheck` until phase 1 exists.
4. [ ] AB/BA deadlock and two-row write-skew tests for any two operations that lock the same rows in a different order (gate 4.1).
5. [ ] Client and adapter retries for 40001 and 40P01, declared under `errors.infrastructure`, and the worker and webhook failure modes once there are outbound payments (gates 4.2, 7.2).
6. [ ] A seeded migration runner in TradeProof's CI: restore a seeded historical database, apply current migrations, and check that historical amounts and invariants hold (gate 7.1).
7. [ ] Capture in CI with a role from [doc/capture_role.sql](doc/capture_role.sql), and keep the `--report` files with each build.
