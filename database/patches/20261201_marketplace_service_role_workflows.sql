drop function if exists public.marketplace_update_item_fulfilment(uuid,text,text);
drop function if exists public.marketplace_confirm_item_completion(uuid);
create function public.marketplace_update_item_fulfilment(p_actor_id uuid,p_order_item_id uuid,p_next_status text,p_seller_note text default null)
returns table(item_id uuid,fulfilment_status text,order_status text)
language plpgsql security definer set search_path=public,pg_temp as $$
declare v_item public.marketplace_order_items%rowtype; v_order public.marketplace_orders%rowtype; v_next text:=lower(trim(coalesce(p_next_status,''))); v_note text:=nullif(left(trim(coalesce(p_seller_note,'')),1000),'');
begin
 if p_actor_id is null then raise exception 'Authenticated member identity is required'; end if;
 select i.* into v_item from public.marketplace_order_items i where i.id=p_order_item_id and i.seller_id=p_actor_id for update;
 if not found then raise exception 'Marketplace item not found for this seller'; end if;
 select o.* into v_order from public.marketplace_orders o where o.id=v_item.order_id for update;
 if v_order.payment_status<>'verified' or v_order.status not in ('paid','processing') then raise exception 'Only verified paid orders can be fulfilled'; end if;
 if v_item.listing_type='physical' then
  if not ((v_item.fulfilment_status='not_started' and v_next='processing') or (v_item.fulfilment_status='processing' and v_next='dispatched') or (v_item.fulfilment_status='dispatched' and v_next='delivered')) then raise exception 'Invalid physical-item fulfilment transition'; end if;
 else
  if not ((v_item.fulfilment_status='not_started' and v_next='processing') or (v_item.fulfilment_status='processing' and v_next='submitted')) then raise exception 'Invalid digital/service fulfilment transition'; end if;
 end if;
 update public.marketplace_order_items set fulfilment_status=v_next,fulfilment_details=fulfilment_details||jsonb_strip_nulls(jsonb_build_object('seller_note',v_note,'seller_updated_at',now())) where id=v_item.id;
 update public.marketplace_orders set status='processing',updated_at=now() where id=v_order.id and status='paid';
 return query select v_item.id,v_next,'processing'::text;
end; $$;
create function public.marketplace_confirm_item_completion(p_actor_id uuid,p_order_item_id uuid)
returns table(item_id uuid,fulfilment_status text,order_status text,seller_credit bigint)
language plpgsql security definer set search_path=public,pg_temp as $$
declare v_item public.marketplace_order_items%rowtype; v_order public.marketplace_orders%rowtype; v_credit bigint; v_complete boolean;
begin
 if p_actor_id is null then raise exception 'Authenticated member identity is required'; end if;
 select i.* into v_item from public.marketplace_order_items i where i.id=p_order_item_id for update;
 if not found then raise exception 'Marketplace order item not found'; end if;
 select o.* into v_order from public.marketplace_orders o where o.id=v_item.order_id for update;
 if v_order.customer_id<>p_actor_id then raise exception 'Only the customer can confirm completion'; end if;
 if v_order.payment_status<>'verified' or v_order.status not in ('paid','processing') then raise exception 'Only verified paid orders can be completed'; end if;
 if v_item.fulfilment_status not in ('delivered','submitted') then raise exception 'Seller has not marked this item delivered or submitted yet'; end if;
 update public.marketplace_order_items set fulfilment_status='accepted',fulfilment_details=fulfilment_details||jsonb_build_object('customer_confirmed_at',now()) where id=v_item.id;
 v_credit:=v_item.seller_net;
 insert into public.marketplace_seller_ledger(seller_id,order_item_id,entry_type,direction,amount,currency,idempotency_key,note)
 values(v_item.seller_id,v_item.id,'sale_credit','credit',v_item.unit_price*v_item.quantity,v_order.currency,'marketplace-sale:'||v_item.id::text,'Gross Marketplace sale released after customer confirmation')
 on conflict(idempotency_key) do nothing;
 if v_item.platform_fee>0 then
  insert into public.marketplace_seller_ledger(seller_id,order_item_id,entry_type,direction,amount,currency,idempotency_key,note)
  values(v_item.seller_id,v_item.id,'platform_commission','debit',v_item.platform_fee,v_order.currency,'marketplace-commission:'||v_item.id::text,'Platform commission on completed Marketplace sale')
  on conflict(idempotency_key) do nothing;
 end if;
 select not exists(select 1 from public.marketplace_order_items i where i.order_id=v_order.id and i.fulfilment_status<>'accepted') into v_complete;
 if v_complete then update public.marketplace_orders set status='completed',completed_at=coalesce(completed_at,now()),updated_at=now() where id=v_order.id; end if;
 return query select v_item.id,'accepted'::text,case when v_complete then 'completed' else 'processing' end,v_credit;
end; $$;
revoke all on function public.marketplace_update_item_fulfilment(uuid,uuid,text,text) from public,anon,authenticated;
grant execute on function public.marketplace_update_item_fulfilment(uuid,uuid,text,text) to service_role;
revoke all on function public.marketplace_confirm_item_completion(uuid,uuid) from public,anon,authenticated;
grant execute on function public.marketplace_confirm_item_completion(uuid,uuid) to service_role;

drop function if exists public.marketplace_request_seller_withdrawal(bigint,text,text,jsonb);
create function public.marketplace_request_seller_withdrawal(p_actor_id uuid,p_amount bigint,p_currency text,p_payout_method text,p_payout_details jsonb)
returns table(withdrawal_id uuid,withdrawal_status text,available_balance_after bigint)
language plpgsql security definer set search_path=public,pg_temp as $$
declare v_seller_status text; v_currency text:=upper(trim(coalesce(p_currency,''))); v_method text:=lower(trim(coalesce(p_payout_method,''))); v_input jsonb:=coalesce(p_payout_details,'{}'::jsonb); v_details jsonb; v_available bigint; v_id uuid;
begin
 if p_actor_id is null then raise exception 'Authenticated member identity is required'; end if;
 if p_amount is null or p_amount<=0 then raise exception 'Enter a valid withdrawal amount'; end if;
 if v_currency !~ '^[A-Z]{3}$' then raise exception 'Invalid currency'; end if;
 if v_method not in ('mobile_money','bank') then raise exception 'Unsupported payout method'; end if;
 if jsonb_typeof(v_input)<>'object' then raise exception 'Payout details must be an object'; end if;
 if v_method='mobile_money' then
  if nullif(trim(v_input->>'phone_number'),'') is null or (v_input->>'phone_number') !~ '^[+0-9][0-9 +() -]{7,19}$' then raise exception 'A valid mobile-money phone number is required'; end if;
  v_details:=jsonb_build_object('phone_number',left(trim(v_input->>'phone_number'),25));
 else
  if nullif(trim(v_input->>'bank_name'),'') is null or nullif(trim(v_input->>'account_name'),'') is null or nullif(trim(v_input->>'account_number'),'') is null then raise exception 'Bank name, account name and account number are required'; end if;
  v_details:=jsonb_build_object('bank_name',left(trim(v_input->>'bank_name'),100),'account_name',left(trim(v_input->>'account_name'),100),'account_number',left(trim(v_input->>'account_number'),40));
 end if;
 perform pg_advisory_xact_lock(hashtextextended(p_actor_id::text||':'||v_currency,0));
 select status into v_seller_status from public.marketplace_sellers where user_id=p_actor_id for update;
 if v_seller_status is distinct from 'approved' then raise exception 'An approved Marketplace seller account is required'; end if;
 select coalesce(sum(case when direction='credit' then amount else -amount end),0)::bigint into v_available from public.marketplace_seller_ledger where seller_id=p_actor_id and currency=v_currency;
 if p_amount>v_available then raise exception 'Insufficient available Marketplace earnings'; end if;
 insert into public.marketplace_withdrawals(seller_id,amount,currency,payout_method,payout_details,status) values(p_actor_id,p_amount,v_currency,v_method,v_details,'pending') returning id into v_id;
 insert into public.marketplace_seller_ledger(seller_id,entry_type,direction,amount,currency,idempotency_key,note) values(p_actor_id,'hold','debit',p_amount,v_currency,'marketplace-withdrawal-hold:'||v_id::text,'Funds reserved for Marketplace withdrawal request');
 return query select v_id,'pending'::text,(v_available-p_amount);
end; $$;
revoke all on function public.marketplace_request_seller_withdrawal(uuid,bigint,text,text,jsonb) from public,anon,authenticated;
grant execute on function public.marketplace_request_seller_withdrawal(uuid,bigint,text,text,jsonb) to service_role;