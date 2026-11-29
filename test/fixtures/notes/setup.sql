create role notes_guest nologin;
grant notes_guest to authenticator;
create schema notes_api;
grant usage on schema notes_api to notes_guest;

create function notes_api.list_notes(
  p_limit integer default 1,
  p_scope uuid default null,
  p_public boolean default true
) returns table (
  "class" integer, title text, "status-code" text, detail jsonb, extra text
)
language sql stable as $sql$
  select 1, null::text, 'in-progress', '{"rating": 4.5, "flag": true}'::jsonb, 'retained'
  where p_limit > 0 and p_public and p_scope is null
$sql$;

-- OUT sits between IN arguments in the catalog name and mode arrays.
create function notes_api.note_count(in p_open boolean, out counted integer, in p_max integer default 9)
language sql stable as $sql$
  select case when p_open then p_max else 0 end
$sql$;

create function notes_api.note_titles() returns setof text
language sql stable as $sql$ select 'Demo note'::text $sql$;

create function notes_api.optional_integer(p_value integer default 9) returns integer
language sql stable as $sql$ select p_value $sql$;

create function notes_api.touch_notes() returns void
language plpgsql as $sql$ begin return; end $sql$;

-- Every scalar comes back as text, so the fixture proves what PostgreSQL received.
create type notes_api.mood as enum ('calm', 'in-progress', 'DONE');
create function notes_api.typed_arguments(
  p_day date, p_at timestamptz, p_local timestamp, p_mood notes_api.mood,
  p_tags text[], p_days date[], p_moods notes_api.mood[], p_flags jsonb[],
  p_until date default null, p_later timestamptz default null, p_next notes_api.mood default 'calm',
  p_numbers integer[] default '{}'
) returns jsonb language sql stable set timezone to 'America/New_York' as $sql$
  select jsonb_build_object(
    'day', p_day::text, 'instant', to_char(p_at at time zone 'UTC', 'YYYY-MM-DD HH24:MI:SS.US'), 'local', p_local::text,
    'mood', p_mood, 'tags', to_jsonb(p_tags), 'days', to_jsonb(p_days), 'moods', to_jsonb(p_moods),
    'flags', to_jsonb(p_flags), 'until', p_until, 'later', p_later is not null, 'next', p_next,
    'numbers', to_jsonb(p_numbers), 'label', case when cardinality(p_tags) = 0 then to_jsonb(7) else to_jsonb('seven'::text) end)
$sql$;

create function notes_api.variadic_note(variadic p_numbers integer[]) returns integer
language sql stable as $sql$ select cardinality(p_numbers) $sql$;

-- PostgREST serves a domain named after a media type as raw bytes.
create domain notes_api."image/png" as bytea;
create function notes_api.note_image(p_id integer, p_digest text) returns notes_api."image/png"
language sql stable as $sql$ select decode('89504e47ff00', 'hex') where p_id = 7 and p_digest = '12' $sql$;

create function notes_api.private_note() returns integer
language sql stable as $sql$ select 0 $sql$;

revoke execute on all functions in schema notes_api from public;
grant execute on function
  notes_api.list_notes(integer, uuid, boolean),
  notes_api.note_count(boolean, integer),
  notes_api.note_titles(),
  notes_api.optional_integer(integer),
  notes_api.note_image(integer, text),
  notes_api.typed_arguments(date, timestamptz, timestamp, notes_api.mood, text[], date[], notes_api.mood[], jsonb[], date, timestamptz, notes_api.mood, integer[]),
  notes_api.touch_notes()
to notes_guest;
