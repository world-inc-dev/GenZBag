drop policy if exists "Marketplace refund participants and admins can view" on public.marketplace_refunds;
create policy "Marketplace refund participants and admins can view"
on public.marketplace_refunds for select to authenticated
using (
  customer_id = (select auth.uid())
  or seller_id = (select auth.uid())
  or ((select auth.jwt()) -> 'app_metadata' ->> 'role') = 'admin'
);