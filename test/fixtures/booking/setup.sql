create role booking_member nologin;
create role booking_viewer nologin;
grant booking_member, booking_viewer to authenticator;

create schema booking_api;
create schema booking_data;
grant usage on schema booking_api, booking_data to booking_member, booking_viewer;

create table booking_data.slots (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null,
  price numeric(12,2) not null constraint slot_price_nonnegative check (price >= 0),
  preview_token uuid not null default gen_random_uuid(),
  expires_at timestamptz,
  closed boolean not null default false
);

create table booking_data.reservations (
  id uuid primary key default gen_random_uuid(),
  slot_id uuid not null unique references booking_data.slots,
  tenant_id uuid not null,
  request_id uuid not null,
  total numeric(12,2) not null
);

create table booking_data.outbox (
  reservation_id uuid primary key references booking_data.reservations,
  tenant_id uuid not null,
  event text not null,
  total numeric(12,2) not null
);

create function booking_data.request_tenant() returns uuid language sql stable as $$
  select (current_setting('request.jwt.claims', true)::jsonb->>'tenant_id')::uuid
$$;

alter table booking_data.slots enable row level security;
alter table booking_data.reservations enable row level security;
alter table booking_data.outbox enable row level security;

create policy tenant_slots on booking_data.slots
  using (tenant_id = booking_data.request_tenant());
create policy tenant_reservations on booking_data.reservations
  using (tenant_id = booking_data.request_tenant());
create policy tenant_outbox on booking_data.outbox
  using (tenant_id = booking_data.request_tenant());

grant select on booking_data.slots to booking_member, booking_viewer;
grant update on booking_data.slots to booking_member;
grant select, insert on booking_data.reservations, booking_data.outbox to booking_member;

create function booking_data.publish_reservation() returns trigger language plpgsql as $$
begin
  insert into booking_data.outbox (reservation_id, tenant_id, event, total)
    values (new.id, new.tenant_id, 'reservation_created', new.total);
  return new;
end;
$$;

create trigger reservation_created after insert on booking_data.reservations
  for each row execute function booking_data.publish_reservation();

create function booking_api.quote_slot(p_slot uuid) returns jsonb language sql stable as $$
  select jsonb_build_object('amount', price::text, 'preview', preview_token)
  from booking_data.slots where id = p_slot and not closed
$$;

create function booking_api.book_slot(p_slot uuid, p_request uuid, p_preview text default null)
returns jsonb language plpgsql as $$
declare
  slot booking_data.slots%rowtype;
  reservation booking_data.reservations%rowtype;
begin
  if current_user <> 'booking_member' then
    raise insufficient_privilege using message = 'Only members can book';
  end if;

  select * into slot from booking_data.slots where id = p_slot and not closed for update;
  if not found then
    raise sqlstate 'PT404' using message = 'Slot unavailable', hint = 'slot_missing';
  end if;
  select * into reservation from booking_data.reservations where slot_id = p_slot;
  if reservation.id is null or reservation.request_id <> p_request then
    if slot.preview_token::text is distinct from p_preview then
      raise sqlstate 'PT409' using message = 'Refresh the booking preview', hint = 'stale_preview';
    elsif reservation.id is not null then
      raise sqlstate 'PT409' using message = 'Slot already reserved', hint = 'slot_taken';
    end if;
    insert into booking_data.reservations (slot_id, tenant_id, request_id, total)
      values (p_slot, slot.tenant_id, p_request, slot.price + 0.02)
      returning * into reservation;
  end if;

  return jsonb_build_object('reference', reservation.id, 'total', reservation.total::text);
end;
$$;

create function booking_data.expire_slots(p_tenant uuid, p_now timestamptz)
returns integer language plpgsql as $$
declare
  affected integer;
begin
  update booking_data.slots set closed = true
    where tenant_id = p_tenant and not closed and expires_at <= p_now;
  get diagnostics affected = row_count;
  return affected;
end;
$$;

revoke execute on all functions in schema booking_api from public;
grant execute on all functions in schema booking_api to booking_member, booking_viewer;
