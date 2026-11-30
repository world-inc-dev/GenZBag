begin;

alter table public.reward_ledger
  drop constraint if exists reward_ledger_entry_type_check;
alter table public.reward_ledger
  add constraint reward_ledger_entry_type_check
  check (entry_type in (
    'task_reward',
    'referral_commission',
    'welcome_bonus',
    'adjustment',
    'withdrawal_debit',
    'withdrawal_reversal',
    'voucher_purchase',
    'client_activation_debit',
    'wallet_topup'
  ));

alter table public.withdrawal_requests
  drop constraint if exists withdrawal_requests_status_check;
alter table public.withdrawal_requests
  add constraint withdrawal_requests_status_check
  check (status in ('pending', 'under_review', 'approved', 'processing', 'rejected', 'paid', 'cancelled'));
alter table public.withdrawal_requests
  add column if not exists payout_reference text,
  add column if not exists provider_fee numeric(14,2),
  add column if not exists recipient_gets numeric(14,2),
  add column if not exists provider_total_debit numeric(14,2),
  add column if not exists payout_fee_mode text;
create unique index if not exists withdrawal_requests_payout_reference_uidx
  on public.withdrawal_requests (payout_reference)
  where payout_reference is not null;

create or replace function public.create_withdrawal_request(
  p_amount numeric,
  p_network text,
  p_mobile_number text
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_user uuid := auth.uid();
  v_network text := lower(trim(coalesce(p_network, '')));
  v_mobile text := regexp_replace(coalesce(p_mobile_number, ''), '[^0-9+]', '', 'g');
  v_balance numeric(14,2);
  v_direct_active integer;
  v_request_id uuid;
  v_fee numeric(14,2);
  v_total numeric(14,2);
begin
  if v_user is null then raise exception 'Sign in is required' using errcode = '42501'; end if;
  if not public.current_user_is_activated() then raise exception 'Your account must be activated before requesting a withdrawal'; end if;
  if p_amount is null or p_amount < 23000 or p_amount <> trunc(p_amount) then raise exception 'Enter a whole-number amount of at least UGX 23,000'; end if;
  if v_network not in ('mtn', 'airtel') then raise exception 'Choose MTN or Airtel Mobile Money'; end if;
  if length(v_mobile) < 9 or length(v_mobile) > 16 then raise exception 'Enter a valid mobile money number'; end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_user::text, 0));
  select count(*)::integer into v_direct_active
    from public.referrals r
   where r.referrer_id = v_user
     and r.status = 'qualified'
     and exists (
       select 1
         from public.activation_payment_submissions a
        where a.user_id = r.referred_user_id
          and a.status = 'verified'
     );
  if v_direct_active < 3 then raise exception 'You need at least 3 active direct referrals before withdrawing'; end if;

  v_fee := round(p_amount * 0.008, 0);
  v_total := p_amount + v_fee;
  select coalesce(sum(case when direction = 'credit' then amount else -amount end), 0)
    into v_balance
    from public.reward_ledger
   where user_id = v_user
     and currency = 'UGX'
     and entry_type in ('referral_commission', 'withdrawal_debit', 'withdrawal_reversal', 'voucher_purchase', 'client_activation_debit');
  if v_total > v_balance then raise exception 'The requested amount plus service fee exceeds your available wallet balance'; end if;
  if exists (
    select 1
      from public.withdrawal_requests
     where user_id = v_user
       and currency = 'UGX'
       and status in ('pending', 'under_review', 'approved', 'processing')
  ) then
    raise exception 'You already have a withdrawal request being processed';
  end if;

  insert into public.withdrawal_requests(user_id, amount, currency, payout_method, payout_details, status)
  values (
    v_user, p_amount, 'UGX', 'mobile_money',
    jsonb_build_object(
      'network', v_network,
      'mobile_number', v_mobile,
      'service_fee', v_fee,
      'fee_rate_percent', 0.80,
      'net_receive', p_amount,
      'total_deducted', v_total
    ),
    'pending'
  )
  returning id into v_request_id;
  insert into public.reward_ledger(user_id, entry_type, direction, amount, currency, reference_type, reference_id, idempotency_key, note)
  values (
    v_user, 'withdrawal_debit', 'debit', v_total, 'UGX', 'withdrawal_request', v_request_id,
    'withdrawal-debit:' || v_request_id::text,
    'Withdrawal amount and 0.80% service fee reserved for request ' || v_request_id::text
  );
  return jsonb_build_object(
    'success', true, 'request_id', v_request_id, 'amount', p_amount,
    'service_fee', v_fee, 'fee_rate_percent', 0.80, 'net_receive', p_amount,
    'total_deducted', v_total, 'status', 'pending'
  );
end;
$function$;

create table if not exists public.wallet_topup_intents (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  transaction_reference text not null unique,
  payer_phone text not null,
  expected_amount numeric(14,2) not null check (expected_amount > 0 and expected_amount = trunc(expected_amount)),
  currency text not null default 'UGX' check (currency = 'UGX'),
  provider_fee numeric(14,2),
  credited_amount numeric(14,2),
  status text not null default 'initiating'
    check (status in ('initiating', 'pending', 'processing', 'confirmed', 'failed', 'disputed')),
  provider_reference text,
  provider_status text,
  failure_reason text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  completed_at timestamptz,
  constraint wallet_topup_fee_nonnegative check (provider_fee is null or provider_fee >= 0),
  constraint wallet_topup_credit_nonnegative check (credited_amount is null or credited_amount >= 0)
);

create index if not exists wallet_topup_intents_user_created_idx
  on public.wallet_topup_intents (user_id, created_at desc);
create unique index if not exists wallet_topup_one_open_user_uidx
  on public.wallet_topup_intents (user_id)
  where status in ('initiating', 'pending', 'processing');
alter table public.wallet_topup_intents enable row level security;
revoke all on public.wallet_topup_intents from anon, authenticated;
grant select on public.wallet_topup_intents to authenticated;
drop policy if exists wallet_topups_select_own on public.wallet_topup_intents;
create policy wallet_topups_select_own
  on public.wallet_topup_intents
  for select to authenticated
  using ((select auth.uid()) = user_id);

create table if not exists public.wallet_topup_webhook_events (
  id uuid primary key default gen_random_uuid(),
  topup_id uuid references public.wallet_topup_intents(id) on delete set null,
  transaction_reference text not null,
  event_type text not null,
  provider_status text not null,
  amount numeric(14,2),
  provider_fee numeric(14,2),
  net_amount numeric(14,2),
  currency text,
  payload_sha256 text not null check (payload_sha256 ~ '^[0-9a-f]{64}$'),
  outcome text not null,
  created_at timestamptz not null default now(),
  unique (transaction_reference, event_type, payload_sha256)
);
alter table public.wallet_topup_webhook_events enable row level security;
revoke all on public.wallet_topup_webhook_events from anon, authenticated;

create table if not exists public.withdrawal_payout_events (
  id uuid primary key default gen_random_uuid(),
  withdrawal_request_id uuid references public.withdrawal_requests(id) on delete set null,
  payout_reference text not null,
  provider_status text not null,
  amount numeric(14,2),
  provider_fee numeric(14,2),
  recipient_gets numeric(14,2),
  total_debit numeric(14,2),
  currency text,
  fee_mode text,
  payload_sha256 text not null check (payload_sha256 ~ '^[0-9a-f]{64}$'),
  outcome text not null,
  created_at timestamptz not null default now(),
  unique (payout_reference, payload_sha256)
);
alter table public.withdrawal_payout_events enable row level security;
revoke all on public.withdrawal_payout_events from anon, authenticated;

create or replace function public.create_obpay_wallet_topup_intent(
  p_user_id uuid,
  p_amount numeric,
  p_payer_phone text
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_phone text := regexp_replace(coalesce(p_payer_phone, ''), '[^0-9+]', '', 'g');
  v_reference text := 'GB-TU-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 32));
  v_id uuid;
begin
  if coalesce(auth.role(), '') <> 'service_role' then
    raise exception 'Trusted payment service authorization required' using errcode = '42501';
  end if;
  if p_user_id is null or p_amount is null or p_amount < 1 or p_amount > 10000000 or p_amount <> trunc(p_amount) then
    raise exception 'Enter a whole UGX amount from 1 to 10,000,000.';
  end if;
  if length(regexp_replace(v_phone, '[^0-9]', '', 'g')) < 9
     or length(regexp_replace(v_phone, '[^0-9]', '', 'g')) > 15 then
    raise exception 'Enter a valid Uganda mobile-money number.';
  end if;
  if not exists (
    select 1
      from public.activation_payment_submissions a
     where a.user_id = p_user_id and a.status = 'verified'
  ) then
    raise exception 'Activate your account before adding wallet funds.';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(p_user_id::text, 0));
  if exists (
    select 1
      from public.wallet_topup_intents t
     where t.user_id = p_user_id
       and t.status in ('initiating', 'pending', 'processing')
  ) then
    raise exception 'You already have a top-up awaiting confirmation. Check its status before starting another.';
  end if;

  insert into public.wallet_topup_intents
    (user_id, transaction_reference, payer_phone, expected_amount, currency, status)
  values
    (p_user_id, v_reference, v_phone, p_amount, 'UGX', 'initiating')
  returning id into v_id;

  return jsonb_build_object(
    'success', true,
    'topup_id', v_id,
    'reference', v_reference,
    'amount', p_amount,
    'currency', 'UGX'
  );
end;
$function$;
revoke all on function public.create_obpay_wallet_topup_intent(uuid, numeric, text) from public, anon, authenticated;
grant execute on function public.create_obpay_wallet_topup_intent(uuid, numeric, text) to service_role;

create or replace function public.record_obpay_wallet_topup_response(
  p_reference text,
  p_status text,
  p_provider_reference text default null,
  p_failure_reason text default null
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_topup public.wallet_topup_intents%rowtype;
  v_status text := lower(btrim(coalesce(p_status, '')));
begin
  if coalesce(auth.role(), '') <> 'service_role' then
    raise exception 'Trusted payment service authorization required' using errcode = '42501';
  end if;
  if v_status not in ('pending', 'processing', 'failed') then
    raise exception 'Invalid ObPay collection response status.';
  end if;
  select * into v_topup
    from public.wallet_topup_intents
   where transaction_reference = btrim(coalesce(p_reference, ''))
   for update;
  if not found then raise exception 'Wallet top-up reference was not found.'; end if;
  if v_topup.status in ('confirmed', 'failed', 'disputed') then
    return jsonb_build_object('success', true, 'status', v_topup.status, 'duplicate', true);
  end if;

  update public.wallet_topup_intents
     set status = case when v_status = 'failed' then 'failed' else v_status end,
         provider_reference = coalesce(nullif(btrim(coalesce(p_provider_reference, '')), ''), provider_reference),
         failure_reason = case when v_status = 'failed' then left(nullif(btrim(coalesce(p_failure_reason, '')), ''), 500) else failure_reason end,
         provider_status = upper(v_status),
         updated_at = now()
   where id = v_topup.id;
  return jsonb_build_object('success', true, 'status', v_status, 'topup_id', v_topup.id);
end;
$function$;
revoke all on function public.record_obpay_wallet_topup_response(text, text, text, text) from public, anon, authenticated;
grant execute on function public.record_obpay_wallet_topup_response(text, text, text, text) to service_role;

create or replace function public.process_obpay_wallet_topup_status(
  p_reference text,
  p_event text,
  p_status text,
  p_amount numeric,
  p_provider_fee numeric,
  p_net_amount numeric,
  p_currency text,
  p_provider_reference text,
  p_payload_sha256 text
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_topup public.wallet_topup_intents%rowtype;
  v_status text := lower(btrim(coalesce(p_status, '')));
  v_currency text := upper(btrim(coalesce(p_currency, '')));
  v_outcome text;
  v_fee numeric(14,2);
  v_credit numeric(14,2);
  v_final_status text;
begin
  if coalesce(auth.role(), '') <> 'service_role' then
    raise exception 'Trusted payment service authorization required' using errcode = '42501';
  end if;
  if p_event is null
     or p_event not in ('collection.success', 'collection.failed', 'status.check')
     or v_status not in ('success', 'failed')
     or p_amount is null or p_amount <= 0
     or v_currency <> 'UGX'
     or coalesce(p_payload_sha256, '') !~ '^[0-9a-f]{64}$' then
    raise exception 'Invalid ObPay wallet top-up status fields.';
  end if;

  select * into v_topup
    from public.wallet_topup_intents
   where transaction_reference = btrim(coalesce(p_reference, ''))
   for update;
  if not found then return jsonb_build_object('success', true, 'outcome', 'unmatched_reference'); end if;

  if p_amount <> v_topup.expected_amount or v_currency <> v_topup.currency then
    update public.wallet_topup_intents
       set status = 'disputed',
           provider_status = upper(v_status),
           provider_reference = nullif(btrim(coalesce(p_provider_reference, '')), ''),
           failure_reason = 'Verified ObPay amount or currency did not match the saved top-up.',
           updated_at = now()
     where id = v_topup.id;
    v_outcome := 'amount_or_currency_mismatch';
  elsif v_topup.status = 'confirmed' then
    v_outcome := 'duplicate_confirmed_payment';
  elsif v_topup.status = 'failed' and v_status = 'failed' then
    v_outcome := 'duplicate_failed_payment';
  elsif v_topup.status in ('failed', 'disputed') and v_status = 'success' then
    update public.wallet_topup_intents
       set status = 'disputed',
           provider_status = 'SUCCESS_AFTER_TERMINAL_FAILURE',
           failure_reason = 'A verified success arrived after a terminal top-up status; manual reconciliation is required.',
           updated_at = now()
     where id = v_topup.id;
    v_outcome := 'terminal_status_conflict';
  elsif v_status = 'failed' then
    update public.wallet_topup_intents
       set status = 'failed',
           provider_status = 'FAILED',
           provider_reference = nullif(btrim(coalesce(p_provider_reference, '')), ''),
           updated_at = now()
     where id = v_topup.id;
    v_outcome := 'payment_failed';
  else
    if p_provider_fee is null or p_net_amount is null
       or p_provider_fee < 0 or p_provider_fee > p_amount
       or p_provider_fee <> trunc(p_provider_fee)
       or p_net_amount <> p_amount - p_provider_fee then
      update public.wallet_topup_intents
         set status = 'disputed',
             provider_status = 'SUCCESS_FEE_UNVERIFIED',
             provider_reference = nullif(btrim(coalesce(p_provider_reference, '')), ''),
             failure_reason = 'ObPay did not provide a matching verified collection fee and net amount.',
             updated_at = now()
       where id = v_topup.id;
      v_outcome := 'fee_mismatch';
    else
      v_fee := p_provider_fee;
      v_credit := p_net_amount;
      if v_topup.status in ('confirmed', 'disputed') then
        v_outcome := 'terminal_status_conflict';
      else
        update public.wallet_topup_intents
           set status = 'confirmed',
               provider_fee = v_fee,
               credited_amount = v_credit,
               provider_status = 'SUCCESS',
               provider_reference = nullif(btrim(coalesce(p_provider_reference, '')), ''),
               failure_reason = null,
               completed_at = now(),
               updated_at = now()
         where id = v_topup.id;

        insert into public.reward_ledger
          (user_id, entry_type, direction, amount, currency, reference_type, reference_id, idempotency_key, note)
        values
          (v_topup.user_id, 'wallet_topup', 'credit', v_credit, 'UGX', 'wallet_topup', v_topup.id,
           'wallet_topup:' || v_topup.id::text,
           'Verified ObPay wallet top-up net of provider fee; reference ' || v_topup.transaction_reference)
        on conflict (idempotency_key) do nothing;
        v_outcome := 'credited';
      end if;
    end if;
  end if;

  insert into public.wallet_topup_webhook_events
    (topup_id, transaction_reference, event_type, provider_status, amount, provider_fee, net_amount, currency, payload_sha256, outcome)
  values
    (v_topup.id, v_topup.transaction_reference, p_event, upper(v_status), p_amount,
     p_provider_fee, p_net_amount, v_currency, p_payload_sha256, v_outcome)
  on conflict (transaction_reference, event_type, payload_sha256) do nothing;

  v_final_status := case
    when v_outcome in ('credited', 'duplicate_confirmed_payment') then 'confirmed'
    when v_outcome in ('payment_failed', 'duplicate_failed_payment') then 'failed'
    when v_outcome in ('amount_or_currency_mismatch', 'terminal_status_conflict', 'fee_mismatch') then 'disputed'
    else v_topup.status
  end;
  return jsonb_build_object(
    'success', true,
    'topup_id', v_topup.id,
    'status', v_final_status,
    'credited_amount', case when v_final_status = 'confirmed' then coalesce(v_credit, v_topup.credited_amount) else null end,
    'outcome', v_outcome
  );
end;
$function$;
revoke all on function public.process_obpay_wallet_topup_status(text, text, text, numeric, numeric, numeric, text, text, text) from public, anon, authenticated;
grant execute on function public.process_obpay_wallet_topup_status(text, text, text, numeric, numeric, numeric, text, text, text) to service_role;

create or replace function public.begin_obpay_withdrawal(p_request_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_req public.withdrawal_requests%rowtype;
  v_reference text;
begin
  if coalesce(auth.role(), '') <> 'service_role' then
    raise exception 'Trusted payment service authorization required' using errcode = '42501';
  end if;
  select * into v_req
    from public.withdrawal_requests
   where id = p_request_id
   for update;
  if not found then raise exception 'Withdrawal request not found.'; end if;
  if v_req.status = 'processing' and v_req.payout_reference is not null then
    return jsonb_build_object(
      'success', true, 'duplicate', true, 'request_id', v_req.id,
      'reference', v_req.payout_reference, 'amount', v_req.amount,
      'currency', v_req.currency, 'payout_details', v_req.payout_details
    );
  end if;
  if v_req.status <> 'pending' then
    raise exception 'Only a pending withdrawal can be sent automatically.';
  end if;

  v_reference := 'GB-WD-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 32));
  update public.withdrawal_requests
     set status = 'processing',
         payout_reference = v_reference,
         payout_details = payout_details || jsonb_build_object('payout_provider', 'OBPay', 'payout_reference', v_reference),
         admin_note = 'Automatic ObPay payout submitted; awaiting verified provider status.',
         reviewed_at = now()
   where id = v_req.id;

  return jsonb_build_object(
    'success', true, 'duplicate', false, 'request_id', v_req.id,
    'reference', v_reference, 'amount', v_req.amount,
    'currency', v_req.currency, 'payout_details', v_req.payout_details
  );
end;
$function$;
revoke all on function public.begin_obpay_withdrawal(uuid) from public, anon, authenticated;
grant execute on function public.begin_obpay_withdrawal(uuid) to service_role;

create or replace function public.process_obpay_withdrawal_status(
  p_reference text,
  p_status text,
  p_amount numeric,
  p_provider_fee numeric,
  p_recipient_gets numeric,
  p_total_debit numeric,
  p_currency text,
  p_fee_mode text,
  p_payload_sha256 text
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_req public.withdrawal_requests%rowtype;
  v_status text := lower(btrim(coalesce(p_status, '')));
  v_mode text := lower(btrim(coalesce(p_fee_mode, '')));
  v_currency text := upper(btrim(coalesce(p_currency, '')));
  v_outcome text;
  v_final_status text;
  v_total numeric(14,2);
begin
  if coalesce(auth.role(), '') <> 'service_role' then
    raise exception 'Trusted payment service authorization required' using errcode = '42501';
  end if;
  if v_status not in ('success', 'failed')
     or p_amount is null or p_amount <= 0
     or v_currency <> 'UGX'
     or coalesce(p_payload_sha256, '') !~ '^[0-9a-f]{64}$' then
    raise exception 'Invalid ObPay payout status fields.';
  end if;

  select * into v_req
    from public.withdrawal_requests
   where payout_reference = btrim(coalesce(p_reference, ''))
   for update;
  if not found then return jsonb_build_object('success', true, 'outcome', 'unmatched_reference'); end if;

  insert into public.withdrawal_payout_events
    (withdrawal_request_id, payout_reference, provider_status, amount, provider_fee, recipient_gets, total_debit, currency, fee_mode, payload_sha256, outcome)
  values
    (v_req.id, v_req.payout_reference, upper(v_status), p_amount, p_provider_fee,
     p_recipient_gets, p_total_debit, v_currency, v_mode, p_payload_sha256, 'received')
  on conflict (payout_reference, payload_sha256) do nothing;

  if v_req.status = 'paid' then
    if v_status = 'failed' then
      v_outcome := 'terminal_status_conflict';
      update public.withdrawal_requests
         set admin_note = 'ObPay reported a failed status after this payout was recorded as paid; manual reconciliation required.'
       where id = v_req.id;
    else
      v_outcome := 'duplicate_paid_payout';
    end if;
  elsif v_req.status = 'rejected' then
    if v_status = 'success' then
      v_outcome := 'terminal_status_conflict';
      update public.withdrawal_requests
         set admin_note = 'ObPay reported a successful payout after the failed request was reversed; manual reconciliation required.'
       where id = v_req.id;
    else
      v_outcome := 'duplicate_failed_payout';
    end if;
  elsif v_req.status <> 'processing' then
    v_outcome := 'unexpected_request_state';
  elsif p_amount <> v_req.amount or v_currency <> v_req.currency then
    v_outcome := 'amount_or_currency_mismatch';
    update public.withdrawal_requests
       set admin_note = 'ObPay payout details did not match the reserved request; manual reconciliation required.'
     where id = v_req.id;
  elsif v_status = 'success' and (
    v_mode <> 'amount'
    or p_provider_fee is null or p_recipient_gets is null or p_total_debit is null
    or p_provider_fee < 0 or p_recipient_gets < 0
    or p_total_debit <> p_amount
    or p_recipient_gets + p_provider_fee <> p_amount
  ) then
    v_outcome := 'fee_mode_or_amount_mismatch';
    update public.withdrawal_requests
       set admin_note = 'ObPay confirmed a payout with unexpected fee or recipient amounts; manual reconciliation required.',
           payout_details = payout_details || jsonb_build_object(
             'provider_fee_mode', v_mode,
             'provider_fee', p_provider_fee,
             'provider_recipient_gets', p_recipient_gets,
             'provider_total_debit', p_total_debit
           )
     where id = v_req.id;
  elsif v_status = 'success' then
    update public.withdrawal_requests
       set status = 'paid',
           provider_reference = v_req.payout_reference,
           provider_fee = p_provider_fee,
           recipient_gets = p_recipient_gets,
           provider_total_debit = p_total_debit,
           payout_fee_mode = v_mode,
           payout_details = payout_details || jsonb_build_object(
             'provider_fee_mode', v_mode,
             'provider_fee', p_provider_fee,
             'provider_recipient_gets', p_recipient_gets,
             'provider_total_debit', p_total_debit
           ),
           admin_note = 'Payout success verified directly with ObPay.',
           paid_at = now()
     where id = v_req.id;
    v_outcome := 'payout_paid';
  else
    v_total := coalesce(
      (v_req.payout_details->>'total_deducted')::numeric,
      v_req.amount + coalesce((v_req.payout_details->>'service_fee')::numeric, 0),
      v_req.amount
    );
    update public.withdrawal_requests
       set status = 'rejected',
           admin_note = 'ObPay confirmed the payout failed; reserved funds were returned.',
           provider_reference = v_req.payout_reference
     where id = v_req.id;
    insert into public.reward_ledger
      (user_id, entry_type, direction, amount, currency, reference_type, reference_id, idempotency_key, note)
    values
      (v_req.user_id, 'withdrawal_reversal', 'credit', v_total, v_req.currency,
       'withdrawal_request', v_req.id, 'withdrawal-reversal:' || v_req.id::text,
       'Withdrawal reservation returned after verified ObPay payout failure ' || v_req.id::text)
    on conflict (idempotency_key) do nothing;
    v_outcome := 'payout_failed_and_reversed';
  end if;

  update public.withdrawal_payout_events
     set outcome = v_outcome
   where payout_reference = v_req.payout_reference
     and payload_sha256 = p_payload_sha256;
  v_final_status := case
    when v_outcome = 'payout_paid' or v_req.status = 'paid' then 'paid'
    when v_outcome = 'payout_failed_and_reversed' or v_req.status = 'rejected' then 'rejected'
    else 'processing'
  end;
  return jsonb_build_object('success', true, 'request_id', v_req.id, 'status', v_final_status, 'outcome', v_outcome);
end;
$function$;
revoke all on function public.process_obpay_withdrawal_status(text, text, numeric, numeric, numeric, numeric, text, text, text) from public, anon, authenticated;
grant execute on function public.process_obpay_withdrawal_status(text, text, numeric, numeric, numeric, numeric, text, text, text) to service_role;

create or replace function public.buy_member_vouchers(p_quantity integer)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_user uuid := auth.uid();
  v_balance numeric;
  v_total numeric;
  v_i integer;
  v_id uuid;
  v_code text;
  v_count integer := 0;
begin
  if v_user is null then raise exception 'Please sign in to buy vouchers.'; end if;
  if not public.current_user_is_activated() then raise exception 'Your account must be activated before you can purchase vouchers.'; end if;
  if p_quantity is null or p_quantity < 1 or p_quantity > 20 then raise exception 'Choose between 1 and 20 vouchers per purchase.'; end if;

  perform pg_advisory_xact_lock(hashtextextended(v_user::text, 0));
  select coalesce(sum(case when direction = 'credit' then amount else -amount end), 0)
    into v_balance
    from public.reward_ledger
   where user_id = v_user
     and currency = 'UGX'
     and entry_type in ('referral_commission', 'withdrawal_debit', 'withdrawal_reversal', 'voucher_purchase', 'client_activation_debit', 'wallet_topup');

  v_total := p_quantity * 18500;
  if v_balance < v_total then
    raise exception 'Insufficient available balance. Your available balance is UGX %.', to_char(greatest(v_balance, 0), 'FM999,999,999');
  end if;

  for v_i in 1..p_quantity loop
    v_id := gen_random_uuid();
    v_code := upper(encode(gen_random_bytes(5), 'hex'));
    insert into public.member_vouchers(id, owner_id, voucher_code) values(v_id, v_user, v_code);
    insert into public.reward_ledger(user_id, entry_type, direction, amount, currency, reference_type, reference_id, idempotency_key, note)
    values(v_user, 'voucher_purchase', 'debit', 18500, 'UGX', 'member_voucher', v_id, 'voucher_purchase:' || v_id::text, 'Purchase of GenZBag activation voucher ' || v_code);
    v_count := v_count + 1;
  end loop;

  return jsonb_build_object('success', true, 'quantity', v_count, 'total', v_total, 'available_balance', v_balance - v_total);
end;
$function$;

create or replace function public.pay_for_downline_client(p_username text, p_amount numeric)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_payer uuid := auth.uid();
  v_client uuid;
  v_country text;
  v_balance numeric;
  v_paid numeric;
  v_remaining numeric;
  v_submission uuid;
  v_contribution uuid;
  v_username text;
  v_amount numeric;
begin
  if v_payer is null then raise exception 'Please sign in to continue.'; end if;
  if not public.current_user_is_activated() then raise exception 'Your account must be activated before paying for a client.'; end if;
  if p_username is null or length(btrim(p_username)) < 3 then raise exception 'Enter a valid client username.'; end if;
  if p_amount is null or p_amount <= 0 or p_amount <> trunc(p_amount) then raise exception 'Enter a whole-number amount greater than UGX 0.'; end if;

  perform pg_advisory_xact_lock(hashtextextended(v_payer::text, 0));
  select id, country, username
    into v_client, v_country, v_username
    from public.profiles
   where lower(username) = lower(btrim(p_username))
     and referred_by = v_payer
   limit 1;
  if v_client is null then raise exception 'That username is not your direct downline member.'; end if;

  perform pg_advisory_xact_lock(hashtextextended(v_client::text, 1));
  if lower(coalesce(v_country, '')) not in ('uganda', 'ug') then
    raise exception 'You can only pay activation fees for clients registered in Uganda.';
  end if;
  if exists(select 1 from public.activation_payment_submissions where user_id = v_client and status in ('pending', 'verified')) then
    raise exception 'This client already has a pending or completed activation payment.';
  end if;

  select coalesce(sum(amount), 0)
    into v_paid
    from public.client_activation_contributions
   where client_id = v_client;
  select coalesce(sum(case when direction = 'credit' then amount else -amount end), 0)
    into v_balance
    from public.reward_ledger
   where user_id = v_payer
     and currency = 'UGX'
     and entry_type in ('referral_commission', 'withdrawal_debit', 'withdrawal_reversal', 'voucher_purchase', 'client_activation_debit', 'wallet_topup');

  v_remaining := 18500 - v_paid;
  if v_remaining <= 0 then
    insert into public.activation_payment_submissions(user_id, amount, currency, payment_method, payment_reference, status)
    values(v_client, 18500, 'UGX', 'sponsor_wallet', 'SPONSOR-WALLET-' || v_client::text, 'verified')
    returning id into v_submission;
    update public.client_activation_contributions
       set activation_submission_id = v_submission
     where client_id = v_client
       and activation_submission_id is null;
    return jsonb_build_object(
      'success', true, 'username', v_username, 'amount_paid_now', 0,
      'total_paid', v_paid, 'activation_fee', 18500, 'remaining', 0,
      'activated', true, 'available_balance', v_balance, 'contribution_id', null
    );
  end if;

  v_amount := p_amount;
  if v_amount > v_remaining then
    raise exception 'The remaining activation amount is UGX %.', to_char(v_remaining, 'FM999,999,999');
  end if;
  if v_balance < v_amount then
    raise exception 'Insufficient available balance. Your available balance is UGX %.', to_char(greatest(v_balance, 0), 'FM999,999,999');
  end if;

  insert into public.client_activation_contributions(payer_id, client_id, amount)
  values(v_payer, v_client, v_amount)
  returning id into v_contribution;
  insert into public.reward_ledger(user_id, entry_type, direction, amount, currency, reference_type, reference_id, idempotency_key, note)
  values(v_payer, 'client_activation_debit', 'debit', v_amount, 'UGX', 'client_activation_contribution', v_contribution, 'client_activation_debit:' || v_contribution::text, 'Payment toward activation of @' || v_username);

  v_paid := v_paid + v_amount;
  v_remaining := greatest(0, 18500 - v_paid);
  if v_remaining = 0 then
    insert into public.activation_payment_submissions(user_id, amount, currency, payment_method, payment_reference, status)
    values(v_client, 18500, 'UGX', 'sponsor_wallet', 'SPONSOR-WALLET-' || v_client::text, 'verified')
    returning id into v_submission;
    update public.client_activation_contributions
       set activation_submission_id = v_submission
     where client_id = v_client
       and activation_submission_id is null;
  end if;

  return jsonb_build_object(
    'success', true, 'username', v_username, 'amount_paid_now', v_amount,
    'total_paid', v_paid, 'activation_fee', 18500, 'remaining', v_remaining,
    'activated', v_remaining = 0, 'available_balance', v_balance - v_amount,
    'contribution_id', v_contribution
  );
end;
$function$;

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
  topup_gross numeric(14,2) := 0;
  topup_fees numeric(14,2) := 0;
  topup_credited numeric(14,2) := 0;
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
   where entry_type = 'unallocated_commission' and direction = 'credit';
  select new_retained - coalesce((
    select sum(amount_ugx)
      from public.activation_financial_ledger
     where entry_type = 'unallocated_commission' and direction = 'debit'
  ), 0) into new_retained;
  pi := pi + new_retained;

  select coalesce(sum(amount), 0), count(*) into wr, wc
    from public.withdrawal_requests
   where currency = 'UGX' and status in ('pending','under_review','approved','processing');
  select coalesce(sum(amount), 0), count(*) into wp, pc
    from public.withdrawal_requests where currency = 'UGX' and status = 'paid';
  select coalesce(sum(expected_amount), 0), coalesce(sum(provider_fee), 0), coalesce(sum(credited_amount), 0)
    into topup_gross, topup_fees, topup_credited
    from public.wallet_topup_intents where status = 'confirmed';

  retained := a - net_commissions - oc;
  return jsonb_build_object(
    'currency','UGX','activation_income',a,'verified_paid_activations',ac,
    'referral_commissions_credited',rc,'referral_commissions_outstanding',rb,
    'other_rewards_credited',oc,'other_rewards_outstanding',ob,
    'total_rewards_outstanding',rb+ob,'withdrawals_reserved',wr,
    'open_withdrawal_count',wc,'withdrawals_paid',wp,'paid_withdrawal_count',pc,
    'wallet_topups_gross',topup_gross,'wallet_topup_provider_fees',topup_fees,
    'wallet_topups_net_credited',topup_credited,
    'platform_unallocated_referral_income',pi,'platform_retained_before_expenses',retained,
    'welcome_bonus_excluded',true,'updated_at',now()
  );
end;
$function$;

commit;
