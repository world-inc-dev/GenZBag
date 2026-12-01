create or replace function public.marketplace_update_item_fulfilment(
  p_order_item_id uuid,
  p_next_status text,
  p_seller_note text default null
)
returns table(item_id uuid, fulfilment_status text, order_status text)
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_user_id uuid := auth.uid();
  v_item public.marketplace_order_items%rowtype;
  v_order public.marketplace_orders%rowtype;
  v_next text := lower(trim(coalesce(p_next_status, '')));
  v_note text := nullif(left(trim(coalesce(p_seller_note, '')), 1000), '');
begin
  if v_user_id is null then raise exception 'Authentication required'; end if;
  select i.* into v_item
  from public.marketplace_order_items i
  where i.id = p_order_item_id and i.seller_id = v_user_id
  for update;
  if not found then raise exception 'Marketplace item not found for this seller'; end if;
  select o.* into v_order from public.marketplace_orders o where o.id = v_item.order_id for update;
  if v_order.payment_status <> 'verified' or v_order.status not in ('paid','processing') then
    raise exception 'Only verified paid orders can be fulfilled';
  end if;
  if v_item.listing_type = 'physical' then
    if not ((v_item.fulfilment_status = 'not_started' and v_next = 'processing')
      or (v_item.fulfilment_status = 'processing' and v_next = 'dispatched')
      or (v_item.fulfilment_status = 'dispatched' and v_next = 'delivered')) then
      raise exception 'Invalid physical-item fulfilment transition';
    end if;
  else
    if not ((v_item.fulfilment_status = 'not_started' and v_next = 'processing')
      or (v_item.fulfilment_status = 'processing' and v_next = 'submitted')) then
      raise exception 'Invalid digital/service fulfilment transition';
    end if;
  end if;
  update public.marketplace_order_items
  set fulfilment_status = v_next,
      fulfilment_details = fulfilment_details || jsonb_strip_nulls(jsonb_build_object('seller_note',v_note,'seller_updated_at',now()))
  where id = v_item.id;
  update public.marketplace_orders set status = 'processing', updated_at = now()
  where id = v_order.id and status = 'paid';
  return query select v_item.id, v_next, 'processing'::text;
end;
$$;

create or replace function public.marketplace_confirm_item_completion(p_order_item_id uuid)
returns table(item_id uuid, fulfilment_status text, order_status text, seller_credit bigint)
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_user_id uuid := auth.uid();
  v_item public.marketplace_order_items%rowtype;
  v_order public.marketplace_orders%rowtype;
  v_credit bigint;
  v_complete boolean;
begin
  if v_user_id is null then raise exception 'Authentication required'; end if;
  select i.* into v_item from public.marketplace_order_items i where i.id = p_order_item_id for update;
  if not found then raise exception 'Marketplace order item not found'; end if;
  select o.* into v_order from public.marketplace_orders o where o.id = v_item.order_id for update;
  if v_order.customer_id <> v_user_id then raise exception 'Only the customer can confirm completion'; end if;
  if v_order.payment_status <> 'verified' or v_order.status not in ('paid','processing') then
    raise exception 'Only verified paid orders can be completed';
  end if;
  if v_item.fulfilment_status not in ('delivered','submitted') then
    raise exception 'Seller has not marked this item delivered or submitted yet';
  end if;
  update public.marketplace_order_items
  set fulfilment_status = 'accepted',
      fulfilment_details = fulfilment_details || jsonb_build_object('customer_confirmed_at',now())
  where id = v_item.id;
  v_credit := v_item.seller_net;
  insert into public.marketplace_seller_ledger
    (seller_id,order_item_id,entry_type,direction,amount,currency,idempotency_key,note)
  values
    (v_item.seller_id,v_item.id,'sale_credit','credit',v_item.unit_price*v_item.quantity,v_order.currency,
     'marketplace-sale:'||v_item.id::text,'Gross Marketplace sale released after customer confirmation')
  on conflict (idempotency_key) do nothing;
  if v_item.platform_fee > 0 then
    insert into public.marketplace_seller_ledger
      (seller_id,order_item_id,entry_type,direction,amount,currency,idempotency_key,note)
    values
      (v_item.seller_id,v_item.id,'platform_commission','debit',v_item.platform_fee,v_order.currency,
       'marketplace-commission:'||v_item.id::text,'Platform commission on completed Marketplace sale')
    on conflict (idempotency_key) do nothing;
  end if;
  select not exists(select 1 from public.marketplace_order_items i where i.order_id=v_order.id and i.fulfilment_status<>'accepted')
  into v_complete;
  if v_complete then
    update public.marketplace_orders set status='completed',completed_at=coalesce(completed_at,now()),updated_at=now()
    where id=v_order.id;
  end if;
  return query select v_item.id,'accepted'::text,case when v_complete then 'completed' else 'processing' end,v_credit;
end;
$$;

revoke all on function public.marketplace_update_item_fulfilment(uuid,text,text) from public,anon;
grant execute on function public.marketplace_update_item_fulfilment(uuid,text,text) to authenticated;
revoke all on function public.marketplace_confirm_item_completion(uuid) from public,anon;
grant execute on function public.marketplace_confirm_item_completion(uuid) to authenticated;