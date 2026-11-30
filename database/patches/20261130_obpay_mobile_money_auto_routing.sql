begin;

alter table public.activation_payment_attempts
  drop constraint if exists activation_payment_attempts_payment_method_check;

alter table public.activation_payment_attempts
  add constraint activation_payment_attempts_payment_method_check
  check (payment_method in ('mobile_money', 'mtn_mobile_money', 'airtel_money'));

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

  if v_quote.payment_method = 'mobile_money' then
    if v_quote.country_group <> 'uganda' or (
      select count(distinct c.payment_method)
        from public.activation_payment_channels c
       where c.country_group = v_quote.country_group
         and c.currency = v_quote.currency
         and c.payment_method in ('mtn_mobile_money', 'airtel_money')
         and c.enabled
    ) <> 2 then
      raise exception 'Both MTN and Airtel must be enabled for automatic Mobile Money routing.';
    end if;
  elsif v_quote.payment_method in ('mtn_mobile_money', 'airtel_money') then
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
  else
    raise exception 'The activation quote is not for Mobile Money.';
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

commit;
