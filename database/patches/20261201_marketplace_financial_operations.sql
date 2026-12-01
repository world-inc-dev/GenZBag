begin;

create table if not exists public.marketplace_country_settings (
  country_code text primary key,
  currency text not null,
  provider text not null,
  enabled boolean not null default false,
  provider_verified boolean not null default false,
  updated_at timestamptz not null default now(),
  updated_by uuid references auth.users(id),
  check (country_code ~ '^[A-Z]{2}$'),
  check (currency ~ '^[A-Z]{3}$')
);

insert into public.marketplace_country_settings(country_code, currency, provider)
values
  ('UG', 'UGX', 'obpay'),
  ('KE', 'KES', 'unconfigured'),
  ('TZ', 'TZS', 'unconfigured'),
  ('RW', 'RWF', 'unconfigured'),
  ('SS', 'SSP', 'unconfigured')
on conflict (country_code) do nothing;

create table if not exists public.marketplace_categories (
  category_key text primary key,
  display_name text not null,
  commission_bps integer not null,
  enabled boolean not null default false,
  updated_at timestamptz not null default now(),
  updated_by uuid references auth.users(id),
  check (category_key ~ '^[a-z0-9][a-z0-9_-]{1,39}$'),
  check (length(btrim(display_name)) between 2 and 80),
  check (commission_bps between 0 and 10000)
);

create table if not exists public.marketplace_sellers (
  user_id uuid primary key references auth.users(id) on delete cascade,
  business_name text not null,
  country_code text not null references public.marketplace_country_settings(country_code),
  payout_network text not null,
  payout_phone text not null,
  verification_status text not null default 'pending'
    check (verification_status in ('pending', 'verified', 'rejected', 'suspended')),
  verification_note text,
  reviewed_by uuid references auth.users(id),
  reviewed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (length(btrim(business_name)) between 2 and 120),
  check (payout_network in ('mtn', 'airtel')),
  check (length(regexp_replace(payout_phone, '[^0-9]', '', 'g')) between 9 and 12)
);

create table if not exists public.marketplace_products (
  id uuid primary key default gen_random_uuid(),
  seller_id uuid not null references public.marketplace_sellers(user_id),
  category_key text not null references public.marketplace_categories(category_key),
  product_type text not null check (product_type in ('physical', 'service', 'digital')),
  title text not null,
  description text not null,
  price numeric(14,2) not null,
  currency text not null,
  country_code text not null references public.marketplace_country_settings(country_code),
  digital_object_path text,
  status text not null default 'pending'
    check (status in ('pending', 'approved', 'rejected', 'suspended')),
  admin_note text,
  reviewed_by uuid references auth.users(id),
  reviewed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (length(btrim(title)) between 3 and 120),
  check (length(btrim(description)) between 10 and 5000),
  check (price > 0 and price = trunc(price)),
  check ((product_type = 'digital') or digital_object_path is null)
);

create table if not exists public.marketplace_orders (
  id uuid primary key default gen_random_uuid(),
  buyer_id uuid not null references auth.users(id),
  seller_id uuid not null references public.marketplace_sellers(user_id),
  product_id uuid not null references public.marketplace_products(id),
  product_title text not null,
  product_type text not null check (product_type in ('physical', 'service', 'digital')),
  fulfillment_details jsonb not null default '{}'::jsonb,
  country_code text not null references public.marketplace_country_settings(country_code),
  currency text not null,
  gross_amount numeric(14,2) not null,
  commission_bps integer not null,
  commission_amount numeric(14,2) not null,
  seller_net_amount numeric(14,2) not null,
  provider_fee numeric(14,2),
  transaction_reference text not null unique,
  provider_reference text,
  payment_status text not null default 'pending'
    check (payment_status in ('pending', 'confirmed', 'failed', 'disputed', 'refunded')),
  fulfillment_status text not null default 'awaiting_payment'
    check (fulfillment_status in ('awaiting_payment', 'awaiting_delivery', 'completed', 'disputed', 'refunded')),
  paid_at timestamptz,
  completed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (gross_amount > 0 and commission_amount >= 0 and seller_net_amount >= 0),
  check (jsonb_typeof(fulfillment_details) = 'object'),
  check (commission_amount + seller_net_amount = gross_amount)
);

create index if not exists marketplace_products_public_idx
  on public.marketplace_products(country_code, category_key, created_at desc)
  where status = 'approved';
create index if not exists marketplace_orders_buyer_idx
  on public.marketplace_orders(buyer_id, created_at desc);
create index if not exists marketplace_orders_seller_idx
  on public.marketplace_orders(seller_id, created_at desc);

create table if not exists public.marketplace_seller_ledger (
  id uuid primary key default gen_random_uuid(),
  seller_id uuid not null references public.marketplace_sellers(user_id),
  order_id uuid references public.marketplace_orders(id),
  payout_id uuid,
  entry_type text not null check (entry_type in ('sale_pending', 'release', 'payout_reserve', 'payout_reversal', 'refund_reversal')),
  bucket text not null check (bucket in ('pending', 'available', 'reserved')),
  direction text not null check (direction in ('credit', 'debit')),
  amount numeric(14,2) not null check (amount > 0),
  currency text not null,
  idempotency_key text not null unique,
  note text not null,
  created_at timestamptz not null default now()
);
create index if not exists marketplace_seller_ledger_balance_idx
  on public.marketplace_seller_ledger(seller_id, currency, bucket);

create table if not exists public.marketplace_platform_ledger (
  id uuid primary key default gen_random_uuid(),
  order_id uuid references public.marketplace_orders(id),
  entry_type text not null check (entry_type in ('gross_sale', 'seller_proceeds', 'provider_fee', 'refund')),
  direction text not null check (direction in ('credit', 'debit')),
  amount numeric(14,2) not null check (amount >= 0),
  currency text not null,
  external_reference text,
  idempotency_key text not null unique,
  details jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

create table if not exists public.marketplace_disputes (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.marketplace_orders(id),
  opened_by uuid not null references auth.users(id),
  reason text not null,
  was_completed boolean not null default false,
  status text not null default 'open' check (status in ('open', 'released', 'refunded', 'rejected')),
  resolution_note text,
  refund_reference text,
  refund_amount numeric(14,2),
  resolved_by uuid references auth.users(id),
  resolved_at timestamptz,
  created_at timestamptz not null default now(),
  check (length(btrim(reason)) between 10 and 2000)
);
create unique index if not exists marketplace_disputes_one_open_per_order_uidx
  on public.marketplace_disputes(order_id) where status = 'open';

create table if not exists public.marketplace_reviews (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null unique references public.marketplace_orders(id),
  product_id uuid not null references public.marketplace_products(id),
  buyer_id uuid not null references auth.users(id),
  rating smallint not null check (rating between 1 and 5),
  review_text text not null default '',
  created_at timestamptz not null default now(),
  check (length(review_text) <= 2000)
);

create table if not exists public.marketplace_payout_requests (
  id uuid primary key default gen_random_uuid(),
  seller_id uuid not null references public.marketplace_sellers(user_id),
  amount numeric(14,2) not null check (amount >= 10000),
  currency text not null,
  payout_network text not null check (payout_network in ('mtn', 'airtel')),
  payout_phone text not null,
  status text not null default 'pending' check (status in ('pending', 'approved', 'rejected', 'paid')),
  provider_reference text,
  admin_note text,
  reviewed_by uuid references auth.users(id),
  reviewed_at timestamptz,
  paid_at timestamptz,
  created_at timestamptz not null default now(),
  check (length(regexp_replace(payout_phone, '[^0-9]', '', 'g')) between 9 and 12),
  check ((status <> 'paid') or (provider_reference is not null and length(btrim(provider_reference)) >= 5))
);
create index if not exists marketplace_payout_requests_seller_idx
  on public.marketplace_payout_requests(seller_id, created_at desc);
create unique index if not exists marketplace_payout_provider_reference_uidx
  on public.marketplace_payout_requests(provider_reference)
  where provider_reference is not null;

alter table public.marketplace_seller_ledger
  add constraint marketplace_seller_ledger_payout_fk
  foreign key (payout_id) references public.marketplace_payout_requests(id);

create table if not exists public.marketplace_payment_events (
  id uuid primary key default gen_random_uuid(),
  order_id uuid references public.marketplace_orders(id),
  transaction_reference text not null,
  event text not null,
  payload_sha256 text not null check (payload_sha256 ~ '^[0-9a-f]{64}$'),
  outcome text not null,
  created_at timestamptz not null default now(),
  unique(transaction_reference, payload_sha256)
);

create table if not exists public.marketplace_audit_logs (
  id uuid primary key default gen_random_uuid(),
  actor_id uuid references auth.users(id),
  action text not null,
  target_type text not null,
  target_id uuid,
  details jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

alter table public.marketplace_country_settings enable row level security;
alter table public.marketplace_categories enable row level security;
alter table public.marketplace_sellers enable row level security;
alter table public.marketplace_products enable row level security;
alter table public.marketplace_orders enable row level security;
alter table public.marketplace_seller_ledger enable row level security;
alter table public.marketplace_platform_ledger enable row level security;
alter table public.marketplace_disputes enable row level security;
alter table public.marketplace_reviews enable row level security;
alter table public.marketplace_payout_requests enable row level security;
alter table public.marketplace_payment_events enable row level security;
alter table public.marketplace_audit_logs enable row level security;

revoke all on public.marketplace_country_settings, public.marketplace_categories,
  public.marketplace_sellers, public.marketplace_products, public.marketplace_orders,
  public.marketplace_seller_ledger, public.marketplace_platform_ledger,
  public.marketplace_disputes, public.marketplace_reviews,
  public.marketplace_payout_requests, public.marketplace_payment_events,
  public.marketplace_audit_logs from anon, authenticated;

grant select on public.marketplace_country_settings, public.marketplace_categories,
  public.marketplace_products, public.marketplace_sellers,
  public.marketplace_orders, public.marketplace_disputes,
  public.marketplace_reviews, public.marketplace_payout_requests,
  public.marketplace_seller_ledger to authenticated;

create policy marketplace_country_public_read on public.marketplace_country_settings
  for select to authenticated using (enabled);
create policy marketplace_categories_public_read on public.marketplace_categories
  for select to authenticated using (enabled);
create policy marketplace_sellers_owner_admin_read on public.marketplace_sellers
  for select to authenticated using (user_id = auth.uid() or auth.jwt()->'app_metadata'->>'role' = 'admin');
create policy marketplace_products_public_read on public.marketplace_products
  for select to authenticated using (
    status = 'approved' or seller_id = auth.uid() or auth.jwt()->'app_metadata'->>'role' = 'admin'
  );
create policy marketplace_orders_participant_read on public.marketplace_orders
  for select to authenticated using (
    buyer_id = auth.uid() or seller_id = auth.uid() or auth.jwt()->'app_metadata'->>'role' = 'admin'
  );
create policy marketplace_seller_ledger_owner_read on public.marketplace_seller_ledger
  for select to authenticated using (
    seller_id = auth.uid() or auth.jwt()->'app_metadata'->>'role' = 'admin'
  );
create policy marketplace_disputes_participant_read on public.marketplace_disputes
  for select to authenticated using (
    exists (
      select 1 from public.marketplace_orders o
      where o.id = order_id and (o.buyer_id = auth.uid() or o.seller_id = auth.uid())
    ) or auth.jwt()->'app_metadata'->>'role' = 'admin'
  );
create policy marketplace_reviews_owner_read on public.marketplace_reviews
  for select to authenticated using (
    buyer_id = auth.uid() or auth.jwt()->'app_metadata'->>'role' = 'admin'
  );
create policy marketplace_payout_requests_owner_admin_read on public.marketplace_payout_requests
  for select to authenticated using (
    seller_id = auth.uid() or auth.jwt()->'app_metadata'->>'role' = 'admin'
  );

insert into storage.buckets(id, name, public, file_size_limit, allowed_mime_types)
values ('marketplace-digital-products', 'marketplace-digital-products', false, 52428800, null)
on conflict (id) do update set public = false,
  file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

create policy marketplace_seller_upload_digital_product on storage.objects
  for insert to authenticated with check (
    bucket_id = 'marketplace-digital-products'
    and (storage.foldername(name))[1] = auth.uid()::text
    and exists (
      select 1 from public.marketplace_products p
      join public.marketplace_sellers s on s.user_id = p.seller_id
      where p.id::text = (storage.foldername(name))[2]
        and p.seller_id = auth.uid()
        and p.product_type = 'digital'
        and p.status in ('pending', 'approved')
        and s.verification_status = 'verified'
    )
  );

create or replace function public.marketplace_apply_as_seller(
  p_business_name text,
  p_country_code text,
  p_payout_network text,
  p_payout_phone text
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_user uuid := auth.uid();
  v_status text;
begin
  if v_user is null then raise exception 'Sign in is required.' using errcode = '42501'; end if;
  if not public.current_user_is_activated() then raise exception 'Account activation is required before selling.'; end if;
  if p_country_code <> 'UG' or p_payout_network not in ('mtn', 'airtel')
     or length(btrim(coalesce(p_business_name, ''))) not between 2 and 120
     or length(regexp_replace(coalesce(p_payout_phone, ''), '[^0-9]', '', 'g')) not between 9 and 12 then
    raise exception 'Enter valid Uganda seller and mobile-money details.';
  end if;
  insert into public.marketplace_sellers(user_id, business_name, country_code, payout_network, payout_phone)
  values(v_user, btrim(p_business_name), p_country_code, p_payout_network, btrim(p_payout_phone))
  on conflict (user_id) do update
    set business_name = excluded.business_name,
        country_code = excluded.country_code,
        payout_network = excluded.payout_network,
        payout_phone = excluded.payout_phone,
        verification_status = case
          when public.marketplace_sellers.verification_status = 'suspended' then 'suspended'
          when public.marketplace_sellers.business_name = excluded.business_name
            and public.marketplace_sellers.country_code = excluded.country_code
            and public.marketplace_sellers.payout_network = excluded.payout_network
            and public.marketplace_sellers.payout_phone = excluded.payout_phone
            then public.marketplace_sellers.verification_status
          else 'pending'
        end,
        updated_at = now()
  returning verification_status into v_status;
  insert into public.marketplace_audit_logs(actor_id, action, target_type, target_id, details)
  values(v_user, 'seller_application_submitted', 'seller', v_user,
    jsonb_build_object('country_code', p_country_code));
  return jsonb_build_object('success', true, 'verification_status', v_status);
end;
$function$;
revoke all on function public.marketplace_apply_as_seller(text, text, text, text) from public, anon;
grant execute on function public.marketplace_apply_as_seller(text, text, text, text) to authenticated;

create or replace function public.marketplace_submit_product(
  p_category_key text,
  p_product_type text,
  p_title text,
  p_description text,
  p_price numeric
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_user uuid := auth.uid();
  v_product uuid;
begin
  if v_user is null then raise exception 'Sign in is required.' using errcode = '42501'; end if;
  if not public.current_user_is_activated() then raise exception 'Account activation is required before selling.'; end if;
  if p_product_type not in ('physical', 'service', 'digital')
     or p_price is null or p_price <= 0 or p_price <> trunc(p_price)
     or length(btrim(coalesce(p_title, ''))) not between 3 and 120
     or length(btrim(coalesce(p_description, ''))) not between 10 and 5000 then
    raise exception 'Enter valid product details and a whole-UGX price.';
  end if;
  if not exists (
    select 1 from public.marketplace_sellers s
    join public.marketplace_country_settings c on c.country_code = s.country_code and c.enabled
    join public.marketplace_categories mc on mc.category_key = p_category_key and mc.enabled
    where s.user_id = v_user and s.verification_status = 'verified' and c.currency = 'UGX'
  ) then raise exception 'Verified Uganda seller status and an enabled marketplace category are required.'; end if;

  insert into public.marketplace_products(
    seller_id, category_key, product_type, title, description, price, currency, country_code
  ) values (v_user, p_category_key, p_product_type, btrim(p_title), btrim(p_description), p_price, 'UGX', 'UG')
  returning id into v_product;
  insert into public.marketplace_audit_logs(actor_id, action, target_type, target_id)
  values(v_user, 'product_submitted', 'product', v_product);
  return jsonb_build_object('success', true, 'product_id', v_product, 'status', 'pending');
end;
$function$;
revoke all on function public.marketplace_submit_product(text, text, text, text, numeric) from public, anon;
grant execute on function public.marketplace_submit_product(text, text, text, text, numeric) to authenticated;

create or replace function public.marketplace_attach_digital_product(p_product_id uuid, p_object_path text)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
begin
  if auth.uid() is null then raise exception 'Sign in is required.' using errcode = '42501'; end if;
  if p_object_path is null or p_object_path !~ (
    '^' || auth.uid()::text || '/' || p_product_id::text || '/[A-Za-z0-9._-]{1,120}$'
  ) then raise exception 'Digital product path is invalid.'; end if;
  update public.marketplace_products
     set digital_object_path = p_object_path, updated_at = now()
   where id = p_product_id and seller_id = auth.uid()
     and product_type = 'digital' and status in ('pending', 'approved');
  if not found then raise exception 'Digital product listing not found or unavailable.'; end if;
  insert into public.marketplace_audit_logs(actor_id, action, target_type, target_id)
  values(auth.uid(), 'digital_asset_attached', 'product', p_product_id);
  return jsonb_build_object('success', true, 'product_id', p_product_id);
end;
$function$;
revoke all on function public.marketplace_attach_digital_product(uuid, text) from public, anon;
grant execute on function public.marketplace_attach_digital_product(uuid, text) to authenticated;

create or replace function public.marketplace_create_order_intent(
  p_product_id uuid,
  p_fulfillment_details jsonb default '{}'::jsonb
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_buyer uuid := auth.uid();
  v_product public.marketplace_products%rowtype;
  v_rate integer;
  v_order public.marketplace_orders%rowtype;
  v_commission numeric(14,2);
  v_reference text;
  v_fulfillment_details jsonb := '{}'::jsonb;
begin
  if v_buyer is null then raise exception 'Sign in to purchase.' using errcode = '42501'; end if;
  if not public.current_user_is_activated() then raise exception 'Account activation is required before purchasing.'; end if;
  if jsonb_typeof(coalesce(p_fulfillment_details, '{}'::jsonb)) <> 'object' then
    raise exception 'Order delivery details must be an object.';
  end if;
  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_buyer::text || ':' || p_product_id::text, 73)
  );
  select * into v_product from public.marketplace_products
   where id = p_product_id and status = 'approved' for share;
  if not found then raise exception 'This product is not available.'; end if;
  if not exists (
    select 1 from public.marketplace_sellers
     where user_id = v_product.seller_id and verification_status = 'verified'
  ) then raise exception 'This seller is not currently approved to trade.'; end if;
  if v_product.seller_id = v_buyer then raise exception 'You cannot purchase your own product.'; end if;
  if v_product.product_type = 'physical' and (
    length(btrim(coalesce(p_fulfillment_details->>'address', ''))) not between 10 and 500
    or length(regexp_replace(coalesce(p_fulfillment_details->>'recipient_phone', ''), '[^0-9]', '', 'g')) not between 9 and 12
  ) then raise exception 'Enter a delivery address and recipient phone number for this physical product.'; end if;
  if v_product.product_type = 'physical' then
    v_fulfillment_details := jsonb_build_object(
      'address', btrim(p_fulfillment_details->>'address'),
      'recipient_phone', regexp_replace(p_fulfillment_details->>'recipient_phone', '[^0-9]', '', 'g')
    );
  end if;
  if v_product.country_code <> 'UG' or v_product.currency <> 'UGX' then
    raise exception 'Checkout is only available for verified Uganda UGX transactions.';
  end if;
  if not exists (
    select 1 from public.marketplace_country_settings
    where country_code = v_product.country_code and currency = v_product.currency
      and provider = 'obpay' and enabled and provider_verified
  ) then raise exception 'Uganda marketplace checkout is not enabled for live payments.'; end if;
  select commission_bps into v_rate from public.marketplace_categories
   where category_key = v_product.category_key and enabled;
  if v_rate is null then raise exception 'Marketplace commission is not configured for this category.'; end if;

  select * into v_order from public.marketplace_orders
   where buyer_id = v_buyer and product_id = p_product_id and payment_status = 'pending'
   order by created_at desc limit 1 for update;
  if found then
    return jsonb_build_object('success', true, 'existing', true, 'order_id', v_order.id,
      'reference', v_order.transaction_reference, 'amount', v_order.gross_amount,
      'currency', v_order.currency, 'status', v_order.payment_status);
  end if;

  v_commission := round(v_product.price * v_rate / 10000, 0);
  v_reference := 'GB-MP-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 24));
  insert into public.marketplace_orders(
    buyer_id, seller_id, product_id, product_title, product_type, fulfillment_details, country_code, currency, gross_amount,
    commission_bps, commission_amount, seller_net_amount, transaction_reference
  ) values (
    v_buyer, v_product.seller_id, v_product.id, v_product.title, v_product.product_type,
    v_fulfillment_details, v_product.country_code, v_product.currency,
    v_product.price, v_rate, v_commission, v_product.price - v_commission, v_reference
  ) returning * into v_order;
  insert into public.marketplace_audit_logs(actor_id, action, target_type, target_id, details)
  values(v_buyer, 'order_created', 'order', v_order.id,
    jsonb_build_object('gross_amount', v_order.gross_amount, 'currency', v_order.currency));
  return jsonb_build_object('success', true, 'existing', false, 'order_id', v_order.id,
    'reference', v_order.transaction_reference, 'amount', v_order.gross_amount,
    'currency', v_order.currency, 'status', v_order.payment_status);
end;
$function$;
revoke all on function public.marketplace_create_order_intent(uuid, jsonb) from public, anon;
grant execute on function public.marketplace_create_order_intent(uuid, jsonb) to authenticated;

create or replace function public.process_marketplace_payment_status(
  p_reference text,
  p_status text,
  p_amount numeric,
  p_provider_fee numeric,
  p_currency text,
  p_provider_reference text,
  p_payload_sha256 text,
  p_event text
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_order public.marketplace_orders%rowtype;
  v_status text := lower(btrim(coalesce(p_status, '')));
  v_currency text := upper(btrim(coalesce(p_currency, '')));
  v_outcome text;
begin
  if coalesce(auth.role(), '') <> 'service_role' then
    raise exception 'Trusted payment service authorization required.' using errcode = '42501';
  end if;
  if v_status not in ('success', 'failed') or p_amount is null or p_amount <= 0
     or v_currency <> 'UGX' or coalesce(p_payload_sha256, '') !~ '^[0-9a-f]{64}$'
     or coalesce(p_event, '') not in ('collection.success', 'collection.failed', 'status.check') then
    raise exception 'Invalid marketplace payment status.';
  end if;
  select * into v_order from public.marketplace_orders
   where transaction_reference = btrim(coalesce(p_reference, '')) for update;
  if not found then return jsonb_build_object('success', true, 'outcome', 'unmatched_reference'); end if;
  insert into public.marketplace_payment_events(order_id, transaction_reference, event, payload_sha256, outcome)
  values(v_order.id, v_order.transaction_reference, p_event, p_payload_sha256, 'received')
  on conflict(transaction_reference, payload_sha256) do nothing;

  if v_order.payment_status = 'confirmed' then
    v_outcome := 'duplicate_confirmed';
  elsif v_order.payment_status in ('failed', 'refunded', 'disputed') then
    v_outcome := 'terminal_order';
  elsif p_amount <> v_order.gross_amount or v_currency <> v_order.currency then
    v_outcome := 'amount_or_currency_mismatch';
  elsif v_status = 'failed' then
    update public.marketplace_orders set payment_status = 'failed', updated_at = now()
     where id = v_order.id;
    v_outcome := 'payment_failed';
  elsif p_provider_fee is null or p_provider_fee < 0 or p_provider_fee > p_amount then
    v_outcome := 'provider_fee_unverified';
  else
    update public.marketplace_orders
       set payment_status = 'confirmed', fulfillment_status = 'awaiting_delivery',
           provider_fee = p_provider_fee, provider_reference = p_provider_reference,
           paid_at = now(), updated_at = now()
     where id = v_order.id;
    if v_order.seller_net_amount > 0 then
      insert into public.marketplace_seller_ledger(
        seller_id, order_id, entry_type, bucket, direction, amount, currency, idempotency_key, note
      ) values (
        v_order.seller_id, v_order.id, 'sale_pending', 'pending', 'credit',
        v_order.seller_net_amount, v_order.currency, 'marketplace-sale-pending:' || v_order.id::text,
        'Seller proceeds held pending delivery confirmation or dispute resolution.'
      ) on conflict(idempotency_key) do nothing;
    end if;
    insert into public.marketplace_platform_ledger(order_id, entry_type, direction, amount, currency, external_reference, idempotency_key, details)
    values
      (v_order.id, 'gross_sale', 'credit', v_order.gross_amount, v_order.currency, p_provider_reference,
       'marketplace-gross:' || v_order.id::text, jsonb_build_object('provider_fee_absorbed_by_platform', true)),
      (v_order.id, 'seller_proceeds', 'debit', v_order.seller_net_amount, v_order.currency, null,
       'marketplace-seller-proceeds:' || v_order.id::text, jsonb_build_object('commission_bps', v_order.commission_bps)),
      (v_order.id, 'provider_fee', 'debit', p_provider_fee, v_order.currency, p_provider_reference,
       'marketplace-provider-fee:' || v_order.id::text, '{}'::jsonb)
    on conflict(idempotency_key) do nothing;
    v_outcome := 'payment_confirmed_held';
  end if;
  update public.marketplace_payment_events set outcome = v_outcome
   where transaction_reference = v_order.transaction_reference and payload_sha256 = p_payload_sha256;
  return jsonb_build_object('success', true, 'order_id', v_order.id, 'outcome', v_outcome);
end;
$function$;
revoke all on function public.process_marketplace_payment_status(text, text, numeric, numeric, text, text, text, text)
  from public, anon, authenticated;
grant execute on function public.process_marketplace_payment_status(text, text, numeric, numeric, text, text, text, text)
  to service_role;

create or replace function public.record_marketplace_collection_rejection(
  p_reference text,
  p_http_status integer,
  p_payload_sha256 text
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_order public.marketplace_orders%rowtype;
  v_outcome text;
begin
  if coalesce(auth.role(), '') <> 'service_role' then
    raise exception 'Trusted payment service authorization required.' using errcode = '42501';
  end if;
  if p_http_status is null or p_http_status not between 400 and 499
     or p_http_status in (408, 409, 425, 429)
     or coalesce(p_payload_sha256, '') !~ '^[0-9a-f]{64}$' then
    raise exception 'Invalid definitive marketplace collection rejection.';
  end if;
  select * into v_order from public.marketplace_orders
   where transaction_reference = btrim(coalesce(p_reference, '')) for update;
  if not found then return jsonb_build_object('success', true, 'outcome', 'unmatched_reference'); end if;
  if v_order.payment_status = 'pending' then
    update public.marketplace_orders set payment_status = 'failed', updated_at = now()
     where id = v_order.id;
    v_outcome := 'provider_rejected';
  else
    v_outcome := 'order_not_pending';
  end if;
  insert into public.marketplace_payment_events(order_id, transaction_reference, event, payload_sha256, outcome)
  values(v_order.id, v_order.transaction_reference, 'collection.rejected', p_payload_sha256, v_outcome)
  on conflict(transaction_reference, payload_sha256) do nothing;
  return jsonb_build_object('success', true, 'order_id', v_order.id, 'outcome', v_outcome);
end;
$function$;
revoke all on function public.record_marketplace_collection_rejection(text, integer, text)
  from public, anon, authenticated;
grant execute on function public.record_marketplace_collection_rejection(text, integer, text)
  to service_role;

create or replace function public.marketplace_confirm_delivery(p_order_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_order public.marketplace_orders%rowtype;
begin
  if auth.uid() is null then raise exception 'Sign in is required.' using errcode = '42501'; end if;
  select * into v_order from public.marketplace_orders
   where id = p_order_id and buyer_id = auth.uid() for update;
  if not found then raise exception 'Order not found.'; end if;
  if v_order.fulfillment_status <> 'awaiting_delivery' or v_order.payment_status <> 'confirmed' then
    raise exception 'Only a paid order awaiting delivery can be completed.';
  end if;
  update public.marketplace_orders set fulfillment_status = 'completed', completed_at = now(), updated_at = now()
   where id = v_order.id;
  if v_order.seller_net_amount > 0 then
    insert into public.marketplace_seller_ledger(
      seller_id, order_id, entry_type, bucket, direction, amount, currency, idempotency_key, note
    ) values
      (v_order.seller_id, v_order.id, 'release', 'pending', 'debit', v_order.seller_net_amount,
       v_order.currency, 'marketplace-release-pending:' || v_order.id::text, 'Pending seller earnings released after buyer confirmation.'),
      (v_order.seller_id, v_order.id, 'release', 'available', 'credit', v_order.seller_net_amount,
       v_order.currency, 'marketplace-release-available:' || v_order.id::text, 'Cleared seller earnings after buyer confirmation.')
    on conflict(idempotency_key) do nothing;
  end if;
  insert into public.marketplace_audit_logs(actor_id, action, target_type, target_id)
  values(auth.uid(), 'delivery_confirmed', 'order', v_order.id);
  return jsonb_build_object('success', true, 'status', 'completed', 'seller_net_amount', v_order.seller_net_amount);
end;
$function$;
revoke all on function public.marketplace_confirm_delivery(uuid) from public, anon;
grant execute on function public.marketplace_confirm_delivery(uuid) to authenticated;

create or replace function public.marketplace_open_dispute(p_order_id uuid, p_reason text)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_order public.marketplace_orders%rowtype;
  v_dispute uuid;
begin
  if auth.uid() is null then raise exception 'Sign in is required.' using errcode = '42501'; end if;
  if length(btrim(coalesce(p_reason, ''))) not between 10 and 2000 then raise exception 'Describe the issue in 10 to 2,000 characters.'; end if;
  select * into v_order from public.marketplace_orders where id = p_order_id for update;
  if not found or auth.uid() not in (v_order.buyer_id, v_order.seller_id) then raise exception 'Order not found.'; end if;
  if v_order.payment_status <> 'confirmed' or v_order.fulfillment_status not in ('awaiting_delivery', 'completed') then
    raise exception 'This order is not eligible for a dispute.';
  end if;
  insert into public.marketplace_disputes(order_id, opened_by, reason, was_completed)
  values(v_order.id, auth.uid(), btrim(p_reason), v_order.fulfillment_status = 'completed')
  returning id into v_dispute;
  update public.marketplace_orders set payment_status = 'disputed', fulfillment_status = 'disputed', updated_at = now()
   where id = v_order.id;
  insert into public.marketplace_audit_logs(actor_id, action, target_type, target_id)
  values(auth.uid(), 'dispute_opened', 'order', v_order.id);
  return jsonb_build_object('success', true, 'dispute_id', v_dispute, 'status', 'open');
end;
$function$;
revoke all on function public.marketplace_open_dispute(uuid, text) from public, anon;
grant execute on function public.marketplace_open_dispute(uuid, text) to authenticated;

create or replace function public.marketplace_submit_review(p_order_id uuid, p_rating smallint, p_review text)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_order public.marketplace_orders%rowtype;
  v_review uuid;
begin
  if auth.uid() is null then raise exception 'Sign in is required.' using errcode = '42501'; end if;
  if p_rating not between 1 and 5 or length(coalesce(p_review, '')) > 2000 then raise exception 'Enter a rating from 1 to 5 and a review under 2,000 characters.'; end if;
  select * into v_order from public.marketplace_orders
   where id = p_order_id and buyer_id = auth.uid() and payment_status = 'confirmed'
     and fulfillment_status = 'completed';
  if not found then raise exception 'A review is available only after a completed purchase.'; end if;
  insert into public.marketplace_reviews(order_id, product_id, buyer_id, rating, review_text)
  values(v_order.id, v_order.product_id, auth.uid(), p_rating, btrim(coalesce(p_review, '')))
  returning id into v_review;
  insert into public.marketplace_audit_logs(actor_id, action, target_type, target_id)
  values(auth.uid(), 'review_submitted', 'review', v_review);
  return jsonb_build_object('success', true, 'review_id', v_review);
end;
$function$;
revoke all on function public.marketplace_submit_review(uuid, smallint, text) from public, anon;
grant execute on function public.marketplace_submit_review(uuid, smallint, text) to authenticated;

create or replace function public.marketplace_get_review_summaries(p_product_ids uuid[])
returns table(product_id uuid, average_rating numeric, review_count bigint)
language sql
security definer
set search_path to ''
as $function$
  select r.product_id, round(avg(r.rating)::numeric, 2), count(*)
    from public.marketplace_reviews r
    join public.marketplace_products p on p.id = r.product_id and p.status = 'approved'
   where auth.uid() is not null
     and cardinality(coalesce(p_product_ids, array[]::uuid[])) <= 100
     and r.product_id = any(coalesce(p_product_ids, array[]::uuid[]))
   group by r.product_id;
$function$;
revoke all on function public.marketplace_get_review_summaries(uuid[]) from public, anon;
grant execute on function public.marketplace_get_review_summaries(uuid[]) to authenticated;

create or replace function public.marketplace_get_product_reviews(p_product_id uuid)
returns table(rating smallint, review_text text, created_at timestamptz)
language sql
security definer
set search_path to ''
as $function$
  select r.rating, r.review_text, r.created_at
    from public.marketplace_reviews r
    join public.marketplace_products p on p.id = r.product_id and p.status = 'approved'
   where auth.uid() is not null and r.product_id = p_product_id
   order by r.created_at desc
   limit 20;
$function$;
revoke all on function public.marketplace_get_product_reviews(uuid) from public, anon;
grant execute on function public.marketplace_get_product_reviews(uuid) to authenticated;

create or replace function public.marketplace_request_payout()
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_user uuid := auth.uid();
  v_seller public.marketplace_sellers%rowtype;
  v_balance numeric(14,2);
  v_amount numeric(14,2);
  v_id uuid;
begin
  if v_user is null then raise exception 'Sign in is required.' using errcode = '42501'; end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_user::text, 71));
  select * into v_seller from public.marketplace_sellers
   where user_id = v_user and verification_status = 'verified' for update;
  if not found then raise exception 'A verified marketplace seller account is required.'; end if;
  if not exists (
    select 1 from public.marketplace_country_settings
     where country_code = v_seller.country_code and currency = 'UGX' and provider_verified
  ) then raise exception 'Seller payouts are not verified for this country and currency.'; end if;
  if exists (select 1 from public.marketplace_payout_requests
    where seller_id = v_user and status in ('pending', 'approved')) then
    raise exception 'You already have a payout request under review.';
  end if;
  select coalesce(sum(case when direction = 'credit' then amount else -amount end), 0)
    into v_balance from public.marketplace_seller_ledger
   where seller_id = v_user and currency = 'UGX' and bucket = 'available';
  if v_balance < 10000 then raise exception 'Minimum marketplace payout is UGX 10,000.'; end if;
  v_amount := trunc(v_balance);
  insert into public.marketplace_payout_requests(seller_id, amount, currency, payout_network, payout_phone)
  values(v_user, v_amount, 'UGX', v_seller.payout_network, v_seller.payout_phone)
  returning id into v_id;
  insert into public.marketplace_seller_ledger(
    seller_id, payout_id, entry_type, bucket, direction, amount, currency, idempotency_key, note
  ) values(v_user, v_id, 'payout_reserve', 'available', 'debit', v_amount, 'UGX',
    'marketplace-payout-reserve:' || v_id::text, 'Marketplace payout amount reserved for manual admin review.');
  insert into public.marketplace_audit_logs(actor_id, action, target_type, target_id)
  values(v_user, 'payout_requested', 'payout', v_id);
  return jsonb_build_object('success', true, 'payout_id', v_id, 'amount', v_amount, 'currency', 'UGX', 'status', 'pending');
end;
$function$;
revoke all on function public.marketplace_request_payout() from public, anon;
grant execute on function public.marketplace_request_payout() to authenticated;

create or replace function public.admin_marketplace_review(
  p_action text,
  p_target_id uuid,
  p_decision text,
  p_note text,
  p_external_reference text default null,
  p_refund_amount numeric default null,
  p_admin_id uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_admin uuid := coalesce(auth.uid(), p_admin_id);
  v_product public.marketplace_products%rowtype;
  v_seller public.marketplace_sellers%rowtype;
  v_order public.marketplace_orders%rowtype;
  v_dispute public.marketplace_disputes%rowtype;
  v_payout public.marketplace_payout_requests%rowtype;
  v_decision text := lower(btrim(coalesce(p_decision, '')));
  v_note text := btrim(coalesce(p_note, ''));
begin
  if (coalesce(auth.role(), '') <> 'service_role'
      and coalesce(auth.jwt()->'app_metadata'->>'role', '') <> 'admin')
     or v_admin is null then
    raise exception 'Administrator authorization required.' using errcode = '42501';
  end if;
  if length(v_note) < 5 or length(v_note) > 500 then raise exception 'Provide an administrator note from 5 to 500 characters.'; end if;

  if p_action = 'seller' then
    if v_decision not in ('verified', 'rejected', 'suspended') then raise exception 'Invalid seller decision.'; end if;
    update public.marketplace_sellers set verification_status = v_decision,
      verification_note = v_note, reviewed_by = v_admin, reviewed_at = now(), updated_at = now()
     where user_id = p_target_id returning * into v_seller;
    if not found then raise exception 'Seller application not found.'; end if;
    insert into public.marketplace_audit_logs(actor_id, action, target_type, target_id, details)
    values(v_admin, 'seller_' || v_decision, 'seller', p_target_id, jsonb_build_object('note', v_note));
  elsif p_action = 'product' then
    if v_decision not in ('approved', 'rejected', 'suspended') then raise exception 'Invalid product decision.'; end if;
    if v_decision = 'approved' and exists (
      select 1 from public.marketplace_products
       where id = p_target_id and product_type = 'digital' and digital_object_path is null
    ) then raise exception 'A digital product cannot be approved before its protected download file is attached.'; end if;
    if v_decision = 'approved' and not exists (
      select 1 from public.marketplace_products p
      join public.marketplace_sellers s on s.user_id = p.seller_id
      join public.marketplace_categories c on c.category_key = p.category_key and c.enabled
      where p.id = p_target_id and s.verification_status = 'verified'
    ) then raise exception 'Only verified sellers and enabled categories can publish listings.'; end if;
    update public.marketplace_products set status = v_decision,
      admin_note = case when v_decision = 'approved' then null else v_note end,
      reviewed_by = v_admin, reviewed_at = now(), updated_at = now()
     where id = p_target_id and status in ('pending', 'approved') returning * into v_product;
    if not found then raise exception 'Product not found or no longer reviewable.'; end if;
    insert into public.marketplace_audit_logs(actor_id, action, target_type, target_id, details)
    values(v_admin, 'product_' || v_decision, 'product', p_target_id, jsonb_build_object('note', v_note));
  elsif p_action = 'payout' then
    select * into v_payout from public.marketplace_payout_requests where id = p_target_id for update;
    if not found or v_payout.status not in ('pending', 'approved') then raise exception 'Payout request not found or already finalized.'; end if;
    if v_decision = 'rejected' then
      if v_payout.status = 'paid' then raise exception 'A paid payout cannot be rejected.'; end if;
      update public.marketplace_payout_requests set status = 'rejected', admin_note = v_note,
        reviewed_by = v_admin, reviewed_at = now() where id = v_payout.id;
      insert into public.marketplace_seller_ledger(
        seller_id, payout_id, entry_type, bucket, direction, amount, currency, idempotency_key, note
      ) values(v_payout.seller_id, v_payout.id, 'payout_reversal', 'available', 'credit',
        v_payout.amount, v_payout.currency, 'marketplace-payout-reversal:' || v_payout.id::text,
        'Reserved marketplace payout funds returned after rejection.');
    elsif v_decision = 'approved' and v_payout.status = 'pending' then
      update public.marketplace_payout_requests set status = 'approved', admin_note = v_note,
        reviewed_by = v_admin, reviewed_at = now() where id = v_payout.id;
    elsif v_decision = 'paid' and v_payout.status = 'approved' then
      if length(btrim(coalesce(p_external_reference, ''))) < 5 or length(p_external_reference) > 120 then
        raise exception 'Enter the actual external transfer reference before recording payment.';
      end if;
      update public.marketplace_payout_requests set status = 'paid', provider_reference = btrim(p_external_reference),
        admin_note = v_note, reviewed_by = v_admin, reviewed_at = now(), paid_at = now()
       where id = v_payout.id;
    else raise exception 'Invalid payout state transition.'; end if;
    insert into public.marketplace_audit_logs(actor_id, action, target_type, target_id, details)
    values(v_admin, 'payout_' || v_decision, 'payout', v_payout.id,
      jsonb_build_object('amount', v_payout.amount, 'currency', v_payout.currency,
        'provider_reference', case when v_decision = 'paid' then p_external_reference else null end, 'note', v_note));
  elsif p_action = 'dispute' then
    select * into v_dispute from public.marketplace_disputes where id = p_target_id and status = 'open' for update;
    if not found then raise exception 'Open dispute not found.'; end if;
    select * into v_order from public.marketplace_orders where id = v_dispute.order_id for update;
    if v_decision = 'release' then
      update public.marketplace_disputes set status = 'released', resolution_note = v_note,
        resolved_by = v_admin, resolved_at = now() where id = v_dispute.id;
      update public.marketplace_orders set payment_status = 'confirmed', fulfillment_status = 'completed',
        completed_at = now(), updated_at = now() where id = v_order.id;
      if not v_dispute.was_completed and v_order.seller_net_amount > 0 then
        insert into public.marketplace_seller_ledger(
          seller_id, order_id, entry_type, bucket, direction, amount, currency, idempotency_key, note
        ) values
          (v_order.seller_id, v_order.id, 'release', 'pending', 'debit', v_order.seller_net_amount,
           v_order.currency, 'marketplace-dispute-release-pending:' || v_order.id::text, 'Dispute resolution released seller hold.'),
          (v_order.seller_id, v_order.id, 'release', 'available', 'credit', v_order.seller_net_amount,
           v_order.currency, 'marketplace-dispute-release-available:' || v_order.id::text, 'Seller earnings released after dispute resolution.')
        on conflict(idempotency_key) do nothing;
      end if;
    elsif v_decision = 'refund' then
      if length(btrim(coalesce(p_external_reference, ''))) < 5 or length(p_external_reference) > 120
         or p_refund_amount is null or p_refund_amount <> trunc(p_refund_amount)
         or p_refund_amount <> v_order.gross_amount then
        raise exception 'Record the actual full refund reference and exact gross amount after refunding through the provider.';
      end if;
      if v_order.seller_net_amount > 0 then
        if (select coalesce(sum(case when direction = 'credit' then amount else -amount end), 0)
              from public.marketplace_seller_ledger
             where order_id = v_order.id and bucket = 'pending') > 0 then
          insert into public.marketplace_seller_ledger(
            seller_id, order_id, entry_type, bucket, direction, amount, currency, idempotency_key, note
          ) values(v_order.seller_id, v_order.id, 'refund_reversal', 'pending', 'debit',
            v_order.seller_net_amount, v_order.currency, 'marketplace-refund-pending:' || v_order.id::text,
            'Seller pending earnings reversed after a verified external refund.');
        else
          if (select coalesce(sum(case when direction = 'credit' then amount else -amount end), 0)
                from public.marketplace_seller_ledger where seller_id = v_order.seller_id
                 and currency = v_order.currency and bucket = 'available') < v_order.seller_net_amount then
            raise exception 'Seller available earnings cannot cover this refund reversal; manual financial reconciliation is required.';
          end if;
          insert into public.marketplace_seller_ledger(
            seller_id, order_id, entry_type, bucket, direction, amount, currency, idempotency_key, note
          ) values(v_order.seller_id, v_order.id, 'refund_reversal', 'available', 'debit',
            v_order.seller_net_amount, v_order.currency, 'marketplace-refund-available:' || v_order.id::text,
            'Seller available earnings reversed after a verified external refund.');
        end if;
      end if;
      update public.marketplace_disputes set status = 'refunded', resolution_note = v_note,
        refund_reference = btrim(p_external_reference), refund_amount = p_refund_amount,
        resolved_by = v_admin, resolved_at = now() where id = v_dispute.id;
      update public.marketplace_orders set payment_status = 'refunded', fulfillment_status = 'refunded', updated_at = now()
       where id = v_order.id;
      insert into public.marketplace_platform_ledger(order_id, entry_type, direction, amount, currency,
        external_reference, idempotency_key, details)
      values(v_order.id, 'seller_proceeds', 'credit', v_order.seller_net_amount, v_order.currency,
        btrim(p_external_reference), 'marketplace-refund-seller-proceeds:' || v_order.id::text,
        jsonb_build_object('note', 'Reversal of seller proceeds for the externally refunded order.'));
      insert into public.marketplace_platform_ledger(order_id, entry_type, direction, amount, currency,
        external_reference, idempotency_key, details)
      values(v_order.id, 'refund', 'debit', p_refund_amount, v_order.currency, btrim(p_external_reference),
        'marketplace-refund:' || v_order.id::text, jsonb_build_object('note', v_note));
    else raise exception 'Choose release or refund for dispute resolution.'; end if;
    insert into public.marketplace_audit_logs(actor_id, action, target_type, target_id, details)
    values(v_admin, 'dispute_' || v_decision, 'dispute', v_dispute.id,
      jsonb_build_object('order_id', v_order.id, 'note', v_note, 'external_reference',
        case when v_decision = 'refund' then p_external_reference else null end));
  elsif p_action = 'order' then
    if v_decision <> 'close_unpaid' or length(v_note) < 10 then
      raise exception 'An unresolved pending order requires an administrator provider-check note of at least 10 characters.';
    end if;
    select * into v_order from public.marketplace_orders where id = p_target_id for update;
    if not found or v_order.payment_status <> 'pending'
       or v_order.fulfillment_status <> 'awaiting_payment' then
      raise exception 'Only an unpaid pending marketplace order can be reconciled.';
    end if;
    update public.marketplace_orders set payment_status = 'failed', updated_at = now()
     where id = v_order.id;
    insert into public.marketplace_audit_logs(actor_id, action, target_type, target_id, details)
    values(v_admin, 'order_closed_after_provider_check', 'order', v_order.id,
      jsonb_build_object('transaction_reference', v_order.transaction_reference, 'note', v_note));
  else
    raise exception 'Unsupported marketplace review action.';
  end if;

  return jsonb_build_object('success', true, 'action', p_action, 'decision', v_decision);
end;
$function$;
revoke all on function public.admin_marketplace_review(text, uuid, text, text, text, numeric, uuid)
  from public, anon, authenticated;
grant execute on function public.admin_marketplace_review(text, uuid, text, text, text, numeric, uuid)
  to service_role;

create or replace function public.admin_marketplace_update_category(
  p_category_key text,
  p_display_name text,
  p_commission_bps integer,
  p_enabled boolean,
  p_admin_id uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_admin uuid := coalesce(auth.uid(), p_admin_id);
begin
  if (coalesce(auth.role(), '') <> 'service_role'
      and coalesce(auth.jwt()->'app_metadata'->>'role', '') <> 'admin')
     or v_admin is null then
    raise exception 'Administrator authorization required.' using errcode = '42501';
  end if;
  if p_category_key !~ '^[a-z0-9][a-z0-9_-]{1,39}$'
     or length(btrim(coalesce(p_display_name, ''))) not between 2 and 80
     or p_commission_bps not between 0 and 10000 then
    raise exception 'Enter valid category settings and commission basis points.';
  end if;
  insert into public.marketplace_categories(category_key, display_name, commission_bps, enabled, updated_by)
  values(p_category_key, btrim(p_display_name), p_commission_bps, coalesce(p_enabled, false), v_admin)
  on conflict(category_key) do update set display_name = excluded.display_name,
    commission_bps = excluded.commission_bps, enabled = excluded.enabled,
    updated_by = v_admin, updated_at = now();
  insert into public.marketplace_audit_logs(actor_id, action, target_type, details)
  values(v_admin, 'category_updated', 'category',
    jsonb_build_object('category_key', p_category_key, 'display_name', p_display_name,
      'commission_bps', p_commission_bps, 'enabled', p_enabled));
  return jsonb_build_object('success', true, 'category_key', p_category_key);
end;
$function$;
revoke all on function public.admin_marketplace_update_category(text, text, integer, boolean, uuid)
  from public, anon, authenticated;
grant execute on function public.admin_marketplace_update_category(text, text, integer, boolean, uuid)
  to service_role;

create or replace function public.admin_marketplace_configure_country(
  p_country_code text,
  p_provider text,
  p_enabled boolean,
  p_verified boolean,
  p_note text,
  p_admin_id uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_admin uuid := coalesce(auth.uid(), p_admin_id);
  v_currency text;
begin
  if (coalesce(auth.role(), '') <> 'service_role'
      and coalesce(auth.jwt()->'app_metadata'->>'role', '') <> 'admin')
     or v_admin is null then
    raise exception 'Administrator authorization required.' using errcode = '42501';
  end if;
  if length(btrim(coalesce(p_note, ''))) < 10 then raise exception 'Record a verification note of at least 10 characters.'; end if;
  v_currency := case upper(p_country_code)
    when 'UG' then 'UGX' when 'KE' then 'KES' when 'TZ' then 'TZS'
    when 'RW' then 'RWF' when 'SS' then 'SSP' else null end;
  if v_currency is null or (p_enabled and not p_verified) then
    raise exception 'Unsupported country or unverified payment arrangement.';
  end if;
  if upper(p_country_code) <> 'UG' and p_enabled then
    raise exception 'Only Uganda UGX is currently supported by the integrated collection provider.';
  end if;
  if upper(p_country_code) = 'UG' and p_provider <> 'obpay' then
    raise exception 'Uganda checkout must use the configured ObPay integration.';
  end if;
  update public.marketplace_country_settings set provider = p_provider, enabled = p_enabled,
    provider_verified = p_verified, updated_by = v_admin, updated_at = now()
   where country_code = upper(p_country_code) returning currency into v_currency;
  if not found then raise exception 'Country settings not found.'; end if;
  insert into public.marketplace_audit_logs(actor_id, action, target_type, details)
  values(v_admin, 'country_settings_updated', 'country',
    jsonb_build_object('country_code', upper(p_country_code), 'currency', v_currency,
      'provider', p_provider, 'enabled', p_enabled, 'provider_verified', p_verified, 'note', p_note));
  return jsonb_build_object('success', true, 'country_code', upper(p_country_code),
    'currency', v_currency, 'enabled', p_enabled);
end;
$function$;
revoke all on function public.admin_marketplace_configure_country(text, text, boolean, boolean, text, uuid)
  from public, anon, authenticated;
grant execute on function public.admin_marketplace_configure_country(text, text, boolean, boolean, text, uuid)
  to service_role;

create policy marketplace_admin_all_country on public.marketplace_country_settings
  for all to authenticated using (auth.jwt()->'app_metadata'->>'role' = 'admin')
  with check (auth.jwt()->'app_metadata'->>'role' = 'admin');
create policy marketplace_admin_all_categories on public.marketplace_categories
  for all to authenticated using (auth.jwt()->'app_metadata'->>'role' = 'admin')
  with check (auth.jwt()->'app_metadata'->>'role' = 'admin');
create policy marketplace_admin_all_orders on public.marketplace_orders
  for all to authenticated using (auth.jwt()->'app_metadata'->>'role' = 'admin')
  with check (auth.jwt()->'app_metadata'->>'role' = 'admin');
create policy marketplace_admin_all_disputes on public.marketplace_disputes
  for all to authenticated using (auth.jwt()->'app_metadata'->>'role' = 'admin')
  with check (auth.jwt()->'app_metadata'->>'role' = 'admin');
create policy marketplace_admin_all_reviews on public.marketplace_reviews
  for all to authenticated using (auth.jwt()->'app_metadata'->>'role' = 'admin')
  with check (auth.jwt()->'app_metadata'->>'role' = 'admin');
create policy marketplace_admin_all_payouts on public.marketplace_payout_requests
  for all to authenticated using (auth.jwt()->'app_metadata'->>'role' = 'admin')
  with check (auth.jwt()->'app_metadata'->>'role' = 'admin');

commit;
