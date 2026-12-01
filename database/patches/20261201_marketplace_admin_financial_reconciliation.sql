create or replace function public.admin_get_marketplace_financial_summary(p_admin_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
declare v_currencies jsonb; v_counts jsonb;
begin
  if p_admin_id is null then raise exception 'Administrator identity is required'; end if;
  select coalesce(jsonb_agg(jsonb_build_object(
    'currency',c.currency,
    'gross_collections',coalesce((select sum(p.expected_amount) from public.marketplace_payments p where p.currency=c.currency and p.status in ('verified','refunded','disputed')),0),
    'recorded_refunds',coalesce((select sum(r.amount) from public.marketplace_refunds r where r.currency=c.currency),0),
    'net_after_recorded_refunds',coalesce((select sum(p.expected_amount) from public.marketplace_payments p where p.currency=c.currency and p.status in ('verified','refunded','disputed')),0)-coalesce((select sum(r.amount) from public.marketplace_refunds r where r.currency=c.currency),0),
    'seller_ledger_net',coalesce((select sum(case when l.direction='credit' then l.amount else -l.amount end) from public.marketplace_seller_ledger l where l.currency=c.currency),0),
    'commission_gross',coalesce((select sum(l.amount) from public.marketplace_seller_ledger l where l.currency=c.currency and l.entry_type='platform_commission' and l.direction='debit'),0),
    'commission_refunded',coalesce((select sum(l.amount) from public.marketplace_seller_ledger l where l.currency=c.currency and l.entry_type='manual_adjustment' and l.direction='credit' and coalesce(l.note,'') ilike '%commission reversed%'),0),
    'paid_manual_payouts',coalesce((select sum(w.amount) from public.marketplace_withdrawals w where w.currency=c.currency and w.status='paid'),0),
    'pending_payout_reservations',coalesce((select sum(w.amount) from public.marketplace_withdrawals w where w.currency=c.currency and w.status in ('pending','under_review','approved','processing')),0)
  ) order by c.currency),'[]'::jsonb) into v_currencies
  from (select currency from public.marketplace_orders union select currency from public.marketplace_payments union select currency from public.marketplace_refunds union select currency from public.marketplace_seller_ledger union select currency from public.marketplace_withdrawals) c;
  select jsonb_build_object(
    'orders_total',(select count(*) from public.marketplace_orders),
    'orders_paid',(select count(*) from public.marketplace_orders where payment_status in ('verified','partially_refunded','refunded')),
    'orders_pending_payment',(select count(*) from public.marketplace_orders where payment_status='pending'),
    'open_disputes',(select count(*) from public.marketplace_disputes where status in ('open','under_review')),
    'refund_records',(select count(*) from public.marketplace_refunds),
    'payout_requests_open',(select count(*) from public.marketplace_withdrawals where status in ('pending','under_review','approved','processing'))
  ) into v_counts;
  return jsonb_build_object('generated_at',now(),'currency_totals',v_currencies,'counts',v_counts,
    'refund_basis','Manually recorded external transfers; not provider-verified by GenZBag',
    'cash_position','Unavailable: reconcile bank and mobile-money statements separately');
end;
$function$;
revoke all on function public.admin_get_marketplace_financial_summary(uuid) from public,anon,authenticated;
grant execute on function public.admin_get_marketplace_financial_summary(uuid) to service_role;