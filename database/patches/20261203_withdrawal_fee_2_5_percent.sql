-- GenZBag withdrawal service fee: 2.5% of gross amount; net amount is sent to member.
begin;
CREATE OR REPLACE FUNCTION public.begin_obpay_withdrawal(p_request_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_req public.withdrawal_requests%rowtype;
  v_reference text;
  v_net numeric(14,2);
begin
  if coalesce(auth.role(),'')<>'service_role' then
    raise exception 'Trusted payment service authorization required' using errcode='42501';
  end if;
  select * into v_req from public.withdrawal_requests where id=p_request_id for update;
  if not found then raise exception 'Withdrawal request not found.'; end if;
  v_net:=coalesce((v_req.payout_details->>'net_receive')::numeric,v_req.amount);
  if v_req.status='processing' and v_req.payout_reference is not null then
    return jsonb_build_object('success',true,'duplicate',true,'request_id',v_req.id,
      'reference',v_req.payout_reference,'amount',v_net,'currency',v_req.currency,'payout_details',v_req.payout_details);
  end if;
  if v_req.status<>'pending' then raise exception 'Only a pending withdrawal can be sent automatically.'; end if;
  v_reference:='GB-WD-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,32));
  update public.withdrawal_requests
     set status='processing',payout_reference=v_reference,
         payout_details=payout_details||jsonb_build_object('payout_provider','OBPay','payout_reference',v_reference),
         admin_note='Automatic ObPay payout submitted; awaiting verified provider status.',reviewed_at=now()
   where id=v_req.id;
  return jsonb_build_object('success',true,'duplicate',false,'request_id',v_req.id,
    'reference',v_reference,'amount',v_net,'currency',v_req.currency,'payout_details',v_req.payout_details);
end;
$function$
;
CREATE OR REPLACE FUNCTION public.create_task_withdrawal_request(p_task_id uuid, p_amount numeric, p_network text, p_mobile_number text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_user uuid := auth.uid();
  v_task public.tasks%rowtype;
  v_network text := lower(trim(coalesce(p_network,'')));
  v_mobile text := regexp_replace(coalesce(p_mobile_number,''),'[^0-9+]','','g');
  v_balance numeric(14,2);
  v_fee numeric(14,2);
  v_net numeric(14,2);
  v_request uuid;
begin
  if v_user is null then raise exception 'Sign in is required' using errcode='42501'; end if;
  if not public.current_user_is_activated() then raise exception 'Your account must be activated before requesting a withdrawal'; end if;
  if p_task_id is null then raise exception 'Choose a task'; end if;
  if p_amount is null or p_amount < 230000 or p_amount <> trunc(p_amount) then
    raise exception 'Each task must independently have a withdrawal amount of at least UGX 230,000';
  end if;
  if v_network not in ('mtn','airtel') then raise exception 'Choose MTN or Airtel Mobile Money'; end if;
  if length(v_mobile)<9 or length(v_mobile)>16 then raise exception 'Enter a valid mobile money number'; end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_user::text||':'||p_task_id::text,0));
  select * into v_task from public.tasks where id=p_task_id;
  if not found or v_task.currency<>'UGX' then raise exception 'This task is not eligible for UGX withdrawal'; end if;
  if not exists(select 1 from public.task_submissions where task_id=p_task_id and user_id=v_user and status='approved') then
    raise exception 'You have no approved earnings for this task';
  end if;

  select coalesce(sum(case
    when entry_type='task_reward' and direction='credit' then amount
    when entry_type='task_reward' and direction='debit' then -amount
    when entry_type='task_withdrawal_debit' and direction='debit' then -amount
    when entry_type='task_withdrawal_debit' and direction='credit' then amount
    when entry_type='task_withdrawal_reversal' and direction='credit' then amount
    when entry_type='task_withdrawal_reversal' and direction='debit' then -amount
    else 0 end),0)
    into v_balance from public.reward_ledger
   where user_id=v_user and task_id=p_task_id and currency='UGX';

  v_fee:=round(p_amount*0.025,0);
  v_net:=p_amount-v_fee;
  if p_amount>v_balance then
    raise exception 'This task has UGX % available; the gross withdrawal exceeds that task balance',
      to_char(greatest(v_balance,0),'FM999,999,999');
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
    jsonb_build_object('withdrawal_type','task','task_id',p_task_id,'task_title',v_task.title,
      'network',v_network,'mobile_number',v_mobile,'service_fee',v_fee,'fee_rate_percent',2.5,
      'net_receive',v_net,'total_deducted',p_amount),'pending')
  returning id into v_request;

  insert into public.reward_ledger(user_id,entry_type,direction,amount,currency,task_id,reference_type,reference_id,idempotency_key,note)
  values(v_user,'task_withdrawal_debit','debit',p_amount,'UGX',p_task_id,'withdrawal_request',v_request,
    'task-withdrawal-debit:'||v_request::text,
    'Task-specific withdrawal; 2.5% service fee included in gross amount for '||v_task.title);

  return jsonb_build_object('success',true,'request_id',v_request,'task_id',p_task_id,
    'amount',p_amount,'service_fee',v_fee,'fee_rate_percent',2.5,'net_receive',v_net,
    'total_deducted',p_amount,'status','pending');
end;
$function$
;
CREATE OR REPLACE FUNCTION public.create_withdrawal_request(p_amount numeric, p_network text, p_mobile_number text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_user uuid := auth.uid();
  v_network text := lower(trim(coalesce(p_network,'')));
  v_mobile text := regexp_replace(coalesce(p_mobile_number,''),'[^0-9+]','','g');
  v_balance numeric(14,2);
  v_direct_active integer;
  v_request_id uuid;
  v_fee numeric(14,2);
  v_net numeric(14,2);
begin
  if v_user is null then raise exception 'Sign in is required' using errcode='42501'; end if;
  if not public.current_user_is_activated() then raise exception 'Your account must be activated before requesting a withdrawal'; end if;
  if p_amount is null or p_amount < 21000 or p_amount <> trunc(p_amount) then
    raise exception 'Enter a whole-number amount of at least UGX 21,000';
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
  v_net := p_amount - v_fee;

  select coalesce(sum(case when direction='credit' then amount else -amount end),0)
    into v_balance
    from public.reward_ledger
   where user_id=v_user and currency='UGX'
     and entry_type in ('referral_commission','withdrawal_debit','withdrawal_reversal','voucher_purchase','client_activation_debit');
  if p_amount > v_balance then raise exception 'The requested amount exceeds your available referral wallet balance'; end if;
  if exists(select 1 from public.withdrawal_requests
             where user_id=v_user and currency='UGX'
               and status in ('pending','under_review','approved','processing')
               and coalesce(payout_details->>'withdrawal_type','referral') <> 'task') then
    raise exception 'You already have a referral-wallet withdrawal request being processed';
  end if;

  insert into public.withdrawal_requests(user_id,amount,currency,payout_method,payout_details,status)
  values(v_user,p_amount,'UGX','mobile_money',
    jsonb_build_object('withdrawal_type','referral','network',v_network,'mobile_number',v_mobile,
      'service_fee',v_fee,'fee_rate_percent',2.5,'net_receive',v_net,'total_deducted',p_amount),
    'pending')
  returning id into v_request_id;

  insert into public.reward_ledger(user_id,entry_type,direction,amount,currency,reference_type,reference_id,idempotency_key,note)
  values(v_user,'withdrawal_debit','debit',p_amount,'UGX','withdrawal_request',v_request_id,
    'withdrawal-debit:'||v_request_id::text,
    'Referral wallet withdrawal; 2.5% service fee included in gross amount for request '||v_request_id::text);

  return jsonb_build_object('success',true,'request_id',v_request_id,'amount',p_amount,
    'service_fee',v_fee,'fee_rate_percent',2.5,'net_receive',v_net,
    'total_deducted',p_amount,'status','pending');
end;
$function$
;
CREATE OR REPLACE FUNCTION public.process_obpay_withdrawal_status(p_reference text, p_status text, p_amount numeric, p_provider_fee numeric, p_recipient_gets numeric, p_total_debit numeric, p_currency text, p_fee_mode text, p_payload_sha256 text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_req public.withdrawal_requests%rowtype;
  v_status text:=lower(btrim(coalesce(p_status,'')));
  v_mode text:=lower(btrim(coalesce(p_fee_mode,'')));
  v_currency text:=upper(btrim(coalesce(p_currency,'')));
  v_outcome text;
  v_final_status text;
  v_total numeric(14,2);
  v_expected_payout numeric(14,2);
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
    update public.withdrawal_requests set admin_note='ObPay payout details did not match the net reserved request; manual reconciliation required.' where id=v_req.id;
  elsif v_status='success' and (
    v_mode<>'amount' or p_provider_fee is null or p_recipient_gets is null or p_total_debit is null
    or p_provider_fee<0 or p_recipient_gets<0 or p_total_debit<>p_amount
    or p_recipient_gets+p_provider_fee<>p_amount
  ) then
    v_outcome:='fee_mode_or_amount_mismatch';
    update public.withdrawal_requests
       set admin_note='ObPay confirmed a payout with unexpected fee or recipient amounts; manual reconciliation required.',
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
      admin_note='ObPay confirmed the payout failed; reserved funds were returned.',
      provider_reference=v_req.payout_reference where id=v_req.id;
    if coalesce(v_req.payout_details->>'withdrawal_type','')='task' then
      insert into public.reward_ledger(user_id,entry_type,direction,amount,currency,task_id,reference_type,reference_id,idempotency_key,note)
      values(v_req.user_id,'task_withdrawal_reversal','credit',v_total,v_req.currency,
        nullif(v_req.payout_details->>'task_id','')::uuid,'withdrawal_request',v_req.id,
        'task-withdrawal-reversal:'||v_req.id::text,'Task withdrawal reservation returned after verified ObPay payout failure')
      on conflict(idempotency_key) do nothing;
    else
      insert into public.reward_ledger(user_id,entry_type,direction,amount,currency,reference_type,reference_id,idempotency_key,note)
      values(v_req.user_id,'withdrawal_reversal','credit',v_total,v_req.currency,'withdrawal_request',v_req.id,
        'withdrawal-reversal:'||v_req.id::text,'Withdrawal reservation returned after verified ObPay payout failure '||v_req.id::text)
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
$function$
;
revoke all on function public.create_withdrawal_request(numeric,text,text) from public, anon;
grant execute on function public.create_withdrawal_request(numeric,text,text) to authenticated;
revoke all on function public.create_task_withdrawal_request(uuid,numeric,text,text) from public, anon;
grant execute on function public.create_task_withdrawal_request(uuid,numeric,text,text) to authenticated;
commit;
