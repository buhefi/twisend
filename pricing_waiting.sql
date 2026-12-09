-- TWISEND: two-tier parcel pricing, server-verified fares, pickup/drop-off waiting fees,
-- unreachable recipient, safe drop, and order SMS bookkeeping. (2026-12-09)
-- Builds on live_tracking.sql. Additive: existing bookings, OTP, cancellation and pricing for
-- bulk/errands keep working.

-- =====================================================================
-- 1. New order columns
-- =====================================================================
alter table public.delivery_orders
  add column if not exists load_tier                text check (load_tier in ('standard','heavy')),
  add column if not exists fare_verified            boolean not null default false,
  add column if not exists quote_id                 uuid,
  add column if not exists pickup_arrived_at        timestamptz,
  add column if not exists picked_up_at             timestamptz,
  add column if not exists dropoff_arrived_at       timestamptz,
  add column if not exists recipient_unreachable_at timestamptz,
  add column if not exists delivered_at             timestamptz,
  add column if not exists pickup_wait_fee          integer not null default 0 check (pickup_wait_fee >= 0),
  add column if not exists dropoff_wait_fee         integer not null default 0 check (dropoff_wait_fee >= 0),
  add column if not exists safe_drop                boolean not null default false,
  add column if not exists safe_drop_photo_url      text,      -- Storage path in the private "safe-drop" bucket
  add column if not exists safe_drop_notes          text check (safe_drop_notes is null or char_length(safe_drop_notes) <= 200);

-- delivery fare + waiting fees, always calculated by the database
alter table public.delivery_orders
  add column if not exists total_price integer
  generated always as (case when fare_kes is null then null else fare_kes + pickup_wait_fee + dropoff_wait_fee end) stored;

-- backfill timestamps of existing orders from their history
update public.delivery_orders d set picked_up_at = e.at
  from (select order_id, max(created_at) at from public.order_events where status = 'picked_up' group by order_id) e
 where e.order_id = d.id and d.picked_up_at is null and d.status in ('picked_up','in_transit','delivered');
update public.delivery_orders d set delivered_at = e.at
  from (select order_id, max(created_at) at from public.order_events where status = 'delivered' group by order_id) e
 where e.order_id = d.id and d.delivered_at is null and d.status = 'delivered';

-- =====================================================================
-- 2. Pricing + waiting-fee formulas (single source of truth)
-- =====================================================================
-- Standard (up to 50 kg): KSh 160 first 3 km, then KSh 25/km.
-- Heavy (50-100 kg):      KSh 200 first 3 km, then KSh 30/km.
-- Rounded UP to the nearest KSh 5.
create or replace function public.tw_fare(p_tier text, p_km numeric)
returns integer language sql immutable set search_path to '' as $$
  select (ceil((case when p_tier = 'heavy' then 200 else 160 end
               + greatest(0, coalesce(p_km,0) - 3) * (case when p_tier = 'heavy' then 30 else 25 end)) / 5.0) * 5)::int
$$;
grant execute on function public.tw_fare(text, numeric) to anon, authenticated;

-- KSh 3 per started minute after the free minutes: max(0, ceil(minutes - free)) * 3
create or replace function public.tw_wait_fee(p_from timestamptz, p_to timestamptz, p_free_min int)
returns integer language sql immutable set search_path to '' as $$
  select case when p_from is null or p_to is null then 0
              else greatest(0, ceil(extract(epoch from (p_to - p_from)) / 60.0 - p_free_min))::int * 3 end
$$;

-- Live GPS runs from "rider arrived at pick-up" until delivered/cancelled.
create or replace function public.tw_order_live(p_status text, p_pickup_arrived timestamptz)
returns boolean language sql immutable set search_path to '' as $$
  select p_status in ('picked_up','in_transit') or (p_status = 'pending' and p_pickup_arrived is not null)
$$;

-- =====================================================================
-- 3. Server-side distance quotes (written only by the fare-quote Edge Function)
-- =====================================================================
create table if not exists public.fare_quotes (
  id           uuid primary key default gen_random_uuid(),
  cache_key    text not null,
  pickup_text  text not null,
  dropoff_text text not null,
  distance_km  numeric(7,1) not null check (distance_km >= 0 and distance_km <= 2000),
  provider     text not null,
  pickup_lat double precision, pickup_lng double precision,
  dropoff_lat double precision, dropoff_lng double precision,
  created_at   timestamptz not null default now(),
  expires_at   timestamptz not null
);
create index if not exists fare_quotes_cache_idx on public.fare_quotes (cache_key, expires_at desc);
alter table public.fare_quotes enable row level security;
revoke all on public.fare_quotes from public, anon, authenticated;

-- =====================================================================
-- 4. create_booking: same behaviour as before, plus optional p_quote_id / p_load_tier.
--    With a valid quote the database sets the fare and distance itself (fare_verified = true);
--    a fare typed into the browser is never trusted for a single parcel.
-- =====================================================================
drop function if exists public.create_booking(text,text,text,text,text,text,text,integer,text,text,numeric,text);
create or replace function public.create_booking(
  p_full_name text, p_phone text, p_customer_type text, p_pickup text, p_dropoff text,
  p_item_description text, p_errand_type text, p_fare_kes integer,
  p_receiver_name text default null, p_receiver_phone text default null,
  p_distance_km numeric default null, p_fare_details text default null,
  p_quote_id uuid default null, p_load_tier text default null)
returns text
language plpgsql
security definer
set search_path to ''
as $function$
declare v_phone text; v_rphone text; v_cid uuid; v_recent int; v_day date; v_n int; v_base text; v_ref text; v_try int := 0;
        q record; v_fare int := p_fare_kes; v_km numeric := p_distance_km; v_ok boolean := false; v_tier text;
begin
  v_phone := public.tw_norm_phone(p_phone);
  if char_length(btrim(coalesce(p_full_name,''))) < 2 or char_length(p_full_name) > 100 then raise exception 'invalid_name' using errcode = '22023'; end if;
  if p_customer_type not in ('individual','shop','wholesaler') then raise exception 'invalid_customer_type' using errcode = '22023'; end if;
  if char_length(btrim(coalesce(p_pickup,''))) < 2 or char_length(p_pickup) > 300 then raise exception 'invalid_pickup' using errcode = '22023'; end if;
  if char_length(btrim(coalesce(p_dropoff,''))) < 2 or char_length(p_dropoff) > 300 then raise exception 'invalid_dropoff' using errcode = '22023'; end if;
  if p_item_description is not null and char_length(p_item_description) > 2000 then raise exception 'invalid_description' using errcode = '22023'; end if;
  if p_errand_type is not null and char_length(p_errand_type) > 50 then raise exception 'invalid_errand_type' using errcode = '22023'; end if;
  if p_fare_kes is not null and (p_fare_kes < 0 or p_fare_kes > 500000) then raise exception 'invalid_fare' using errcode = '22023'; end if;
  if p_receiver_name is not null and char_length(p_receiver_name) > 200 then raise exception 'invalid_receiver' using errcode = '22023'; end if;
  if p_distance_km is not null and (p_distance_km < 0 or p_distance_km > 2000) then raise exception 'invalid_distance' using errcode = '22023'; end if;
  if p_fare_details is not null and char_length(p_fare_details) > 2000 then raise exception 'invalid_description' using errcode = '22023'; end if;
  if p_load_tier is not null and p_load_tier not in ('standard','heavy') then raise exception 'invalid_load_tier' using errcode = '22023'; end if;
  v_rphone := case when nullif(btrim(coalesce(p_receiver_phone,'')),'') is null then null else public.tw_norm_phone(p_receiver_phone) end;
  v_tier := case when p_errand_type is null then p_load_tier end;

  -- single parcel with a server quote for exactly these addresses: the database prices it
  if p_quote_id is not null and v_tier is not null then
    select * into q from public.fare_quotes where id = p_quote_id and expires_at > now();
    if found and lower(btrim(q.pickup_text)) = lower(btrim(p_pickup)) and lower(btrim(q.dropoff_text)) = lower(btrim(p_dropoff)) then
      v_km := q.distance_km; v_fare := public.tw_fare(v_tier, q.distance_km); v_ok := true;
    end if;
  end if;

  insert into public.customers (full_name, phone_number, customer_type)
  values (btrim(p_full_name), v_phone, p_customer_type)
  on conflict (phone_number) do update set customer_type = excluded.customer_type
  returning id into v_cid;

  select count(*) into v_recent from public.delivery_orders where customer_id = v_cid and created_at > now() - interval '1 hour';
  if v_recent >= 20 then raise exception 'too_many_requests' using errcode = '54000'; end if;

  update public.customers set booking_count = booking_count + 1 where id = v_cid returning booking_count into v_n;

  v_day  := (now() at time zone 'Africa/Nairobi')::date;
  v_base := 'TWI-' || to_char(v_day, 'DDMMYY') || '-' || public.tw_ref_letter(p_pickup) || public.tw_ref_letter(p_dropoff) || v_n;
  perform pg_advisory_xact_lock(hashtext(v_base));
  v_ref := v_base;
  while exists (select 1 from public.delivery_orders where booking_ref = v_ref) loop
    v_try := v_try + 1;
    if v_try > 26 then raise exception 'ref_conflict' using errcode = '23505'; end if;
    v_ref := v_base || chr(64 + v_try);
  end loop;

  insert into public.delivery_orders (customer_id, pickup_location, dropoff_location, item_description, errand_type, fare_kes, booking_ref,
                                      receiver_name, receiver_phone, distance_km, fare_details,
                                      load_tier, fare_verified, quote_id, pickup_lat, pickup_lng, dropoff_lat, dropoff_lng)
  values (v_cid, btrim(p_pickup), btrim(p_dropoff), nullif(btrim(coalesce(p_item_description,'')),''), nullif(btrim(coalesce(p_errand_type,'')),''), v_fare, v_ref,
          nullif(btrim(coalesce(p_receiver_name,'')),''), v_rphone, v_km, nullif(btrim(coalesce(p_fare_details,'')),''),
          v_tier, v_ok, case when v_ok then p_quote_id end,
          case when v_ok then q.pickup_lat end, case when v_ok then q.pickup_lng end,
          case when v_ok then q.dropoff_lat end, case when v_ok then q.dropoff_lng end);

  return v_ref;
end $function$;
revoke all on function public.create_booking(text,text,text,text,text,text,text,integer,text,text,numeric,text,uuid,text) from public;
grant execute on function public.create_booking(text,text,text,text,text,text,text,integer,text,text,numeric,text,uuid,text) to anon, authenticated;

-- =====================================================================
-- 5. Status timestamps + waiting fees (set by the database on every status change)
-- =====================================================================
create or replace function public.tw_order_status_times()
returns trigger language plpgsql set search_path to '' as $$
begin
  if new.status is distinct from old.status then
    if new.status = 'picked_up' then
      new.picked_up_at    := coalesce(new.picked_up_at, now());
      new.pickup_wait_fee := public.tw_wait_fee(new.pickup_arrived_at, new.picked_up_at, 10);
    elsif new.status = 'delivered' then
      new.delivered_at     := coalesce(new.delivered_at, now());
      new.dropoff_wait_fee := public.tw_wait_fee(new.dropoff_arrived_at, new.delivered_at, 15);
    end if;
    -- an admin moving an order back undoes the later step
    if old.status = 'delivered' and new.status <> 'delivered' then
      new.delivered_at := null; new.dropoff_wait_fee := 0; new.safe_drop := false;
    end if;
    if new.status = 'pending' and old.status in ('picked_up','in_transit','delivered') then
      new.picked_up_at := null; new.pickup_wait_fee := 0;
      new.dropoff_arrived_at := null; new.recipient_unreachable_at := null;
    end if;
  end if;
  return new;
end $$;
revoke all on function public.tw_order_status_times() from public, anon, authenticated;
drop trigger if exists tw_order_status_times on public.delivery_orders;
create trigger tw_order_status_times before update of status on public.delivery_orders
  for each row execute function public.tw_order_status_times();

-- =====================================================================
-- 6. Rider actions
-- =====================================================================
-- "Arrived at Pickup" / "Arrived at Drop-off"
create or replace function public.staff_mark_arrival(p_order uuid, p_stage text)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare v_role text; o record; v_at timestamptz;
begin
  v_role := public.tw_staff_role();
  if v_role is null then raise exception 'not_staff' using errcode = '42501'; end if;
  select id, status, rider_id, pickup_arrived_at, dropoff_arrived_at into o from public.delivery_orders where id = p_order for update;
  if not found then raise exception 'order_not_found' using errcode = 'P0002'; end if;
  if o.rider_id is null then raise exception 'not_assigned' using errcode = '22023'; end if;
  if v_role <> 'admin' and o.rider_id is distinct from auth.uid() then raise exception 'not_your_order' using errcode = '42501'; end if;
  if p_stage = 'pickup' then
    if o.status <> 'pending' then raise exception 'invalid_transition' using errcode = '22023'; end if;
    update public.delivery_orders set pickup_arrived_at = coalesce(pickup_arrived_at, now())
     where id = p_order returning pickup_arrived_at into v_at;
    return jsonb_build_object('ok', true, 'stage', 'pickup', 'at', v_at, 'first', o.pickup_arrived_at is null);
  elsif p_stage = 'dropoff' then
    if o.status not in ('picked_up','in_transit') then raise exception 'invalid_transition' using errcode = '22023'; end if;
    if o.status = 'picked_up' then
      perform set_config('tw.note', 'Rider arrived at drop-off', true);
      update public.delivery_orders set status = 'in_transit' where id = p_order;
    end if;
    update public.delivery_orders set dropoff_arrived_at = coalesce(dropoff_arrived_at, now())
     where id = p_order returning dropoff_arrived_at into v_at;
    return jsonb_build_object('ok', true, 'stage', 'dropoff', 'at', v_at, 'first', o.dropoff_arrived_at is null);
  end if;
  raise exception 'invalid_stage' using errcode = '22023';
end $$;
revoke all on function public.staff_mark_arrival(uuid, text) from public, anon;
grant execute on function public.staff_mark_arrival(uuid, text) to authenticated;

-- "Recipient Not Picking"
create or replace function public.staff_recipient_unreachable(p_order uuid)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare v_role text; o record; v_at timestamptz;
begin
  v_role := public.tw_staff_role();
  if v_role is null then raise exception 'not_staff' using errcode = '42501'; end if;
  select id, status, rider_id, dropoff_arrived_at, recipient_unreachable_at into o from public.delivery_orders where id = p_order for update;
  if not found then raise exception 'order_not_found' using errcode = 'P0002'; end if;
  if v_role <> 'admin' and o.rider_id is distinct from auth.uid() then raise exception 'not_your_order' using errcode = '42501'; end if;
  if o.status <> 'in_transit' or o.dropoff_arrived_at is null then raise exception 'not_arrived' using errcode = '22023'; end if;
  update public.delivery_orders set recipient_unreachable_at = coalesce(recipient_unreachable_at, now())
   where id = p_order returning recipient_unreachable_at into v_at;
  return jsonb_build_object('ok', true, 'at', v_at, 'first', o.recipient_unreachable_at is null);
end $$;
revoke all on function public.staff_recipient_unreachable(uuid) from public, anon;
grant execute on function public.staff_recipient_unreachable(uuid) to authenticated;

-- "Safe Drop (Gateman / Doorstep)": needs an uploaded photo + gateman name or gate/door number.
create or replace function public.staff_safe_drop(p_order uuid, p_photo_path text, p_notes text)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare v_role text; o record; v_notes text := btrim(coalesce(p_notes,''));
begin
  v_role := public.tw_staff_role();
  if v_role is null then raise exception 'not_staff' using errcode = '42501'; end if;
  select id, status, rider_id, dropoff_arrived_at into o from public.delivery_orders where id = p_order for update;
  if not found then raise exception 'order_not_found' using errcode = 'P0002'; end if;
  if v_role <> 'admin' and o.rider_id is distinct from auth.uid() then raise exception 'not_your_order' using errcode = '42501'; end if;
  if o.status <> 'in_transit' or o.dropoff_arrived_at is null then raise exception 'not_arrived' using errcode = '22023'; end if;
  if char_length(v_notes) < 2 or char_length(v_notes) > 200 then raise exception 'invalid_safe_drop_notes' using errcode = '22023'; end if;
  if p_photo_path is null or p_photo_path !~ ('^' || p_order::text || '/[A-Za-z0-9._-]{1,80}\.(jpg|jpeg|png|webp)$')
     or not exists (select 1 from storage.objects where bucket_id = 'safe-drop' and name = p_photo_path) then
    raise exception 'missing_safe_drop_photo' using errcode = '22023';
  end if;
  update public.delivery_orders set safe_drop = true, safe_drop_photo_url = p_photo_path, safe_drop_notes = v_notes where id = p_order;
  perform set_config('tw.note', left('Safe drop: ' || v_notes, 300), true);
  update public.delivery_orders set status = 'delivered' where id = p_order;
  return jsonb_build_object('ok', true, 'status', 'delivered');
end $$;
revoke all on function public.staff_safe_drop(uuid, text, text) from public, anon;
grant execute on function public.staff_safe_drop(uuid, text, text) to authenticated;

-- =====================================================================
-- 7. Safe-drop photos: private bucket, staff can upload/view only for orders they may see
-- =====================================================================
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('safe-drop', 'safe-drop', false, 5242880, array['image/jpeg','image/png','image/webp'])
on conflict (id) do update set public = false, file_size_limit = 5242880, allowed_mime_types = array['image/jpeg','image/png','image/webp'];

create or replace function public.tw_can_access_order_file(p_name text)
returns boolean language plpgsql stable security definer set search_path to '' as $$
declare v_role text; v_id uuid;
begin
  v_role := public.tw_staff_role();
  if v_role is null or p_name !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/' then return false; end if;
  v_id := split_part(p_name, '/', 1)::uuid;
  return v_role = 'admin' or exists (select 1 from public.delivery_orders where id = v_id and rider_id = auth.uid());
end $$;
revoke all on function public.tw_can_access_order_file(text) from public, anon;
grant execute on function public.tw_can_access_order_file(text) to authenticated;

drop policy if exists "Staff upload safe-drop photos" on storage.objects;
create policy "Staff upload safe-drop photos" on storage.objects for insert to authenticated
  with check (bucket_id = 'safe-drop' and public.tw_can_access_order_file(name));
drop policy if exists "Staff view safe-drop photos" on storage.objects;
create policy "Staff view safe-drop photos" on storage.objects for select to authenticated
  using (bucket_id = 'safe-drop' and public.tw_can_access_order_file(name));

-- =====================================================================
-- 8. Order SMS bookkeeping (used by the OTP server's /api/order-sms; service role only)
-- =====================================================================
create table if not exists public.order_sms (
  order_id   uuid not null references public.delivery_orders(id) on delete cascade,
  event      text not null check (event in ('pickup_arrived','dropoff_arrived','recipient_unreachable')),
  status     text not null default 'claimed' check (status in ('claimed','sent','failed')),
  detail     text,
  created_at timestamptz not null default now(),
  primary key (order_id, event)
);
alter table public.order_sms enable row level security;
revoke all on public.order_sms from public, anon, authenticated;

create or replace function public.tw_sms_claim(p_order uuid, p_event text, p_user uuid)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare v_role text; o record; v_at timestamptz; v_claimed boolean;
begin
  select s.role into v_role from public.staff s where s.user_id = p_user and s.active;
  if v_role is null then return jsonb_build_object('ok', false, 'reason', 'not_staff'); end if;
  select d.id, d.booking_ref, d.rider_id, d.status, d.receiver_phone, d.pickup_arrived_at, d.dropoff_arrived_at, d.recipient_unreachable_at,
         c.phone_number as sender_phone
    into o from public.delivery_orders d left join public.customers c on c.id = d.customer_id where d.id = p_order;
  if not found then return jsonb_build_object('ok', false, 'reason', 'order_not_found'); end if;
  if v_role <> 'admin' and o.rider_id is distinct from p_user then return jsonb_build_object('ok', false, 'reason', 'not_your_order'); end if;
  v_at := case p_event when 'pickup_arrived' then o.pickup_arrived_at when 'dropoff_arrived' then o.dropoff_arrived_at
                       when 'recipient_unreachable' then o.recipient_unreachable_at end;
  if v_at is null or v_at < now() - interval '3 hours' or o.status in ('delivered','cancelled') then
    return jsonb_build_object('ok', false, 'reason', 'not_applicable');
  end if;
  insert into public.order_sms (order_id, event) values (p_order, p_event)
  on conflict (order_id, event) do update set status = 'claimed', created_at = now(), detail = null
    where public.order_sms.status = 'failed'
  returning true into v_claimed;
  if v_claimed is null then return jsonb_build_object('ok', false, 'reason', 'already_sent'); end if;
  return jsonb_build_object('ok', true, 'ref', o.booking_ref, 'sender_phone', o.sender_phone,
                            'recipient_phone', case when p_event = 'dropoff_arrived' then o.receiver_phone end);
end $$;
revoke all on function public.tw_sms_claim(uuid, text, uuid) from public, anon, authenticated;
grant execute on function public.tw_sms_claim(uuid, text, uuid) to service_role;

create or replace function public.tw_sms_result(p_order uuid, p_event text, p_ok boolean, p_detail text)
returns void language sql security definer set search_path to '' as $$
  update public.order_sms set status = case when p_ok then 'sent' else 'failed' end, detail = left(p_detail, 500)
   where order_id = p_order and event = p_event;
$$;
revoke all on function public.tw_sms_result(uuid, text, boolean, text) from public, anon, authenticated;
grant execute on function public.tw_sms_result(uuid, text, boolean, text) to service_role;

-- =====================================================================
-- 9. Staff order list + history now include the new fields
-- =====================================================================
create or replace function public.staff_list_orders(p_search text default null, p_status text default null, p_assignment text default null)
returns jsonb language plpgsql stable security definer set search_path to '' as $function$
declare v_role text; v_q text; v_qd text; v_res jsonb;
begin
  v_role := public.tw_staff_role();
  if v_role is null then raise exception 'not_staff' using errcode = '42501'; end if;
  v_q  := lower(btrim(coalesce(p_search,'')));
  v_qd := regexp_replace(v_q, '[^0-9]', '', 'g');
  if v_qd like '0%' then v_qd := '254' || substr(v_qd, 2); end if;
  select coalesce(jsonb_agg(to_jsonb(x) order by x.created_at desc), '[]'::jsonb) into v_res from (
    select o.id, o.booking_ref, o.status, o.created_at, o.assigned_at,
           c.full_name as customer_name, c.phone_number as customer_phone, c.customer_type, c.booking_count as customer_bookings,
           o.pickup_location as pickup, o.dropoff_location as dropoff, o.item_description, o.errand_type, o.fare_kes,
           o.receiver_name, o.receiver_phone, o.distance_km, o.fare_details,
           o.rider_id, s.full_name as rider_name, s.phone as rider_phone,
           coalesce(o.picked_up_at, (select max(e.created_at) from public.order_events e where e.order_id = o.id and e.status = 'picked_up')) as picked_up_at,
           (select max(e.created_at) from public.order_events e where e.order_id = o.id and e.status = 'in_transit') as in_transit_at,
           coalesce(o.delivered_at, (select max(e.created_at) from public.order_events e where e.order_id = o.id and e.status = 'delivered')) as delivered_at,
           o.load_tier, o.fare_verified, o.pickup_arrived_at, o.dropoff_arrived_at, o.recipient_unreachable_at,
           o.pickup_wait_fee, o.dropoff_wait_fee, o.total_price, o.safe_drop, o.safe_drop_photo_url, o.safe_drop_notes
    from public.delivery_orders o
    left join public.customers c on c.id = o.customer_id
    left join public.staff s on s.user_id = o.rider_id
    where (v_role = 'admin' or o.rider_id = auth.uid())
      and (coalesce(p_status,'') = '' or o.status = p_status)
      and (coalesce(p_assignment,'') <> 'unassigned' or (v_role = 'admin' and o.rider_id is null))
      and (v_q = '' or position(v_q in lower(coalesce(o.booking_ref,''))) > 0
                    or position(v_q in lower(coalesce(c.full_name,''))) > 0
                    or position(v_q in lower(coalesce(o.receiver_name,''))) > 0
                    or (char_length(v_qd) >= 4 and (position(v_qd in coalesce(c.phone_number,'')) > 0 or position(v_qd in coalesce(o.receiver_phone,'')) > 0)))
    order by o.created_at desc limit 200
  ) x;
  return v_res;
end $function$;

create or replace function public.staff_order_history(p_order uuid)
returns jsonb language plpgsql stable security definer set search_path to '' as $function$
declare v_role text; o record;
begin
  v_role := public.tw_staff_role();
  if v_role is null then raise exception 'not_staff' using errcode = '42501'; end if;
  select rider_id, pickup_arrived_at, dropoff_arrived_at, recipient_unreachable_at into o from public.delivery_orders where id = p_order;
  if not found then raise exception 'order_not_found' using errcode = 'P0002'; end if;
  if v_role <> 'admin' and o.rider_id is distinct from auth.uid() then raise exception 'not_your_order' using errcode = '42501'; end if;
  return coalesce((select jsonb_agg(h.j order by h.at) from (
      select e.created_at as at, jsonb_build_object('status', e.status, 'at', e.created_at, 'by', s.full_name, 'role', s.role, 'note', e.note) as j
        from public.order_events e left join public.staff s on s.user_id = e.actor where e.order_id = p_order
      union all select o.pickup_arrived_at, jsonb_build_object('status','arrived_pickup','at',o.pickup_arrived_at) where o.pickup_arrived_at is not null
      union all select o.dropoff_arrived_at, jsonb_build_object('status','arrived_dropoff','at',o.dropoff_arrived_at) where o.dropoff_arrived_at is not null
      union all select o.recipient_unreachable_at, jsonb_build_object('status','recipient_unreachable','at',o.recipient_unreachable_at) where o.recipient_unreachable_at is not null
    ) h), '[]'::jsonb);
end $function$;

-- =====================================================================
-- 10. Customer tracking: six steps, live map from pick-up arrival
-- =====================================================================
create or replace function public.track_parcel(p_ref text)
returns jsonb language plpgsql stable security definer set search_path to '' as $function$
declare v_ref text; o record; v_rank int; v_stages jsonb; v_pu timestamptz; v_it timestamptz; v_dl timestamptz;
begin
  v_ref := upper(regexp_replace(btrim(coalesce(p_ref,'')), '\s', '', 'g'));
  if v_ref !~ '^TWI-[0-9]{6}-([A-Z]{2}[0-9]{1,6}[A-Z]?|O[0-9]{1,6})$' then return jsonb_build_object('found', false); end if;
  select id, status, created_at, pickup_arrived_at, picked_up_at, dropoff_arrived_at, delivered_at into o from public.delivery_orders where booking_ref = v_ref;
  if not found then return jsonb_build_object('found', false); end if;
  v_rank := case o.status when 'picked_up' then 2 when 'in_transit' then 3 when 'delivered' then 4 else 1 end;
  if o.status = 'cancelled' then v_rank := 0; end if;
  v_pu := coalesce(o.picked_up_at, (select max(created_at) from public.order_events where order_id = o.id and status = 'picked_up'));
  v_it := (select max(created_at) from public.order_events where order_id = o.id and status = 'in_transit');
  v_dl := coalesce(o.delivered_at, (select max(created_at) from public.order_events where order_id = o.id and status = 'delivered'));
  v_stages := jsonb_build_array(
    jsonb_build_object('key','pending','label','Order received','done', true, 'at', o.created_at),
    jsonb_build_object('key','arrived_pickup','label','Rider at pick-up','done', v_rank >= 2 or (v_rank = 1 and o.pickup_arrived_at is not null), 'at', o.pickup_arrived_at),
    jsonb_build_object('key','picked_up','label','Parcel picked up','done', v_rank >= 2, 'at', case when v_rank >= 2 then v_pu end),
    jsonb_build_object('key','in_transit','label','In transit','done', v_rank >= 3, 'at', case when v_rank >= 3 then v_it end),
    jsonb_build_object('key','arrived_dropoff','label','Rider at drop-off','done', v_rank >= 4 or (v_rank = 3 and o.dropoff_arrived_at is not null), 'at', o.dropoff_arrived_at),
    jsonb_build_object('key','delivered','label','Arrived / delivered','done', v_rank >= 4, 'at', case when v_rank >= 4 then v_dl end));
  return jsonb_build_object('found', true, 'tracking_number', v_ref, 'status', o.status, 'cancelled', o.status = 'cancelled',
                            'live', public.tw_order_live(o.status, o.pickup_arrived_at), 'stages', v_stages);
end $function$;

-- live GPS: accept and show from pick-up arrival onwards
create or replace function public.staff_update_location(
  p_lat double precision, p_lng double precision,
  p_accuracy real default null, p_heading real default null, p_speed real default null)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare v_uid uuid := auth.uid(); v_n int; v_last timestamptz;
begin
  if public.tw_staff_role() is null then raise exception 'not_staff' using errcode = '42501'; end if;
  select count(*) into v_n from public.delivery_orders
   where rider_id = v_uid and public.tw_order_live(status, pickup_arrived_at);
  if v_n = 0 then
    delete from public.rider_live_location where rider_id = v_uid;
    return jsonb_build_object('ok', true, 'active', false);
  end if;
  if p_lat is null or p_lng is null or p_lat not between -5.5 and 5.5 or p_lng not between 33.5 and 42.5 then
    return jsonb_build_object('ok', false, 'active', true, 'reason', 'out_of_area');
  end if;
  select updated_at into v_last from public.rider_live_location where rider_id = v_uid;
  if v_last is not null and v_last > now() - interval '4 seconds' then
    return jsonb_build_object('ok', true, 'active', true, 'throttled', true);
  end if;
  insert into public.rider_live_location as l (rider_id, lat, lng, accuracy_m, heading, speed_mps, updated_at)
  values (v_uid, p_lat, p_lng,
          case when p_accuracy >= 0 then least(p_accuracy, 100000) end,
          case when p_heading >= 0 and p_heading < 360 then p_heading end,
          case when p_speed >= 0 then least(p_speed, 100) end, now())
  on conflict (rider_id) do update
     set lat = excluded.lat, lng = excluded.lng, accuracy_m = excluded.accuracy_m,
         heading = excluded.heading, speed_mps = excluded.speed_mps, updated_at = now();
  return jsonb_build_object('ok', true, 'active', true, 'orders', v_n);
end $$;

create or replace function public.track_parcel_live(p_ref text, p_phone text)
returns jsonb language plpgsql stable security definer set search_path to '' as $$
declare v_ref text; v_phone text; o record; l record; v_since timestamptz; v_rider jsonb := null; v_name text; v_live boolean;
begin
  v_ref := upper(regexp_replace(btrim(coalesce(p_ref,'')), '\s', '', 'g'));
  if v_ref !~ '^TWI-[0-9]{6}-([A-Z]{2}[0-9]{1,6}[A-Z]?|O[0-9]{1,6})$' then return jsonb_build_object('found', false); end if;
  begin v_phone := public.tw_norm_phone(p_phone); exception when others then return jsonb_build_object('found', false); end;
  select d.id, d.status, d.rider_id, d.pickup_location, d.dropoff_location, d.pickup_arrived_at, d.picked_up_at,
         d.pickup_lat, d.pickup_lng, d.dropoff_lat, d.dropoff_lng
    into o from public.delivery_orders d join public.customers c on c.id = d.customer_id
   where d.booking_ref = v_ref and c.phone_number = v_phone;
  if not found then return jsonb_build_object('found', false); end if;
  v_live := public.tw_order_live(o.status, o.pickup_arrived_at);
  if v_live and o.rider_id is not null then
    v_since := coalesce(o.pickup_arrived_at, o.picked_up_at,
                        (select max(e.created_at) from public.order_events e where e.order_id = o.id and e.status = 'picked_up'),
                        now() - interval '2 hours') - interval '2 minutes';
    select split_part(btrim(s.full_name), ' ', 1) into v_name from public.staff s where s.user_id = o.rider_id;
    select * into l from public.rider_live_location r where r.rider_id = o.rider_id and r.updated_at >= v_since;
    v_rider := jsonb_build_object('name', v_name, 'lat', l.lat, 'lng', l.lng, 'accuracy_m', l.accuracy_m, 'heading', l.heading,
      'updated_at', l.updated_at,
      'age_seconds', case when l.updated_at is not null then greatest(0, floor(extract(epoch from now() - l.updated_at)))::int end);
  end if;
  return jsonb_build_object('found', true, 'tracking_number', v_ref, 'status', o.status, 'live', v_live,
    'pickup',  jsonb_build_object('label', o.pickup_location,  'lat', o.pickup_lat,  'lng', o.pickup_lng),
    'dropoff', jsonb_build_object('label', o.dropoff_location, 'lat', o.dropoff_lat, 'lng', o.dropoff_lng),
    'rider', v_rider, 'server_time', now());
end $$;

create or replace function public.tw_clear_rider_location()
returns trigger language plpgsql security definer set search_path to '' as $$
begin
  if tg_table_name = 'staff' then
    if old.is_online and not new.is_online then delete from public.rider_live_location where rider_id = new.user_id; end if;
    return new;
  end if;
  if old.rider_id is not null
     and (not public.tw_order_live(new.status, new.pickup_arrived_at) or new.rider_id is distinct from old.rider_id)
     and not exists (select 1 from public.delivery_orders d
                      where d.rider_id = old.rider_id and public.tw_order_live(d.status, d.pickup_arrived_at) and d.id <> new.id)
  then
    delete from public.rider_live_location where rider_id = old.rider_id;
  end if;
  return new;
end $$;
