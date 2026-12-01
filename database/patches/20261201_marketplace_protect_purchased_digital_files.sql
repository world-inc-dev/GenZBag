drop policy if exists marketplace_digital_seller_delete on storage.objects;
create policy marketplace_digital_seller_delete on storage.objects
for delete to authenticated
using (
 bucket_id='marketplace-digital-files'
 and (storage.foldername(name))[1]=(select auth.uid())::text
 and exists(
  select 1 from public.marketplace_listings l
  where l.id::text=(storage.foldername(name))[2]
   and l.seller_id=(select auth.uid())
   and l.status in ('draft','rejected','pending_review')
   and not exists(select 1 from public.marketplace_order_items oi where oi.listing_id=l.id)
 )
);