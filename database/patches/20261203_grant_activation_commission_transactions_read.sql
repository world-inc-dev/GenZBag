-- Allow signed-in members to read their own activation commission rows.
-- The existing activation_commission_read_own_or_admin RLS policy restricts
-- rows to the current recipient or an administrator.
GRANT SELECT ON TABLE public.activation_commission_transactions TO authenticated;
