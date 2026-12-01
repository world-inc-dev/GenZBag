begin;
create table if not exists public.marketplace_categories (
 id uuid primary key default gen_random_uuid(),
 slug text not null unique check (slug ~ '^[a-z0-9-]{2,60}$'),
 name text not null check (char_length(btrim(name)) between 2 and 80),
 description text not null default '',
 listing_type text not null check (listing_type in ('physical','digital','service','learning','business')),
 commission_rate numeric(5,2) not null default 10 check (commission_rate >= 0 and commission_rate <= 30),
 is_active boolean not null default true, sort_order integer not null default 100,
 created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
create table if not exists public.marketplace_sellers (
 user_id uuid primary key references auth.users(id) on delete cascade,
 store_name text not null check (char_length(btrim(store_name)) between 2 and 80),
 store_description text not null default '' check (char_length(store_description) <= 1200),
 country_code text not null default 'UG' check (country_code ~ '^[A-Z]{2}$'),
 contact_email text, status text not null default 'pending_review' check (status in ('pending_review','approved','suspended','rejected')),
 reviewed_by uuid references auth.users(id), reviewed_at timestamptz, review_note text,
 created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
create table if not exists public.marketplace_listings (
 id uuid primary key default gen_random_uuid(),
 seller_id uuid not null references public.marketplace_sellers(user_id) on delete restrict,
 category_id uuid not null references public.marketplace_categories(id) on delete restrict,
 listing_type text not null check (listing_type in ('physical','digital','service','learning','business')),
 title text not null check (char_length(btrim(title)) between 3 and 140),
 description text not null check (char_length(btrim(description)) between 10 and 5000),
 price_amount bigint not null check (price_amount > 0),
 currency text not null default 'UGX' check (currency ~ '^[A-Z]{3}$'),
 stock_quantity integer check (stock_quantity is null or stock_quantity >= 0),
 delivery_type text not null check (delivery_type in ('shipping','download','service_delivery','collection','appointment')),
 digital_file_path text, cover_image_url text,
 status text not null default 'draft' check (status in ('draft','pending_review','approved','rejected','suspended','archived')),
 rejection_note text, is_featured boolean not null default false,
 approved_at timestamptz, approved_by uuid references auth.users(id),
 created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
 constraint marketplace_listing_type_matches_delivery check (
  (listing_type='physical' and delivery_type in ('shipping','collection')) or
  (listing_type in ('digital','learning') and delivery_type='download') or
  (listing_type in ('service','business') and delivery_type in ('service_delivery','appointment'))
 )
);
create table if not exists public.marketplace_listing_media (
 id uuid primary key default gen_random_uuid(),
 listing_id uuid not null references public.marketplace_listings(id) on delete cascade,
 seller_id uuid not null references auth.users(id) on delete cascade,
 media_url text not null check (media_url ~ '^https://'),
 alt_text text not null default '' check (char_length(alt_text) <= 180),
 sort_order integer not null default 0, created_at timestamptz not null default now()
);
create table if not exists public.marketplace_orders (
 id uuid primary key default gen_random_uuid(),
 customer_id uuid not null references auth.users(id) on delete restrict,
 order_number text not null unique, currency text not null check (currency ~ '^[A-Z]{3}$'),
 subtotal_amount bigint not null check (subtotal_amount >= 0),
 delivery_amount bigint not null default 0 check (delivery_amount >= 0),
 tax_amount bigint not null default 0 check (tax_amount >= 0),
 total_amount bigint not null check (total_amount > 0),
 status text not null default 'pending_payment' check (status in ('pending_payment','paid','processing','completed','cancelled','disputed','partially_refunded','refunded')),
 payment_status text not null default 'pending' check (payment_status in ('pending','verified','failed','partially_refunded','refunded')),
 shipping_details jsonb not null default '{}'::jsonb, idempotency_key text not null unique,
 created_at timestamptz not null default now(), updated_at timestamptz not null default now(), completed_at timestamptz
);
create table if not exists public.marketplace_order_items (
 id uuid primary key default gen_random_uuid(),
 order_id uuid not null references public.marketplace_orders(id) on delete restrict,
 listing_id uuid references public.marketplace_listings(id) on delete set null,
 seller_id uuid not null references public.marketplace_sellers(user_id) on delete restrict,
 title_snapshot text not null, listing_type text not null check (listing_type in ('physical','digital','service','learning','business')),
 quantity integer not null default 1 check (quantity > 0), unit_price bigint not null check (unit_price > 0),
 commission_rate numeric(5,2) not null check (commission_rate >= 0 and commission_rate <= 30),
 platform_fee bigint not null check (platform_fee >= 0), seller_net bigint not null check (seller_net >= 0),
 fulfilment_status text not null default 'not_started' check (fulfilment_status in ('not_started','processing','dispatched','delivered','submitted','accepted','disputed','cancelled','refunded')),
 fulfilment_details jsonb not null default '{}'::jsonb, created_at timestamptz not null default now()
);
create table if not exists public.marketplace_payments (
 id uuid primary key default gen_random_uuid(),
 order_id uuid not null references public.marketplace_orders(id) on delete restrict,
 customer_id uuid not null references auth.users(id) on delete restrict,
 provider text not null default 'OBPay', provider_reference text not null unique,
 expected_amount bigint not null check (expected_amount > 0), provider_fee bigint check (provider_fee is null or provider_fee >= 0),
 net_amount bigint check (net_amount is null or net_amount >= 0), currency text not null check (currency ~ '^[A-Z]{3}$'),
 status text not null default 'initiating' check (status in ('initiating','pending','verified','failed','refunded','disputed')),
 provider_transaction_id text unique, verified_at timestamptz,
 created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
create table if not exists public.marketplace_seller_ledger (
 id uuid primary key default gen_random_uuid(),
 seller_id uuid not null references public.marketplace_sellers(user_id) on delete restrict,
 order_item_id uuid references public.marketplace_order_items(id) on delete restrict,
 entry_type text not null check (entry_type in ('sale_credit','platform_commission','refund_debit','withdrawal_debit','payout_reversal','manual_adjustment','hold','release')),
 direction text not null check (direction in ('credit','debit')), amount bigint not null check (amount > 0),
 currency text not null check (currency ~ '^[A-Z]{3}$'), idempotency_key text not null unique,
 note text, created_at timestamptz not null default now()
);
create table if not exists public.marketplace_withdrawals (
 id uuid primary key default gen_random_uuid(),
 seller_id uuid not null references public.marketplace_sellers(user_id) on delete restrict,
 amount bigint not null check (amount > 0), currency text not null check (currency ~ '^[A-Z]{3}$'),
 payout_method text not null check (payout_method in ('mobile_money','bank')),
 payout_details jsonb not null default '{}'::jsonb,
 status text not null default 'pending' check (status in ('pending','under_review','approved','processing','paid','rejected','cancelled')),
 provider_reference text, admin_note text, reviewed_by uuid references auth.users(id), reviewed_at timestamptz, paid_at timestamptz,
 created_at timestamptz not null default now()
);
create index if not exists marketplace_listings_public_idx on public.marketplace_listings(status,category_id,created_at desc);
create index if not exists marketplace_listings_seller_idx on public.marketplace_listings(seller_id,created_at desc);
create index if not exists marketplace_orders_customer_idx on public.marketplace_orders(customer_id,created_at desc);
create index if not exists marketplace_order_items_seller_idx on public.marketplace_order_items(seller_id,fulfilment_status);
create index if not exists marketplace_payments_order_idx on public.marketplace_payments(order_id,status);
create index if not exists marketplace_seller_ledger_seller_idx on public.marketplace_seller_ledger(seller_id,created_at desc);
create index if not exists marketplace_withdrawals_seller_idx on public.marketplace_withdrawals(seller_id,created_at desc);
insert into public.marketplace_categories(slug,name,description,listing_type,commission_rate,sort_order) values
 ('fashion-accessories','Fashion & Accessories','Clothing, bags, shoes and accessories.','physical',8,10),
 ('electronics-home','Electronics & Home','Electronics, devices and household products.','physical',8,20),
 ('digital-products','Digital Products','Original downloadable designs, templates, guides and resources.','digital',12,30),
 ('creative-services','Creative & Digital Services','Design, writing, web development and media services.','service',10,40),
 ('learning-materials','Learning Materials','Original educational resources and study materials.','learning',10,50),
 ('business-services','Business Services','Branding, printing, promotion and business support services.','business',10,60)
on conflict(slug) do nothing;
alter table public.marketplace_categories enable row level security;
alter table public.marketplace_sellers enable row level security;
alter table public.marketplace_listings enable row level security;
alter table public.marketplace_listing_media enable row level security;
alter table public.marketplace_orders enable row level security;
alter table public.marketplace_order_items enable row level security;
alter table public.marketplace_payments enable row level security;
alter table public.marketplace_seller_ledger enable row level security;
alter table public.marketplace_withdrawals enable row level security;
drop policy if exists marketplace_categories_read on public.marketplace_categories;
create policy marketplace_categories_read on public.marketplace_categories for select to anon,authenticated using (is_active or coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin');
drop policy if exists marketplace_categories_admin on public.marketplace_categories;
create policy marketplace_categories_admin on public.marketplace_categories for all to authenticated using (coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin') with check (coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin');
drop policy if exists marketplace_sellers_read on public.marketplace_sellers;
create policy marketplace_sellers_read on public.marketplace_sellers for select to anon,authenticated using (status='approved' or user_id=(select auth.uid()) or coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin');
drop policy if exists marketplace_sellers_insert_self on public.marketplace_sellers;
create policy marketplace_sellers_insert_self on public.marketplace_sellers for insert to authenticated with check (user_id=(select auth.uid()) and status='pending_review');
drop policy if exists marketplace_sellers_admin on public.marketplace_sellers;
create policy marketplace_sellers_admin on public.marketplace_sellers for all to authenticated using (coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin') with check (coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin');
drop policy if exists marketplace_listings_read on public.marketplace_listings;
create policy marketplace_listings_read on public.marketplace_listings for select to anon,authenticated using (status='approved' or seller_id=(select auth.uid()) or coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin');
drop policy if exists marketplace_listings_insert_seller on public.marketplace_listings;
create policy marketplace_listings_insert_seller on public.marketplace_listings for insert to authenticated with check (seller_id=(select auth.uid()) and status in ('draft','pending_review') and exists(select 1 from public.marketplace_sellers s where s.user_id=(select auth.uid()) and s.status='approved'));
drop policy if exists marketplace_listings_update_seller on public.marketplace_listings;
create policy marketplace_listings_update_seller on public.marketplace_listings for update to authenticated using (seller_id=(select auth.uid()) and status in ('draft','rejected')) with check (seller_id=(select auth.uid()) and status in ('draft','pending_review','rejected'));
drop policy if exists marketplace_listings_admin on public.marketplace_listings;
create policy marketplace_listings_admin on public.marketplace_listings for all to authenticated using (coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin') with check (coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin');
drop policy if exists marketplace_media_read on public.marketplace_listing_media;
create policy marketplace_media_read on public.marketplace_listing_media for select to anon,authenticated using (exists(select 1 from public.marketplace_listings l where l.id=listing_id and (l.status='approved' or l.seller_id=(select auth.uid()))) or coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin');
drop policy if exists marketplace_media_insert_seller on public.marketplace_listing_media;
create policy marketplace_media_insert_seller on public.marketplace_listing_media for insert to authenticated with check (seller_id=(select auth.uid()) and exists(select 1 from public.marketplace_listings l where l.id=listing_id and l.seller_id=(select auth.uid()) and l.status in ('draft','pending_review','rejected')));
drop policy if exists marketplace_media_delete_seller on public.marketplace_listing_media;
create policy marketplace_media_delete_seller on public.marketplace_listing_media for delete to authenticated using (seller_id=(select auth.uid()));
drop policy if exists marketplace_media_admin on public.marketplace_listing_media;
create policy marketplace_media_admin on public.marketplace_listing_media for all to authenticated using (coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin') with check (coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin');
drop policy if exists marketplace_orders_read on public.marketplace_orders;
create policy marketplace_orders_read on public.marketplace_orders for select to authenticated using (customer_id=(select auth.uid()) or coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin');
drop policy if exists marketplace_orders_admin on public.marketplace_orders;
create policy marketplace_orders_admin on public.marketplace_orders for all to authenticated using (coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin') with check (coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin');
drop policy if exists marketplace_items_read on public.marketplace_order_items;
create policy marketplace_items_read on public.marketplace_order_items for select to authenticated using (seller_id=(select auth.uid()) or exists(select 1 from public.marketplace_orders o where o.id=order_id and o.customer_id=(select auth.uid())) or coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin');
drop policy if exists marketplace_items_admin on public.marketplace_order_items;
create policy marketplace_items_admin on public.marketplace_order_items for all to authenticated using (coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin') with check (coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin');
drop policy if exists marketplace_payments_read on public.marketplace_payments;
create policy marketplace_payments_read on public.marketplace_payments for select to authenticated using (customer_id=(select auth.uid()) or coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin');
drop policy if exists marketplace_payments_admin on public.marketplace_payments;
create policy marketplace_payments_admin on public.marketplace_payments for all to authenticated using (coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin') with check (coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin');
drop policy if exists marketplace_ledger_read on public.marketplace_seller_ledger;
create policy marketplace_ledger_read on public.marketplace_seller_ledger for select to authenticated using (seller_id=(select auth.uid()) or coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin');
drop policy if exists marketplace_ledger_admin on public.marketplace_seller_ledger;
create policy marketplace_ledger_admin on public.marketplace_seller_ledger for all to authenticated using (coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin') with check (coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin');
drop policy if exists marketplace_withdrawals_read on public.marketplace_withdrawals;
create policy marketplace_withdrawals_read on public.marketplace_withdrawals for select to authenticated using (seller_id=(select auth.uid()) or coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin');
drop policy if exists marketplace_withdrawals_admin on public.marketplace_withdrawals;
create policy marketplace_withdrawals_admin on public.marketplace_withdrawals for all to authenticated using (coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin') with check (coalesce((select auth.jwt())->'app_metadata'->>'role','')='admin');
grant select on public.marketplace_categories,public.marketplace_sellers,public.marketplace_listings,public.marketplace_listing_media to anon,authenticated;
grant insert on public.marketplace_sellers to authenticated;
grant insert,update,delete on public.marketplace_listings to authenticated;
grant insert,delete on public.marketplace_listing_media to authenticated;
grant select on public.marketplace_orders,public.marketplace_order_items,public.marketplace_payments,public.marketplace_seller_ledger,public.marketplace_withdrawals to authenticated;
grant usage,select on all sequences in schema public to authenticated;
commit;