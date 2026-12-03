-- Read-only preflight. Do not write.
SELECT current_database() AS db,
       current_setting('request.jwt.claim.role', true) AS jwt_role;

SELECT to_regprocedure('public.apply_lead_operational_outcome(uuid, uuid, text, text, text, timestamptz)') AS existing_rpc,
       to_regprocedure('public.inbound_lead_is_team_direct(public.inbound_leads)') AS existing_team_direct,
       to_regprocedure('public.inbound_lead_has_operational_unsuccessful(jsonb)') AS existing_has_unsuccessful;

SELECT tgname, pg_get_triggerdef(oid) AS def
FROM pg_trigger
WHERE tgrelid = 'public.inbound_leads'::regclass
  AND NOT tgisinternal
ORDER BY tgname;

SELECT indexname
FROM pg_indexes
WHERE schemaname = 'public'
  AND indexname = 'notifications_operational_outcome_key';

SELECT column_name, data_type, is_nullable
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'inbound_leads'
  AND column_name IN (
    'id','status','source','metadata','assigned_agent_id','attributed_agent_id',
    'submitted_by_agent_id','responsible_installer_id','callback_at','updated_at',
    'accepted_at','kyc_outcome','call_initiated_at','kyc_started_at','kyc_completed_at',
    'installed_at','preferred_agent_id'
  )
ORDER BY column_name;

SELECT column_name, data_type
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'notifications'
  AND column_name IN ('id','agent_id','related_id','type','title','message','is_read','metadata')
ORDER BY column_name;

SELECT pg_get_constraintdef(oid)
FROM pg_constraint
WHERE conrelid = 'public.notifications'::regclass
  AND conname = 'notifications_type_check';
