-- Rollback for 20261123140000 + EXECUTE revoke. Do not apply unless rolling back.
BEGIN;
DROP TRIGGER IF EXISTS inbound_leads_protect_team_unsuccessful ON public.inbound_leads;
DROP FUNCTION IF EXISTS public.apply_lead_operational_outcome(uuid, uuid, text, text, text, timestamptz);
DROP FUNCTION IF EXISTS public.inbound_leads_protect_team_unsuccessful();
DROP FUNCTION IF EXISTS public.inbound_lead_is_team_direct(public.inbound_leads);
DROP FUNCTION IF EXISTS public.inbound_lead_has_operational_unsuccessful(jsonb);
DROP INDEX IF EXISTS public.notifications_operational_outcome_key;
COMMIT;
