# Changelog

Before 1.0 each minor version may break. Each breaking change says what to do.

## 0.1.0 (unreleased)

The first release. Before it, projects pinned the package by Git commit.

### Upgrading from a pinned commit

Code pinned to a commit up to `15ac06d` needs these changes.

- **Security checks run by default.** `generate` and `check` refuse what an API role can reach and use to get around row-level security:
  - an exposed view without `security_invoker`, or a materialized view, and any such view that an exposed view reads, in any schema;
  - a `SECURITY DEFINER` routine that an API role may run, when its `search_path` is missing, includes `public` or a schema that an API role may create objects in, or does not end with `pg_temp`, when a superuser owns it, or when PUBLIC may run it;
  - an API role that is a superuser, has BYPASSRLS, or is a member of a role that is.

  Fix each in SQL, or waive it by its key under `security_waivers`. Each waiver needs a reason, and an owner, review tag or expiry. See the README.
- **Waivers.** An `expires` date is enforced even where `require_waiver_review: false` relaxes coverage waivers. Security and compatibility waivers always need an owner, review tag or expiry. `require_all_waiver_fields: true` requires all three for every waiver.
- **Targets in a multi-target file** merge into the root mappings, such as `options`, key by key, instead of replacing them. Lists and other values still replace the default, and `null` removes it. Each target reads `<TARGET>_DATABASE_URL`, with no fallback to `DATABASE_URL`: set one variable per target, or `database_url_env`.
- **`require_waiver_review` defaults to true.** Give each coverage waiver an owner, review tag or expiry, or set it to `false`.
- **A dispatcher's `inputClass`** defaults to `<Prefix>Action` when unset.
- **The PostgREST harness requires `targetHandshake`.** `PostgrestTestHarness.open` and the generated `open` throw without one. A suite against a stub server passes `allowUnverifiedTarget: true`.
- **Strict numbers on the web.** With `strict_numbers`, on by default in a project, generated code refuses an integer outside ±9,007,199,254,740,991 when it reads a response. The message is now `Expected <field> to be an integer from -9007199254740991 to 9007199254740991`.
- **Generated harness checks** include a concurrent duplicate for each scenario fixture of an idempotent operation that says what it `stored`. An API that books a duplicate request twice now fails its suite.
- **Snapshots change once.** Capture now sets its own `search_path`, time zone, date, interval and float formats, and orders text by byte value. The snapshot gains a `security` section and `readsDefinerViews` on API relations. Run `generate` once. The snapshot `version` stays 1.
- **Library imports.**
  - `generateDartCompatibilityMocks` moved from `pg_dart_contract.dart` to `project.dart`.
  - `ContractProject.artifacts` is now an extension in `project.dart`. Import `project.dart` to call it.
  - `postgrest_testing.dart` and `compatibility_testing.dart` export `ContractProject`. Generated testing code imports it from there, and no longer imports `project.dart`. Run `generate` to update it.

### Added since the pinned commits

- [LICENSE](LICENSE): MIT. Generated Dart, snapshots, coverage files and reports carry no terms from this package.
- `check --report FILE` and `compat --report FILE` write a JSON record of the run: for each target, the SHA-256 of the snapshot and of each generated file compared, the waivers in force, each problem, and whether it passed.
- `class_prefix` names the generated Dart types apart from the file names.
- Idempotent traits accept `replay: identical`, which requires a repeat to answer with the same status and body.
- `behaviourChecks` takes `race`, which checks a duplicate that arrives at once, and `afterCheck`, which runs after each passing check, for invariants such as a ledger that sums to zero. `PostgresTestSession.lockTables` and `PostgrestTestHarness.raceOnTables` hold concurrent requests behind SHARE table locks.
- `PostgresPrivilegeAudit` gains opt-in audits: `unsafeDefinerSearchPaths`, `privilegedRoles`, `defaultPrivileges`, `appendOnlyProblems`, `wallClockReads` and `plpgsqlCheck`. The last needs the plpgsql_check extension, which nothing installs or requires.
- [doc/capture_role.sql](doc/capture_role.sql) creates a login role that can capture and audit without superuser rights.
- CI runs three jobs side by side, each with a time limit: analysis and tests, the live PostgreSQL and PostgREST suites, and [a web check](tool/check_web.dart). That check compiles a generated contract in a package with no dependencies, and runs it on the Dart VM and as JavaScript.
- [Six faults](tool/live_faults_test.dart) that each once got through a gate now run in the live suite, and must fail by default.

### Fixed since the pinned commits

- The tests no longer time out on two-CPU machines. Command tests compile the command once, and the main library no longer imports `dart_style`.
- The owner of a routine no longer counts as an API role when it holds an explicit EXECUTE grant.
