create or replace function public.record_obpay_marketplace_collection_response(
 p_reference text,p_status text,p_failure_reason text default null
) returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare v_payment public.marketplace_payments%rowtype; v_order public.marketplace_orders%rowtype;
begin
 if p_status not in ('pending','failed') then raise exception 'Invalid collection response status'; end if;
 select * into v_payment from public.marketplace_payments where provider_reference=p_reference and provider='ObPay' for update;
 if not found then raise exception 'Marketplace payment reference not found'; end if;
 select * into v_order from public.marketplace_orders where id=v_payment.order_id for update;
 if v_payment.status='verified' then return jsonb_build_object('success',true,'status','verified'); end if;
 if v_payment.status in ('failed','refunded','disputed') then return jsonb_build_object('success',true,'status',v_payment.status); end if;
 update public.marketplace_payments set status=p_status,updated_at=now() where id=v_payment.id;
 if p_status='failed' then
  update public.marketplace_orders set payment_status='failed',status='cancelled',updated_at=now() where id=v_order.id and payment_status='pending';
  update public.marketplace_listings l set stock_quantity=l.stock_quantity+i.quantity,updated_at=now()
   from public.marketplace_order_items i where i.order_id=v_order.id and i.listing_id=l.id and l.stock_quantity is not null;
 end if;
 return jsonb_build_object('success',true,'status',p_status);
end;
$$;
revoke all on function public.record_obpay_marketplace_collection_response(text,text,text) from public,anon,authenticated;
grant execute on function public.record_obpay_marketplace_collection_response(text,text,text) to service_role;
