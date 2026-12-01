insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values('marketplace-digital-files','marketplace-digital-files',false,26214400,
 array['application/pdf','application/epub+zip','application/zip','application/vnd.openxmlformats-officedocument.wordprocessingml.document','application/msword','application/vnd.openxmlformats-officedocument.presentationml.presentation','application/vnd.ms-powerpoint','application/vnd.openxmlformats-officedocument.spreadsheetml.sheet','image/png','image/jpeg'])
on conflict(id) do update set public=false,file_size_limit=26214400,allowed_mime_types=excluded.allowed_mime_types;

drop policy if exists marketplace_digital_seller_upload on storage.objects;
create policy marketplace_digital_seller_upload on storage.objects for insert to authenticated
with check (
 bucket_id='marketplace-digital-files'
 and (storage.foldername(name))[1]=(select auth.uid())::text
 and exists(select 1 from public.marketplace_listings l join public.marketplace_sellers s on s.user_id=l.seller_id
  where l.id::text=(storage.foldername(name))[2] and l.seller_id=(select auth.uid())
  and s.status='approved' and l.listing_type in ('digital','learning') and l.status='draft')
);
drop policy if exists marketplace_digital_seller_delete on storage.objects;
create policy marketplace_digital_seller_delete on storage.objects for delete to authenticated
using (
 bucket_id='marketplace-digital-files'
 and (storage.foldername(name))[1]=(select auth.uid())::text
 and exists(select 1 from public.marketplace_listings l
  where l.id::text=(storage.foldername(name))[2] and l.seller_id=(select auth.uid()))
);