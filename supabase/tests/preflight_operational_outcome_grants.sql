-- Read-only: EXECUTE grants and presence of RPC, trigger, index.
SELECT
  r.routine_schema,
  r.routine_name,
  p.grantee,
  p.privilege_type
FROM information_schema.routines r
LEFT JOIN information_schema.routine_privileges p
  ON p.specific_schema = r.specific_schema
 AND p.specific_name = r.specific_name
 AND p.privilege_type = 'EXECUTE'
WHERE r.routine_schema = 'public'
  AND r.routine_name = 'apply_lead_operational_outcome'
ORDER BY p.grantee;

SELECT tgname
FROM pg_trigger
WHERE tgrelid = 'public.inbound_leads'::regclass
  AND tgname = 'inbound_leads_protect_team_unsuccessful'
  AND NOT tgisinternal;

SELECT indexname
FROM pg_indexes
WHERE schemaname = 'public'
  AND indexname = 'notifications_operational_outcome_key';
