create table if not exists public.marketplace_refunds (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.marketplace_orders(id) on delete restrict,
  order_item_id uuid not null references public.marketplace_order_items(id) on delete restrict,
  customer_id uuid not null references auth.users(id) on delete restrict,
  seller_id uuid not null references public.marketplace_sellers(user_id) on delete restrict,
  amount bigint not null check (amount > 0),
  currency text not null check (currency ~ '^[A-Z]{3}$'),
  refund_method text not null check (refund_method in ('mobile_money','bank')),
  external_reference text not null unique check (char_length(external_reference) between 5 and 120),
  status text not null default 'manually_recorded' check (status = 'manually_recorded'),
  recorded_by uuid not null references auth.users(id) on delete restrict,
  admin_note text not null check (char_length(admin_note) between 10 and 1000),
  created_at timestamptz not null default now(),
  constraint marketplace_refunds_one_full_refund_per_item unique(order_item_id)
);

create index if not exists marketplace_refunds_order_idx on public.marketplace_refunds(order_id, created_at desc);
create index if not exists marketplace_refunds_customer_idx on public.marketplace_refunds(customer_id, created_at desc);
alter table public.marketplace_refunds enable row level security;
revoke all on public.marketplace_refunds from anon, authenticated;
grant select on public.marketplace_refunds to authenticated;
drop policy if exists "Marketplace refund participants and admins can view" on public.marketplace_refunds;
create policy "Marketplace refund participants and admins can view"
on public.marketplace_refunds for select to authenticated
using (customer_id=(select auth.uid()) or seller_id=(select auth.uid()) or (auth.jwt()->'app_metadata'->>'role')='admin');

create or replace function public.admin_record_marketplace_refund(
  p_order_item_id uuid,p_refund_method text,p_external_reference text,p_admin_note text,p_admin_id uuid
) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $function$
declare
  v_item public.marketplace_order_items%rowtype;
  v_order public.marketplace_orders%rowtype;
  v_existing public.marketplace_refunds%rowtype;
  v_dispute public.marketplace_disputes%rowtype;
  v_amount bigint;
  v_total_refunded bigint;
  v_fully_refunded boolean;
  v_has_earnings boolean;
begin
  if p_admin_id is null then raise exception 'Administrator identity is required'; end if;
  if p_order_item_id is null then raise exception 'Order item is required'; end if;
  if p_refund_method not in ('mobile_money','bank') then raise exception 'Unsupported manual refund method'; end if;
  if p_external_reference is null or char_length(trim(p_external_reference)) not between 5 and 120 then raise exception 'Enter the actual completed refund transaction reference'; end if;
  if p_admin_note is null or char_length(trim(p_admin_note)) not between 10 and 1000 then raise exception 'Provide a refund audit note between 10 and 1000 characters'; end if;

  select * into v_item from public.marketplace_order_items where id=p_order_item_id for update;
  if not found then raise exception 'Marketplace order item not found'; end if;
  select * into v_order from public.marketplace_orders where id=v_item.order_id for update;
  if not found then raise exception 'Marketplace order not found'; end if;

  select * into v_existing from public.marketplace_refunds where order_item_id=v_item.id;
  if found then
    if v_existing.external_reference=trim(p_external_reference) then
      return jsonb_build_object('success',true,'duplicate',true,'refund_id',v_existing.id,'amount',v_existing.amount,'currency',v_existing.currency,'status',v_existing.status);
    end if;
    raise exception 'A refund has already been recorded for this order item';
  end if;

  select * into v_dispute from public.marketplace_disputes
   where order_item_id=v_item.id and status='resolved_customer'
   order by reviewed_at desc nulls last limit 1;
  if not found then raise exception 'Only a customer-favourable resolved dispute can be refunded'; end if;
  if v_item.fulfilment_status<>'disputed' then raise exception 'This item is not on dispute hold'; end if;
  if v_order.payment_status not in ('verified','partially_refunded') then raise exception 'Only verified paid orders can be refunded'; end if;

  v_amount:=v_item.unit_price*v_item.quantity;
  if v_amount<=0 then raise exception 'Refund amount is invalid'; end if;
  select coalesce(sum(amount),0) into v_total_refunded from public.marketplace_refunds where order_id=v_order.id;
  if v_total_refunded+v_amount>v_order.total_amount then raise exception 'Refund amount exceeds the remaining paid order balance'; end if;

  insert into public.marketplace_refunds(order_id,order_item_id,customer_id,seller_id,amount,currency,refund_method,external_reference,status,recorded_by,admin_note)
  values(v_order.id,v_item.id,v_order.customer_id,v_item.seller_id,v_amount,v_order.currency,p_refund_method,trim(p_external_reference),'manually_recorded',p_admin_id,trim(p_admin_note));

  select exists(select 1 from public.marketplace_seller_ledger where order_item_id=v_item.id and entry_type='sale_credit' and direction='credit') into v_has_earnings;
  if v_has_earnings then
    insert into public.marketplace_seller_ledger(seller_id,order_item_id,entry_type,direction,amount,currency,idempotency_key,note)
    values(v_item.seller_id,v_item.id,'refund_debit','debit',v_amount,v_order.currency,'marketplace-refund-gross:'||v_item.id::text,'Gross sale reversed after manually recorded customer refund')
    on conflict(idempotency_key) do nothing;
    if v_item.platform_fee>0 then
      insert into public.marketplace_seller_ledger(seller_id,order_item_id,entry_type,direction,amount,currency,idempotency_key,note)
      values(v_item.seller_id,v_item.id,'manual_adjustment','credit',v_item.platform_fee,v_order.currency,'marketplace-refund-fee-reversal:'||v_item.id::text,'Platform commission reversed after customer refund')
      on conflict(idempotency_key) do nothing;
    end if;
  end if;

  update public.marketplace_order_items set fulfilment_status='refunded',
    fulfilment_details=fulfilment_details||jsonb_build_object('refund_recorded_at',now(),'refund_reference',trim(p_external_reference))
    where id=v_item.id;
  if v_item.listing_id is not null then
    update public.marketplace_listings set stock_quantity=stock_quantity+v_item.quantity,updated_at=now()
    where id=v_item.listing_id and stock_quantity is not null;
  end if;

  v_total_refunded:=v_total_refunded+v_amount;
  v_fully_refunded:=v_total_refunded>=v_order.total_amount;
  update public.marketplace_orders set
    payment_status=case when v_fully_refunded then 'refunded' else 'partially_refunded' end,
    status=case when v_fully_refunded then 'refunded' else 'partially_refunded' end,updated_at=now()
    where id=v_order.id;
  if v_fully_refunded then
    update public.marketplace_payments set status='refunded',updated_at=now()
    where order_id=v_order.id and status in ('verified','disputed');
  end if;
  return jsonb_build_object('success',true,'duplicate',false,'refund_id',(select id from public.marketplace_refunds where order_item_id=v_item.id),
    'amount',v_amount,'currency',v_order.currency,'status','manually_recorded','order_fully_refunded',v_fully_refunded,'seller_ledger_reversed',v_has_earnings);
end;
$function$;
revoke all on function public.admin_record_marketplace_refund(uuid,text,text,text,uuid) from public,anon,authenticated;
grant execute on function public.admin_record_marketplace_refund(uuid,text,text,text,uuid) to service_role;