begin;

create or replace function public.buy_member_vouchers(p_quantity integer)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_user uuid := auth.uid();
  v_country_code text;
  v_country text;
  v_config record;
  v_balance numeric;
  v_total numeric;
  v_id uuid;
  v_code text;
begin
  if v_user is null then raise exception 'Please sign in to buy vouchers.'; end if;
  if not public.current_user_is_activated() then
    raise exception 'Your account must be activated before you can purchase vouchers.';
  end if;
  if p_quantity is null or p_quantity < 1 or p_quantity > 20 then
    raise exception 'Choose between 1 and 20 vouchers per purchase.';
  end if;

  select country_code, country into v_country_code, v_country
    from public.profiles where id = v_user;
  if nullif(upper(btrim(coalesce(v_country_code, ''))), '') is not null then
    if upper(btrim(v_country_code)) <> 'UG' then
      raise exception 'Vouchers can only be purchased for Uganda accounts.';
    end if;
  elsif lower(btrim(coalesce(v_country, ''))) not in ('uganda', 'ug') then
    raise exception 'Vouchers can only be purchased for Uganda accounts.';
  end if;

  select * into v_config from public.resolve_activation_config('UG');
  if v_config.package_code is null or v_config.fee_currency <> 'UGX'
     or v_config.fee_amount <= 0 then
    raise exception 'Uganda activation pricing is unavailable.';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_user::text, 0));
  select coalesce(sum(case when direction = 'credit' then amount else -amount end), 0)
    into v_balance
    from public.reward_ledger
   where user_id = v_user
     and currency = 'UGX'
     and entry_type in ('referral_commission', 'withdrawal_debit', 'withdrawal_reversal',
                        'voucher_purchase', 'client_activation_debit', 'wallet_topup');

  v_total := p_quantity * v_config.fee_amount;
  if v_balance < v_total then
    raise exception 'Insufficient available balance. Your available balance is UGX %.',
      to_char(greatest(v_balance, 0), 'FM999,999,999');
  end if;

  for i in 1..p_quantity loop
    v_id := gen_random_uuid();
    v_code := upper(encode(extensions.gen_random_bytes(5), 'hex'));
    insert into public.member_vouchers(id, owner_id, voucher_code)
    values(v_id, v_user, v_code);
    insert into public.reward_ledger
      (user_id, entry_type, direction, amount, currency, reference_type,
       reference_id, idempotency_key, note)
    values
      (v_user, 'voucher_purchase', 'debit', v_config.fee_amount, 'UGX',
       'member_voucher', v_id, 'voucher_purchase:' || v_id::text,
       'Purchase of GenZBag activation voucher ' || v_code);
  end loop;

  return jsonb_build_object(
    'success', true, 'quantity', p_quantity, 'unit_fee', v_config.fee_amount,
    'currency', v_config.fee_currency, 'total', v_total,
    'available_balance', v_balance - v_total
  );
end;
$function$;

revoke all on function public.buy_member_vouchers(integer) from public, anon;
grant execute on function public.buy_member_vouchers(integer) to authenticated;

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
        'activation_fee', cfg.fee_amount,
        'currency', cfg.fee_currency,
        'remaining', greatest(0, coalesce(cfg.fee_amount, 0) - x.paid),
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
  join public.profiles p on p.id = x.client_id
  left join lateral public.resolve_activation_config(
    case
      when upper(btrim(coalesce(p.country_code, ''))) ~ '^[A-Z]{2}$'
        then upper(btrim(p.country_code))
      when lower(btrim(coalesce(p.country, ''))) in ('uganda', 'ug') then 'UG'
      else null
    end
  ) cfg on true;

  return v_rows;
end;
$function$;

revoke all on function public.get_my_client_activation_history() from public, anon;
grant execute on function public.get_my_client_activation_history() to authenticated;

create or replace function public.pay_for_downline_client(p_username text, p_amount numeric)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_payer uuid := auth.uid();
  v_client uuid;
  v_payer_country_code text;
  v_payer_country text;
  v_country text;
  v_country_code text;
  v_config record;
  v_balance numeric;
  v_paid numeric;
  v_remaining numeric;
  v_submission uuid;
  v_contribution uuid;
  v_username text;
  v_amount numeric;
begin
  if v_payer is null then raise exception 'Please sign in to continue.'; end if;
  if not public.current_user_is_activated() then
    raise exception 'Your account must be activated before paying for a client.';
  end if;
  if p_username is null or length(btrim(p_username)) < 3 then
    raise exception 'Enter a valid client username.';
  end if;
  if p_amount is null or p_amount <= 0 or p_amount <> trunc(p_amount) then
    raise exception 'Enter a whole-number contribution greater than zero.';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_payer::text, 0));
  select country_code, country into v_payer_country_code, v_payer_country
    from public.profiles where id = v_payer;
  if nullif(upper(btrim(coalesce(v_payer_country_code, ''))), '') is not null then
    if upper(btrim(v_payer_country_code)) <> 'UG' then
      raise exception 'Sponsor-wallet activation is currently available only for Uganda accounts.';
    end if;
  elsif lower(btrim(coalesce(v_payer_country, ''))) not in ('uganda', 'ug') then
    raise exception 'Sponsor-wallet activation is currently available only for Uganda accounts.';
  end if;

  select id, country, country_code, username
    into v_client, v_country, v_country_code, v_username
    from public.profiles
   where lower(username) = lower(btrim(p_username))
     and referred_by = v_payer
   limit 1;
  if v_client is null then
    raise exception 'That username is not your direct downline member.';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_client::text, 1));
  if nullif(upper(btrim(coalesce(v_country_code, ''))), '') is not null then
    if upper(btrim(v_country_code)) <> 'UG' then
      raise exception 'You can only pay activation fees for clients registered in Uganda.';
    end if;
  elsif lower(btrim(coalesce(v_country, ''))) not in ('uganda', 'ug') then
    raise exception 'You can only pay activation fees for clients registered in Uganda.';
  end if;

  select * into v_config from public.resolve_activation_config('UG');
  if v_config.package_code is null or v_config.fee_currency <> 'UGX'
     or v_config.fee_amount <= 0 then
    raise exception 'Uganda activation pricing is unavailable.';
  end if;

  if exists (
    select 1 from public.activation_payment_submissions
     where user_id = v_client and status in ('pending', 'verified')
  ) then
    raise exception 'This client already has a pending or completed activation payment.';
  end if;

  select coalesce(sum(amount), 0) into v_paid
    from public.client_activation_contributions where client_id = v_client;
  select coalesce(sum(case when direction = 'credit' then amount else -amount end), 0)
    into v_balance
    from public.reward_ledger
   where user_id = v_payer
     and currency = 'UGX'
     and entry_type in ('referral_commission', 'withdrawal_debit', 'withdrawal_reversal',
                        'voucher_purchase', 'client_activation_debit', 'wallet_topup');

  v_remaining := v_config.fee_amount - v_paid;
  if v_remaining <= 0 then
    insert into public.activation_payment_submissions
      (user_id, amount, currency, payment_method, payment_reference, status,
       package_code, country_code, country_group, accounting_amount_ugx,
       commission_l1_ugx, commission_l2_ugx, commission_l3_ugx)
    values
      (v_client, v_config.fee_amount, 'UGX', 'sponsor_wallet',
       'SPONSOR-WALLET-' || v_client::text, 'verified',
       'activation', 'UG', 'uganda', v_config.fee_amount,
       v_config.commission_l1_ugx, v_config.commission_l2_ugx,
       v_config.commission_l3_ugx)
    returning id into v_submission;

    update public.client_activation_contributions
       set activation_submission_id = v_submission
     where client_id = v_client and activation_submission_id is null;
    return jsonb_build_object(
      'success', true, 'username', v_username, 'amount_paid_now', 0,
      'total_paid', v_paid, 'activation_fee', v_config.fee_amount,
      'currency', 'UGX', 'remaining', 0, 'activated', true,
      'available_balance', v_balance, 'contribution_id', null,
      'activation_submission_id', v_submission
    );
  end if;

  v_amount := p_amount;
  if v_amount > v_remaining then
    raise exception 'The remaining activation amount is UGX %.',
      to_char(v_remaining, 'FM999,999,999');
  end if;
  if v_balance < v_amount then
    raise exception 'Insufficient available balance. Your available balance is UGX %.',
      to_char(greatest(v_balance, 0), 'FM999,999,999');
  end if;

  insert into public.client_activation_contributions(payer_id, client_id, amount)
  values(v_payer, v_client, v_amount)
  returning id into v_contribution;
  insert into public.reward_ledger
    (user_id, entry_type, direction, amount, currency, reference_type,
     reference_id, idempotency_key, note)
  values
    (v_payer, 'client_activation_debit', 'debit', v_amount, 'UGX',
     'client_activation_contribution', v_contribution,
     'client_activation_debit:' || v_contribution::text,
     'Payment toward activation of @' || v_username);

  v_paid := v_paid + v_amount;
  v_remaining := greatest(0, v_config.fee_amount - v_paid);
  if v_remaining = 0 then
    insert into public.activation_payment_submissions
      (user_id, amount, currency, payment_method, payment_reference, status,
       package_code, country_code, country_group, accounting_amount_ugx,
       commission_l1_ugx, commission_l2_ugx, commission_l3_ugx)
    values
      (v_client, v_config.fee_amount, 'UGX', 'sponsor_wallet',
       'SPONSOR-WALLET-' || v_client::text, 'verified',
       'activation', 'UG', 'uganda', v_config.fee_amount,
       v_config.commission_l1_ugx, v_config.commission_l2_ugx,
       v_config.commission_l3_ugx)
    returning id into v_submission;

    update public.client_activation_contributions
       set activation_submission_id = v_submission
     where client_id = v_client and activation_submission_id is null;
  end if;

  return jsonb_build_object(
    'success', true, 'username', v_username, 'amount_paid_now', v_amount,
    'total_paid', v_paid, 'activation_fee', v_config.fee_amount,
    'currency', 'UGX', 'remaining', v_remaining,
    'activated', v_remaining = 0, 'available_balance', v_balance - v_amount,
    'contribution_id', v_contribution,
    'activation_submission_id', v_submission
  );
end;
$function$;

revoke all on function public.pay_for_downline_client(text, numeric) from public, anon;
grant execute on function public.pay_for_downline_client(text, numeric) to authenticated;

drop trigger if exists activation_package_verified on public.activation_payment_submissions;
drop trigger if exists activation_package_verified_insert_or_update on public.activation_payment_submissions;
drop trigger if exists activation_package_verified_insert on public.activation_payment_submissions;
drop trigger if exists activation_package_verified_update on public.activation_payment_submissions;
create trigger activation_package_verified_insert
after insert on public.activation_payment_submissions
for each row
when (new.status = 'verified' and new.package_code is not null)
execute function public.process_package_activation_verified();
create trigger activation_package_verified_update
after update of status on public.activation_payment_submissions
for each row
when (new.status = 'verified' and old.status is distinct from 'verified'
      and new.package_code is not null)
execute function public.process_package_activation_verified();

create or replace function public.redeem_member_voucher(p_username text)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_user uuid := auth.uid();
  v_target uuid;
  v_owner_country_code text;
  v_owner_country text;
  v_country text;
  v_country_code text;
  v_config record;
  v_voucher public.member_vouchers%rowtype;
  v_today_count integer;
  v_submission uuid;
begin
  if v_user is null then raise exception 'Please sign in to activate a member.'; end if;
  if not public.current_user_is_activated() then
    raise exception 'Your account must be activated before you can activate another member.';
  end if;
  if p_username is null or length(btrim(p_username)) < 3 then
    raise exception 'Enter a valid username.';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_user::text, 0));
  select country_code, country into v_owner_country_code, v_owner_country
    from public.profiles where id = v_user;
  if nullif(upper(btrim(coalesce(v_owner_country_code, ''))), '') is not null then
    if upper(btrim(v_owner_country_code)) <> 'UG' then
      raise exception 'Vouchers can only be used by Uganda accounts.';
    end if;
  elsif lower(btrim(coalesce(v_owner_country, ''))) not in ('uganda', 'ug') then
    raise exception 'Vouchers can only be used by Uganda accounts.';
  end if;

  select id, country, country_code into v_target, v_country, v_country_code
    from public.profiles
   where lower(username) = lower(btrim(p_username))
     and referred_by = v_user
   limit 1;
  if v_target is null then
    raise exception 'That username is not your direct downline member.';
  end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_target::text, 1));
  if nullif(upper(btrim(coalesce(v_country_code, ''))), '') is not null then
    if upper(btrim(v_country_code)) <> 'UG' then
      raise exception 'Vouchers can only activate members registered in Uganda.';
    end if;
  elsif lower(btrim(coalesce(v_country, ''))) not in ('uganda', 'ug') then
    raise exception 'Vouchers can only activate members registered in Uganda.';
  end if;

  select * into v_config from public.resolve_activation_config('UG');
  if v_config.package_code is null or v_config.fee_currency <> 'UGX'
     or v_config.fee_amount <= 0 then
    raise exception 'Uganda activation pricing is unavailable.';
  end if;
  if exists (
    select 1 from public.activation_payment_submissions
     where user_id = v_target and status in ('pending', 'verified')
  ) then
    raise exception 'This member already has a pending or completed activation payment.';
  end if;

  select count(*) into v_today_count
    from public.member_vouchers
   where owner_id = v_user
     and status = 'redeemed'
     and (redeemed_at at time zone 'Africa/Kampala')::date =
         (now() at time zone 'Africa/Kampala')::date;
  if v_today_count >= 2 then
    raise exception 'Daily limit reached. You can activate only 2 members per day.';
  end if;

  select * into v_voucher
    from public.member_vouchers
   where owner_id = v_user and status = 'available'
   order by purchased_at, id
   limit 1
   for update;
  if v_voucher.id is null then
    raise exception 'You do not have an available voucher. Purchase one first.';
  end if;

  insert into public.activation_payment_submissions
    (user_id, amount, currency, payment_method, payment_reference, status,
     package_code, country_code, country_group, accounting_amount_ugx,
     commission_l1_ugx, commission_l2_ugx, commission_l3_ugx)
  values
    (v_target, v_config.fee_amount, 'UGX', 'voucher',
     'VOUCHER-' || v_voucher.voucher_code, 'verified',
     'activation', 'UG', 'uganda', v_config.fee_amount,
     v_config.commission_l1_ugx, v_config.commission_l2_ugx,
     v_config.commission_l3_ugx)
  returning id into v_submission;

  update public.member_vouchers
     set status = 'redeemed', redeemed_at = now(), redeemed_by = v_target,
         activation_submission_id = v_submission
   where id = v_voucher.id;

  return jsonb_build_object(
    'success', true, 'username', btrim(p_username),
    'voucher_code', v_voucher.voucher_code, 'activated_at', now(),
    'activation_fee', v_config.fee_amount, 'currency', 'UGX',
    'activations_today', v_today_count + 1,
    'activation_submission_id', v_submission
  );
end;
$function$;

revoke all on function public.redeem_member_voucher(text) from public, anon;
grant execute on function public.redeem_member_voucher(text) to authenticated;

create or replace function public.handle_genzbag_activation_verified()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_config record;
  v_username text;
  v_profile_country_code text;
  v_profile_country text;
  v_parent uuid;
  v_next_parent uuid;
  v_seen uuid[] := array[new.user_id]::uuid[];
  v_level integer;
  v_commission numeric;
  v_remainder numeric;
  v_transaction_id text;
  v_parent_username text;
  v_eligible boolean;
begin
  if new.payment_method = 'grandfathered' and new.amount = 0 then
    return new;
  end if;
  if new.status <> 'verified' or coalesce(new.currency, '') <> 'UGX'
     or new.amount is null or new.amount <= 0
     or coalesce(new.payment_method, '') not in ('mobile_money', 'mtn_mobile_money',
                                                  'airtel_money', 'voucher', 'sponsor_wallet') then
    raise exception 'Legacy activation is missing a verified Uganda payment.';
  end if;

  if exists (
    select 1 from public.activation_financial_ledger
     where activation_submission_id = new.id
  ) or exists (
    select 1 from public.activation_commission_transactions
     where activation_submission_id = new.id
  ) or exists (
    select 1 from public.reward_ledger
     where reference_type = 'activation_submission'
       and reference_id = new.id
  ) then
    return new;
  end if;

  select country_code, country into v_profile_country_code, v_profile_country
    from public.profiles where id = new.user_id;
  if nullif(upper(btrim(coalesce(new.country_code, v_profile_country_code, ''))), '') is not null then
    if upper(btrim(coalesce(new.country_code, v_profile_country_code))) <> 'UG' then
      raise exception 'Legacy activation is supported only for Uganda accounts.';
    end if;
  elsif lower(btrim(coalesce(v_profile_country, ''))) not in ('uganda', 'ug') then
    raise exception 'Legacy activation is supported only for Uganda accounts.';
  end if;
  select * into v_config from public.resolve_activation_config('UG');
  if v_config.package_code is null or v_config.fee_currency <> 'UGX'
     or v_config.commission_l1_ugx + v_config.commission_l2_ugx +
        v_config.commission_l3_ugx > new.amount then
    raise exception 'Legacy activation pricing or commissions are invalid.';
  end if;

  select username, referred_by into v_username, v_parent
    from public.profiles where id = new.user_id;
  insert into public.activation_financial_ledger
    (transaction_id, activation_submission_id, entry_type, direction, amount_ugx, metadata)
  values
    ('activation:' || new.id::text || ':legacy-income', new.id,
     'activation_income', 'credit', new.amount,
     jsonb_build_object('legacy', true, 'currency', new.currency,
                        'payment_method', new.payment_method));

  v_remainder := new.amount - v_config.commission_l1_ugx -
                 v_config.commission_l2_ugx - v_config.commission_l3_ugx;
  if v_remainder > 0 then
    insert into public.activation_financial_ledger
      (transaction_id, activation_submission_id, entry_type, direction, amount_ugx)
    values
      ('activation:' || new.id::text || ':legacy-remainder', new.id,
       'platform_remainder', 'credit', v_remainder);
  end if;

  insert into public.reward_ledger
    (user_id, entry_type, direction, amount, currency, reference_type,
     reference_id, idempotency_key, note)
  values
    (new.user_id, 'welcome_bonus', 'credit', 5000, 'UGX',
     'activation_submission', new.id,
     'activation_welcome_bonus:' || new.user_id::text,
     'One-time GenZBag legacy activation welcome bonus')
  on conflict (idempotency_key) do nothing;

  update public.referrals
     set status = 'qualified', qualified_at = coalesce(qualified_at, now())
   where referred_user_id = new.user_id
     and referrer_id = v_parent
     and status <> 'qualified';

  for v_level in 1..3 loop
    v_commission := case v_level
      when 1 then v_config.commission_l1_ugx
      when 2 then v_config.commission_l2_ugx
      else v_config.commission_l3_ugx
    end;
    if v_commission <= 0 then continue; end if;

    v_transaction_id := 'activation:' || new.id::text ||
                        ':legacy-commission:L' || v_level::text;
    v_eligible := false;
    v_parent_username := null;
    if v_parent is not null and not (v_parent = any(v_seen)) then
      select referred_by, username into v_next_parent, v_parent_username
        from public.profiles where id = v_parent;
      v_eligible := v_parent <> new.user_id and exists (
        select 1 from public.activation_payment_submissions
         where user_id = v_parent and status = 'verified'
      );
    else
      v_next_parent := null;
    end if;

    if v_eligible then
      insert into public.activation_commission_transactions
        (transaction_id, activation_submission_id, commission_level,
         event_type, recipient_user_id, amount_ugx, metadata)
      values
        (v_transaction_id, new.id, v_level, 'credit', v_parent, v_commission,
         jsonb_build_object('legacy', true, 'recipient_username', v_parent_username));
      insert into public.reward_ledger
        (user_id, entry_type, direction, amount, currency, reference_type,
         reference_id, idempotency_key, note)
      values
        (v_parent, 'referral_commission', 'credit', v_commission, 'UGX',
         'activation_submission', new.id,
         'activation_commission:' || new.id::text || ':legacy:L' || v_level::text,
         'Level ' || v_level::text || ' referral commission from legacy @' ||
         coalesce(v_username, 'member'))
      on conflict (idempotency_key) do nothing;
    else
      insert into public.activation_commission_transactions
        (transaction_id, activation_submission_id, commission_level,
         event_type, recipient_user_id, amount_ugx, metadata)
      values
        (v_transaction_id, new.id, v_level, 'retained', null, v_commission,
         jsonb_build_object('legacy', true, 'reason', 'legacy_recipient_not_eligible'));
      insert into public.activation_financial_ledger
        (transaction_id, activation_submission_id, entry_type, direction,
         amount_ugx, metadata)
      values
        ('activation:' || new.id::text || ':legacy-unallocated:L' || v_level::text,
         new.id, 'unallocated_commission', 'credit', v_commission,
         jsonb_build_object('commission_level', v_level,
                            'reason', 'legacy_recipient_not_eligible'));
    end if;

    if v_parent is not null then v_seen := array_append(v_seen, v_parent); end if;
    v_parent := v_next_parent;
  end loop;
  return new;
end;
$function$;

revoke all on function public.handle_genzbag_activation_verified() from public, anon, authenticated;
drop trigger if exists activation_legacy_verified on public.activation_payment_submissions;
drop trigger if exists activation_legacy_verified_insert on public.activation_payment_submissions;
drop trigger if exists activation_legacy_verified_update on public.activation_payment_submissions;
create trigger activation_legacy_verified_insert
after insert on public.activation_payment_submissions
for each row
when (new.status = 'verified' and new.package_code is null)
execute function public.handle_genzbag_activation_verified();
create trigger activation_legacy_verified_update
after update of status on public.activation_payment_submissions
for each row
when (new.status = 'verified' and old.status is distinct from 'verified'
      and new.package_code is null)
execute function public.handle_genzbag_activation_verified();

create or replace function public.enqueue_activation_commission_email()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_package text := upper(coalesce(new.metadata->>'package', 'ACTIVATION'));
begin
  if new.event_type <> 'credit' then return new; end if;
  insert into public.email_outbox
    (user_id, recipient_email, subject, html_body, text_body, status,
     activation_submission_id, idempotency_key)
  select new.recipient_user_id,
         coalesce(recipient.contact_email, recipient_auth.email),
         'GenZBag referral commission earned',
         '<p>You earned a UGX ' || to_char(new.amount_ugx, 'FM999,999,999.00') ||
         ' referral commission from an activated ' || v_package || ' member.</p>',
         'You earned a UGX ' || to_char(new.amount_ugx, 'FM999,999,999.00') ||
         ' referral commission from an activated ' || v_package || ' member.',
         'pending', new.activation_submission_id,
         'activation_commission_email:' || new.activation_submission_id::text ||
         ':L' || new.commission_level::text
    from public.profiles recipient
    left join auth.users recipient_auth on recipient_auth.id = recipient.id
   where recipient.id = new.recipient_user_id
     and coalesce(recipient.contact_email, recipient_auth.email) is not null
  on conflict (idempotency_key) do nothing;
  return new;
end;
$function$;

revoke all on function public.enqueue_activation_commission_email() from public, anon, authenticated;
drop trigger if exists activation_commission_email_outbox on public.activation_commission_transactions;
create trigger activation_commission_email_outbox
after insert on public.activation_commission_transactions
for each row
when (new.event_type = 'credit')
execute function public.enqueue_activation_commission_email();

commit;
