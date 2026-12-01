-- TWISEND solo mode: every new order goes to your rider account when no rider is set.
-- (The orders table in your database is public.delivery_orders.)

create or replace function public.tw_autoassign_solo_rider()
returns trigger language plpgsql as $$
begin
  if new.rider_id is null then
    new.rider_id    := 'd8c89f16-c7cd-4f80-b3a7-7f651b432b59'::uuid;
    new.assigned_at := now();
  end if;
  return new;
end $$;

drop trigger if exists tw_autoassign_solo_rider on public.delivery_orders;
create trigger tw_autoassign_solo_rider
  before insert on public.delivery_orders
  for each row execute function public.tw_autoassign_solo_rider();

-- One-line backfill for existing unassigned orders:
update public.delivery_orders set rider_id = 'd8c89f16-c7cd-4f80-b3a7-7f651b432b59', assigned_at = now() where rider_id is null;

-- When you hire riders: drop trigger tw_autoassign_solo_rider on public.delivery_orders;
