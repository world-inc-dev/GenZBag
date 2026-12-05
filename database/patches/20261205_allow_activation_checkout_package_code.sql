-- Permit the single activation product code in the checkout quote and payment attempt records.
-- Existing historical package codes remain valid.
begin;
alter table public.activation_payment_quotes
  drop constraint if exists activation_payment_quotes_package_code_check;
alter table public.activation_payment_quotes
  add constraint activation_payment_quotes_package_code_check
  check (package_code in ('basic','standard','premium','activation'));

alter table public.activation_payment_attempts
  drop constraint if exists activation_payment_attempts_package_code_check;
alter table public.activation_payment_attempts
  add constraint activation_payment_attempts_package_code_check
  check (package_code in ('basic','standard','premium','activation'));
commit;
