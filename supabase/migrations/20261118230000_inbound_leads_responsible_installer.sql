-- Phase 2 Step 2 — original-team attribution on inbound leads (immutable)
--
-- Rule (enforced):
--   responsible_installer_id = the installer of the FIRST team-agent assignee.
--   attributed_agent_id      = that first team-agent assignee.
--   Once set, neither column is overwritten by unassign, reassignment, or
--   membership transfer. A new installer never inherits another team's stamp.
--
-- Solo installer assignees leave both NULL (self-owned via assigned_agent_id).
--
-- Stamp points: BEFORE INSERT OR UPDATE OF assigned_agent_id.
-- Does NOT change website create/dispatch/offer routing or commissions.

BEGIN;

ALTER TABLE public.inbound_leads
  ADD COLUMN IF NOT EXISTS responsible_installer_id uuid
    REFERENCES public.agents (id) ON DELETE SET NULL;

ALTER TABLE public.inbound_leads
  ADD COLUMN IF NOT EXISTS attributed_agent_id uuid
    REFERENCES public.agents (id) ON DELETE SET NULL;

COMMENT ON COLUMN public.inbound_leads.responsible_installer_id IS
  'Phase 2: ORIGINAL responsible installer at first team-agent assignment. Immutable; never rewritten on transfer/unassign/reassign.';

COMMENT ON COLUMN public.inbound_leads.attributed_agent_id IS
  'Phase 2: agent who first received the lead under a responsible installer. Immutable with responsible_installer_id.';

CREATE INDEX IF NOT EXISTS inbound_leads_responsible_installer_idx
  ON public.inbound_leads (responsible_installer_id)
  WHERE responsible_installer_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS inbound_leads_attributed_agent_idx
  ON public.inbound_leads (attributed_agent_id)
  WHERE attributed_agent_id IS NOT NULL;

CREATE OR REPLACE FUNCTION public.resolve_responsible_installer_id(p_agent_id uuid)
RETURNS uuid
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_installer uuid;
  v_is_installer boolean;
BEGIN
  IF p_agent_id IS NULL THEN
    RETURN NULL;
  END IF;

  SELECT a.is_installer INTO v_is_installer
  FROM public.agents a
  WHERE a.id = p_agent_id;

  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  -- Solo installer accepting: no separate responsible installer
  IF coalesce(v_is_installer, false) THEN
    RETURN NULL;
  END IF;

  SELECT m.installer_id INTO v_installer
  FROM public.installer_team_memberships m
  WHERE m.agent_id = p_agent_id
    AND m.status = 'active'
  LIMIT 1;

  RETURN v_installer;
END;
$$;

REVOKE ALL ON FUNCTION public.resolve_responsible_installer_id(uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.resolve_responsible_installer_id(uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.trg_inbound_leads_stamp_responsible_installer()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_installer uuid;
BEGIN
  -- INSERT path: may arrive with assigned_agent_id already set
  IF TG_OP = 'INSERT' THEN
    IF NEW.assigned_agent_id IS NULL THEN
      RETURN NEW;
    END IF;
    IF NEW.responsible_installer_id IS NOT NULL THEN
      -- Respect explicit service-role stamp if already provided
      IF NEW.attributed_agent_id IS NULL THEN
        NEW.attributed_agent_id := NEW.assigned_agent_id;
      END IF;
      RETURN NEW;
    END IF;
    v_installer := public.resolve_responsible_installer_id(NEW.assigned_agent_id);
    IF v_installer IS NOT NULL THEN
      NEW.responsible_installer_id := v_installer;
      NEW.attributed_agent_id := NEW.assigned_agent_id;
    END IF;
    RETURN NEW;
  END IF;

  -- UPDATE path: only when assignment identity changes
  IF NEW.assigned_agent_id IS NOT DISTINCT FROM OLD.assigned_agent_id THEN
    RETURN NEW;
  END IF;

  -- Unassign / clear: keep original attribution forever
  IF NEW.assigned_agent_id IS NULL THEN
    NEW.responsible_installer_id := OLD.responsible_installer_id;
    NEW.attributed_agent_id := OLD.attributed_agent_id;
    RETURN NEW;
  END IF;

  -- Reassignment: if original stamp exists, keep it (do not expose to new installer)
  IF OLD.responsible_installer_id IS NOT NULL THEN
    NEW.responsible_installer_id := OLD.responsible_installer_id;
    NEW.attributed_agent_id := OLD.attributed_agent_id;
    RETURN NEW;
  END IF;

  -- First assignment to a team agent: stamp once
  v_installer := public.resolve_responsible_installer_id(NEW.assigned_agent_id);
  IF v_installer IS NOT NULL THEN
    NEW.responsible_installer_id := v_installer;
    NEW.attributed_agent_id := NEW.assigned_agent_id;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_inbound_leads_stamp_responsible_installer ON public.inbound_leads;
CREATE TRIGGER trg_inbound_leads_stamp_responsible_installer
  BEFORE INSERT OR UPDATE OF assigned_agent_id ON public.inbound_leads
  FOR EACH ROW
  EXECUTE FUNCTION public.trg_inbound_leads_stamp_responsible_installer();

REVOKE ALL ON FUNCTION public.trg_inbound_leads_stamp_responsible_installer()
  FROM PUBLIC, anon, authenticated;

DROP POLICY IF EXISTS "Installers read responsible inbound leads" ON public.inbound_leads;
CREATE POLICY "Installers read responsible inbound leads"
  ON public.inbound_leads
  FOR SELECT
  TO authenticated
  USING (responsible_installer_id = auth.uid());

-- ---------------------------------------------------------------------------
-- Metrics: separate buckets; historical registrations via membership windows
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.team_agent_metric_buckets(
  p_installer_id uuid,
  p_agent_id uuid
)
RETURNS TABLE (
  inbound_leads_total bigint,
  inbound_leads_installed bigint,
  registrations_installed bigint,
  notes text
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  uid uuid := auth.uid();
BEGIN
  IF uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = '42501';
  END IF;

  IF uid IS DISTINCT FROM p_installer_id AND NOT public.is_user_admin(uid) THEN
    RAISE EXCEPTION 'Not allowed' USING ERRCODE = '42501';
  END IF;

  -- Inbound: original-team stamp (survives unassign / reassign / membership end)
  SELECT
    count(*),
    count(*) FILTER (WHERE l.status = 'installed')
  INTO inbound_leads_total, inbound_leads_installed
  FROM public.inbound_leads l
  WHERE l.responsible_installer_id = p_installer_id
    AND l.attributed_agent_id = p_agent_id;

  -- Registrations: historical via membership period overlap (created_at in window).
  -- Does not alter registration rows or commission calculation.
  SELECT count(*) INTO registrations_installed
  FROM public.customer_registrations r
  WHERE r.agent_id = p_agent_id
    AND r.status = 'installed'
    AND coalesce(r.commission_exempt, false) = false
    AND EXISTS (
      SELECT 1
      FROM public.installer_team_memberships m
      WHERE m.installer_id = p_installer_id
        AND m.agent_id = p_agent_id
        AND r.created_at >= m.started_at
        AND r.created_at < coalesce(m.ended_at, 'infinity'::timestamptz)
    );

  notes := 'Buckets are separate: never sum inbound_* with registrations_installed. Inbound uses immutable responsible_installer_id + attributed_agent_id. Registrations use membership time windows (active or ended).';
  RETURN NEXT;
END;
$$;

REVOKE ALL ON FUNCTION public.team_agent_metric_buckets(uuid, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.team_agent_metric_buckets(uuid, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.team_agent_metric_buckets(uuid, uuid) TO service_role;

COMMIT;
