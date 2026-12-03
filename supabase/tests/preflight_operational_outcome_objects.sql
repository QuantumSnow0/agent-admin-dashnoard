SELECT 'trigger'::text AS kind, tgname AS name
FROM pg_trigger
WHERE tgrelid = 'public.inbound_leads'::regclass
  AND tgname = 'inbound_leads_protect_team_unsuccessful'
  AND NOT tgisinternal
UNION ALL
SELECT 'index'::text, indexname
FROM pg_indexes
WHERE schemaname = 'public'
  AND indexname = 'notifications_operational_outcome_key'
UNION ALL
SELECT 'rpc'::text, 'apply_lead_operational_outcome'
WHERE to_regprocedure('public.apply_lead_operational_outcome(uuid, uuid, text, text, text, timestamptz)') IS NOT NULL;
