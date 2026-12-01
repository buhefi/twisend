-- OPTIONAL hardening. Your ad_banners table and ad-banners bucket already exist, but their write
-- policies currently let ANY logged-in user (including a rider account) change banners.
-- This limits writes to active Admin staff. Public read of active banners and files is unchanged.

drop policy if exists "Staff can view all ad banners"   on public.ad_banners;
drop policy if exists "Staff can insert ad banners"     on public.ad_banners;
drop policy if exists "Staff can update ad banners"     on public.ad_banners;
drop policy if exists "Staff can delete ad banners"     on public.ad_banners;
create policy "Admins can view all ad banners" on public.ad_banners for select to authenticated using (public.tw_staff_role() = 'admin');
create policy "Admins can insert ad banners"   on public.ad_banners for insert to authenticated with check (public.tw_staff_role() = 'admin');
create policy "Admins can update ad banners"   on public.ad_banners for update to authenticated using (public.tw_staff_role() = 'admin') with check (public.tw_staff_role() = 'admin');
create policy "Admins can delete ad banners"   on public.ad_banners for delete to authenticated using (public.tw_staff_role() = 'admin');

drop policy if exists "Authenticated staff can upload ad banner files" on storage.objects;
drop policy if exists "Authenticated staff can update ad banner files" on storage.objects;
drop policy if exists "Authenticated staff can delete ad banner files" on storage.objects;
create policy "Admins can upload ad banner files" on storage.objects for insert to authenticated with check (bucket_id = 'ad-banners' and public.tw_staff_role() = 'admin');
create policy "Admins can update ad banner files" on storage.objects for update to authenticated using (bucket_id = 'ad-banners' and public.tw_staff_role() = 'admin');
create policy "Admins can delete ad banner files" on storage.objects for delete to authenticated using (bucket_id = 'ad-banners' and public.tw_staff_role() = 'admin');
