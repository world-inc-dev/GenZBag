-- Additive package-priced activation and referral commission workflow.
-- Existing voucher and sponsor-wallet activations remain on their legacy path.
begin;

alter table public.profiles
  add column if not exists country_code text;

create table if not exists public.activation_country_group_map (
  country_code text primary key check (country_code ~ '^[A-Z]{2}$'),
  country_group text not null check (country_group in ('uganda', 'east_africa', 'other_africa'))
);

insert into public.activation_country_group_map(country_code, country_group) values
  ('UG','uganda'),
  ('BI','east_africa'), ('CD','east_africa'), ('KE','east_africa'),
  ('RW','east_africa'), ('SO','east_africa'), ('SS','east_africa'), ('TZ','east_africa'),
  ('DZ','other_africa'), ('AO','other_africa'), ('BJ','other_africa'), ('BW','other_africa'),
  ('BF','other_africa'), ('CV','other_africa'), ('CM','other_africa'), ('CF','other_africa'),
  ('TD','other_africa'), ('KM','other_africa'), ('CG','other_africa'), ('CI','other_africa'),
  ('DJ','other_africa'), ('EG','other_africa'), ('GQ','other_africa'), ('ER','other_africa'),
  ('SZ','other_africa'), ('ET','other_africa'), ('GA','other_africa'), ('GM','other_africa'),
  ('GH','other_africa'), ('GN','other_africa'), ('GW','other_africa'), ('LS','other_africa'),
  ('LR','other_africa'), ('LY','other_africa'), ('MG','other_africa'), ('MW','other_africa'),
  ('ML','other_africa'), ('MR','other_africa'), ('MU','other_africa'), ('MA','other_africa'),
  ('MZ','other_africa'), ('NA','other_africa'), ('NE','other_africa'), ('NG','other_africa'),
  ('ST','other_africa'), ('SN','other_africa'), ('SC','other_africa'), ('SL','other_africa'),
  ('ZA','other_africa'), ('SD','other_africa'), ('TG','other_africa'), ('TN','other_africa'),
  ('ZM','other_africa'), ('ZW','other_africa')
on conflict (country_code) do update set country_group = excluded.country_group;

create or replace function public.set_profile_country_code()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_code text;
begin
  if new.country_code is not null then
    new.country_code := upper(btrim(new.country_code));
    if new.country_code !~ '^[A-Z]{2}$' then
      raise exception 'Country code must be a two-letter ISO code.';
    end if;
    return new;
  end if;

  select upper(nullif(btrim(u.raw_user_meta_data ->> 'country_code'), ''))
    into v_code
    from auth.users u
   where u.id = new.id;

  if v_code is null or v_code !~ '^[A-Z]{2}$' then
    v_code := case lower(btrim(coalesce(new.country, '')))
      when 'uganda' then 'UG'
      when 'kenya' then 'KE'
      when 'tanzania' then 'TZ'
      when 'united republic of tanzania' then 'TZ'
      when 'rwanda' then 'RW'
      when 'burundi' then 'BI'
      when 'democratic republic of the congo' then 'CD'
      when 'dr congo' then 'CD'
      when 'south sudan' then 'SS'
      when 'somalia' then 'SO'
      when 'nigeria' then 'NG'
      when 'south africa' then 'ZA'
      when 'ghana' then 'GH'
      when 'egypt' then 'EG'
      when 'ethiopia' then 'ET'
      when 'united states' then 'US'
      when 'united states of america' then 'US'
      when 'united kingdom' then 'GB'
      when 'canada' then 'CA'
      when 'australia' then 'AU'
      when 'india' then 'IN'
      else null
    end;
  end if;

  new.country_code := v_code;
  return new;
end;
$function$;

drop trigger if exists profiles_set_country_code on public.profiles;
create trigger profiles_set_country_code
before insert on public.profiles
for each row execute function public.set_profile_country_code();

update public.profiles p
   set country_code = case lower(btrim(coalesce(p.country, '')))
     when 'uganda' then 'UG'
     when 'kenya' then 'KE'
     when 'tanzania' then 'TZ'
     when 'united republic of tanzania' then 'TZ'
     when 'rwanda' then 'RW'
     when 'burundi' then 'BI'
     when 'democratic republic of the congo' then 'CD'
     when 'dr congo' then 'CD'
     when 'south sudan' then 'SS'
     when 'somalia' then 'SO'
     when 'nigeria' then 'NG'
     when 'south africa' then 'ZA'
     when 'ghana' then 'GH'
     when 'egypt' then 'EG'
     when 'ethiopia' then 'ET'
     when 'united states' then 'US'
     when 'united states of america' then 'US'
     when 'united kingdom' then 'GB'
     when 'canada' then 'CA'
     when 'australia' then 'AU'
     when 'india' then 'IN'
     else p.country_code
   end
 where p.country_code is null;

create table if not exists public.activation_package_prices (
  country_group text not null check (country_group in ('uganda', 'east_africa', 'other_africa', 'international')),
  package_code text not null check (package_code in ('basic', 'standard', 'premium')),
  fee_amount numeric(14,2) not null check (fee_amount > 0),
  fee_currency text not null check (fee_currency in ('UGX', 'USD')),
  commission_l1_ugx numeric(14,2) not null check (commission_l1_ugx >= 0),
  commission_l2_ugx numeric(14,2) not null check (commission_l2_ugx >= 0),
  commission_l3_ugx numeric(14,2) not null check (commission_l3_ugx >= 0),
  updated_at timestamptz not null default now(),
  updated_by uuid references auth.users(id),
  primary key (country_group, package_code),
  check (fee_currency <> 'USD' or country_group = 'international'),
  check (fee_currency <> 'UGX' or country_group <> 'international')
);

insert into public.activation_package_prices
  (country_group, package_code, fee_amount, fee_currency, commission_l1_ugx, commission_l2_ugx, commission_l3_ugx)
values
  ('uganda','basic',18500,'UGX',8000,4000,2000),
  ('uganda','standard',30500,'UGX',12000,5000,3000),
  ('uganda','premium',50500,'UGX',20000,8000,4000),
  ('east_africa','basic',19500,'UGX',8000,4000,2000),
  ('east_africa','standard',31500,'UGX',12000,5000,3000),
  ('east_africa','premium',51500,'UGX',20000,8000,4000),
  ('other_africa','basic',20500,'UGX',8000,4000,2000),
  ('other_africa','standard',32500,'UGX',12000,5000,3000),
  ('other_africa','premium',52500,'UGX',20000,8000,4000),
  ('international','basic',10,'USD',8000,4000,2000),
  ('international','standard',15,'USD',12000,5000,3000),
  ('international','premium',25,'USD',20000,8000,4000)
on conflict (country_group, package_code) do nothing;

create table if not exists public.activation_payment_channels (
  id uuid primary key default gen_random_uuid(),
  country_group text not null check (country_group in ('uganda', 'east_africa', 'other_africa', 'international')),
  currency text not null check (currency in ('UGX', 'USD')),
  payment_method text not null check (payment_method ~ '^[a-z][a-z0-9_]{2,31}$'),
  display_name text not null check (length(btrim(display_name)) between 2 and 100),
  instructions jsonb not null default '{}'::jsonb,
  enabled boolean not null default false,
  updated_at timestamptz not null default now(),
  updated_by uuid references auth.users(id),
  unique (country_group, currency, payment_method)
);

insert into public.activation_payment_channels
  (country_group, currency, payment_method, display_name, instructions, enabled)
values
  ('uganda','UGX','mtn_mobile_money','MTN Mobile Money','{}'::jsonb,false),
  ('uganda','UGX','airtel_money','Airtel Money','{}'::jsonb,false)
on conflict (country_group, currency, payment_method) do nothing;

create table if not exists public.activation_payment_quotes (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  country_code text not null check (country_code ~ '^[A-Z]{2}$'),
  country_group text not null check (country_group in ('uganda', 'east_africa', 'other_africa', 'international')),
  package_code text not null check (package_code in ('basic', 'standard', 'premium')),
  payment_method text not null,
  expected_amount numeric(14,2) not null check (expected_amount > 0),
  currency text not null check (currency in ('UGX', 'USD')),
  accounting_amount_ugx numeric(14,2) not null check (accounting_amount_ugx > 0),
  commission_l1_ugx numeric(14,2) not null check (commission_l1_ugx >= 0),
  commission_l2_ugx numeric(14,2) not null check (commission_l2_ugx >= 0),
  commission_l3_ugx numeric(14,2) not null check (commission_l3_ugx >= 0),
  fx_rate numeric(18,8) not null check (fx_rate > 0),
  fx_provider text,
  fx_as_of timestamptz,
  expires_at timestamptz not null,
  used_at timestamptz,
  created_at timestamptz not null default now()
);

create index if not exists activation_payment_quotes_user_created_idx
  on public.activation_payment_quotes(user_id, created_at desc);

create table if not exists public.activation_payment_attempts (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id),
  quote_id uuid not null unique references public.activation_payment_quotes(id),
  package_code text not null check (package_code in ('basic', 'standard', 'premium')),
  country_code text not null check (country_code ~ '^[A-Z]{2}$'),
  country_group text not null check (country_group in ('uganda', 'east_africa')),
  payment_method text not null check (payment_method in ('mtn_mobile_money', 'airtel_money')),
  payment_provider text not null default 'PesaJet',
  provider text not null check (provider in ('MTN', 'AIRTEL', 'SANDBOX')),
  expected_amount numeric(14,2) not null check (expected_amount > 0),
  currency text not null check (currency in ('UGX', 'USD')),
  accounting_amount_ugx numeric(14,2) not null check (accounting_amount_ugx > 0),
  commission_l1_ugx numeric(14,2) not null check (commission_l1_ugx >= 0),
  commission_l2_ugx numeric(14,2) not null check (commission_l2_ugx >= 0),
  commission_l3_ugx numeric(14,2) not null check (commission_l3_ugx >= 0),
  fx_rate numeric(18,8) not null check (fx_rate > 0),
  fx_provider text,
  fx_as_of timestamptz,
  payer_phone text not null check (length(btrim(payer_phone)) between 7 and 32),
  transaction_reference text not null unique,
  provider_transaction_id text unique,
  provider_reference text,
  status text not null default 'initiating'
    check (status in ('initiating', 'pending', 'processing', 'completed', 'failed', 'expired', 'disputed')),
  failure_reason text,
  activation_submission_id uuid unique references public.activation_payment_submissions(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  completed_at timestamptz
);

create index if not exists activation_payment_attempts_user_created_idx
  on public.activation_payment_attempts(user_id, created_at desc);
create index if not exists activation_payment_attempts_status_created_idx
  on public.activation_payment_attempts(status, created_at desc);

create table if not exists public.activation_payment_webhook_events (
  id uuid primary key default gen_random_uuid(),
  attempt_id uuid references public.activation_payment_attempts(id),
  provider_transaction_id text not null,
  transaction_reference text not null,
  event_type text not null check (event_type in ('payment.completed', 'payment.failed', 'payment.expired')),
  provider_status text not null,
  amount numeric(14,2) not null,
  currency text not null,
  provider text not null,
  provider_reference text,
  payload_sha256 text not null check (payload_sha256 ~ '^[0-9a-f]{64}$'),
  outcome text not null,
  received_at timestamptz not null default now(),
  unique (provider_transaction_id, event_type, payload_sha256)
);

create index if not exists activation_payment_webhook_events_received_idx
  on public.activation_payment_webhook_events(received_at desc);

alter table public.activation_payment_submissions
  add column if not exists package_code text,
  add column if not exists country_code text,
  add column if not exists country_group text,
  add column if not exists accounting_amount_ugx numeric(14,2),
  add column if not exists commission_l1_ugx numeric(14,2),
  add column if not exists commission_l2_ugx numeric(14,2),
  add column if not exists commission_l3_ugx numeric(14,2),
  add column if not exists fx_rate numeric(18,8),
  add column if not exists fx_provider text,
  add column if not exists fx_as_of timestamptz,
  add column if not exists payer_phone text,
  add column if not exists quote_id uuid references public.activation_payment_quotes(id),
  add column if not exists refund_reference text,
  add column if not exists refunded_amount numeric(14,2),
  add column if not exists refunded_currency text,
  add column if not exists refunded_by uuid references auth.users(id),
  add column if not exists refunded_at timestamptz,
  add column if not exists payment_provider text,
  add column if not exists provider_transaction_id text,
  add column if not exists activated_at timestamptz,
  add column if not exists verification_source text not null default 'manual_review';

create unique index if not exists activation_payment_provider_transaction_unique_idx
  on public.activation_payment_submissions(provider_transaction_id)
  where provider_transaction_id is not null;

alter table public.email_outbox
  add column if not exists idempotency_key text;

do $migration$
begin
  if exists (
    select idempotency_key
      from public.email_outbox
     where idempotency_key is not null
     group by idempotency_key
    having count(*) > 1
  ) then
    raise exception 'Duplicate email outbox idempotency keys exist; reconcile them before applying this migration.';
  end if;

  if not exists (
    select 1
      from pg_index i
      join pg_attribute a
        on a.attrelid = i.indrelid
       and a.attnum = any(i.indkey)
     where i.indrelid = 'public.email_outbox'::regclass
       and i.indisunique
       and i.indnkeyatts = 1
       and i.indpred is null
       and i.indexprs is null
       and a.attname = 'idempotency_key'
  ) then
    execute 'create unique index email_outbox_idempotency_key_unique_idx on public.email_outbox(idempotency_key)';
  end if;
end;
$migration$;

do $migration$
declare
  v_constraint record;
  v_definition text;
begin
  for v_constraint in
    select conname, pg_get_constraintdef(oid) as definition
      from pg_constraint
     where conrelid = 'public.activation_payment_submissions'::regclass
       and contype = 'c'
       and pg_get_constraintdef(oid) ilike '%status%'
       and pg_get_constraintdef(oid) ilike '%pending%'
       and pg_get_constraintdef(oid) ilike '%verified%'
  loop
    if v_constraint.definition not ilike '%refunded%' and v_constraint.definition ilike '%rejected%' then
      v_definition := replace(v_constraint.definition, '''rejected''', '''rejected'', ''refunded''');
      if v_definition = v_constraint.definition then
        raise exception 'Could not extend activation status constraint % to include refunded.', v_constraint.conname;
      end if;
      execute format('alter table public.activation_payment_submissions drop constraint %I', v_constraint.conname);
      execute format('alter table public.activation_payment_submissions add constraint %I %s', v_constraint.conname, v_definition);
    end if;
  end loop;
end;
$migration$;

alter table public.activation_payment_submissions
  drop constraint if exists activation_reference_required;
alter table public.activation_payment_submissions
  drop constraint if exists activation_payment_submissions_payment_method_check;
alter table public.activation_payment_submissions
  add constraint activation_payment_submissions_payment_method_check
  check (payment_method = any (array[
    'mobile_money','mtn_mobile_money','airtel_money','bank_transfer','card',
    'grandfathered','voucher','sponsor_wallet'
  ]::text[]));
alter table public.activation_payment_submissions
  add constraint activation_reference_required
  check (
    (payment_method = 'grandfathered' and amount = 0 and currency = 'UGX' and status = 'verified')
    or (
      payment_method in ('mtn_mobile_money','airtel_money','mobile_money','bank_transfer','card')
      and amount > 0
      and currency in ('UGX','USD')
      and payment_reference is not null
      and length(btrim(payment_reference)) between 5 and 120
    )
    or (
      payment_method in ('voucher','sponsor_wallet')
      and amount >= 0
      and payment_reference is not null
      and length(btrim(payment_reference)) between 5 and 120
      and status = 'verified'
    )
  );

create table if not exists public.activation_commission_transactions (
  id uuid primary key default gen_random_uuid(),
  transaction_id text not null unique,
  activation_submission_id uuid not null references public.activation_payment_submissions(id),
  commission_level integer not null check (commission_level between 1 and 3),
  event_type text not null check (event_type in ('credit', 'retained', 'reversal', 'retained_reversal')),
  recipient_user_id uuid references auth.users(id),
  amount_ugx numeric(14,2) not null check (amount_ugx > 0),
  created_at timestamptz not null default now(),
  metadata jsonb not null default '{}'::jsonb,
  check (
    (event_type in ('credit','reversal') and recipient_user_id is not null)
    or (event_type in ('retained','retained_reversal') and recipient_user_id is null)
  )
);

create index if not exists activation_commission_transactions_activation_idx
  on public.activation_commission_transactions(activation_submission_id, created_at);
create index if not exists activation_commission_transactions_recipient_idx
  on public.activation_commission_transactions(recipient_user_id, created_at desc);

create table if not exists public.activation_financial_ledger (
  id uuid primary key default gen_random_uuid(),
  transaction_id text not null unique,
  activation_submission_id uuid not null references public.activation_payment_submissions(id),
  entry_type text not null check (entry_type in ('activation_income','platform_remainder','unallocated_commission','refund')),
  direction text not null check (direction in ('credit','debit')),
  amount_ugx numeric(14,2) not null check (amount_ugx > 0),
  created_at timestamptz not null default now(),
  metadata jsonb not null default '{}'::jsonb
);

create index if not exists activation_financial_ledger_activation_idx
  on public.activation_financial_ledger(activation_submission_id, created_at);

alter table public.activation_country_group_map enable row level security;
alter table public.activation_package_prices enable row level security;
alter table public.activation_payment_channels enable row level security;
alter table public.activation_payment_quotes enable row level security;
alter table public.activation_payment_attempts enable row level security;
alter table public.activation_payment_webhook_events enable row level security;
alter table public.activation_commission_transactions enable row level security;
alter table public.activation_financial_ledger enable row level security;

revoke all on public.activation_country_group_map, public.activation_package_prices,
  public.activation_payment_channels, public.activation_payment_quotes,
  public.activation_payment_attempts, public.activation_payment_webhook_events,
  public.activation_commission_transactions, public.activation_financial_ledger
from anon, authenticated;
grant all on public.activation_country_group_map, public.activation_package_prices,
  public.activation_payment_channels, public.activation_payment_quotes,
  public.activation_payment_attempts, public.activation_payment_webhook_events,
  public.activation_commission_transactions, public.activation_financial_ledger
to service_role;
grant select on public.activation_payment_attempts,
 public.activation_payment_webhook_events to authenticated;

drop policy if exists activation_attempt_read_own_or_admin on public.activation_payment_attempts;
create policy activation_attempt_read_own_or_admin
on public.activation_payment_attempts
for select to authenticated
using ((select auth.uid()) = user_id or ((select auth.jwt())->'app_metadata'->>'role') = 'admin');

drop policy if exists activation_webhook_events_read_admin on public.activation_payment_webhook_events;
create policy activation_webhook_events_read_admin
on public.activation_payment_webhook_events
for select to authenticated
using (((select auth.jwt())->'app_metadata'->>'role') = 'admin');

drop policy if exists activation_read_own_or_admin on public.activation_payment_submissions;
create policy activation_read_own_or_admin
on public.activation_payment_submissions
for select to authenticated
using ((select auth.uid()) = user_id or ((select auth.jwt())->'app_metadata'->>'role') = 'admin');

drop policy if exists activation_insert_own_pending on public.activation_payment_submissions;
drop policy if exists activation_admin_update on public.activation_payment_submissions;
revoke insert, update, delete on public.activation_payment_submissions from authenticated;

drop policy if exists activation_commission_read_own_or_admin on public.activation_commission_transactions;
create policy activation_commission_read_own_or_admin
on public.activation_commission_transactions
for select to authenticated
using (
  recipient_user_id = (select auth.uid())
  or ((select auth.jwt())->'app_metadata'->>'role') = 'admin'
);

drop policy if exists activation_financial_read_admin on public.activation_financial_ledger;
create policy activation_financial_read_admin
on public.activation_financial_ledger
for select to authenticated
using (((select auth.jwt())->'app_metadata'->>'role') = 'admin');

drop trigger if exists activation_payment_submissions_verified on public.activation_payment_submissions;

do $migration$
declare
  v_trigger record;
begin
  for v_trigger in
    select t.tgname
      from pg_trigger t
      join pg_proc p on p.oid = t.tgfoid
      join pg_class c on c.oid = t.tgrelid
      join pg_namespace n on n.oid = c.relnamespace
     where n.nspname = 'public'
       and c.relname = 'activation_payment_submissions'
       and not t.tgisinternal
       and p.proname = 'handle_genzbag_activation_verified'
  loop
    execute format('drop trigger %I on public.activation_payment_submissions', v_trigger.tgname);
  end loop;
end;
$migration$;

create trigger activation_legacy_verified
after insert or update of status on public.activation_payment_submissions
for each row
when (new.status = 'verified' and new.package_code is null)
execute function public.handle_genzbag_activation_verified();

create or replace function public.process_package_activation_verified()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_package_user uuid := new.user_id;
  v_parent uuid;
  v_next_parent uuid;
  v_seen uuid[] := array[new.user_id]::uuid[];
  v_level integer;
  v_commission numeric(14,2);
  v_remainder numeric(14,2);
  v_username text;
  v_parent_username text;
  v_eligible boolean;
  v_transaction_id text;
begin
  if new.package_code is null or new.accounting_amount_ugx is null then
    raise exception 'Package activation is missing its financial snapshot.';
  end if;

  if new.commission_l1_ugx + new.commission_l2_ugx + new.commission_l3_ugx > new.accounting_amount_ugx then
    raise exception 'Configured referral commissions exceed the activation value.';
  end if;

  select p.username
    into v_username
    from public.profiles p
   where p.id = v_package_user;

  insert into public.activation_financial_ledger
    (transaction_id, activation_submission_id, entry_type, direction, amount_ugx, metadata)
  values
    ('activation:' || new.id::text || ':income', new.id, 'activation_income', 'credit',
      new.accounting_amount_ugx, jsonb_build_object('currency', new.currency, 'amount', new.amount, 'package', new.package_code));

  v_remainder := new.accounting_amount_ugx - new.commission_l1_ugx - new.commission_l2_ugx - new.commission_l3_ugx;
  if v_remainder > 0 then
    insert into public.activation_financial_ledger
      (transaction_id, activation_submission_id, entry_type, direction, amount_ugx)
    values ('activation:' || new.id::text || ':remainder', new.id, 'platform_remainder', 'credit', v_remainder);
  end if;

  insert into public.reward_ledger
    (user_id, entry_type, direction, amount, currency, reference_type, reference_id, idempotency_key, note)
  values
    (v_package_user, 'welcome_bonus', 'credit', 5000, 'UGX', 'activation_submission', new.id,
      'activation_welcome_bonus:' || v_package_user::text, 'One-time GenZBag activation welcome bonus')
  on conflict (idempotency_key) do nothing;

  update public.referrals
     set status = 'qualified', qualified_at = coalesce(qualified_at, now())
   where referred_user_id = v_package_user
     and referrer_id = (select p.referred_by from public.profiles p where p.id = v_package_user)
     and status <> 'qualified';

  select p.referred_by into v_parent
    from public.profiles p
   where p.id = v_package_user;

  for v_level in 1..3 loop
    v_commission := case v_level
      when 1 then new.commission_l1_ugx
      when 2 then new.commission_l2_ugx
      else new.commission_l3_ugx
    end;
    if v_commission <= 0 then
      continue;
    end if;

    v_transaction_id := 'activation:' || new.id::text || ':commission:L' || v_level::text;
    v_eligible := false;
    v_parent_username := null;

    if v_parent is not null and not (v_parent = any(v_seen)) then
      select p.referred_by, p.username
        into v_next_parent, v_parent_username
        from public.profiles p
       where p.id = v_parent;

      v_eligible := v_parent <> v_package_user
        and exists (
          select 1
            from public.activation_payment_submissions a
           where a.user_id = v_parent
             and a.status = 'verified'
        );
    else
      v_next_parent := null;
    end if;

    if v_eligible then
      insert into public.activation_commission_transactions
        (transaction_id, activation_submission_id, commission_level, event_type, recipient_user_id, amount_ugx, metadata)
      values (v_transaction_id, new.id, v_level, 'credit', v_parent, v_commission,
        jsonb_build_object('package', new.package_code, 'recipient_username', v_parent_username));

      insert into public.reward_ledger
        (user_id, entry_type, direction, amount, currency, reference_type, reference_id, idempotency_key, note)
      values (v_parent, 'referral_commission', 'credit', v_commission, 'UGX', 'activation_submission', new.id,
        'activation_commission:' || new.id::text || ':L' || v_level::text,
        'Level ' || v_level::text || ' referral commission from @' || coalesce(v_username, 'member') ||
        ' (' || upper(new.package_code) || ')');

      if exists (
        select 1
          from public.profiles recipient
          left join auth.users recipient_auth on recipient_auth.id = recipient.id
         where recipient.id = v_parent
           and coalesce(recipient.contact_email, recipient_auth.email) is not null
      ) then
        insert into public.email_outbox
          (user_id, recipient_email, subject, html_body, text_body, status, activation_submission_id, idempotency_key)
        select v_parent, coalesce(recipient.contact_email, recipient_auth.email),
          'GenZBag referral commission earned',
          '<p>You earned a UGX ' || to_char(v_commission, 'FM999,999,999.00') ||
          ' referral commission from an activated ' || upper(new.package_code) || ' member.</p>',
          'You earned a UGX ' || to_char(v_commission, 'FM999,999,999.00') ||
          ' referral commission from an activated ' || upper(new.package_code) || ' member.',
          'pending', new.id, 'activation_commission_email:' || new.id::text || ':L' || v_level::text
        from public.profiles recipient
        left join auth.users recipient_auth on recipient_auth.id = recipient.id
        where recipient.id = v_parent
        on conflict (idempotency_key) do nothing;
      end if;
    else
      insert into public.activation_commission_transactions
        (transaction_id, activation_submission_id, commission_level, event_type, recipient_user_id, amount_ugx, metadata)
      values (v_transaction_id, new.id, v_level, 'retained', null, v_commission,
        jsonb_build_object('package', new.package_code, 'reason',
          case when v_parent is null then 'no_referral_level'
               when v_parent = any(v_seen) then 'referral_cycle'
               else 'recipient_not_activated' end));

      insert into public.activation_financial_ledger
        (transaction_id, activation_submission_id, entry_type, direction, amount_ugx, metadata)
      values ('activation:' || new.id::text || ':unallocated:L' || v_level::text, new.id,
        'unallocated_commission', 'credit', v_commission,
        jsonb_build_object('commission_level', v_level, 'reason',
          case when v_parent is null then 'no_referral_level'
               when v_parent = any(v_seen) then 'referral_cycle'
               else 'recipient_not_activated' end));
    end if;

    if v_parent is not null then
      v_seen := array_append(v_seen, v_parent);
    end if;
    v_parent := v_next_parent;
  end loop;

  return new;
end;
$function$;

drop trigger if exists activation_package_verified on public.activation_payment_submissions;
create trigger activation_package_verified
after update of status on public.activation_payment_submissions
for each row
when (old.status is distinct from new.status and new.status = 'verified' and new.package_code is not null)
execute function public.process_package_activation_verified();

create or replace function public.submit_activation_quote(
  p_quote_id uuid,
  p_payment_reference text,
  p_payer_phone text default null
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_user uuid := auth.uid();
  v_quote public.activation_payment_quotes%rowtype;
  v_profile_code text;
  v_submission_id uuid;
  v_reference text := btrim(coalesce(p_payment_reference, ''));
  v_payer_phone text := nullif(btrim(coalesce(p_payer_phone, '')), '');
begin
  if v_user is null then raise exception 'Please sign in to submit an activation payment.'; end if;
  if v_reference !~ '^[[:print:]]{5,120}$' then raise exception 'Enter a valid payment transaction reference.'; end if;
  if v_payer_phone is not null and length(v_payer_phone) > 32 then raise exception 'Enter a valid payer phone number.'; end if;

  perform pg_advisory_xact_lock(hashtextextended(v_user::text, 0));
  select * into v_quote
    from public.activation_payment_quotes q
   where q.id = p_quote_id and q.user_id = v_user
   for update;
  if not found then raise exception 'This activation quote is invalid or belongs to another account.'; end if;
  if v_quote.used_at is not null then raise exception 'This activation quote has already been used. Request a new quote.'; end if;
  if v_quote.expires_at <= now() then raise exception 'This activation quote expired. Request a new quote.'; end if;
  if v_quote.payment_method in ('mobile_money','mtn_mobile_money','airtel_money')
     and (v_payer_phone is null or length(v_payer_phone) < 7) then
    raise exception 'Enter the phone number used to make the mobile-money payment.';
  end if;
  if not exists (
    select 1
      from public.activation_payment_channels c
     where c.country_group = v_quote.country_group
       and c.currency = v_quote.currency
       and c.payment_method = v_quote.payment_method
       and c.enabled
  ) then
    raise exception 'This payment option is no longer available. Request a new quote.';
  end if;

  select p.country_code into v_profile_code from public.profiles p where p.id = v_user;
  if v_profile_code is null or upper(v_profile_code) <> v_quote.country_code then
    raise exception 'Your saved country has changed. Refresh the package and payment options.';
  end if;
  if v_quote.commission_l1_ugx + v_quote.commission_l2_ugx + v_quote.commission_l3_ugx > v_quote.accounting_amount_ugx then
    raise exception 'This package is not available at the current exchange rate. Contact support.';
  end if;
  if exists (
    select 1 from public.activation_payment_submissions a
     where a.user_id = v_user and a.status in ('pending', 'verified')
  ) then
    raise exception 'You already have a pending or active activation. Refresh the activation page.';
  end if;

  insert into public.activation_payment_submissions
    (user_id, amount, currency, payment_method, payment_reference, status,
     package_code, country_code, country_group, accounting_amount_ugx,
     commission_l1_ugx, commission_l2_ugx, commission_l3_ugx,
     fx_rate, fx_provider, fx_as_of, payer_phone, quote_id)
  values
    (v_user, v_quote.expected_amount, v_quote.currency, v_quote.payment_method, v_reference, 'pending',
     v_quote.package_code, v_quote.country_code, v_quote.country_group, v_quote.accounting_amount_ugx,
     v_quote.commission_l1_ugx, v_quote.commission_l2_ugx, v_quote.commission_l3_ugx,
     v_quote.fx_rate, v_quote.fx_provider, v_quote.fx_as_of, v_payer_phone, v_quote.id)
  returning id into v_submission_id;

  insert into public.email_outbox
    (user_id, recipient_email, subject, html_body, text_body, status, activation_submission_id, idempotency_key)
  select a.user_id, coalesce(p.contact_email, u.email), 'GenZBag activation payment submitted',
    '<p>Your ' || upper(a.package_code) || ' activation payment details were submitted and are under administrator review.</p>',
    'Your ' || upper(a.package_code) || ' activation payment details were submitted and are under administrator review.',
    'pending', a.id, 'activation_submitted_email:' || a.id::text
    from public.activation_payment_submissions a
    join public.profiles p on p.id = a.user_id
    left join auth.users u on u.id = a.user_id
   where a.id = v_submission_id and coalesce(p.contact_email, u.email) is not null
  on conflict (idempotency_key) do nothing;

  update public.activation_payment_quotes set used_at = now() where id = v_quote.id;
  return jsonb_build_object('success', true, 'activation_id', v_submission_id, 'status', 'pending');
end;
$function$;

revoke all on function public.submit_activation_quote(uuid, text, text) from public, anon;
grant execute on function public.submit_activation_quote(uuid, text, text) to authenticated;

create or replace function public.create_pesajet_activation_attempt(
  p_quote_id uuid,
  p_user_id uuid,
  p_provider text,
  p_payer_phone text
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_quote public.activation_payment_quotes%rowtype;
  v_provider text := upper(btrim(coalesce(p_provider, '')));
  v_payer_digits text := regexp_replace(coalesce(p_payer_phone, ''), '[^0-9]', '', 'g');
  v_profile_digits text;
  v_reference text := 'GB-PJ-' || upper(replace(gen_random_uuid()::text, '-', ''));
  v_attempt_id uuid;
begin
  if coalesce(auth.role(), '') <> 'service_role' then
    raise exception 'Trusted payment service authorization required' using errcode = '42501';
  end if;
  if p_user_id is null or p_quote_id is null or v_provider not in ('MTN', 'AIRTEL', 'SANDBOX') then
    raise exception 'A valid customer, quote, and PesaJet provider are required.';
  end if;
  if length(v_payer_digits) < 7 or length(v_payer_digits) > 15 then
    raise exception 'Enter the customer''s registered phone number.';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(p_user_id::text, 0));
  select regexp_replace(coalesce(p.phone, ''), '[^0-9]', '', 'g')
    into v_profile_digits
    from public.profiles p
   where p.id = p_user_id
   for update;
  if v_profile_digits is null or v_payer_digits <> v_profile_digits then
    raise exception 'The payment phone number must match the customer''s registered phone number.';
  end if;

  select * into v_quote
    from public.activation_payment_quotes q
   where q.id = p_quote_id and q.user_id = p_user_id
   for update;
  if not found or v_quote.used_at is not null or v_quote.expires_at <= now() then
    raise exception 'The activation quote is invalid, expired, or already used.';
  end if;
  if v_quote.country_group not in ('uganda', 'east_africa') then
    raise exception 'PesaJet Mobile Money is not configured for this country group.';
  end if;
  if v_provider = 'MTN' and v_quote.payment_method not in ('mtn_mobile_money', 'mobile_money') then
    raise exception 'The selected quote is not configured for MTN Mobile Money.';
  end if;
  if v_provider = 'AIRTEL' and v_quote.payment_method not in ('airtel_money', 'mobile_money') then
    raise exception 'The selected quote is not configured for Airtel Money.';
  end if;
  if not exists (
    select 1
      from public.activation_payment_channels c
     where c.country_group = v_quote.country_group
       and c.currency = v_quote.currency
       and c.payment_method = v_quote.payment_method
       and c.enabled
  ) then
    raise exception 'The quoted payment channel is no longer available.';
  end if;
  if exists (
    select 1 from public.activation_payment_submissions a
     where a.user_id = p_user_id and a.status in ('pending', 'verified')
  ) or exists (
    select 1 from public.activation_payment_attempts a
     where a.user_id = p_user_id and a.status in ('initiating', 'pending', 'processing')
  ) then
    raise exception 'This account already has an activation payment in progress or an active activation.';
  end if;

  insert into public.activation_payment_attempts
    (user_id, quote_id, package_code, country_code, country_group, payment_method,
     provider, expected_amount, currency, accounting_amount_ugx,
     commission_l1_ugx, commission_l2_ugx, commission_l3_ugx,
     fx_rate, fx_provider, fx_as_of, payer_phone, transaction_reference, status)
  values
    (p_user_id, v_quote.id, v_quote.package_code, v_quote.country_code, v_quote.country_group,
     case when v_provider = 'AIRTEL' then 'airtel_money' else 'mtn_mobile_money' end,
     v_provider, v_quote.expected_amount, v_quote.currency, v_quote.accounting_amount_ugx,
     v_quote.commission_l1_ugx, v_quote.commission_l2_ugx, v_quote.commission_l3_ugx,
     v_quote.fx_rate, v_quote.fx_provider, v_quote.fx_as_of, btrim(p_payer_phone), v_reference, 'initiating')
  returning id into v_attempt_id;

  update public.activation_payment_quotes set used_at = now() where id = v_quote.id;
  return jsonb_build_object('success', true, 'attempt_id', v_attempt_id, 'reference', v_reference);
end;
$function$;

revoke all on function public.create_pesajet_activation_attempt(uuid, uuid, text, text) from public, anon, authenticated;
grant execute on function public.create_pesajet_activation_attempt(uuid, uuid, text, text) to service_role;

create or replace function public.process_pesajet_activation_webhook(
  p_transaction_id text,
  p_reference text,
  p_event text,
  p_status text,
  p_amount numeric,
  p_currency text,
  p_provider text,
  p_provider_reference text,
  p_failure_reason text,
  p_payload_sha256 text
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_attempt public.activation_payment_attempts%rowtype;
  v_existing_attempt_id uuid;
  v_activation_id uuid;
  v_outcome text;
  v_event_status text := upper(btrim(coalesce(p_status, '')));
  v_currency text := upper(btrim(coalesce(p_currency, '')));
  v_provider text := upper(btrim(coalesce(p_provider, '')));
  v_transaction_id text := btrim(coalesce(p_transaction_id, ''));
  v_reference text := btrim(coalesce(p_reference, ''));
begin
  if coalesce(auth.role(), '') <> 'service_role' then
    raise exception 'Trusted payment service authorization required' using errcode = '42501';
  end if;
  if p_event is null
     or p_event not in ('payment.completed', 'payment.failed', 'payment.expired')
     or v_transaction_id !~ '^[[:print:]]{3,120}$'
     or v_reference !~ '^[[:print:]]{5,120}$'
     or v_event_status not in ('COMPLETED', 'FAILED', 'EXPIRED', 'PENDING', 'PROCESSING')
     or p_amount is null or p_amount <= 0
     or v_currency !~ '^[A-Z]{3}$'
     or v_provider !~ '^[A-Z][A-Z0-9_-]{1,31}$'
     or coalesce(p_payload_sha256, '') !~ '^[0-9a-f]{64}$' then
    raise exception 'Invalid PesaJet webhook fields.';
  end if;

  if exists (
    select 1
      from public.activation_payment_webhook_events e
     where e.provider_transaction_id = v_transaction_id
       and e.event_type = p_event
       and e.payload_sha256 = p_payload_sha256
  ) then
    select a.activation_submission_id into v_activation_id
      from public.activation_payment_attempts a
     where a.transaction_reference = v_reference;
    return jsonb_build_object(
      'success', true,
      'duplicate', true,
      'outcome', 'duplicate_delivery',
      'activation_submission_id', v_activation_id
    );
  end if;

  select * into v_attempt
    from public.activation_payment_attempts a
   where a.transaction_reference = v_reference
   for update;
  if not found then
    insert into public.activation_payment_webhook_events
      (provider_transaction_id, transaction_reference, event_type, provider_status,
       amount, currency, provider, provider_reference, payload_sha256, outcome)
    values
      (v_transaction_id, v_reference, p_event, v_event_status, p_amount, v_currency,
       v_provider, nullif(btrim(coalesce(p_provider_reference, '')), ''),
       p_payload_sha256, 'unmatched_reference')
    on conflict (provider_transaction_id, event_type, payload_sha256) do nothing;
    return jsonb_build_object('success', true, 'duplicate', false, 'outcome', 'unmatched_reference');
  end if;

  select a.id into v_existing_attempt_id
    from public.activation_payment_attempts a
   where a.provider_transaction_id = v_transaction_id
     and a.id <> v_attempt.id;
  if found then
    v_outcome := 'transaction_id_already_used';
    update public.activation_payment_attempts
       set status = 'disputed',
           failure_reason = 'PesaJet transaction ID was already associated with another payment attempt.',
           updated_at = now()
     where id = v_attempt.id;
  elsif (v_attempt.provider_transaction_id is not null and v_attempt.provider_transaction_id <> v_transaction_id)
     or v_attempt.provider <> v_provider then
    v_outcome := 'provider_transaction_mismatch';
    update public.activation_payment_attempts
       set status = 'disputed',
           failure_reason = 'PesaJet transaction ID or payment provider did not match the recorded attempt.',
           updated_at = now()
     where id = v_attempt.id;
  elsif p_amount <> v_attempt.expected_amount or v_currency <> upper(v_attempt.currency) then
    v_outcome := 'amount_or_currency_mismatch';
    update public.activation_payment_attempts
       set status = 'disputed',
           provider_transaction_id = v_transaction_id,
           provider_reference = nullif(btrim(coalesce(p_provider_reference, '')), ''),
           failure_reason = 'Signed PesaJet payment amount or currency did not match the quote.',
           updated_at = now()
     where id = v_attempt.id;
  elsif (p_event = 'payment.completed' and v_event_status <> 'COMPLETED')
     or (p_event = 'payment.failed' and v_event_status <> 'FAILED')
     or (p_event = 'payment.expired' and v_event_status <> 'EXPIRED') then
    v_outcome := 'event_status_mismatch';
    update public.activation_payment_attempts
       set status = 'disputed',
           provider_transaction_id = v_transaction_id,
           failure_reason = 'PesaJet event name and transaction status did not agree.',
           updated_at = now()
     where id = v_attempt.id;
  elsif v_attempt.status = 'completed' then
    v_activation_id := v_attempt.activation_submission_id;
    v_outcome := case when p_event = 'payment.completed'
      then 'duplicate_completed_transaction'
      else 'event_conflict_after_activation' end;
  elsif v_attempt.status in ('failed', 'expired', 'disputed') then
    if (v_attempt.status = 'failed' and p_event = 'payment.failed')
       or (v_attempt.status = 'expired' and p_event = 'payment.expired') then
      v_outcome := 'duplicate_terminal_event';
    else
      v_outcome := 'terminal_attempt_conflict';
    end if;
    if v_outcome = 'terminal_attempt_conflict' and v_attempt.status <> 'disputed' then
      update public.activation_payment_attempts
         set status = 'disputed',
             failure_reason = 'A new terminal PesaJet event conflicted with a previously terminal attempt.',
             updated_at = now()
       where id = v_attempt.id;
    end if;
  elsif p_event = 'payment.failed' then
    v_outcome := 'payment_failed';
    update public.activation_payment_attempts
       set status = 'failed',
           provider_transaction_id = v_transaction_id,
           provider_reference = nullif(btrim(coalesce(p_provider_reference, '')), ''),
           failure_reason = left(nullif(btrim(coalesce(p_failure_reason, '')), ''), 500),
           updated_at = now()
     where id = v_attempt.id;
  elsif p_event = 'payment.expired' then
    v_outcome := 'payment_expired';
    update public.activation_payment_attempts
       set status = 'expired',
           provider_transaction_id = v_transaction_id,
           provider_reference = nullif(btrim(coalesce(p_provider_reference, '')), ''),
           failure_reason = left(nullif(btrim(coalesce(p_failure_reason, '')), ''), 500),
           updated_at = now()
     where id = v_attempt.id;
  elsif p_event = 'payment.completed' then
    perform pg_advisory_xact_lock(hashtextextended(v_attempt.user_id::text, 0));
    if exists (
      select 1 from public.activation_payment_submissions a
       where a.user_id = v_attempt.user_id and a.status in ('pending', 'verified')
    ) then
      v_outcome := 'member_already_has_activation';
      update public.activation_payment_attempts
         set status = 'disputed',
             provider_transaction_id = v_transaction_id,
             failure_reason = 'A pending or active activation already exists for this member.',
             updated_at = now()
       where id = v_attempt.id;
    else
      insert into public.activation_payment_submissions
        (user_id, amount, currency, payment_method, payment_reference, status,
         package_code, country_code, country_group, accounting_amount_ugx,
         commission_l1_ugx, commission_l2_ugx, commission_l3_ugx,
         fx_rate, fx_provider, fx_as_of, payer_phone, quote_id,
         payment_provider, provider_transaction_id, verification_source)
      values
        (v_attempt.user_id, v_attempt.expected_amount, v_attempt.currency,
         v_attempt.payment_method, v_attempt.transaction_reference, 'pending',
         v_attempt.package_code, v_attempt.country_code, v_attempt.country_group,
         v_attempt.accounting_amount_ugx, v_attempt.commission_l1_ugx,
         v_attempt.commission_l2_ugx, v_attempt.commission_l3_ugx,
         v_attempt.fx_rate, v_attempt.fx_provider, v_attempt.fx_as_of,
         v_attempt.payer_phone, v_attempt.quote_id, 'PesaJet',
         v_transaction_id, 'pesajet_webhook')
      returning id into v_activation_id;

      update public.activation_payment_attempts
         set status = 'completed',
             provider_transaction_id = v_transaction_id,
             provider_reference = nullif(btrim(coalesce(p_provider_reference, '')), ''),
             activation_submission_id = v_activation_id,
             completed_at = now(),
             updated_at = now()
       where id = v_attempt.id;

      update public.activation_payment_submissions
         set status = 'verified',
             reviewed_at = now(),
             activated_at = now()
       where id = v_activation_id;

      insert into public.email_outbox
        (user_id, recipient_email, subject, html_body, text_body, status, activation_submission_id, idempotency_key)
      select a.user_id, coalesce(p.contact_email, u.email), 'GenZBag activation confirmed',
        '<p>Your ' || upper(a.package_code) || ' package payment was confirmed by PesaJet. Your GenZBag account is active.</p>',
        'Your ' || upper(a.package_code) || ' package payment was confirmed by PesaJet. Your GenZBag account is active.',
        'pending', a.id, 'activation_pesajet_confirmation_email:' || a.id::text
        from public.activation_payment_submissions a
        join public.profiles p on p.id = a.user_id
        left join auth.users u on u.id = a.user_id
       where a.id = v_activation_id and coalesce(p.contact_email, u.email) is not null
      on conflict (idempotency_key) do nothing;

      v_outcome := 'activated';
    end if;
  else
    v_outcome := 'unsupported_transition';
    update public.activation_payment_attempts
       set status = 'disputed',
           provider_transaction_id = v_transaction_id,
           failure_reason = 'PesaJet payment event could not be applied to this attempt.',
           updated_at = now()
     where id = v_attempt.id;
  end if;

  insert into public.activation_payment_webhook_events
    (attempt_id, provider_transaction_id, transaction_reference, event_type, provider_status,
     amount, currency, provider, provider_reference, payload_sha256, outcome)
  values
    (v_attempt.id, v_transaction_id, v_reference, p_event, v_event_status, p_amount,
     v_currency, v_provider, nullif(btrim(coalesce(p_provider_reference, '')), ''),
     p_payload_sha256, v_outcome)
  on conflict (provider_transaction_id, event_type, payload_sha256) do nothing;

  return jsonb_build_object(
    'success', true,
    'duplicate', v_outcome in ('duplicate_completed_transaction', 'duplicate_terminal_event'),
    'outcome', v_outcome,
    'activation_submission_id', v_activation_id
  );
end;
$function$;

revoke all on function public.process_pesajet_activation_webhook(text, text, text, text, numeric, text, text, text, text, text) from public, anon, authenticated;
grant execute on function public.process_pesajet_activation_webhook(text, text, text, text, numeric, text, text, text, text, text) to service_role;

create or replace function public.admin_review_package_activation(
  p_activation_id uuid,
  p_decision text,
  p_note text,
  p_received_amount numeric default null,
  p_received_currency text default null,
  p_admin_id uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_activation public.activation_payment_submissions%rowtype;
  v_note text := left(btrim(coalesce(p_note, '')), 500);
  v_currency text := upper(btrim(coalesce(p_received_currency, '')));
begin
  if coalesce(auth.role(), '') <> 'service_role'
     and coalesce(auth.jwt()->'app_metadata'->>'role', '') <> 'admin' then
    raise exception 'Administrator authorization required' using errcode = '42501';
  end if;
  if p_decision not in ('verified', 'rejected') then raise exception 'Invalid activation decision.'; end if;
  if p_admin_id is null then raise exception 'Reviewer identity is required.'; end if;
  if p_decision = 'rejected' and length(v_note) < 5 then
    raise exception 'Provide a rejection reason of at least five characters.';
  end if;

  select * into v_activation
    from public.activation_payment_submissions a
   where a.id = p_activation_id and a.package_code is not null
   for update;
  if not found then raise exception 'Package activation submission not found.'; end if;
  if v_activation.status <> 'pending' then
    raise exception 'This activation has already been reviewed; its decision cannot be changed.';
  end if;
  if p_decision = 'verified' then
    if p_received_amount is null or p_received_amount <> v_activation.amount
       or v_currency <> upper(v_activation.currency) then
      raise exception 'Verified funds must exactly match the quoted amount and currency.';
    end if;
    if v_activation.payment_reference is null or length(btrim(v_activation.payment_reference)) < 5 then
      raise exception 'A valid payment reference is required before approval.';
    end if;
  end if;

  update public.activation_payment_submissions
     set status = p_decision,
         admin_note = nullif(v_note, ''),
         reviewed_by = p_admin_id,
         reviewed_at = now()
   where id = p_activation_id;

  if p_decision = 'rejected' then
    insert into public.email_outbox
      (user_id, recipient_email, subject, html_body, text_body, status, activation_submission_id, idempotency_key)
    select a.user_id, coalesce(p.contact_email, u.email), 'GenZBag activation payment needs attention',
      '<p>Your activation payment was not approved.</p><p>Reason: ' ||
      replace(replace(replace(replace(v_note, '&', '&amp;'), '<', '&lt;'), '>', '&gt;'), '"', '&quot;') ||
      '</p><p>You can submit a corrected payment reference and try again.</p>',
      'Your activation payment was not approved. Reason: ' || v_note || '. You can submit a corrected payment reference and try again.',
      'pending', a.id, 'activation_rejected_email:' || a.id::text
      from public.activation_payment_submissions a
      join public.profiles p on p.id = a.user_id
      left join auth.users u on u.id = a.user_id
     where a.id = p_activation_id and coalesce(p.contact_email, u.email) is not null
    on conflict (idempotency_key) do nothing;
  else
    insert into public.email_outbox
      (user_id, recipient_email, subject, html_body, text_body, status, activation_submission_id, idempotency_key)
    select a.user_id, coalesce(p.contact_email, u.email), 'GenZBag activation approved',
      '<p>Your ' || upper(a.package_code) || ' activation has been approved. Your GenZBag account is now active.</p>',
      'Your ' || upper(a.package_code) || ' activation has been approved. Your GenZBag account is now active.',
      'pending', a.id, 'activation_approved_email:' || a.id::text
      from public.activation_payment_submissions a
      join public.profiles p on p.id = a.user_id
      left join auth.users u on u.id = a.user_id
     where a.id = p_activation_id and coalesce(p.contact_email, u.email) is not null
    on conflict (idempotency_key) do nothing;
  end if;

  insert into public.admin_audit_logs
    (admin_id, action, target_type, target_id, details)
  values
    (p_admin_id, 'activation_' || p_decision, 'activation_submission', p_activation_id,
      jsonb_build_object('user_id', v_activation.user_id, 'package', v_activation.package_code,
        'note', nullif(v_note, ''), 'received_amount', p_received_amount,
        'received_currency', v_currency));

  return jsonb_build_object('success', true, 'activation_id', p_activation_id, 'status', p_decision);
end;
$function$;

revoke all on function public.admin_review_package_activation(uuid, text, text, numeric, text, uuid) from public, anon, authenticated;
grant execute on function public.admin_review_package_activation(uuid, text, text, numeric, text, uuid) to service_role;

create or replace function public.admin_refund_package_activation(
  p_activation_id uuid,
  p_refund_reference text,
  p_refund_amount numeric,
  p_refund_currency text,
  p_note text,
  p_admin_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_activation public.activation_payment_submissions%rowtype;
  v_commission record;
  v_reference text := btrim(coalesce(p_refund_reference, ''));
begin
  if coalesce(auth.role(), '') <> 'service_role'
     and coalesce(auth.jwt()->'app_metadata'->>'role', '') <> 'admin' then
    raise exception 'Administrator authorization required' using errcode = '42501';
  end if;
  if p_admin_id is null or v_reference !~ '^[[:print:]]{5,120}$' then
    raise exception 'A valid reviewer and actual refund transaction reference are required.';
  end if;
  if length(btrim(coalesce(p_note, ''))) < 5 then raise exception 'Provide a refund reason of at least five characters.'; end if;

  select * into v_activation
    from public.activation_payment_submissions a
   where a.id = p_activation_id and a.package_code is not null
   for update;
  if not found or v_activation.status <> 'verified' then
    raise exception 'Only a currently verified package activation can be refunded.';
  end if;
  if p_refund_amount is null or p_refund_amount <> v_activation.amount
     or upper(btrim(coalesce(p_refund_currency, ''))) <> upper(v_activation.currency) then
    raise exception 'Refund amount and currency must match the verified activation.';
  end if;

  update public.activation_payment_submissions
     set status = 'refunded',
         refund_reference = v_reference,
         refunded_amount = p_refund_amount,
         refunded_currency = upper(btrim(p_refund_currency)),
         refunded_by = p_admin_id,
         refunded_at = now(),
         admin_note = left(btrim(coalesce(p_note, '')), 500)
   where id = p_activation_id;

  update public.referrals
     set status = 'pending', qualified_at = null
   where referred_user_id = v_activation.user_id
     and status = 'qualified';

  insert into public.activation_financial_ledger
    (transaction_id, activation_submission_id, entry_type, direction, amount_ugx, metadata)
  values ('activation:' || p_activation_id::text || ':refund', p_activation_id,
    'refund', 'debit', v_activation.accounting_amount_ugx,
    jsonb_build_object('refund_reference', v_reference, 'note', left(btrim(p_note), 500)));

  for v_commission in
    select c.commission_level, c.recipient_user_id, c.amount_ugx
      from public.activation_commission_transactions c
     where c.activation_submission_id = p_activation_id and c.event_type in ('credit', 'retained')
  loop
    if v_commission.recipient_user_id is not null then
      insert into public.activation_commission_transactions
        (transaction_id, activation_submission_id, commission_level, event_type, recipient_user_id, amount_ugx, metadata)
      values ('activation:' || p_activation_id::text || ':commission:L' || v_commission.commission_level::text || ':reversal',
        p_activation_id, v_commission.commission_level, 'reversal', v_commission.recipient_user_id,
        v_commission.amount_ugx, jsonb_build_object('refund_reference', v_reference));

      insert into public.reward_ledger
        (user_id, entry_type, direction, amount, currency, reference_type, reference_id, idempotency_key, note)
      values (v_commission.recipient_user_id, 'referral_commission', 'debit', v_commission.amount_ugx,
        'UGX', 'activation_refund', p_activation_id,
        'activation_commission_reversal:' || p_activation_id::text || ':L' || v_commission.commission_level::text,
        'Reversal of referral commission due to activation refund');
    else
      insert into public.activation_commission_transactions
        (transaction_id, activation_submission_id, commission_level, event_type, recipient_user_id, amount_ugx, metadata)
      values ('activation:' || p_activation_id::text || ':commission:L' || v_commission.commission_level::text || ':retained-reversal',
        p_activation_id, v_commission.commission_level, 'retained_reversal', null,
        v_commission.amount_ugx, jsonb_build_object('refund_reference', v_reference));

      insert into public.activation_financial_ledger
        (transaction_id, activation_submission_id, entry_type, direction, amount_ugx, metadata)
      values ('activation:' || p_activation_id::text || ':unallocated:L' || v_commission.commission_level::text || ':reversal',
        p_activation_id, 'unallocated_commission', 'debit', v_commission.amount_ugx,
        jsonb_build_object('refund_reference', v_reference, 'commission_level', v_commission.commission_level));
    end if;
  end loop;

  if v_activation.accounting_amount_ugx >
     v_activation.commission_l1_ugx + v_activation.commission_l2_ugx + v_activation.commission_l3_ugx then
    insert into public.activation_financial_ledger
      (transaction_id, activation_submission_id, entry_type, direction, amount_ugx, metadata)
    values ('activation:' || p_activation_id::text || ':remainder:reversal', p_activation_id,
      'platform_remainder', 'debit',
      v_activation.accounting_amount_ugx - v_activation.commission_l1_ugx - v_activation.commission_l2_ugx - v_activation.commission_l3_ugx,
      jsonb_build_object('refund_reference', v_reference));
  end if;

  insert into public.email_outbox
    (user_id, recipient_email, subject, html_body, text_body, status, activation_submission_id, idempotency_key)
  select a.user_id, coalesce(p.contact_email, u.email), 'GenZBag activation refunded',
    '<p>Your activation was refunded and your account is no longer active.</p>',
    'Your activation was refunded and your account is no longer active.',
    'pending', a.id, 'activation_refunded_email:' || a.id::text
    from public.activation_payment_submissions a
    join public.profiles p on p.id = a.user_id
    left join auth.users u on u.id = a.user_id
   where a.id = p_activation_id and coalesce(p.contact_email, u.email) is not null
  on conflict (idempotency_key) do nothing;

  insert into public.admin_audit_logs
    (admin_id, action, target_type, target_id, details)
  values
    (p_admin_id, 'activation_refunded', 'activation_submission', p_activation_id,
      jsonb_build_object('user_id', v_activation.user_id, 'refund_reference', v_reference,
        'refund_amount', p_refund_amount, 'refund_currency', upper(btrim(p_refund_currency)),
        'note', left(btrim(p_note), 500)));

  return jsonb_build_object('success', true, 'activation_id', p_activation_id, 'status', 'refunded');
end;
$function$;

revoke all on function public.admin_refund_package_activation(uuid, text, numeric, text, text, uuid) from public, anon, authenticated;
grant execute on function public.admin_refund_package_activation(uuid, text, numeric, text, text, uuid) to service_role;

create or replace function public.admin_financial_summary()
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  a numeric(14,2) := 0;
  ac bigint := 0;
  rc numeric(14,2) := 0;
  net_commissions numeric(14,2) := 0;
  rb numeric(14,2) := 0;
  oc numeric(14,2) := 0;
  ob numeric(14,2) := 0;
  wr numeric(14,2) := 0;
  wc bigint := 0;
  wp numeric(14,2) := 0;
  pc bigint := 0;
  pi numeric(14,2) := 0;
  retained numeric(14,2) := 0;
  new_retained numeric(14,2) := 0;
begin
  if coalesce(auth.jwt()->>'role','') <> 'service_role'
     and coalesce(auth.jwt()->'app_metadata'->>'role','') <> 'admin' then
    raise exception 'Administrator authorization required' using errcode = '42501';
  end if;

  select coalesce(sum(case when direction = 'credit' then amount_ugx else -amount_ugx end), 0)
    into a
    from public.activation_financial_ledger
   where entry_type in ('activation_income', 'refund');
  select coalesce(sum(amount), 0), count(*)
    into retained, ac
    from public.activation_payment_submissions
   where status = 'verified'
     and package_code is null
     and payment_method in ('mobile_money','mtn_mobile_money','airtel_money')
     and currency = 'UGX';
  a := a + retained;
  select count(*) into ac from public.activation_payment_submissions where status = 'verified';

  select
    coalesce(sum(case when entry_type = 'referral_commission' and direction = 'credit' then amount else 0 end), 0),
    coalesce(sum(case
      when entry_type = 'referral_commission' and direction = 'credit' then amount
      when entry_type = 'referral_commission' and direction = 'debit' then -amount
      when entry_type = 'withdrawal_debit' and direction = 'debit' then -amount
      when entry_type = 'withdrawal_debit' and direction = 'credit' then amount
      when entry_type = 'withdrawal_reversal' and direction = 'credit' then amount
      when entry_type = 'withdrawal_reversal' and direction = 'debit' then -amount else 0 end), 0),
    coalesce(sum(case when entry_type in ('task_reward','adjustment') and direction = 'credit' then amount else 0 end), 0),
    coalesce(sum(case when entry_type in ('task_reward','adjustment') and direction = 'credit' then amount
                      when entry_type in ('task_reward','adjustment') and direction = 'debit' then -amount else 0 end), 0)
    into rc, rb, oc, ob
    from public.reward_ledger
   where currency = 'UGX';

  select coalesce(sum(case
    when entry_type = 'referral_commission' and direction = 'credit' then amount
    when entry_type = 'referral_commission' and direction = 'debit' then -amount
    else 0 end), 0)
    into net_commissions
    from public.reward_ledger
   where currency = 'UGX';

  select coalesce(sum(amount), 0) into pi from public.platform_income_ledger where currency = 'UGX';
  select coalesce(sum(amount_ugx), 0) into new_retained
    from public.activation_financial_ledger
   where entry_type = 'unallocated_commission'
     and direction = 'credit';
  select new_retained - coalesce((
    select sum(amount_ugx)
      from public.activation_financial_ledger
     where entry_type = 'unallocated_commission' and direction = 'debit'
  ), 0) into new_retained;
  pi := pi + new_retained;

  select coalesce(sum(amount), 0), count(*) into wr, wc
    from public.withdrawal_requests where currency = 'UGX' and status in ('pending','under_review','approved');
  select coalesce(sum(amount), 0), count(*) into wp, pc
    from public.withdrawal_requests where currency = 'UGX' and status = 'paid';

  retained := a - net_commissions - oc;
  return jsonb_build_object(
    'currency','UGX','activation_income',a,'verified_paid_activations',ac,
    'referral_commissions_credited',rc,'referral_commissions_outstanding',rb,
    'other_rewards_credited',oc,'other_rewards_outstanding',ob,
    'total_rewards_outstanding',rb+ob,'withdrawals_reserved',wr,
    'open_withdrawal_count',wc,'withdrawals_paid',wp,'paid_withdrawal_count',pc,
    'platform_unallocated_referral_income',pi,'platform_retained_before_expenses',retained,
    'welcome_bonus_excluded',true,'updated_at',now()
  );
end;
$function$;

commit;
