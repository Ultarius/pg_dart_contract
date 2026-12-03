const disposableDatabaseSql = '''
select coalesce(
  pg_catalog.shobj_description(oid, 'pg_database') = 'pg_dart_contract:disposable',
  false
)
from pg_catalog.pg_database
where datname = pg_catalog.current_database()
''';

const disposableDatabaseRequired =
    'This helper requires a disposable PostgreSQL database with the comment '
    'pg_dart_contract:disposable';
