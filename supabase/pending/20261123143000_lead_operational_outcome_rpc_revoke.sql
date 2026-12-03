-- Tighten EXECUTE on apply_lead_operational_outcome.
-- Supabase default privileges still granted anon/authenticated after REVOKE FROM PUBLIC.
-- Flag-off deploy requires service_role only so clients cannot bypass the Edge Function.
BEGIN;
REVOKE ALL ON FUNCTION public.apply_lead_operational_outcome(uuid, uuid, text, text, text, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.apply_lead_operational_outcome(uuid, uuid, text, text, text, timestamptz) TO service_role;
COMMIT;
