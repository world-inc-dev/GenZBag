begin;

create or replace function public.marketplace_create_checkout(
  p_customer_id uuid,
  p_listing_id uuid,
  p_quantity integer,
  p_idempotency_key text,
  p_payment_reference text,
  p_shipping_details jsonb default '{}'::jsonb
) returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_listing public.marketplace_listings%rowtype;
  v_category public.marketplace_categories%rowtype;
  v_seller public.marketplace_sellers%rowtype;
  v_order_id uuid;
  v_order_number text;
  v_total bigint;
  v_fee bigint;
  v_seller_net bigint;
  v_order public.marketplace_orders%rowtype;
begin
  if p_customer_id is null or p_listing_id is null or p_quantity is null or p_quantity < 1 or p_quantity > 20
     or p_idempotency_key is null or length(p_idempotency_key) < 16 or length(p_idempotency_key) > 100
     or p_payment_reference is null or p_payment_reference !~ '^GB-MP-[A-F0-9-]{20,60}$' then
    raise exception 'Invalid checkout request';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_customer_id::text || ':' || p_idempotency_key, 0));
  select * into v_order from public.marketplace_orders
   where customer_id = p_customer_id and idempotency_key = p_idempotency_key;
  if found then
    return jsonb_build_object('success', true, 'order_id', v_order.id, 'order_number', v_order.order_number,
      'amount', v_order.total_amount, 'currency', v_order.currency,
      'payment_reference', (select provider_reference from public.marketplace_payments where order_id=v_order.id limit 1),
      'existing', true);
  end if;
  select * into v_listing from public.marketplace_listings where id = p_listing_id and status = 'approved' for update;
  if not found then raise exception 'This listing is not available'; end if;
  if v_listing.currency <> 'UGX' then raise exception 'ObPay Marketplace checkout currently supports UGX listings only'; end if;
  select * into v_seller from public.marketplace_sellers where user_id=v_listing.seller_id and status='approved';
  if not found then raise exception 'Seller is not currently approved'; end if;
  if v_listing.seller_id = p_customer_id then raise exception 'You cannot purchase your own listing'; end if;
  select * into v_category from public.marketplace_categories where id=v_listing.category_id and is_active=true;
  if not found then raise exception 'Listing category is unavailable'; end if;
  if v_listing.stock_quantity is not null and v_listing.stock_quantity < p_quantity then raise exception 'Not enough stock is available'; end if;
  v_total := v_listing.price_amount * p_quantity;
  v_fee := round(v_total * v_category.commission_rate / 100.0)::bigint;
  v_seller_net := v_total - v_fee;
  if v_total <= 0 or v_total > 100000000 then raise exception 'Order amount is outside the permitted range'; end if;
  v_order_number := 'MP-' || upper(substr(replace(gen_random_uuid()::text,'-',''),1,12));
  insert into public.marketplace_orders(customer_id,order_number,currency,subtotal_amount,delivery_amount,tax_amount,total_amount,status,payment_status,shipping_details,idempotency_key)
  values(p_customer_id,v_order_number,'UGX',v_total,0,0,v_total,'pending_payment','pending',coalesce(p_shipping_details,'{}'::jsonb),p_idempotency_key)
  returning id into v_order_id;
  insert into public.marketplace_order_items(order_id,listing_id,seller_id,title_snapshot,listing_type,quantity,unit_price,commission_rate,platform_fee,seller_net,fulfilment_status)
  values(v_order_id,v_listing.id,v_listing.seller_id,v_listing.title,v_listing.listing_type,p_quantity,v_listing.price_amount,v_category.commission_rate,v_fee,v_seller_net,'not_started');
  if v_listing.stock_quantity is not null then
    update public.marketplace_listings set stock_quantity=stock_quantity-p_quantity,updated_at=now() where id=v_listing.id;
  end if;
  insert into public.marketplace_payments(order_id,customer_id,provider,provider_reference,expected_amount,currency,status)
  values(v_order_id,p_customer_id,'ObPay',p_payment_reference,v_total,'UGX','initiating');
  return jsonb_build_object('success',true,'order_id',v_order_id,'order_number',v_order_number,'amount',v_total,'currency','UGX','payment_reference',p_payment_reference,'existing',false);
end;
$$;
revoke all on function public.marketplace_create_checkout(uuid,uuid,integer,text,text,jsonb) from public,anon,authenticated;
grant execute on function public.marketplace_create_checkout(uuid,uuid,integer,text,text,jsonb) to service_role;

create or replace function public.process_obpay_marketplace_webhook(
 p_reference text,p_event text,p_status text,p_amount bigint,p_currency text,p_provider_transaction_id text,p_payload_sha256 text
) returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare v_payment public.marketplace_payments%rowtype; v_order public.marketplace_orders%rowtype;
begin
 if p_reference is null or p_event not in ('collection.success','collection.failed') or p_status not in ('success','failed')
    or p_amount is null or p_amount<=0 or p_currency is null or p_currency<>'UGX' then
   raise exception 'Invalid Marketplace payment notification';
 end if;
 select * into v_payment from public.marketplace_payments where provider_reference=p_reference and provider='ObPay' for update;
 if not found then raise exception 'Marketplace payment reference not found'; end if;
 select * into v_order from public.marketplace_orders where id=v_payment.order_id for update;
 if not found then raise exception 'Marketplace order not found'; end if;
 if v_payment.expected_amount<>p_amount or v_payment.currency<>p_currency then raise exception 'Marketplace payment amount or currency mismatch'; end if;
 if v_payment.status='verified' then return jsonb_build_object('success',true,'duplicate',true,'order_id',v_order.id,'payment_status','verified'); end if;
 if v_payment.status in ('failed','refunded','disputed') then return jsonb_build_object('success',true,'duplicate',true,'order_id',v_order.id,'payment_status',v_payment.status); end if;
 if p_status='success' then
   update public.marketplace_payments set status='verified',verified_at=now(),provider_transaction_id=coalesce(nullif(p_provider_transaction_id,''),p_reference),updated_at=now() where id=v_payment.id;
   update public.marketplace_orders set payment_status='verified',status='paid',updated_at=now() where id=v_order.id and payment_status='pending';
   return jsonb_build_object('success',true,'order_id',v_order.id,'order_number',v_order.order_number,'payment_status','verified');
 else
   update public.marketplace_payments set status='failed',updated_at=now() where id=v_payment.id;
   update public.marketplace_orders set payment_status='failed',status='cancelled',updated_at=now() where id=v_order.id and payment_status='pending';
   update public.marketplace_listings l set stock_quantity=l.stock_quantity+i.quantity,updated_at=now()
    from public.marketplace_order_items i where i.order_id=v_order.id and i.listing_id=l.id and l.stock_quantity is not null;
   return jsonb_build_object('success',true,'order_id',v_order.id,'payment_status','failed');
 end if;
end;
$$;
revoke all on function public.process_obpay_marketplace_webhook(text,text,text,bigint,text,text,text) from public,anon,authenticated;
grant execute on function public.process_obpay_marketplace_webhook(text,text,text,bigint,text,text,text) to service_role;
commit;
