-- Disable the chance-based cash-prize RPC at the database boundary.
-- Historical ledger entries are retained; the function remains owned by postgres.
REVOKE EXECUTE ON FUNCTION public.spin_and_win() FROM PUBLIC, anon, authenticated, service_role;
