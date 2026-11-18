-- Rollback for 20261118230000_inbound_leads_responsible_installer.sql

BEGIN;

DROP FUNCTION IF EXISTS public.team_agent_metric_buckets(uuid, uuid);
DROP POLICY IF EXISTS "Installers read responsible inbound leads" ON public.inbound_leads;
DROP TRIGGER IF EXISTS trg_inbound_leads_stamp_responsible_installer ON public.inbound_leads;
DROP FUNCTION IF EXISTS public.trg_inbound_leads_stamp_responsible_installer();
DROP FUNCTION IF EXISTS public.resolve_responsible_installer_id(uuid);

ALTER TABLE public.inbound_leads
  DROP COLUMN IF EXISTS attributed_agent_id;
ALTER TABLE public.inbound_leads
  DROP COLUMN IF EXISTS responsible_installer_id;

COMMIT;
