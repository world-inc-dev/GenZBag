-- Ensure rejected task withdrawals are restored to the same task wallet.
create or replace function public.admin_review_withdrawal(
  p_request_id uuid, p_status text, p_note text default null, p_provider_reference text default null
) returns jsonb
language plpgsql security definer set search_path to ''
as $function$
declare
  v_req public.withdrawal_requests%rowtype;
  v_note text := left(trim(coalesce(p_note,'')),500);
  v_reference text := left(trim(coalesce(p_provider_reference,'')),120);
  v_total numeric(14,2);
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
      v_req.amount + coalesce((v_req.payout_details->>'service_fee')::numeric,0),
      v_req.amount
    );
    if v_is_task then
      insert into public.reward_ledger(
        user_id,entry_type,direction,amount,currency,task_id,
        reference_type,reference_id,idempotency_key,note
      )
      values(
        v_req.user_id,'task_withdrawal_reversal','credit',v_total,v_req.currency,v_task_id,
        'withdrawal_request',v_req.id,'task-withdrawal-reversal:'||v_req.id::text,
        'Task-specific withdrawal reservation and fee returned after rejection'
      )
      on conflict(idempotency_key) do nothing;
    else
      insert into public.reward_ledger(
        user_id,entry_type,direction,amount,currency,reference_type,reference_id,idempotency_key,note
      )
      values(
        v_req.user_id,'withdrawal_reversal','credit',v_total,v_req.currency,
        'withdrawal_request',v_req.id,'withdrawal-reversal:'||v_req.id::text,
        'Reserved withdrawal amount and service fee returned after request rejection '||v_req.id::text
      )
      on conflict(idempotency_key) do nothing;
    end if;
  end if;
  return jsonb_build_object('success',true,'request_id',p_request_id,'status',p_status);
end;
$function$;
