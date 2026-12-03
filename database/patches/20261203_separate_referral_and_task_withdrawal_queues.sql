-- Update the standard referral-wallet withdrawal minimum to UGX 21,000.
-- Task-specific withdrawals are intentionally handled by a separate task-scoped flow;
-- they must not draw from the referral wallet.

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
  if p_amount is null or p_amount < 21000 or p_amount <> trunc(p_amount) then raise exception 'Enter a whole-number amount of at least UGX 21,000'; end if;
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
       and coalesce(payout_details->>'withdrawal_type','referral') <> 'task'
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
