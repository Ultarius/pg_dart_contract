import 'dart:convert';

import 'disposable_database.dart';
import 'options.dart';

/// One call of the function that refuses requests, such as `ui.fail('gone')`.
final class FailureSite {
  const FailureSite(this.function, this.line, this.error);

  final String function;
  final int line;
  final String error;

  /// The same however far down the function it is.
  String get name => '$function: $error';

  @override
  String toString() => '$function line $line: $error';
}

/// Lists every call of [function] in PL/pgSQL, as one JSON value for [readFailureSites]. Its
/// first argument has to be the code itself. A call that computes it, or that is made in
/// another language, is listed as one that cannot be read.
String failureSitesSql(String function) {
  final name = _function(function);
  final call =
      r'\m' +
      name.replaceAll('.', r'\s*\.\s*') +
      r"\s*\((?:\s*'([A-Za-z0-9_.-]+)'\s*[,)]|)";
  // Mask comments and strings without moving the positions used in error traces.
  // Keep simple quoted codes for the literal first-argument check.
  return r'''
select coalesce(jsonb_agg(jsonb_build_object('function', function, 'line', line, 'error', error)
  order by function collate "C", line, error collate "C"), '[]')
from (
  select n.nspname || '.' || p.proname as function,
    1 + regexp_count(left(source.body, regexp_instr(source.body, $re$_CALL_$re$, 1, found.ord::int, 0, 'i') - 1), E'\n') as line,
    case when l.lanname = 'plpgsql' then found.captures[1] end as error
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace
  join pg_language l on l.oid = p.prolang
  cross join lateral (
    _MASKED_ROUTINE_BODY_
  ) source
  cross join lateral regexp_matches(source.body, $re$_CALL_$re$, 'gi')
    with ordinality as found(captures, ord)
  where p.oid <> '_FUNCTION_'::regproc and n.nspname !~ '^pg_' and n.nspname <> 'information_schema'
) sites;
'''
      .replaceFirst(
        '_MASKED_ROUTINE_BODY_',
        maskedRoutineBodySql(keepFailureCodes: true),
      )
      .replaceAll('_FUNCTION_', name)
      .replaceAll('_CALL_', call);
}

/// Masks comments and literals in the surrounding query's p.prosrc and keeps
/// offsets intact for reporting line numbers.
String maskedRoutineBodySql({bool keepFailureCodes = false}) {
  final keepCode = keepFailureCodes
      ? r"part.token ~ $re$^'[A-Za-z0-9_.-]+'$$re$"
      : 'false';
  return r'''
with recursive scan(rest, depth, position, masked) as (
  select coalesce(p.prosrc, '') collate "C", 0, 0, ''::text collate "C"
  union all
  select substr(rest, length(part.token) + 1),
    case when part.token = '/*' then depth + 1
      when depth > 0 and part.token = '*/' then depth - 1 else depth end,
    position + length(part.token),
    case
      when depth > 0 or left(part.token, 2) in ('--', '/*')
        then regexp_replace(part.token, E'[^\n]', ' ', 'g')
      when quote.delimiter is not null or part.token ~ $re$^([eE]'|'|")$re$
        then case when _KEEP_FAILURE_CODE_ then part.token
          else '?' || regexp_replace(substr(part.token, 2), E'[^\n]', ' ', 'g') end
      else part.token end
  from scan
  cross join lateral (
    select case when depth = 0 then (regexp_match(rest,
      $re$^(\$(?:[a-zA-Z_][a-zA-Z_0-9]*)?\$)$re$))[1] end as delimiter
  ) quote
  cross join lateral (
    select case
      when depth > 0 then (regexp_match(rest, $re$^(/\*|\*/|[^*/]+|.)$re$))[1]
      when quote.delimiter is not null and strpos(substr(rest, length(quote.delimiter) + 1), quote.delimiter) > 0
        then left(rest, 2 * length(quote.delimiter) + strpos(substr(rest, length(quote.delimiter) + 1), quote.delimiter) - 1)
      else (regexp_match(rest,
        $re$^(--[^\n]*|/\*|[eE]'(?:\\.|''|[^'\\])*'|'(?:''|[^'])*'|"(?:""|[^"])*"|(?:(?![eE]')[^/'"$-])+|.)$re$))[1]
      end as token
  ) part
  where rest <> ''
)
select string_agg(masked, '' order by position) as body from scan
'''
      .replaceFirst('_KEEP_FAILURE_CODE_', keepCode);
}

/// Reads the result of [failureSitesSql].
List<FailureSite> readFailureSites(Object? json) => [
  for (final site in (json is String ? jsonDecode(json) : json) as List)
    switch (site as Json) {
      {
        'function': final String function,
        'line': final int line,
        'error': final String error,
      } =>
        FailureSite(function, line, error),
      _ => throw FormatException(
        'The failure in ${site['function']} line ${site['line']} does not name its error',
      ),
    },
];

/// Makes [function] say where it was called from, in the `details` of the answer. Only for a
/// disposable database, and [on] false takes it back. The function keeps its identity, so
/// its grants and the plans that use it stay valid.
String traceFailuresSql(String function, {bool on = true}) {
  final name = _function(function);
  final [schema, bare] = name.split('.');
  final original = '$schema.${bare}_untraced';
  const guard =
      '''
  if ($disposableDatabaseSql) is distinct from true then
    raise exception '$disposableDatabaseRequired';
  end if;''';
  return on
      ? '''
do \$trace\$
declare
  target regprocedure;
  definition text;
  header text;
  names text;
  grantee regrole;
begin
$guard
  if to_regproc('$original') is not null then return; end if;
  target := '$name'::regproc::regprocedure;
  definition := pg_get_functiondef(target);
  header := substr(definition, 1, strpos(definition, E'\\nAS ') - 1);
  names := (select string_agg(format('\$%s', i), ', ') from generate_series(1, (select pronargs from pg_proc where oid = target)) i);
  execute replace(definition, '$name(', '$original(');
  for grantee in select acl.grantee::regrole from pg_proc p, aclexplode(p.proacl) acl
    where p.oid = target and acl.grantee <> 0 and acl.privilege_type = 'EXECUTE' loop
    execute format('grant execute on function $original to %s', grantee);
  end loop;
  execute header || format(E'\\nAS \$body\$
declare
  context text;
  state text;
  hint text;
  message text;
begin
  get diagnostics context = pg_context;
  begin
    perform $original(%s);
  exception when others then
    get stacked diagnostics state = returned_sqlstate, hint = pg_exception_hint, message = message_text;
    raise exception using errcode = state, hint = hint, message = message, detail = context;
  end;
end \$body\$', names);
end \$trace\$;
'''
      : '''
do \$trace\$
begin
$guard
  if to_regproc('$original') is null then return; end if;
  execute replace(pg_get_functiondef('$original'::regproc), '$original(', '$name(');
  drop function $original;
end \$trace\$;
''';
}

/// The site a traced refusal came from, as `schema.function line 12`, or null without one.
String? failureSiteOf(Object? body, String function) {
  if (body is! Json) return null;
  final details = body['details'];
  if (details is! String) return null;
  for (final match in RegExp(
    r'PL/pgSQL function ([^\s(]+)\([^)]*\) line (\d+)',
  ).allMatches(details)) {
    if (match[1] != function) return '${match[1]} line ${match[2]}';
  }
  return null;
}

/// The [sites] that [reached] leaves out, which holds results of [failureSiteOf]. A site in
/// [accepted], by its [FailureSite.name], needs a reason. One that was reached after all, or
/// that no longer exists, is listed too.
List<String> unreachedFailures(
  List<FailureSite> sites,
  Set<String> reached, {
  Map<String, String> accepted = const {},
}) {
  bool wasReached(FailureSite site) =>
      reached.contains('${site.function} line ${site.line}');
  final names = {
    for (final site in sites)
      if (!wasReached(site)) site.name,
  };
  return [
    for (final site in sites)
      if (!wasReached(site) && !accepted.containsKey(site.name)) '$site',
    for (final MapEntry(key: name, value: reason) in accepted.entries)
      if (!names.contains(name))
        '$name is accepted, and was reached or is gone'
      else if (reason.trim().isEmpty)
        '$name needs a reason',
  ];
}

String _function(String name) =>
    RegExp(r'^[a-z_][a-z0-9_]*\.[a-z_][a-z0-9_]*$').hasMatch(name)
    ? name
    : throw FormatException('Unsupported function $name');
