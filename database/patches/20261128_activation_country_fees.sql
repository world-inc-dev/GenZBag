-- Update the Uganda activation price while retaining legacy payment records.
-- Foreign-country fees are display-only until country-specific payment methods
-- and authoritative payment validation are configured.
begin;

alter table public.activation_payment_submissions
  drop constraint if exists activation_reference_required;

alter table public.activation_payment_submissions
  add constraint activation_reference_required
  check (
    (payment_method = 'grandfathered' and amount = 0 and status = 'verified')
    or (
      payment_method in ('mobile_money', 'mtn_mobile_money', 'airtel_money')
      and amount in (18500, 19500)
      and payment_reference is not null
      and length(btrim(payment_reference)) between 5 and 120
    )
    or (
      payment_method in ('voucher', 'sponsor_wallet')
      and amount in (18500, 19500)
      and payment_reference is not null
      and length(btrim(payment_reference)) between 5 and 120
      and status = 'verified'
    )
  );

drop policy if exists activation_insert_own_pending on public.activation_payment_submissions;
create policy activation_insert_own_pending
on public.activation_payment_submissions
for insert to authenticated
with check (
  (select auth.uid()) = user_id
  and amount = 18500
  and currency = 'UGX'
  and payment_method in ('mobile_money', 'mtn_mobile_money', 'airtel_money')
  and status = 'pending'
  and reviewed_by is null
  and reviewed_at is null
  and admin_note is null
  and exists (
    select 1
    from public.profiles p
    where p.id = user_id
      and lower(btrim(coalesce(p.country, ''))) in ('uganda', 'ug')
  )
);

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
     and entry_type in ('referral_commission', 'withdrawal_debit', 'withdrawal_reversal', 'voucher_purchase', 'client_activation_debit');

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

create or replace function public.get_my_client_activation_history()
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_user uuid := auth.uid();
  v_rows jsonb;
begin
  if v_user is null then raise exception 'Please sign in.'; end if;

  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'username', p.username,
        'paid', x.paid,
        'remaining', greatest(0, 18500 - x.paid),
        'activated', x.submission_id is not null,
        'updated_at', x.updated_at
      ) order by x.updated_at desc
    ),
    '[]'::jsonb
  )
  into v_rows
  from (
    select c.client_id, sum(c.amount) as paid, max(c.created_at) as updated_at,
           max(c.activation_submission_id::text)::uuid as submission_id
      from public.client_activation_contributions c
     where c.payer_id = v_user
     group by c.client_id
  ) x
  join public.profiles p on p.id = x.client_id;

  return v_rows;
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
     and entry_type in ('referral_commission', 'withdrawal_debit', 'withdrawal_reversal', 'voucher_purchase', 'client_activation_debit');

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

create or replace function public.redeem_member_voucher(p_username text)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_user uuid := auth.uid();
  v_target uuid;
  v_country text;
  v_voucher public.member_vouchers%rowtype;
  v_today_count integer;
  v_submission uuid;
begin
  if v_user is null then raise exception 'Please sign in to activate a member.'; end if;
  if not public.current_user_is_activated() then raise exception 'Your account must be activated before you can activate another member.'; end if;
  if p_username is null or length(btrim(p_username)) < 3 then raise exception 'Enter a valid username.'; end if;

  perform pg_advisory_xact_lock(hashtextextended(v_user::text, 0));
  select id, country
    into v_target, v_country
    from public.profiles
   where lower(username) = lower(btrim(p_username))
     and referred_by = v_user
   limit 1;
  if v_target is null then raise exception 'That username is not your direct downline member.'; end if;
  if lower(coalesce(v_country, '')) not in ('uganda', 'ug') then
    raise exception 'Vouchers can only activate members registered in Uganda.';
  end if;
  if exists(select 1 from public.activation_payment_submissions where user_id = v_target and status in ('pending', 'verified')) then
    raise exception 'This member already has a pending or completed activation payment.';
  end if;

  select count(*)
    into v_today_count
    from public.member_vouchers
   where owner_id = v_user
     and status = 'redeemed'
     and (redeemed_at at time zone 'Africa/Kampala')::date = (now() at time zone 'Africa/Kampala')::date;
  if v_today_count >= 2 then raise exception 'Daily limit reached. You can activate only 2 members per day.'; end if;

  select *
    into v_voucher
    from public.member_vouchers
   where owner_id = v_user
     and status = 'available'
   order by purchased_at, id
   limit 1
   for update;
  if v_voucher.id is null then raise exception 'You do not have an available voucher. Purchase one first.'; end if;

  insert into public.activation_payment_submissions(user_id, amount, currency, payment_method, payment_reference, status)
  values(v_target, 18500, 'UGX', 'voucher', 'VOUCHER-' || v_voucher.voucher_code, 'verified')
  returning id into v_submission;
  update public.member_vouchers
     set status = 'redeemed', redeemed_at = now(), redeemed_by = v_target, activation_submission_id = v_submission
   where id = v_voucher.id;

  return jsonb_build_object(
    'success', true, 'username', btrim(p_username), 'voucher_code', v_voucher.voucher_code,
    'activated_at', now(), 'activations_today', v_today_count + 1
  );
end;
$function$;

commit;
