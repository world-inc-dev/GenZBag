-- One account activation option. Keep legacy package rows for historical audit records,
-- but only the basic row is offered for new checkouts.
begin;
update public.activation_package_prices
   set fee_amount = case when country_group = 'international' then 10 else 18000 end,
       commission_l1_ugx = 10000,
       commission_l2_ugx = 4000,
       commission_l3_ugx = 2000,
       updated_at = now()
 where package_code = 'basic';

-- Keep alternative Uganda activation paths aligned with the new fee.
do $migration$
declare
  v_signature regprocedure;
begin
  foreach v_signature in array array[
    'public.buy_member_vouchers(integer)'::regprocedure,
    'public.get_my_client_activation_history()'::regprocedure,
    'public.pay_for_downline_client(text,numeric)'::regprocedure,
    'public.redeem_member_voucher(text)'::regprocedure
  ] loop
    execute replace(pg_get_functiondef(v_signature), '18500', '18000');
  end loop;
end;
$migration$;
commit;
