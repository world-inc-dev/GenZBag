begin;
drop policy if exists marketplace_categories_admin on public.marketplace_categories;
create policy marketplace_categories_admin_update on public.marketplace_categories
 for update to authenticated
 using (coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin')
 with check (coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin');

drop policy if exists marketplace_sellers_admin on public.marketplace_sellers;
create policy marketplace_sellers_admin_update on public.marketplace_sellers
 for update to authenticated
 using (coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin')
 with check (coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin');

drop policy if exists marketplace_listings_admin on public.marketplace_listings;
drop policy if exists marketplace_listings_update_seller on public.marketplace_listings;
create policy marketplace_listings_update_owner_or_admin on public.marketplace_listings
 for update to authenticated
 using (
  (seller_id=(select auth.uid()) and status in ('draft','rejected'))
  or coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin'
 )
 with check (
  (seller_id=(select auth.uid()) and status in ('draft','pending_review','rejected'))
  or coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin'
 );

drop policy if exists marketplace_media_admin on public.marketplace_listing_media;
drop policy if exists marketplace_media_delete_seller on public.marketplace_listing_media;
create policy marketplace_media_delete_owner_or_admin on public.marketplace_listing_media
 for delete to authenticated
 using (seller_id=(select auth.uid()) or coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin');

drop policy if exists marketplace_orders_admin on public.marketplace_orders;
drop policy if exists marketplace_items_admin on public.marketplace_order_items;
drop policy if exists marketplace_payments_admin on public.marketplace_payments;
drop policy if exists marketplace_ledger_admin on public.marketplace_seller_ledger;
drop policy if exists marketplace_withdrawals_admin on public.marketplace_withdrawals;
commit;