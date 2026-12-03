-- Isolated schema for applying 20261123140000 against a disposable cluster.
-- Do not run against production.
CREATE EXTENSION IF NOT EXISTS pgcrypto;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
    CREATE ROLE anon NOLOGIN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
    CREATE ROLE authenticated NOLOGIN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
    CREATE ROLE service_role NOLOGIN;
  END IF;
END $$;

CREATE TABLE IF NOT EXISTS public.inbound_leads (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  source text,
  product text,
  status text NOT NULL DEFAULT 'assigned',
  customer_name text NOT NULL DEFAULT 'Test',
  primary_phone text NOT NULL DEFAULT '0700000000',
  assigned_agent_id uuid,
  attributed_agent_id uuid,
  submitted_by_agent_id uuid,
  responsible_installer_id uuid,
  callback_at timestamptz,
  accepted_at timestamptz,
  kyc_outcome text,
  call_initiated_at timestamptz,
  kyc_started_at timestamptz,
  kyc_completed_at timestamptz,
  installed_at timestamptz,
  preferred_agent_id uuid,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb
);

CREATE TABLE IF NOT EXISTS public.notifications (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  agent_id uuid NOT NULL,
  related_id uuid,
  type text NOT NULL,
  title text,
  message text,
  is_read boolean NOT NULL DEFAULT false,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.lead_offers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  lead_id uuid NOT NULL,
  agent_id uuid NOT NULL,
  status text NOT NULL DEFAULT 'offered',
  created_at timestamptz NOT NULL DEFAULT now()
);

-- Immutable attribution: keep original stamps if assignment later changes.
CREATE OR REPLACE FUNCTION public.trg_inbound_leads_stamp_responsible_installer()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF TG_OP = 'UPDATE' AND NEW.assigned_agent_id IS DISTINCT FROM OLD.assigned_agent_id THEN
    IF OLD.responsible_installer_id IS NOT NULL THEN
      NEW.responsible_installer_id := OLD.responsible_installer_id;
      NEW.attributed_agent_id := OLD.attributed_agent_id;
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_inbound_leads_stamp_responsible_installer ON public.inbound_leads;
CREATE TRIGGER trg_inbound_leads_stamp_responsible_installer
  BEFORE INSERT OR UPDATE OF assigned_agent_id ON public.inbound_leads
  FOR EACH ROW
  EXECUTE FUNCTION public.trg_inbound_leads_stamp_responsible_installer();
