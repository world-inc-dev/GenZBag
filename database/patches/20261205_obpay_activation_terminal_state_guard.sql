-- Prevent a late HTTP response from downgrading a webhook-verified activation.
create or replace function public.record_obpay_collection_response(
  p_reference text,
  p_status text,
  p_provider_reference text default null,
  p_failure_reason text default null
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_attempt public.activation_payment_attempts%rowtype;
begin
  if coalesce(auth.role(), '') <> 'service_role' then
    raise exception 'Trusted payment service authorization required' using errcode = '42501';
  end if;

  select * into v_attempt
    from public.activation_payment_attempts
   where transaction_reference = btrim(p_reference)
   for update;
  if not found then raise exception 'ObPay payment attempt not found.'; end if;

  if p_status not in ('initiating', 'pending', 'processing', 'completed', 'failed', 'expired', 'disputed') then
    raise exception 'Invalid ObPay attempt status.';
  end if;

  -- A webhook or status lookup may finish before the /collect HTTP response
  -- returns. Never let that later response overwrite a terminal result.
  if v_attempt.status in ('completed', 'failed', 'expired', 'disputed') then
    return jsonb_build_object(
      'success', true,
      'attempt_id', v_attempt.id,
      'status', v_attempt.status,
      'unchanged', true
    );
  end if;

  update public.activation_payment_attempts
     set status = p_status,
         provider_transaction_id = coalesce(nullif(btrim(coalesce(p_provider_reference, '')), ''), provider_transaction_id),
         provider_reference = coalesce(nullif(btrim(coalesce(p_provider_reference, '')), ''), provider_reference),
         failure_reason = left(nullif(btrim(coalesce(p_failure_reason, '')), ''), 500),
         completed_at = case when p_status in ('completed', 'failed', 'expired') then now() else completed_at end,
         updated_at = now()
   where id = v_attempt.id;

  return jsonb_build_object('success', true, 'attempt_id', v_attempt.id, 'status', p_status);
end;
$function$;

revoke all on function public.record_obpay_collection_response(text, text, text, text) from public, anon, authenticated;
grant execute on function public.record_obpay_collection_response(text, text, text, text) to service_role;
