begin;

alter table public.activation_package_prices
  drop constraint if exists activation_package_prices_package_code_check;

insert into public.activation_package_prices
  (country_group, package_code, fee_amount, fee_currency,
   commission_l1_ugx, commission_l2_ugx, commission_l3_ugx)
values
  ('uganda', 'activation', 18000, 'UGX', 10000, 4000, 2000),
  ('east_africa', 'activation', 19500, 'UGX', 10000, 4000, 2000),
  ('other_africa', 'activation', 20500, 'UGX', 10000, 4000, 2000),
  ('international', 'activation', 10, 'USD', 10000, 4000, 2000)
on conflict (country_group, package_code) do update
set fee_amount = excluded.fee_amount,
    fee_currency = excluded.fee_currency,
    commission_l1_ugx = excluded.commission_l1_ugx,
    commission_l2_ugx = excluded.commission_l2_ugx,
    commission_l3_ugx = excluded.commission_l3_ugx,
    updated_at = now();

alter table public.activation_package_prices
  add constraint activation_package_prices_package_code_check
  check (package_code in ('basic', 'standard', 'premium', 'activation'));

create or replace function public.resolve_activation_config(p_country_code text)
returns table (
  country_code text,
  country_group text,
  package_code text,
  fee_amount numeric,
  fee_currency text,
  commission_l1_ugx numeric,
  commission_l2_ugx numeric,
  commission_l3_ugx numeric
)
language plpgsql
stable
security definer
set search_path to ''
as $function$
declare
  v_code text := upper(btrim(coalesce(p_country_code, '')));
  v_group text;
begin
  if v_code = '' then
    v_group := 'international';
  else
    select m.country_group into v_group
      from public.activation_country_group_map m
     where m.country_code = v_code;
    if v_group is null then
      v_group := 'international';
    end if;
  end if;

  return query
  select v_code,
         v_group,
         p.package_code,
         p.fee_amount,
         p.fee_currency,
         p.commission_l1_ugx,
         p.commission_l2_ugx,
         p.commission_l3_ugx
    from public.activation_package_prices p
   where p.country_group = v_group
     and p.package_code = 'activation'
   order by p.updated_at desc nulls last
   limit 1;
end;
$function$;

revoke all on function public.resolve_activation_config(text) from public, anon;
grant execute on function public.resolve_activation_config(text) to authenticated, service_role;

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

  if exists (
    select 1
      from public.activation_financial_ledger l
     where l.activation_submission_id = new.id
       and l.entry_type = 'activation_income'
  ) then
    return new;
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
        jsonb_build_object('package', new.package_code, 'recipient_username', v_parent_username))
      on conflict (transaction_id) do nothing;

      insert into public.reward_ledger
        (user_id, entry_type, direction, amount, currency, reference_type, reference_id, idempotency_key, note)
      values (v_parent, 'referral_commission', 'credit', v_commission, 'UGX', 'activation_submission', new.id,
        'activation_commission:' || new.id::text || ':L' || v_level::text,
        'Level ' || v_level::text || ' referral commission from @' || coalesce(v_username, 'member') ||
        ' (' || upper(new.package_code) || ')')
      on conflict (idempotency_key) do nothing;
    else
      insert into public.activation_commission_transactions
        (transaction_id, activation_submission_id, commission_level, event_type, recipient_user_id, amount_ugx, metadata)
      values (v_transaction_id, new.id, v_level, 'retained', null, v_commission,
        jsonb_build_object('package', new.package_code, 'reason',
          case when v_parent is null then 'no_referral_level'
               when v_parent = any(v_seen) then 'referral_cycle'
               else 'recipient_not_activated' end))
      on conflict (transaction_id) do nothing;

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
drop trigger if exists activation_package_verified_insert_or_update on public.activation_payment_submissions;
create trigger activation_package_verified_insert_or_update
after insert or update of status, package_code, accounting_amount_ugx,
                         commission_l1_ugx, commission_l2_ugx, commission_l3_ugx
on public.activation_payment_submissions
for each row
when (new.status = 'verified' and new.package_code is not null)
execute function public.process_package_activation_verified();

drop trigger if exists activation_legacy_verified on public.activation_payment_submissions;
create trigger activation_legacy_verified
after insert or update of status, package_code
on public.activation_payment_submissions
for each row
when (new.status = 'verified' and new.package_code is null)
execute function public.handle_genzbag_activation_verified();

create or replace function public.handle_genzbag_activation_verified()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_package public.activation_package_prices%rowtype;
  v_username text;
  v_parent uuid;
  v_level integer;
  v_commission numeric;
  v_transaction_id text;
begin
  if exists (
    select 1
      from public.activation_financial_ledger l
     where l.activation_submission_id = new.id
       and l.entry_type = 'activation_income'
  ) then
    return new;
  end if;

  select p.*
    into v_package
    from public.activation_package_prices p
   where p.country_group = 'uganda'
     and p.package_code = 'activation'
     and p.fee_currency = 'UGX'
   order by p.updated_at desc nulls last
   limit 1;

  if v_package.package_code is null then
    raise exception 'Legacy activation configuration is unavailable.';
  end if;

  select p.username, p.referred_by
    into v_username, v_parent
    from public.profiles p
   where p.id = new.user_id;

  insert into public.activation_financial_ledger
    (transaction_id, activation_submission_id, entry_type, direction, amount_ugx, metadata)
  values
    ('activation:' || new.id::text || ':legacy-income', new.id, 'activation_income', 'credit',
      v_package.fee_amount,
      jsonb_build_object('legacy', true, 'payment_method', new.payment_method, 'package', null));

  insert into public.reward_ledger
    (user_id, entry_type, direction, amount, currency, reference_type, reference_id, idempotency_key, note)
  values
    (new.user_id, 'welcome_bonus', 'credit', 5000, 'UGX', 'activation_submission', new.id,
      'activation_welcome_bonus:' || new.user_id::text, 'One-time GenZBag legacy activation welcome bonus')
  on conflict (idempotency_key) do nothing;

  update public.referrals
     set status = 'qualified', qualified_at = coalesce(qualified_at, now())
   where referred_user_id = new.user_id
     and referrer_id = v_parent
     and status <> 'qualified';

  for v_level in 1..3 loop
    v_commission := case v_level
      when 1 then v_package.commission_l1_ugx
      when 2 then v_package.commission_l2_ugx
      else v_package.commission_l3_ugx
    end;
    v_transaction_id := 'activation:' || new.id::text || ':legacy-commission:L' || v_level::text;

    if v_parent is not null and v_commission > 0 and exists (
      select 1
        from public.activation_payment_submissions a
       where a.user_id = v_parent
         and a.status = 'verified'
    ) then
      insert into public.activation_commission_transactions
        (transaction_id, activation_submission_id, commission_level, event_type, recipient_user_id, amount_ugx, metadata)
      values (v_transaction_id, new.id, v_level, 'credit', v_parent, v_commission,
        jsonb_build_object('legacy', true, 'recipient_username', (select p.username from public.profiles p where p.id = v_parent)))
      on conflict (transaction_id) do nothing;

      insert into public.reward_ledger
        (user_id, entry_type, direction, amount, currency, reference_type, reference_id, idempotency_key, note)
      values (v_parent, 'referral_commission', 'credit', v_commission, 'UGX', 'activation_submission', new.id,
        'activation_commission:' || new.id::text || ':legacy:L' || v_level::text,
        'Level ' || v_level::text || ' referral commission from legacy @' || coalesce(v_username, 'member'))
      on conflict (idempotency_key) do nothing;
    else
      insert into public.activation_commission_transactions
        (transaction_id, activation_submission_id, commission_level, event_type, recipient_user_id, amount_ugx, metadata)
      values (v_transaction_id, new.id, v_level, 'retained', null, v_commission,
        jsonb_build_object('legacy', true, 'reason', 'legacy_recipient_not_eligible'))
      on conflict (transaction_id) do nothing;
    end if;

    v_parent := (select p.referred_by from public.profiles p where p.id = v_parent);
  end loop;

  return new;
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
  if v_payer is null then
    raise exception 'Please sign in to continue.';
  end if;
  if not public.current_user_is_activated() then
    raise exception 'Your account must be activated before paying for a client.';
  end if;
  if p_username is null or length(btrim(p_username)) < 3 then
    raise exception 'Enter a valid client username.';
  end if;
  if p_amount is null or p_amount <= 0 or p_amount <> trunc(p_amount) then
    raise exception 'Enter a whole-number contribution greater than zero.';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(v_payer::text, 0));
  select id, country, country_code, username
    into v_client, v_country, v_country_code, v_username
    from public.profiles
   where lower(username) = lower(btrim(p_username))
     and referred_by = v_payer
   limit 1;
  if v_client is null then
    raise exception 'That username is not your direct downline member.';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(v_client::text, 1));
  if v_country_code is null then
    v_country_code := case lower(btrim(coalesce(v_country, '')))
      when 'uganda' then 'UG'
      else null
    end;
  end if;
  select * into v_config
    from public.resolve_activation_config(v_country_code);
  if v_config.package_code is null then
    raise exception 'Activation pricing is unavailable for this country.';
  end if;

  if exists (
    select 1
      from public.activation_payment_submissions
     where user_id = v_client
       and status in ('pending', 'verified')
  ) then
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
     and currency = v_config.fee_currency
     and entry_type in ('referral_commission', 'withdrawal_debit', 'withdrawal_reversal',
                        'voucher_purchase', 'client_activation_debit', 'wallet_topup');

  v_remaining := v_config.fee_amount - v_paid;
  if v_remaining <= 0 then
    insert into public.activation_payment_submissions
      (user_id, amount, currency, payment_method, payment_reference, status,
       package_code, country_code, country_group, accounting_amount_ugx,
       commission_l1_ugx, commission_l2_ugx, commission_l3_ugx)
    values
      (v_client, v_config.fee_amount, v_config.fee_currency, 'sponsor_wallet',
       'SPONSOR-WALLET-' || v_client::text, 'verified',
       'activation', v_config.country_code, v_config.country_group,
       v_config.fee_amount, v_config.commission_l1_ugx,
       v_config.commission_l2_ugx, v_config.commission_l3_ugx)
    returning id into v_submission;

    update public.client_activation_contributions
       set activation_submission_id = v_submission
     where client_id = v_client
       and activation_submission_id is null;
    return jsonb_build_object(
      'success', true, 'username', v_username, 'amount_paid_now', 0,
      'total_paid', v_paid, 'activation_fee', v_config.fee_amount,
      'currency', v_config.fee_currency, 'remaining', 0,
      'activated', true, 'available_balance', v_balance, 'contribution_id', null
    );
  end if;

  v_amount := p_amount;
  if v_amount > v_remaining then
    raise exception 'The remaining activation amount is % %.', v_config.fee_currency, to_char(v_remaining, 'FM999,999,999');
  end if;
  if v_balance < v_amount then
    raise exception 'Insufficient available balance. Your available balance is % %.', v_config.fee_currency,
      to_char(greatest(v_balance, 0), 'FM999,999,999');
  end if;

  insert into public.client_activation_contributions(payer_id, client_id, amount)
  values(v_payer, v_client, v_amount)
  returning id into v_contribution;
  insert into public.reward_ledger
    (user_id, entry_type, direction, amount, currency, reference_type, reference_id, idempotency_key, note)
  values
    (v_payer, 'client_activation_debit', 'debit', v_amount, v_config.fee_currency,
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
      (v_client, v_config.fee_amount, v_config.fee_currency, 'sponsor_wallet',
       'SPONSOR-WALLET-' || v_client::text, 'verified',
       'activation', v_config.country_code, v_config.country_group,
       v_config.fee_amount, v_config.commission_l1_ugx,
       v_config.commission_l2_ugx, v_config.commission_l3_ugx)
    returning id into v_submission;

    update public.client_activation_contributions
       set activation_submission_id = v_submission
     where client_id = v_client
       and activation_submission_id is null;
  end if;

  return jsonb_build_object(
    'success', true, 'username', v_username, 'amount_paid_now', v_amount,
    'total_paid', v_paid, 'activation_fee', v_config.fee_amount,
    'currency', v_config.fee_currency, 'remaining', v_remaining,
    'activated', v_remaining = 0, 'available_balance', v_balance - v_amount,
    'contribution_id', v_contribution
  );
end;
$function$;

revoke all on function public.pay_for_downline_client(text, numeric) from public, anon;
grant execute on function public.pay_for_downline_client(text, numeric) to authenticated;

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
  v_country_code text;
  v_config record;
  v_voucher public.member_vouchers%rowtype;
  v_today_count integer;
  v_submission uuid;
begin
  if v_user is null then
    raise exception 'Please sign in to activate a member.';
  end if;
  if not public.current_user_is_activated() then
    raise exception 'Your account must be activated before you can activate another member.';
  end if;
  if p_username is null or length(btrim(p_username)) < 3 then
    raise exception 'Enter a valid username.';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(v_user::text, 0));
  select id, country, country_code
    into v_target, v_country, v_country_code
    from public.profiles
   where lower(username) = lower(btrim(p_username))
     and referred_by = v_user
   limit 1;
  if v_target is null then
    raise exception 'That username is not your direct downline member.';
  end if;

  if v_country_code is null then
    v_country_code := case lower(btrim(coalesce(v_country, '')))
      when 'uganda' then 'UG'
      else null
    end;
  end if;
  select * into v_config
    from public.resolve_activation_config(v_country_code);
  if v_config.package_code is null then
    raise exception 'Activation pricing is unavailable for this country.';
  end if;

  if exists (
    select 1
      from public.activation_payment_submissions
     where user_id = v_target
       and status in ('pending', 'verified')
  ) then
    raise exception 'This member already has a pending or completed activation payment.';
  end if;

  select count(*)
    into v_today_count
    from public.member_vouchers
   where owner_id = v_user
     and status = 'redeemed'
     and (redeemed_at at time zone 'Africa/Kampala')::date = (now() at time zone 'Africa/Kampala')::date;
  if v_today_count >= 2 then
    raise exception 'Daily limit reached. You can activate only 2 members per day.';
  end if;

  select *
    into v_voucher
    from public.member_vouchers
   where owner_id = v_user
     and status = 'available'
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
    (v_target, v_config.fee_amount, v_config.fee_currency, 'voucher',
     'VOUCHER-' || v_voucher.voucher_code, 'verified',
     'activation', v_config.country_code, v_config.country_group,
     v_config.fee_amount, v_config.commission_l1_ugx,
     v_config.commission_l2_ugx, v_config.commission_l3_ugx)
  returning id into v_submission;

  update public.member_vouchers
     set status = 'redeemed',
         redeemed_at = now(),
         redeemed_by = v_target,
         activation_submission_id = v_submission
   where id = v_voucher.id;

  return jsonb_build_object(
    'success', true,
    'username', btrim(p_username),
    'voucher_code', v_voucher.voucher_code,
    'activated_at', now(),
    'activations_today', v_today_count + 1
  );
end;
$function$;

revoke all on function public.redeem_member_voucher(text) from public, anon;
grant execute on function public.redeem_member_voucher(text) to authenticated;

commit;
