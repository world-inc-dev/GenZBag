alter table public.activation_payment_attempts
  alter column payment_provider set default 'OBPay';

alter table public.activation_payment_attempts
  drop constraint if exists activation_payment_attempts_provider_check;
alter table public.activation_payment_attempts
  add constraint activation_payment_attempts_provider_check
  check (provider in ('MTN', 'AIRTEL', 'OBPay', 'OBPAY', 'SANDBOX'));

alter table public.activation_payment_webhook_events
  drop constraint if exists activation_payment_webhook_events_event_type_check;
alter table public.activation_payment_webhook_events
  add constraint activation_payment_webhook_events_event_type_check
  check (event_type in (
    'collection.success',
    'collection.failed',
    'payment.completed',
    'payment.failed',
    'payment.expired',
    'test.ping'
  ));

create or replace function public.create_obpay_activation_attempt(
  p_quote_id uuid,
  p_user_id uuid,
  p_payer_phone text
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_quote public.activation_payment_quotes%rowtype;
  v_profile_phone text;
  v_payer_digits text := regexp_replace(coalesce(p_payer_phone, ''), '[^0-9]', '', 'g');
  v_reference text := 'GB-OBP-' || upper(replace(gen_random_uuid()::text, '-', ''));
  v_attempt_id uuid;
begin
  if coalesce(auth.role(), '') <> 'service_role' then
    raise exception 'Trusted payment service authorization required' using errcode = '42501';
  end if;
  if p_user_id is null or p_quote_id is null or length(v_payer_digits) < 7 or length(v_payer_digits) > 15 then
    raise exception 'A valid customer, quote, and payer phone are required.';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(p_user_id::text, 0));
  select regexp_replace(coalesce(p.phone, ''), '[^0-9]', '', 'g')
    into v_profile_phone
    from public.profiles p
   where p.id = p_user_id
   for update;
  if v_profile_phone is null or v_payer_digits <> v_profile_phone then
    raise exception 'The payment phone number must match the customer registered phone number.';
  end if;

  select * into v_quote
    from public.activation_payment_quotes q
   where q.id = p_quote_id and q.user_id = p_user_id
   for update;
  if not found or v_quote.used_at is not null or v_quote.expires_at <= now() then
    raise exception 'The activation quote is invalid, expired, or already used.';
  end if;
  if v_quote.country_group not in ('uganda', 'east_africa') then
    raise exception 'ObPay Mobile Money is not configured for this country group.';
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
     payment_provider, provider, expected_amount, currency, accounting_amount_ugx,
     commission_l1_ugx, commission_l2_ugx, commission_l3_ugx,
     fx_rate, fx_provider, fx_as_of, payer_phone, transaction_reference, status)
  values
    (p_user_id, v_quote.id, v_quote.package_code, v_quote.country_code, v_quote.country_group,
     v_quote.payment_method, 'OBPay', 'OBPay',
     v_quote.expected_amount, v_quote.currency, v_quote.accounting_amount_ugx,
     v_quote.commission_l1_ugx, v_quote.commission_l2_ugx, v_quote.commission_l3_ugx,
     v_quote.fx_rate, v_quote.fx_provider, v_quote.fx_as_of, btrim(p_payer_phone), v_reference, 'initiating')
  returning id into v_attempt_id;

  update public.activation_payment_quotes set used_at = now() where id = v_quote.id;
  return jsonb_build_object(
    'success', true,
    'attempt_id', v_attempt_id,
    'reference', v_reference,
    'amount', v_quote.expected_amount,
    'currency', v_quote.currency,
    'package_code', v_quote.package_code
  );
end;
$function$;

revoke all on function public.create_obpay_activation_attempt(uuid, uuid, text) from public, anon, authenticated;
grant execute on function public.create_obpay_activation_attempt(uuid, uuid, text) to service_role;

create or replace function public.record_obpay_collection_response(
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
  v_attempt public.activation_payment_attempts%rowtype;
begin
  if coalesce(auth.role(), '') <> 'service_role' then
    raise exception 'Trusted payment service authorization required' using errcode = '42501';
  end if;
  select * into v_attempt
    from public.activation_payment_attempts
   where transaction_reference = btrim(p_reference)
   for update;
  if not found then raise exception 'ObPay payment attempt not found.'; end if;
  if p_status not in ('initiating', 'pending', 'processing', 'completed', 'failed', 'expired', 'disputed') then
    raise exception 'Invalid ObPay attempt status.';
  end if;

  update public.activation_payment_attempts
     set status = p_status,
         provider_transaction_id = coalesce(nullif(btrim(coalesce(p_provider_reference, '')), ''), provider_transaction_id),
         provider_reference = nullif(btrim(coalesce(p_provider_reference, '')), ''),
         failure_reason = left(nullif(btrim(coalesce(p_failure_reason, '')), ''), 500),
         completed_at = case when p_status in ('completed', 'failed', 'expired') then now() else completed_at end,
         updated_at = now()
   where id = v_attempt.id;
  return jsonb_build_object('success', true, 'attempt_id', v_attempt.id, 'status', p_status);
end;
$function$;

revoke all on function public.record_obpay_collection_response(text, text, text, text) from public, anon, authenticated;
grant execute on function public.record_obpay_collection_response(text, text, text, text) to service_role;

create or replace function public.process_obpay_activation_status(
  p_reference text,
  p_status text,
  p_amount numeric,
  p_currency text
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_attempt public.activation_payment_attempts%rowtype;
  v_activation_id uuid;
  v_event text;
begin
  if coalesce(auth.role(), '') <> 'service_role' then
    raise exception 'Trusted payment service authorization required' using errcode = '42501';
  end if;
  select * into v_attempt
    from public.activation_payment_attempts
   where transaction_reference = btrim(p_reference)
   for update;
  if not found then return jsonb_build_object('success', true, 'outcome', 'unmatched_reference'); end if;
  if p_status = 'success' then v_event := 'collection.success';
  elsif p_status = 'failed' then v_event := 'collection.failed';
  else return jsonb_build_object('success', true, 'outcome', 'still_pending');
  end if;

  if p_amount <> v_attempt.expected_amount or upper(btrim(p_currency)) <> upper(v_attempt.currency) then
    update public.activation_payment_attempts
       set status = 'disputed',
           failure_reason = 'ObPay status amount or currency did not match the quote.',
           updated_at = now()
     where id = v_attempt.id;
    return jsonb_build_object('success', true, 'outcome', 'amount_or_currency_mismatch');
  end if;

  if v_attempt.status = 'completed' then
    return jsonb_build_object('success', true, 'outcome', 'duplicate_completed_transaction',
      'activation_submission_id', v_attempt.activation_submission_id);
  end if;

  if v_event = 'collection.failed' then
    update public.activation_payment_attempts
       set status = 'failed',
           completed_at = now(),
           updated_at = now()
     where id = v_attempt.id;
    return jsonb_build_object('success', true, 'outcome', 'collection_failed');
  end if;

  perform pg_advisory_xact_lock(hashtextextended(v_attempt.user_id::text, 0));
  if exists (
    select 1 from public.activation_payment_submissions a
     where a.user_id = v_attempt.user_id and a.status in ('pending', 'verified')
  ) then
    update public.activation_payment_attempts
       set status = 'disputed',
           failure_reason = 'A pending or active activation already exists for this member.',
           updated_at = now()
     where id = v_attempt.id;
    return jsonb_build_object('success', true, 'outcome', 'member_already_has_activation');
  end if;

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
     v_attempt.payer_phone, v_attempt.quote_id, 'OBPay',
     v_attempt.transaction_reference, 'obpay_status_lookup')
  returning id into v_activation_id;

  update public.activation_payment_attempts
     set status = 'completed',
         provider_transaction_id = coalesce(provider_transaction_id, transaction_reference),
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
    '<p>Your ' || upper(a.package_code) || ' package payment was confirmed by ObPay. Your GenZBag account is active.</p>',
    'Your ' || upper(a.package_code) || ' package payment was confirmed by ObPay. Your GenZBag account is active.',
    'pending', a.id, 'activation_obpay_confirmation_email:' || a.id::text
    from public.activation_payment_submissions a
    join public.profiles p on p.id = a.user_id
    left join auth.users u on u.id = a.user_id
   where a.id = v_activation_id and coalesce(p.contact_email, u.email) is not null
  on conflict (idempotency_key) do nothing;

  return jsonb_build_object('success', true, 'outcome', 'activated',
    'activation_submission_id', v_activation_id);
end;
$function$;

revoke all on function public.process_obpay_activation_status(text, text, numeric, text) from public, anon, authenticated;
grant execute on function public.process_obpay_activation_status(text, text, numeric, text) to service_role;

create or replace function public.process_obpay_activation_webhook(
  p_reference text,
  p_event text,
  p_status text,
  p_amount numeric,
  p_currency text,
  p_provider_reference text,
  p_payload_sha256 text
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
begin
  if coalesce(auth.role(), '') <> 'service_role' then
    raise exception 'Trusted payment service authorization required' using errcode = '42501';
  end if;
  if p_event not in ('collection.success', 'collection.failed')
     or p_status not in ('success', 'failed')
     or coalesce(p_payload_sha256, '') !~ '^[0-9a-f]{64}$' then
    raise exception 'Invalid ObPay webhook fields.';
  end if;

  insert into public.activation_payment_webhook_events
    (attempt_id, provider_transaction_id, transaction_reference, event_type, provider_status,
     amount, currency, provider, provider_reference, payload_sha256, outcome)
  select a.id, coalesce(a.provider_transaction_id, a.transaction_reference), a.transaction_reference,
    p_event, upper(p_status), p_amount, upper(p_currency), 'OBPay',
    nullif(btrim(coalesce(p_provider_reference, '')), ''), p_payload_sha256,
    case when p_status = 'success' then 'collection_success' else 'collection_failed' end
  from public.activation_payment_attempts a
  where a.transaction_reference = btrim(p_reference)
  on conflict (provider_transaction_id, event_type, payload_sha256) do nothing;

  return public.process_obpay_activation_status(
    p_reference,
    p_status,
    p_amount,
    p_currency
  );
end;
$function$;

revoke all on function public.process_obpay_activation_webhook(text, text, text, numeric, text, text, text) from public, anon, authenticated;
grant execute on function public.process_obpay_activation_webhook(text, text, text, numeric, text, text, text) to service_role;
