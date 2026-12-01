create or replace function public.admin_review_marketplace_withdrawal(
  p_request_id uuid,
  p_status text,
  p_note text,
  p_provider_reference text,
  p_admin_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_request public.marketplace_withdrawals%rowtype;
  v_status text := lower(trim(coalesce(p_status,'')));
  v_reference text := nullif(left(trim(coalesce(p_provider_reference,'')),120),'');
  v_note text := nullif(left(trim(coalesce(p_note,'')),500),'');
begin
  if p_admin_id is null then raise exception 'Administrator identity is required'; end if;
  if v_status not in ('under_review','approved','processing','paid','rejected') then raise exception 'Invalid Marketplace payout decision'; end if;
  if v_status='paid' and (v_reference is null or length(v_reference)<5) then raise exception 'Actual payment reference is required before marking a payout paid'; end if;
  select * into v_request from public.marketplace_withdrawals where id=p_request_id for update;
  if not found then raise exception 'Marketplace payout request not found'; end if;
  if v_request.status=v_status then
    if v_status='paid' and v_request.provider_reference is distinct from v_reference then raise exception 'This payout is already recorded with a different payment reference'; end if;
    return jsonb_build_object('success',true,'duplicate',true,'status',v_status);
  end if;
  if v_status='under_review' and v_request.status<>'pending' then raise exception 'Only pending payout requests can enter review';
  elsif v_status='approved' and v_request.status not in ('pending','under_review') then raise exception 'Only pending or reviewed requests can be approved';
  elsif v_status='processing' and v_request.status<>'approved' then raise exception 'Only approved requests can enter processing';
  elsif v_status='paid' and v_request.status<>'processing' then raise exception 'Only processing payouts can be marked paid';
  elsif v_status='rejected' and v_request.status not in ('pending','under_review','approved') then raise exception 'This payout can no longer be rejected';
  end if;
  if v_status='rejected' then
    insert into public.marketplace_seller_ledger(seller_id,entry_type,direction,amount,currency,idempotency_key,note)
    values(v_request.seller_id,'release','credit',v_request.amount,v_request.currency,
      'marketplace-withdrawal-release:'||v_request.id::text,
      coalesce(v_note,'Reserved funds released after Marketplace payout rejection'))
    on conflict(idempotency_key) do nothing;
  end if;
  update public.marketplace_withdrawals
  set status=v_status,admin_note=coalesce(v_note,admin_note),
      provider_reference=case when v_status='paid' then v_reference else provider_reference end,
      reviewed_by=p_admin_id,reviewed_at=now(),
      paid_at=case when v_status='paid' then now() else paid_at end
  where id=v_request.id;
  return jsonb_build_object('success',true,'duplicate',false,'status',v_status);
end;
$$;
revoke all on function public.admin_review_marketplace_withdrawal(uuid,text,text,text,uuid) from public,anon,authenticated;
grant execute on function public.admin_review_marketplace_withdrawal(uuid,text,text,text,uuid) to service_role;