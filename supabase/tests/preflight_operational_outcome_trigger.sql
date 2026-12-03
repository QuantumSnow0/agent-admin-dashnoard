SELECT tgname
FROM pg_trigger
WHERE tgrelid = 'public.inbound_leads'::regclass
  AND tgname = 'inbound_leads_protect_team_unsuccessful'
  AND NOT tgisinternal;
