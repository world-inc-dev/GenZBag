-- Trigger functions are invoked by their installed triggers, not by client RPC calls.
-- Remove direct EXECUTE grants from API roles while preserving trigger execution.
REVOKE EXECUTE ON FUNCTION public.process_package_activation_verified() FROM PUBLIC, anon, authenticated, service_role;
REVOKE EXECUTE ON FUNCTION public.set_profile_country_code() FROM PUBLIC, anon, authenticated, service_role;
