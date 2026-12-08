-- The least a role needs to run `generate` and `check`, and the opt-in audits
-- of PostgresPrivilegeAudit, without superuser rights.
--
-- Capture reads the system catalogs, which every role may read, in a read-only
-- transaction. It also looks up, by name, the objects that the configuration
-- names, which takes USAGE on their schemas, and it reads the tables of
-- meta_schema. The api_schema itself needs no grant.
--
-- Run it with psql, as a role that may create roles and grant on these
-- schemas, with the names of your project:
--
--   psql -v capture_role=contract_capture -v named_schema=app \
--        -v meta_schema=app_meta -f doc/capture_role.sql "$ADMIN_DATABASE_URL"
--
-- Then give the role a password, or whatever sign-in your platform uses, and
-- capture with DATABASE_URL pointing at it. tool/live_postgres_test.dart runs
-- this file and checks that the role captures the same snapshot as a
-- superuser, and gets the same audit results.

create role :"capture_role" login
  nosuperuser nocreatedb nocreaterole noinherit nobypassrls noreplication;
-- Capture only reads. Should anything else sign in as this role, it can't
-- write either.
alter role :"capture_role" set default_transaction_read_only = on;
grant connect on database :"DBNAME" to :"capture_role";

-- The schemas of table_schemas and tables, and the schema of failure_function.
-- Repeat this line for each one. appendOnlyProblems needs it for the schema of
-- the table it audits as well.
grant usage on schema :"named_schema" to :"capture_role";

-- Only with meta_schema.
grant usage on schema :"meta_schema" to :"capture_role";
grant select on all tables in schema :"meta_schema" to :"capture_role";
-- Tables created later in meta_schema, by the role that runs this file. Add
-- FOR ROLE when another role, such as the one that migrates, creates them.
alter default privileges in schema :"meta_schema"
  grant select on tables to :"capture_role";
