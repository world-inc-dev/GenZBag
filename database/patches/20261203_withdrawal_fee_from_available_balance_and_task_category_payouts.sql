begin;

create or replace function public.create_withdrawal_request(
  p_amount numeric,
  p_network text,
  p_mobile_number text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_user uuid := auth.uid();
  v_network text := lower(trim(coalesce(p_network,'')));
  v_mobile text := regexp_replace(coalesce(p_mobile_number,''),'[^0-9+]','','g');
  v_balance numeric(14,2);
  v_direct_active integer;
  v_request_id uuid;
  v_fee numeric(14,2);
  v_total numeric(14,2);
begin
  if v_user is null then raise exception 'Sign in is required' using errcode='42501'; end if;
  if not public.current_user_is_activated() then raise exception 'Your account must be activated before requesting a withdrawal'; end if;
  if p_amount is null or p_amount < 21000 or p_amount <> trunc(p_amount) then
    raise exception 'Enter a whole-number payout amount of at least UGX 21,000';
  end if;
  if v_network not in ('mtn','airtel') then raise exception 'Choose MTN or Airtel Mobile Money'; end if;
  if length(v_mobile) < 9 or length(v_mobile) > 16 then raise exception 'Enter a valid mobile money number'; end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_user::text,0));

  select count(*)::integer into v_direct_active
    from public.referrals r
   where r.referrer_id=v_user and r.status='qualified'
     and exists(select 1 from public.activation_payment_submissions a
                 where a.user_id=r.referred_user_id and a.status='verified');
  if v_direct_active < 3 then raise exception 'You need at least 3 active direct referrals before withdrawing'; end if;

  v_fee := round(p_amount * 0.025,0);
  v_total := p_amount + v_fee;

  select coalesce(sum(case when direction='credit' then amount else -amount end),0)
    into v_balance
    from public.reward_ledger
   where user_id=v_user and currency='UGX'
     and entry_type in ('referral_commission','withdrawal_debit','withdrawal_reversal','voucher_purchase','client_activation_debit');
  if v_total > v_balance then
    raise exception 'Available Balance must cover the requested payout plus its 2.5%% service fee. Required: UGX %, available: UGX %',
      to_char(v_total,'FM999,999,999'),to_char(greatest(v_balance,0),'FM999,999,999');
  end if;

  if exists(select 1 from public.withdrawal_requests
             where user_id=v_user and currency='UGX'
               and status in ('pending','under_review','approved','processing')
               and coalesce(payout_details->>'withdrawal_type','referral') <> 'task') then
    raise exception 'You already have a referral-wallet withdrawal request being processed';
  end if;

  insert into public.withdrawal_requests(user_id,amount,currency,payout_method,payout_details,status)
  values(v_user,p_amount,'UGX','mobile_money',
    jsonb_build_object(
      'withdrawal_type','referral',
      'network',v_network,
      'mobile_number',v_mobile,
      'service_fee',v_fee,
      'fee_rate_percent',2.5,
      'fee_source','available_balance',
      'fee_from_available_balance',true,
      'net_receive',p_amount,
      'total_deducted',v_total,
      'available_balance_deduction',v_total
    ),
    'pending')
  returning id into v_request_id;

  insert into public.reward_ledger(user_id,entry_type,direction,amount,currency,reference_type,reference_id,idempotency_key,note)
  values(v_user,'withdrawal_debit','debit',p_amount,'UGX','withdrawal_request',v_request_id,
    'withdrawal-debit:'||v_request_id::text,
    'Referral withdrawal payout amount reserved in full for request '||v_request_id::text);

  insert into public.reward_ledger(user_id,entry_type,direction,amount,currency,reference_type,reference_id,idempotency_key,note)
  values(v_user,'withdrawal_debit','debit',v_fee,'UGX','withdrawal_fee',v_request_id,
    'withdrawal-fee-debit:'||v_request_id::text,
    'GenZBag 2.5% withdrawal service fee charged separately from Available Balance for request '||v_request_id::text);

  return jsonb_build_object(
    'success',true,
    'request_id',v_request_id,
    'amount',p_amount,
    'service_fee',v_fee,
    'fee_rate_percent',2.5,
    'fee_source','available_balance',
    'net_receive',p_amount,
    'total_deducted',v_total,
    'available_balance_deduction',v_total,
    'status','pending'
  );
end;
$function$;

create or replace function public.create_task_withdrawal_request(
  p_task_id uuid,
  p_amount numeric,
  p_network text,
  p_mobile_number text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_user uuid := auth.uid();
  v_task public.tasks%rowtype;
  v_network text := lower(trim(coalesce(p_network,'')));
  v_mobile text := regexp_replace(coalesce(p_mobile_number,''),'[^0-9+]','','g');
  v_task_balance numeric(14,2);
  v_available_balance numeric(14,2);
  v_fee numeric(14,2);
  v_total numeric(14,2);
  v_request uuid;
begin
  if v_user is null then raise exception 'Sign in is required' using errcode='42501'; end if;
  if not public.current_user_is_activated() then raise exception 'Your account must be activated before requesting a withdrawal'; end if;
  if p_task_id is null then raise exception 'Choose a task'; end if;
  if p_amount is null or p_amount < 230000 or p_amount <> trunc(p_amount) then
    raise exception 'Each task must independently have a payout amount of at least UGX 230,000';
  end if;
  if v_network not in ('mtn','airtel') then raise exception 'Choose MTN or Airtel Mobile Money'; end if;
  if length(v_mobile)<9 or length(v_mobile)>16 then raise exception 'Enter a valid mobile money number'; end if;

  -- Use the same per-member lock as referral withdrawals so simultaneous requests
  -- cannot spend the same Available Balance fee funds twice.
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_user::text,0));

  select * into v_task from public.tasks where id=p_task_id;
  if not found or v_task.currency<>'UGX' then raise exception 'This task is not eligible for UGX withdrawal'; end if;
  if not exists(select 1 from public.task_submissions where task_id=p_task_id and user_id=v_user and status='approved') then
    raise exception 'You have no approved earnings for this task'; end if;

  select coalesce(sum(case
    when entry_type='task_reward' and direction='credit' then amount
    when entry_type='task_reward' and direction='debit' then -amount
    when entry_type='task_withdrawal_debit' and direction='debit' then -amount
    when entry_type='task_withdrawal_debit' and direction='credit' then amount
    when entry_type='task_withdrawal_reversal' and direction='credit' then amount
    when entry_type='task_withdrawal_reversal' and direction='debit' then -amount
    else 0 end),0)
    into v_task_balance
    from public.reward_ledger
   where user_id=v_user and task_id=p_task_id and currency='UGX';

  select coalesce(sum(case when direction='credit' then amount else -amount end),0)
    into v_available_balance
    from public.reward_ledger
   where user_id=v_user and currency='UGX'
     and entry_type in ('referral_commission','withdrawal_debit','withdrawal_reversal','voucher_purchase','client_activation_debit');

  v_fee:=round(p_amount*0.025,0);
  v_total:=p_amount+v_fee;

  if p_amount>v_task_balance then
    raise exception 'This task has UGX % available; the requested payout exceeds that task balance',
      to_char(greatest(v_task_balance,0),'FM999,999,999');
  end if;
  if v_fee>v_available_balance then
    raise exception 'Your Available Balance needs UGX % to cover this task withdrawal service fee; current Available Balance: UGX %',
      to_char(v_fee,'FM999,999,999'),to_char(greatest(v_available_balance,0),'FM999,999,999');
  end if;

  if exists(select 1 from public.withdrawal_requests
             where user_id=v_user and currency='UGX'
               and status in ('pending','under_review','approved','processing')
               and payout_details->>'withdrawal_type'='task'
               and payout_details->>'task_id'=p_task_id::text) then
    raise exception 'This task already has a withdrawal request being processed';
  end if;

  insert into public.withdrawal_requests(user_id,amount,currency,payout_method,payout_details,status)
  values(v_user,p_amount,'UGX','mobile_money',
    jsonb_build_object(
      'withdrawal_type','task',
      'task_id',p_task_id,
      'task_title',v_task.title,
      'network',v_network,
      'mobile_number',v_mobile,
      'service_fee',v_fee,
      'fee_rate_percent',2.5,
      'fee_source','available_balance',
      'fee_from_available_balance',true,
      'task_amount_reserved',p_amount,
      'net_receive',p_amount,
      'total_deducted',v_total,
      'task_balance_deduction',p_amount,
      'available_balance_deduction',v_fee
    ),
    'pending')
  returning id into v_request;

  insert into public.reward_ledger(user_id,entry_type,direction,amount,currency,task_id,reference_type,reference_id,idempotency_key,note)
  values(v_user,'task_withdrawal_debit','debit',p_amount,'UGX',p_task_id,'withdrawal_request',v_request,
    'task-withdrawal-debit:'||v_request::text,
    'Task-specific payout amount reserved in full for '||v_task.title);

  insert into public.reward_ledger(user_id,entry_type,direction,amount,currency,reference_type,reference_id,idempotency_key,note)
  values(v_user,'withdrawal_debit','debit',v_fee,'UGX','withdrawal_fee',v_request,
    'withdrawal-fee-debit:'||v_request::text,
    'GenZBag 2.5% task withdrawal service fee charged separately from Available Balance for '||v_task.title);

  return jsonb_build_object(
    'success',true,
    'request_id',v_request,
    'task_id',p_task_id,
    'amount',p_amount,
    'service_fee',v_fee,
    'fee_rate_percent',2.5,
    'fee_source','available_balance',
    'net_receive',p_amount,
    'total_deducted',v_total,
    'task_balance_deduction',p_amount,
    'available_balance_deduction',v_fee,
    'status','pending'
  );
end;
$function$;

create or replace function public.admin_review_withdrawal(
  p_request_id uuid,
  p_status text,
  p_note text default null,
  p_provider_reference text default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_req public.withdrawal_requests%rowtype;
  v_note text := left(trim(coalesce(p_note,'')),500);
  v_reference text := left(trim(coalesce(p_provider_reference,'')),120);
  v_total numeric(14,2);
  v_fee numeric(14,2);
  v_fee_separate boolean;
  v_task_id uuid;
  v_is_task boolean;
begin
  if current_setting('request.jwt.claim.role', true) is distinct from 'service_role' then
    raise exception 'Service authorization required' using errcode='42501';
  end if;
  if p_status not in ('under_review','approved','rejected','paid') then
    raise exception 'Invalid withdrawal decision';
  end if;
  select * into v_req from public.withdrawal_requests where id=p_request_id for update;
  if not found then raise exception 'Withdrawal request not found'; end if;
  if v_req.status in ('paid','rejected','cancelled') then
    raise exception 'This withdrawal request has already been closed';
  end if;
  if p_status='paid' then
    if v_req.status <> 'approved' then raise exception 'Approve the request before recording a payout'; end if;
    if v_reference='' then raise exception 'Enter the mobile money transaction reference'; end if;
  elsif p_status='under_review' and v_req.status not in ('pending','under_review') then
    raise exception 'Only pending requests can move to review';
  elsif p_status='approved' and v_req.status not in ('pending','under_review') then
    raise exception 'Only pending or reviewed requests can be approved';
  elsif p_status='rejected' and v_req.status not in ('pending','under_review','approved') then
    raise exception 'This request cannot be rejected in its current state';
  end if;

  v_is_task := coalesce(v_req.payout_details->>'withdrawal_type','')='task';
  v_fee_separate := coalesce((v_req.payout_details->>'fee_from_available_balance')::boolean,false);
  v_fee := coalesce((v_req.payout_details->>'service_fee')::numeric,0);
  if v_is_task then
    v_task_id := nullif(v_req.payout_details->>'task_id','')::uuid;
    if v_task_id is null then raise exception 'Task withdrawal request is missing its task reference'; end if;
  end if;

  update public.withdrawal_requests
    set status=p_status,
        admin_note=case when v_note='' then admin_note else v_note end,
        reviewed_at=case when p_status in ('under_review','approved','rejected') then now() else reviewed_at end,
        provider_reference=case when p_status='paid' then v_reference else provider_reference end,
        paid_at=case when p_status='paid' then now() else paid_at end
    where id=p_request_id;

  if p_status='rejected' then
    v_total := coalesce(
      (v_req.payout_details->>'total_deducted')::numeric,
      v_req.amount + v_fee,
      v_req.amount
    );

    if v_fee_separate then
      if v_is_task then
        insert into public.reward_ledger(
          user_id,entry_type,direction,amount,currency,task_id,
          reference_type,reference_id,idempotency_key,note
        )
        values(
          v_req.user_id,'task_withdrawal_reversal','credit',v_req.amount,v_req.currency,v_task_id,
          'withdrawal_request',v_req.id,'task-withdrawal-reversal:'||v_req.id::text,
          'Task payout amount returned to its task balance after rejection'
        )
        on conflict(idempotency_key) do nothing;
      else
        insert into public.reward_ledger(
          user_id,entry_type,direction,amount,currency,reference_type,reference_id,idempotency_key,note
        )
        values(
          v_req.user_id,'withdrawal_reversal','credit',v_req.amount,v_req.currency,
          'withdrawal_request',v_req.id,'withdrawal-reversal:'||v_req.id::text,
          'Requested payout amount returned to Available Balance after rejection'
        )
        on conflict(idempotency_key) do nothing;
      end if;

      if v_fee>0 then
        insert into public.reward_ledger(
          user_id,entry_type,direction,amount,currency,reference_type,reference_id,idempotency_key,note
        )
        values(
          v_req.user_id,'withdrawal_reversal','credit',v_fee,v_req.currency,
          'withdrawal_fee',v_req.id,'withdrawal-fee-reversal:'||v_req.id::text,
          'Separate service fee returned to Available Balance after withdrawal rejection'
        )
        on conflict(idempotency_key) do nothing;
      end if;
    elsif v_is_task then
      insert into public.reward_ledger(
        user_id,entry_type,direction,amount,currency,task_id,
        reference_type,reference_id,idempotency_key,note
      )
      values(
        v_req.user_id,'task_withdrawal_reversal','credit',v_total,v_req.currency,v_task_id,
        'withdrawal_request',v_req.id,'task-withdrawal-reversal:'||v_req.id::text,
        'Legacy task withdrawal reservation and fee returned after rejection'
      )
      on conflict(idempotency_key) do nothing;
    else
      insert into public.reward_ledger(
        user_id,entry_type,direction,amount,currency,reference_type,reference_id,idempotency_key,note
      )
      values(
        v_req.user_id,'withdrawal_reversal','credit',v_total,v_req.currency,
        'withdrawal_request',v_req.id,'withdrawal-reversal:'||v_req.id::text,
        'Legacy reserved withdrawal amount and service fee returned after rejection '||v_req.id::text
      )
      on conflict(idempotency_key) do nothing;
    end if;
  end if;
  return jsonb_build_object('success',true,'request_id',p_request_id,'status',p_status);
end;
$function$;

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
set search_path = ''
as $function$
declare
  v_req public.withdrawal_requests%rowtype;
  v_status text:=lower(btrim(coalesce(p_status,'')));
  v_mode text:=lower(btrim(coalesce(p_fee_mode,'')));
  v_currency text:=upper(btrim(coalesce(p_currency,'')));
  v_outcome text;
  v_final_status text;
  v_total numeric(14,2);
  v_expected_payout numeric(14,2);
  v_fee numeric(14,2);
  v_fee_separate boolean;
  v_is_task boolean;
begin
  if coalesce(auth.role(),'')<>'service_role' then
    raise exception 'Trusted payment service authorization required' using errcode='42501';
  end if;
  if v_status not in ('success','failed') or p_amount is null or p_amount<=0 or v_currency<>'UGX'
     or coalesce(p_payload_sha256,'') !~ '^[0-9a-f]{64}$' then
    raise exception 'Invalid ObPay payout status fields.';
  end if;

  select * into v_req from public.withdrawal_requests
   where payout_reference=btrim(coalesce(p_reference,'')) for update;
  if not found then return jsonb_build_object('success',true,'outcome','unmatched_reference'); end if;

  v_expected_payout:=coalesce((v_req.payout_details->>'net_receive')::numeric,v_req.amount);
  v_fee_separate:=coalesce((v_req.payout_details->>'fee_from_available_balance')::boolean,false);
  v_fee:=coalesce((v_req.payout_details->>'service_fee')::numeric,0);
  v_is_task:=coalesce(v_req.payout_details->>'withdrawal_type','')='task';

  insert into public.withdrawal_payout_events
    (withdrawal_request_id,payout_reference,provider_status,amount,provider_fee,recipient_gets,total_debit,currency,fee_mode,payload_sha256,outcome)
  values(v_req.id,v_req.payout_reference,upper(v_status),p_amount,p_provider_fee,p_recipient_gets,p_total_debit,v_currency,v_mode,p_payload_sha256,'received')
  on conflict(payout_reference,payload_sha256) do nothing;

  if v_req.status='paid' then
    if v_status='failed' then
      v_outcome:='terminal_status_conflict';
      update public.withdrawal_requests set admin_note='ObPay reported a failed status after this payout was recorded as paid; manual reconciliation required.' where id=v_req.id;
    else v_outcome:='duplicate_paid_payout'; end if;
  elsif v_req.status='rejected' then
    if v_status='success' then
      v_outcome:='terminal_status_conflict';
      update public.withdrawal_requests set admin_note='ObPay reported a successful payout after the failed request was reversed; manual reconciliation required.' where id=v_req.id;
    else v_outcome:='duplicate_failed_payout'; end if;
  elsif v_req.status<>'processing' then
    v_outcome:='unexpected_request_state';
  elsif p_amount<>v_expected_payout or v_currency<>v_req.currency then
    v_outcome:='amount_or_currency_mismatch';
    update public.withdrawal_requests set admin_note='ObPay payout details did not match the requested payout amount; manual reconciliation required.' where id=v_req.id;
  elsif v_status='success' and (
    v_mode<>'amount' or p_provider_fee is null or p_recipient_gets is null or p_total_debit is null
    or p_provider_fee<0 or p_recipient_gets<0 or p_total_debit<>p_amount
    or p_recipient_gets+p_provider_fee<>p_amount
  ) then
    v_outcome:='fee_mode_or_amount_mismatch';
    update public.withdrawal_requests
       set admin_note='ObPay confirmed a payout with unexpected provider fee or recipient amounts; manual reconciliation required.',
           payout_details=payout_details||jsonb_build_object('provider_fee_mode',v_mode,'provider_fee',p_provider_fee,
             'provider_recipient_gets',p_recipient_gets,'provider_total_debit',p_total_debit)
     where id=v_req.id;
  elsif v_status='success' then
    update public.withdrawal_requests
       set status='paid',provider_reference=v_req.payout_reference,provider_fee=p_provider_fee,
           recipient_gets=p_recipient_gets,provider_total_debit=p_total_debit,payout_fee_mode=v_mode,
           payout_details=payout_details||jsonb_build_object('provider_fee_mode',v_mode,'provider_fee',p_provider_fee,
             'provider_recipient_gets',p_recipient_gets,'provider_total_debit',p_total_debit),
           admin_note='Payout success verified directly with ObPay.',paid_at=now()
     where id=v_req.id;
    v_outcome:='payout_paid';
  else
    v_total:=coalesce((v_req.payout_details->>'total_deducted')::numeric,v_req.amount);
    update public.withdrawal_requests set status='rejected',
      admin_note='ObPay confirmed the payout failed; reserved balances were returned.',
      provider_reference=v_req.payout_reference where id=v_req.id;

    if v_fee_separate then
      if v_is_task then
        insert into public.reward_ledger(user_id,entry_type,direction,amount,currency,task_id,reference_type,reference_id,idempotency_key,note)
        values(v_req.user_id,'task_withdrawal_reversal','credit',v_req.amount,v_req.currency,
          nullif(v_req.payout_details->>'task_id','')::uuid,'withdrawal_request',v_req.id,
          'task-withdrawal-reversal:'||v_req.id::text,'Task payout amount returned to its task balance after verified ObPay failure')
        on conflict(idempotency_key) do nothing;
      else
        insert into public.reward_ledger(user_id,entry_type,direction,amount,currency,reference_type,reference_id,idempotency_key,note)
        values(v_req.user_id,'withdrawal_reversal','credit',v_req.amount,v_req.currency,'withdrawal_request',v_req.id,
          'withdrawal-reversal:'||v_req.id::text,'Requested payout amount returned to Available Balance after verified ObPay failure')
        on conflict(idempotency_key) do nothing;
      end if;

      if v_fee>0 then
        insert into public.reward_ledger(user_id,entry_type,direction,amount,currency,reference_type,reference_id,idempotency_key,note)
        values(v_req.user_id,'withdrawal_reversal','credit',v_fee,v_req.currency,'withdrawal_fee',v_req.id,
          'withdrawal-fee-reversal:'||v_req.id::text,'Separate service fee returned to Available Balance after verified ObPay failure')
        on conflict(idempotency_key) do nothing;
      end if;
    elsif v_is_task then
      insert into public.reward_ledger(user_id,entry_type,direction,amount,currency,task_id,reference_type,reference_id,idempotency_key,note)
      values(v_req.user_id,'task_withdrawal_reversal','credit',v_total,v_req.currency,
        nullif(v_req.payout_details->>'task_id','')::uuid,'withdrawal_request',v_req.id,
        'task-withdrawal-reversal:'||v_req.id::text,'Legacy task withdrawal reservation returned after verified ObPay payout failure')
      on conflict(idempotency_key) do nothing;
    else
      insert into public.reward_ledger(user_id,entry_type,direction,amount,currency,reference_type,reference_id,idempotency_key,note)
      values(v_req.user_id,'withdrawal_reversal','credit',v_total,v_req.currency,'withdrawal_request',v_req.id,
        'withdrawal-reversal:'||v_req.id::text,'Legacy withdrawal reservation returned after verified ObPay payout failure '||v_req.id::text)
      on conflict(idempotency_key) do nothing;
    end if;
    v_outcome:='payout_failed_and_reversed';
  end if;

  update public.withdrawal_payout_events set outcome=v_outcome
   where payout_reference=v_req.payout_reference and payload_sha256=p_payload_sha256;
  v_final_status:=case
    when v_outcome='payout_paid' or v_req.status='paid' then 'paid'
    when v_outcome='payout_failed_and_reversed' or v_req.status='rejected' then 'rejected'
    else 'processing' end;
  return jsonb_build_object('success',true,'request_id',v_req.id,'status',v_final_status,'outcome',v_outcome);
end;
$function$;

create or replace function public.get_my_task_withdrawal_balances()
returns table (
  task_id uuid,
  task_title text,
  currency text,
  earned_amount numeric,
  withdrawable_amount numeric,
  eligible boolean
)
language plpgsql
security definer
set search_path = ''
as $function$
declare v_user uuid := auth.uid();
begin
  if v_user is null then raise exception 'Sign in is required' using errcode='42501'; end if;
  return query
  select t.id,t.title,t.currency,
    coalesce(sum(case
      when rl.entry_type='task_reward' and rl.direction='credit' then rl.amount
      when rl.entry_type='task_reward' and rl.direction='debit' then -rl.amount
      when rl.entry_type='task_withdrawal_debit' and rl.direction='debit' then -rl.amount
      when rl.entry_type='task_withdrawal_debit' and rl.direction='credit' then rl.amount
      when rl.entry_type='task_withdrawal_reversal' and rl.direction='credit' then rl.amount
      when rl.entry_type='task_withdrawal_reversal' and rl.direction='debit' then -rl.amount
      else 0 end),0)::numeric,
    coalesce(sum(case
      when rl.entry_type='task_reward' and rl.direction='credit' then rl.amount
      when rl.entry_type='task_reward' and rl.direction='debit' then -rl.amount
      when rl.entry_type='task_withdrawal_debit' and rl.direction='debit' then -rl.amount
      when rl.entry_type='task_withdrawal_debit' and rl.direction='credit' then rl.amount
      when rl.entry_type='task_withdrawal_reversal' and rl.direction='credit' then rl.amount
      when rl.entry_type='task_withdrawal_reversal' and rl.direction='debit' then -rl.amount
      else 0 end),0)::numeric,
    (t.currency='UGX' and coalesce(sum(case
      when rl.entry_type='task_reward' and rl.direction='credit' then rl.amount
      when rl.entry_type='task_reward' and rl.direction='debit' then -rl.amount
      when rl.entry_type='task_withdrawal_debit' and rl.direction='debit' then -rl.amount
      when rl.entry_type='task_withdrawal_debit' and rl.direction='credit' then rl.amount
      when rl.entry_type='task_withdrawal_reversal' and rl.direction='credit' then rl.amount
      when rl.entry_type='task_withdrawal_reversal' and rl.direction='debit' then -rl.amount
      else 0 end),0) >= 230000)
  from public.tasks t
  left join public.reward_ledger rl on rl.user_id=v_user and rl.task_id=t.id and rl.currency=t.currency
  where exists(select 1 from public.task_submissions ts where ts.task_id=t.id and ts.user_id=v_user and ts.status='approved')
  group by t.id,t.title,t.currency
  having coalesce(sum(case
    when rl.entry_type='task_reward' and rl.direction='credit' then rl.amount
    when rl.entry_type='task_reward' and rl.direction='debit' then -rl.amount
    when rl.entry_type='task_withdrawal_debit' and rl.direction='debit' then -rl.amount
    when rl.entry_type='task_withdrawal_debit' and rl.direction='credit' then rl.amount
    when rl.entry_type='task_withdrawal_reversal' and rl.direction='credit' then rl.amount
    when rl.entry_type='task_withdrawal_reversal' and rl.direction='debit' then -rl.amount
    else 0 end),0)>0
  order by t.title;
end;
$function$;

create or replace function public.get_my_task_withdrawal_balances_by_category(
  p_category text default null,
  p_title_filter text default null
)
returns table (
  task_id uuid,
  task_title text,
  task_category text,
  currency text,
  earned_amount numeric,
  withdrawable_amount numeric,
  eligible boolean
)
language plpgsql
security definer
set search_path = ''
as $function$
declare v_user uuid := auth.uid();
begin
  if v_user is null then raise exception 'Sign in is required' using errcode='42501'; end if;
  return query
  select t.id,t.title,t.category,t.currency,
    coalesce(sum(case
      when rl.entry_type='task_reward' and rl.direction='credit' then rl.amount
      when rl.entry_type='task_reward' and rl.direction='debit' then -rl.amount
      when rl.entry_type='task_withdrawal_debit' and rl.direction='debit' then -rl.amount
      when rl.entry_type='task_withdrawal_debit' and rl.direction='credit' then rl.amount
      when rl.entry_type='task_withdrawal_reversal' and rl.direction='credit' then rl.amount
      when rl.entry_type='task_withdrawal_reversal' and rl.direction='debit' then -rl.amount
      else 0 end),0)::numeric,
    coalesce(sum(case
      when rl.entry_type='task_reward' and rl.direction='credit' then rl.amount
      when rl.entry_type='task_reward' and rl.direction='debit' then -rl.amount
      when rl.entry_type='task_withdrawal_debit' and rl.direction='debit' then -rl.amount
      when rl.entry_type='task_withdrawal_debit' and rl.direction='credit' then rl.amount
      when rl.entry_type='task_withdrawal_reversal' and rl.direction='credit' then rl.amount
      when rl.entry_type='task_withdrawal_reversal' and rl.direction='debit' then -rl.amount
      else 0 end),0)::numeric,
    (t.currency='UGX' and coalesce(sum(case
      when rl.entry_type='task_reward' and rl.direction='credit' then rl.amount
      when rl.entry_type='task_reward' and rl.direction='debit' then -rl.amount
      when rl.entry_type='task_withdrawal_debit' and rl.direction='debit' then -rl.amount
      when rl.entry_type='task_withdrawal_debit' and rl.direction='credit' then rl.amount
      when rl.entry_type='task_withdrawal_reversal' and rl.direction='credit' then rl.amount
      when rl.entry_type='task_withdrawal_reversal' and rl.direction='debit' then -rl.amount
      else 0 end),0) >= 230000)
  from public.tasks t
  left join public.reward_ledger rl on rl.user_id=v_user and rl.task_id=t.id and rl.currency=t.currency
  where exists(select 1 from public.task_submissions ts where ts.task_id=t.id and ts.user_id=v_user and ts.status='approved')
    and (p_category is null or lower(t.category)=lower(p_category))
    and (p_title_filter is null or t.title ilike '%'||p_title_filter||'%')
  group by t.id,t.title,t.category,t.currency
  having coalesce(sum(case
    when rl.entry_type='task_reward' and rl.direction='credit' then rl.amount
    when rl.entry_type='task_reward' and rl.direction='debit' then -rl.amount
    when rl.entry_type='task_withdrawal_debit' and rl.direction='debit' then -rl.amount
    when rl.entry_type='task_withdrawal_debit' and rl.direction='credit' then rl.amount
    when rl.entry_type='task_withdrawal_reversal' and rl.direction='credit' then rl.amount
    when rl.entry_type='task_withdrawal_reversal' and rl.direction='debit' then -rl.amount
    else 0 end),0)>0
  order by t.title;
end;
$function$;

revoke all on function public.create_withdrawal_request(numeric,text,text) from public, anon;
grant execute on function public.create_withdrawal_request(numeric,text,text) to authenticated;
revoke all on function public.create_task_withdrawal_request(uuid,numeric,text,text) from public, anon;
grant execute on function public.create_task_withdrawal_request(uuid,numeric,text,text) to authenticated;
revoke all on function public.get_my_task_withdrawal_balances() from public, anon;
grant execute on function public.get_my_task_withdrawal_balances() to authenticated;
revoke all on function public.get_my_task_withdrawal_balances_by_category(text,text) from public, anon;
grant execute on function public.get_my_task_withdrawal_balances_by_category(text,text) to authenticated;

commit;