-- TWISEND: let a customer cancel their own order from the website.
-- Only the status changes to 'cancelled'. The order row, customer name, phone,
-- order details and tracking number are all kept so staff can follow up.
-- The order must belong to the phone number sent, and must still be 'pending'
-- (not yet picked up). The status change is logged in order_events by the
-- existing tw_order_events_upd trigger.

create or replace function public.cancel_booking(p_ref text, p_phone text)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare v_ref text; v_phone text; o record;
begin
  v_ref := upper(regexp_replace(btrim(coalesce(p_ref,'')), '\s', '', 'g'));
  if v_ref !~ '^TWI-[0-9]{6}-([A-Z]{2}[0-9]{1,6}[A-Z]?|O[0-9]{1,6})$' then
    return jsonb_build_object('ok', false, 'reason', 'not_found');
  end if;
  v_phone := public.tw_norm_phone(p_phone);

  select d.id, d.status into o
  from public.delivery_orders d
  join public.customers c on c.id = d.customer_id
  where d.booking_ref = v_ref and c.phone_number = v_phone
  for update of d;

  if not found then
    return jsonb_build_object('ok', false, 'reason', 'not_found');
  end if;
  if o.status = 'cancelled' then
    return jsonb_build_object('ok', true, 'status', 'cancelled', 'already', true);
  end if;
  if o.status <> 'pending' then
    return jsonb_build_object('ok', false, 'reason', 'not_cancellable', 'status', o.status);
  end if;

  perform set_config('tw.note', 'Cancelled by customer on the website', true);
  update public.delivery_orders set status = 'cancelled' where id = o.id;
  return jsonb_build_object('ok', true, 'status', 'cancelled');
end $function$;

revoke all on function public.cancel_booking(text, text) from public;
grant execute on function public.cancel_booking(text, text) to anon, authenticated;
