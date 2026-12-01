alter table public.marketplace_listings
  drop constraint if exists marketplace_listings_currency_ugx;
alter table public.marketplace_listings
  add constraint marketplace_listings_currency_ugx check (currency='UGX') not valid;
alter table public.marketplace_listings
  validate constraint marketplace_listings_currency_ugx;