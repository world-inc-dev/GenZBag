-- These tables are member-only and their RLS policies target authenticated users.
-- Remove unnecessary table-level grants from the anonymous API role.
REVOKE ALL PRIVILEGES ON TABLE public.client_activation_contributions FROM anon;
REVOKE ALL PRIVILEGES ON TABLE public.member_conversation_reads FROM anon;
