-- Lets the staff dashboard delete DELIVERED orders (one or many) in one click.
-- Your tables use row-level security with no direct policies (all access goes through functions),
-- so a DELETE policy is NOT needed or recommended. This function is the permission:
--   * Admin: may delete any delivered order.
--   * Rider: may delete only delivered orders assigned to them.
--   * It can never delete an order that is not delivered. order_events rows are removed
--     automatically (the foreign key is ON DELETE CASCADE).

create or replace function public.staff_delete_delivered(p_ids uuid[])
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare v_role text := public.tw_staff_role(); v_refs text[];
begin
  if v_role is null then raise exception 'not_staff' using errcode = '42501'; end if;
  if coalesce(array_length(p_ids,1),0) > 500 then raise exception 'too_many' using errcode = '22023'; end if;
  with d as (
    delete from public.delivery_orders o
    where o.id = any(p_ids) and o.status = 'delivered' and (v_role = 'admin' or o.rider_id = auth.uid())
    returning o.booking_ref)
  select coalesce(array_agg(booking_ref), '{}') into v_refs from d;
  return jsonb_build_object('deleted', coalesce(array_length(v_refs,1),0), 'refs', to_jsonb(v_refs));
end $$;

revoke all on function public.staff_delete_delivered(uuid[]) from public, anon;
grant execute on function public.staff_delete_delivered(uuid[]) to authenticated;
