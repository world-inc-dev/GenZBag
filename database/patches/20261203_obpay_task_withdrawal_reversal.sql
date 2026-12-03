-- ObPay payout failures must return reserved task funds to the same task ledger.
do $migration$
declare
  v_definition text;
  v_old text := $old$
    insert into public.reward_ledger
      (user_id, entry_type, direction, amount, currency, reference_type, reference_id, idempotency_key, note)
    values
      (v_req.user_id, 'withdrawal_reversal', 'credit', v_total, v_req.currency,
       'withdrawal_request', v_req.id, 'withdrawal-reversal:' || v_req.id::text,
       'Withdrawal reservation returned after verified ObPay payout failure ' || v_req.id::text)
    on conflict (idempotency_key) do nothing;
$old$;
  v_new text := $new$
    if coalesce(v_req.payout_details->>'withdrawal_type','') = 'task' then
      insert into public.reward_ledger
        (user_id, entry_type, direction, amount, currency, task_id, reference_type, reference_id, idempotency_key, note)
      values
        (v_req.user_id, 'task_withdrawal_reversal', 'credit', v_total, v_req.currency,
         nullif(v_req.payout_details->>'task_id','')::uuid,
         'withdrawal_request', v_req.id, 'task-withdrawal-reversal:' || v_req.id::text,
         'Task withdrawal reservation returned after verified ObPay payout failure')
      on conflict (idempotency_key) do nothing;
    else
      insert into public.reward_ledger
        (user_id, entry_type, direction, amount, currency, reference_type, reference_id, idempotency_key, note)
      values
        (v_req.user_id, 'withdrawal_reversal', 'credit', v_total, v_req.currency,
         'withdrawal_request', v_req.id, 'withdrawal-reversal:' || v_req.id::text,
         'Withdrawal reservation returned after verified ObPay payout failure ' || v_req.id::text)
      on conflict (idempotency_key) do nothing;
    end if;
$new$;
begin
  v_definition := replace(pg_get_functiondef(
    'public.process_obpay_withdrawal_status(text,text,numeric,numeric,numeric,numeric,text,text,text)'::regprocedure
  ), E'\\r\\n', E'\\n');
  if position(v_old in v_definition)=0 then
    raise exception 'Expected ObPay withdrawal reversal block was not found; migration stopped safely';
  end if;
  v_definition := replace(v_definition,v_old,v_new);
  execute v_definition;
end;
$migration$;
