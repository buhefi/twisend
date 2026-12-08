-- TWISEND live GPS parcel tracking (2026-12-08)
-- Adds: rider_live_location table (one row per rider, RPC-only access),
--       optional pickup/drop-off coordinates on delivery_orders,
--       staff_update_location, track_parcel_live, attach_booking_coords,
--       and cleanup triggers. Existing functions are NOT modified.

-- 1. Latest position per rider. No RLS policies = nobody can read/write it directly.
create table if not exists public.rider_live_location (
  rider_id    uuid primary key references public.staff(user_id) on delete cascade,
  lat         double precision not null check (lat between -5.5 and 5.5),
  lng         double precision not null check (lng between 33.5 and 42.5),
  accuracy_m  real check (accuracy_m is null or accuracy_m >= 0),
  heading     real check (heading is null or (heading >= 0 and heading < 360)),
  speed_mps   real check (speed_mps is null or speed_mps >= 0),
  updated_at  timestamptz not null default now()
);
alter table public.rider_live_location enable row level security;
revoke all on public.rider_live_location from public, anon, authenticated;

-- 2. Optional map pins per order (old orders simply stay null).
alter table public.delivery_orders
  add column if not exists pickup_lat  double precision,
  add column if not exists pickup_lng  double precision,
  add column if not exists dropoff_lat double precision,
  add column if not exists dropoff_lng double precision;

-- 3. Rider sends a GPS fix. Only accepted while the caller has an order
--    in picked_up / in_transit. Returns {active:false} when there is nothing
--    to share, which tells the Staff app to switch GPS off.
create or replace function public.staff_update_location(
  p_lat double precision, p_lng double precision,
  p_accuracy real default null, p_heading real default null, p_speed real default null)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare v_uid uuid := auth.uid(); v_n int; v_last timestamptz;
begin
  if public.tw_staff_role() is null then raise exception 'not_staff' using errcode = '42501'; end if;

  select count(*) into v_n from public.delivery_orders
   where rider_id = v_uid and status in ('picked_up','in_transit');
  if v_n = 0 then
    delete from public.rider_live_location where rider_id = v_uid;
    return jsonb_build_object('ok', true, 'active', false);
  end if;

  if p_lat is null or p_lng is null or p_lat not between -5.5 and 5.5 or p_lng not between 33.5 and 42.5 then
    return jsonb_build_object('ok', false, 'active', true, 'reason', 'out_of_area');
  end if;

  -- server-side throttle: ignore writes closer than 4 seconds apart
  select updated_at into v_last from public.rider_live_location where rider_id = v_uid;
  if v_last is not null and v_last > now() - interval '4 seconds' then
    return jsonb_build_object('ok', true, 'active', true, 'throttled', true);
  end if;

  insert into public.rider_live_location as l (rider_id, lat, lng, accuracy_m, heading, speed_mps, updated_at)
  values (v_uid, p_lat, p_lng,
          case when p_accuracy >= 0 then least(p_accuracy, 100000) end,
          case when p_heading >= 0 and p_heading < 360 then p_heading end,
          case when p_speed >= 0 then least(p_speed, 100) end,
          now())
  on conflict (rider_id) do update
     set lat = excluded.lat, lng = excluded.lng, accuracy_m = excluded.accuracy_m,
         heading = excluded.heading, speed_mps = excluded.speed_mps, updated_at = now();

  return jsonb_build_object('ok', true, 'active', true, 'orders', v_n);
end $$;

revoke all on function public.staff_update_location(double precision, double precision, real, real, real) from public, anon;
grant execute on function public.staff_update_location(double precision, double precision, real, real, real) to authenticated;

-- 4. Customer live view: needs booking ref AND the phone used to book.
--    Rider position is only returned while the order is picked_up / in_transit,
--    and only for fixes taken after the parcel was picked up.
create or replace function public.track_parcel_live(p_ref text, p_phone text)
returns jsonb
language plpgsql
stable
security definer
set search_path to ''
as $$
declare v_ref text; v_phone text; o record; l record; v_since timestamptz; v_rider jsonb := null; v_name text;
begin
  v_ref := upper(regexp_replace(btrim(coalesce(p_ref,'')), '\s', '', 'g'));
  if v_ref !~ '^TWI-[0-9]{6}-([A-Z]{2}[0-9]{1,6}[A-Z]?|O[0-9]{1,6})$' then
    return jsonb_build_object('found', false);
  end if;
  begin
    v_phone := public.tw_norm_phone(p_phone);
  exception when others then
    return jsonb_build_object('found', false);
  end;

  select d.id, d.status, d.rider_id, d.pickup_location, d.dropoff_location,
         d.pickup_lat, d.pickup_lng, d.dropoff_lat, d.dropoff_lng
    into o
    from public.delivery_orders d join public.customers c on c.id = d.customer_id
   where d.booking_ref = v_ref and c.phone_number = v_phone;
  if not found then return jsonb_build_object('found', false); end if;

  if o.status in ('picked_up','in_transit') and o.rider_id is not null then
    select max(e.created_at) into v_since from public.order_events e
     where e.order_id = o.id and e.status = 'picked_up';
    v_since := coalesce(v_since, now() - interval '2 hours') - interval '2 minutes';

    select split_part(btrim(s.full_name), ' ', 1) into v_name from public.staff s where s.user_id = o.rider_id;
    select * into l from public.rider_live_location r where r.rider_id = o.rider_id and r.updated_at >= v_since;
    v_rider := jsonb_build_object(
      'name', v_name,
      'lat', l.lat, 'lng', l.lng, 'accuracy_m', l.accuracy_m, 'heading', l.heading,
      'updated_at', l.updated_at,
      'age_seconds', case when l.updated_at is not null then greatest(0, floor(extract(epoch from now() - l.updated_at)))::int end);
  end if;

  return jsonb_build_object(
    'found', true, 'tracking_number', v_ref, 'status', o.status,
    'live', o.status in ('picked_up','in_transit'),
    'pickup',  jsonb_build_object('label', o.pickup_location,  'lat', o.pickup_lat,  'lng', o.pickup_lng),
    'dropoff', jsonb_build_object('label', o.dropoff_location, 'lat', o.dropoff_lat, 'lng', o.dropoff_lng),
    'rider', v_rider,
    'server_time', now());
end $$;

revoke all on function public.track_parcel_live(text, text) from public;
grant execute on function public.track_parcel_live(text, text) to anon, authenticated;

-- 5. Save map pins right after booking. Separate from create_booking so that
--    booking is never affected. Only fills empty coordinates on a fresh, pending order.
create or replace function public.attach_booking_coords(
  p_ref text, p_phone text,
  p_pickup_lat double precision, p_pickup_lng double precision,
  p_dropoff_lat double precision, p_dropoff_lng double precision)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare v_ref text; v_phone text; v_id uuid;
begin
  v_ref := upper(regexp_replace(btrim(coalesce(p_ref,'')), '\s', '', 'g'));
  begin v_phone := public.tw_norm_phone(p_phone); exception when others then return jsonb_build_object('ok', false); end;
  if p_pickup_lat  is null or p_pickup_lat  not between -5.5 and 5.5 or p_pickup_lng  is null or p_pickup_lng  not between 33.5 and 42.5
  or p_dropoff_lat is null or p_dropoff_lat not between -5.5 and 5.5 or p_dropoff_lng is null or p_dropoff_lng not between 33.5 and 42.5 then
    return jsonb_build_object('ok', false, 'reason', 'invalid_coords');
  end if;

  select d.id into v_id
    from public.delivery_orders d join public.customers c on c.id = d.customer_id
   where d.booking_ref = v_ref and c.phone_number = v_phone
     and d.status = 'pending' and d.created_at > now() - interval '2 hours'
     and d.pickup_lat is null and d.dropoff_lat is null;
  if v_id is null then return jsonb_build_object('ok', false); end if;

  update public.delivery_orders
     set pickup_lat = p_pickup_lat, pickup_lng = p_pickup_lng,
         dropoff_lat = p_dropoff_lat, dropoff_lng = p_dropoff_lng
   where id = v_id;
  return jsonb_build_object('ok', true);
end $$;

revoke all on function public.attach_booking_coords(text, text, double precision, double precision, double precision, double precision) from public;
grant execute on function public.attach_booking_coords(text, text, double precision, double precision, double precision, double precision) to anon, authenticated;

-- 6. Cleanup: when an order leaves picked_up/in_transit (delivered, cancelled,
--    admin override) or is re-assigned, remove the rider's live row if they
--    have no other active order. Also clear it when a rider goes offline.
create or replace function public.tw_clear_rider_location()
returns trigger
language plpgsql
security definer
set search_path to ''
as $$
begin
  if tg_table_name = 'staff' then
    if old.is_online and not new.is_online then
      delete from public.rider_live_location where rider_id = new.user_id;
    end if;
    return new;
  end if;

  if old.rider_id is not null
     and (new.status not in ('picked_up','in_transit') or new.rider_id is distinct from old.rider_id)
     and not exists (select 1 from public.delivery_orders d
                      where d.rider_id = old.rider_id and d.status in ('picked_up','in_transit') and d.id <> new.id)
  then
    delete from public.rider_live_location where rider_id = old.rider_id;
  end if;
  return new;
end $$;
revoke all on function public.tw_clear_rider_location() from public, anon, authenticated;

drop trigger if exists tw_clear_rider_location on public.delivery_orders;
create trigger tw_clear_rider_location
  after update of status, rider_id on public.delivery_orders
  for each row
  when (old.status is distinct from new.status or old.rider_id is distinct from new.rider_id)
  execute function public.tw_clear_rider_location();

drop trigger if exists tw_clear_rider_location_offline on public.staff;
create trigger tw_clear_rider_location_offline
  after update of is_online on public.staff
  for each row
  when (old.is_online and not new.is_online)
  execute function public.tw_clear_rider_location();
