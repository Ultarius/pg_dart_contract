create role desk_visitor nologin;
create schema desk_api;
create schema desk_private;
grant usage on schema desk_api to desk_visitor;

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

create function desk_api.act(p_do text, p_with jsonb) returns jsonb language sql as $$ select p_with $$;
create function desk_api.ask(question text, details jsonb, p_limit integer default 10) returns jsonb language sql stable as $$ select details $$;
create function desk_api.opening_day() returns date language sql stable as $$ select date '2026-01-01' $$;
create function desk_api.raw(p_filter jsonb) returns jsonb language sql stable as $$ select p_filter $$;
revoke execute on all functions in schema desk_api from public;
grant execute on all functions in schema desk_api to desk_visitor;
