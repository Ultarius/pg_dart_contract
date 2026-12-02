create role desk_visitor nologin;
create schema desk_api;
create schema desk_private;
grant usage on schema desk_api, desk_private to desk_visitor;

-- Writes are published in a table.
create table desk_private.writes (action text not null, schema jsonb, errors text[], traits jsonb);
insert into desk_private.writes (action, schema) values
  ('book_room', '{"type":"object","additionalProperties":false,"required":["version","room","guests","mood"],
    "properties":{"version":{"const":"v1"},"room":{"type":"string","format":"uuid"},"guests":{"type":"integer","minimum":1},
      "mood":{"type":"string","enum":["calm","in-progress"]},"note":{"type":["string","null"]},
      "action":{"type":"string"},"agreed":{"type":"boolean","const":true},
      "contact":{"type":"object","additionalProperties":false,"required":["name"],"properties":{"name":{"type":"string"},"phone":{"type":"string"}}},
      "tags":{"type":"array","items":{"type":"string"}}}}'),
  ('close_desk', '{"type":"object","additionalProperties":false}'),
  ('free_text', '{"type":"object","required":["text"],"properties":{"text":{"type":"string"}}}'),
  ('pay', '{"type":"object","additionalProperties":false,"required":["method"],"properties":{"method":{"oneOf":[
    {"type":"object","additionalProperties":false,"required":["card"],"properties":{"card":{"type":"string"}}},
    {"type":"object","additionalProperties":false,"required":["iban"],"properties":{"iban":{"type":"string"}}}]}}}'),
  ('rate_room', '{"type":"object","additionalProperties":false,"required":["mood"],"properties":{
    "mood":{"type":"string","enum":["calm","in-progress"]},"color":{"type":"string","enum":["red"]}}}'),
  ('paint_room', '{"type":"object","additionalProperties":false,"properties":{"color":{"type":"string","enum":["red","blue"]}}}'),
  ('undescribed', null);
update desk_private.writes set errors = '{room_taken,too_many_guests}' where action = 'book_room';
update desk_private.writes set errors = '{}', traits = '{"idempotent":true}' where action = 'close_desk';

create type desk_private.staff as enum ('keeper', 'guest');
create table desk_private.accounts (
  role text not null check (role in ('keeper', 'guest', 'it''s')),
  code varchar(9) check (code in ('a', 'b')),
  level integer check (level > 0), shift text check (shift = 'day' or shift in ('a', 'b')),
  single text check (single in ('staff')), kind desk_private.staff check (kind in ('keeper', 'guest')),
  -- As PostgreSQL writes a varchar list after a restore.
  restored varchar(9) check (restored::text = any (array['a'::varchar::text, 'b'::varchar::text])),
  narrowed text check (narrowed in ('a', 'b')) check (narrowed in ('b', 'c')),
  negated text check ((negated in ('retired', 'former')) is false),
  partly text check (partly in ('a', 'b')) check (partly <> 'b'),
  unchecked text, constraint later check (unchecked in ('a')) not enforced
);

create table desk_private.errors (error text primary key, status integer not null);
insert into desk_private.errors values
  ('sign_in', 401), ('room_taken', 409), ('too_many_guests', 422), ('closed_day', 404);

-- Questions are published through a function.
create table desk_private.questions (name text primary key);
insert into desk_private.questions values ('close_desk'), ('free_rooms');
create function desk_private.question_schema(p_name text) returns jsonb language sql immutable as $$
  select case p_name
    when 'free_rooms' then '{"type":"object","additionalProperties":false,"required":["day"],"properties":{"day":{"type":"string","format":"date"}}}'::jsonb
    else '{"type":"object","additionalProperties":false,"properties":{}}'::jsonb end
$$;

create table desk_private.audit_log (id integer) partition by range (id);
create table desk_private.audit_segment partition of desk_private.audit_log
  for values from (0) to (100) partition by range (id);
create table desk_private.audit_leaf partition of desk_private.audit_segment
  for values from (0) to (10);

create view desk_private.fixtures as
select name, operation, input::jsonb, outputs::jsonb, null::jsonb as vary, stored::jsonb from (values
  ('booking', 'act.book_room', '{"guests":1,"room":null}', '{"id":{"table":"desk_private.bookings","where":{"room":{"$input":"room"}},"column":"id"}}', '{"desk_private.bookings":[{"note":null}]}'),
  ('closing', 'act.close_desk', '{}', null, null)) as f(name, operation, input, outputs, stored);
create view desk_private.failures as
select operation, error, name, actor, input::jsonb, after from (values
  ('act.book_room', 'room_taken', null, null, null, array['booking']),
  ('act.book_room', 'sign_in', 'guest', 'visitor', '{"guests":2}', null)) as f(operation, error, name, actor, input, after);
create function desk_private.fail(p_error text, p_message text default null) returns void language plpgsql stable as $$
begin raise exception using errcode = 'PT409', hint = p_error, message = coalesce(p_message, 'Refused'); end $$;
-- The details name the second call by its line.
create function desk_private.refuse(p_second boolean) returns void language plpgsql as $$
begin
  if not p_second then perform desk_private.fail('closed_day'); end if;
  -- desk_private.fail('commented')
  if p_second
  then
    perform desk_private.fail( 'room_taken', 'It''s taken, (sorry)');
  end if;
end $$;
create view desk_private.nodes as select 'text' as type, 'TextNode' as name, '{"type":"object"}'::jsonb as schema;

create function desk_api.act(p_do text, p_with jsonb) returns jsonb language plpgsql as $$
begin
  if p_do = 'close_desk' and current_user <> 'desk_visitor' then
    raise insufficient_privilege using message = 'Only desk staff may close the desk';
  end if;
  if p_do = 'book_room' then
    if jsonb_typeof(p_with) is distinct from 'object'
       or p_with->'version' is distinct from '"v1"'::jsonb
       or jsonb_typeof(p_with->'room') is distinct from 'string'
       or (p_with->>'room') !~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
       or jsonb_typeof(p_with->'guests') is distinct from 'number'
       or coalesce(p_with->>'mood', '') not in ('calm', 'in-progress') then
      raise sqlstate 'PT400' using message = 'Invalid booking input';
    end if;
    if exists (
      select key from jsonb_object_keys(p_with) as submitted(key)
      where not exists (
        select from desk_private.writes w
        where w.action = p_do and w.schema->'properties' ? submitted.key
      )
    ) then
      raise sqlstate 'PT400' using message = 'Invalid booking input';
    end if;
    if (p_with->>'guests')::numeric < 1 or mod((p_with->>'guests')::numeric, 1) <> 0 then
      raise sqlstate 'PT400' using message = 'Invalid guest count';
    end if;
    return jsonb_build_object('reference', 'demo-booking', 'guests', p_with->'guests');
  end if;
  return p_with;
end;
$$;
create function desk_api.ask(question text, details jsonb, p_limit integer default 10) returns jsonb language sql stable as $$ select details $$;
create function desk_api.opening_day() returns date language sql stable as $$ select date '2026-01-01' $$;
create function desk_api.raw(p_filter jsonb) returns jsonb language sql stable as $$ select p_filter $$;
revoke execute on all functions in schema desk_api from public;
grant execute on all functions in schema desk_api to desk_visitor;

-- The fixture dispatcher reads its declared field names as the caller.
revoke execute on all functions in schema desk_private from public;
grant select (action, schema) on desk_private.writes to desk_visitor;
