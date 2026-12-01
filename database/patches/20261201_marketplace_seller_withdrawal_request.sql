create or replace function public.marketplace_request_seller_withdrawal(
  p_amount bigint,
  p_currency text,
  p_payout_method text,
  p_payout_details jsonb
)
returns table(withdrawal_id uuid, withdrawal_status text, available_balance_after bigint)
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_user_id uuid := auth.uid();
  v_seller_status text;
  v_currency text := upper(trim(coalesce(p_currency, '')));
  v_method text := lower(trim(coalesce(p_payout_method, '')));
  v_details jsonb := coalesce(p_payout_details, '{}'::jsonb);
  v_available bigint;
  v_withdrawal_id uuid;
begin
  if v_user_id is null then raise exception 'Authentication required'; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'Enter a valid withdrawal amount'; end if;
  if v_currency !~ '^[A-Z]{3}$' then raise exception 'Invalid currency'; end if;
  if v_method not in ('mobile_money', 'bank') then raise exception 'Unsupported payout method'; end if;
  if jsonb_typeof(v_details) <> 'object' then raise exception 'Payout details must be an object'; end if;
  if v_method = 'mobile_money' and (
    nullif(trim(v_details->>'phone_number'), '') is null
    or (v_details->>'phone_number') !~ '^[+0-9][0-9 +() -]{7,19}$'
  ) then raise exception 'A valid mobile-money phone number is required'; end if;
  if v_method = 'bank' and (
    nullif(trim(v_details->>'bank_name'), '') is null
    or nullif(trim(v_details->>'account_name'), '') is null
    or nullif(trim(v_details->>'account_number'), '') is null
  ) then raise exception 'Bank name, account name and account number are required'; end if;

  perform pg_advisory_xact_lock(hashtextextended(v_user_id::text || ':' || v_currency, 0));
  select status into v_seller_status from public.marketplace_sellers where user_id = v_user_id for update;
  if v_seller_status is distinct from 'approved' then raise exception 'An approved Marketplace seller account is required'; end if;

  select coalesce(sum(case when direction = 'credit' then amount else -amount end), 0)::bigint
  into v_available
  from public.marketplace_seller_ledger
  where seller_id = v_user_id and currency = v_currency;
  if p_amount > v_available then raise exception 'Insufficient available Marketplace earnings'; end if;

  insert into public.marketplace_withdrawals (seller_id, amount, currency, payout_method, payout_details, status)
  values (v_user_id, p_amount, v_currency, v_method, v_details, 'pending')
  returning id into v_withdrawal_id;

  insert into public.marketplace_seller_ledger (seller_id, entry_type, direction, amount, currency, idempotency_key, note)
  values (v_user_id, 'hold', 'debit', p_amount, v_currency,
    'marketplace-withdrawal-hold:' || v_withdrawal_id::text,
    'Funds reserved for Marketplace withdrawal request');

  return query select v_withdrawal_id, 'pending'::text, (v_available - p_amount);
end;
$$;
revoke all on function public.marketplace_request_seller_withdrawal(bigint, text, text, jsonb) from public, anon;
grant execute on function public.marketplace_request_seller_withdrawal(bigint, text, text, jsonb) to authenticated;