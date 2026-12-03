-- =============================================================================
-- Team-lead installer handover (request → accept/decline)
-- STATUS: PENDING — do NOT apply to production without explicit authorization.
--
-- Does not rewrite attributed_agent_id, submitted_by_agent_id, or
-- responsible_installer_id. Ownership moves only via assigned_agent_id after
-- the receiving installer accepts. Never creates lead_offers or pool dispatch.
-- =============================================================================

BEGIN;

ALTER TABLE public.notifications
  DROP CONSTRAINT IF EXISTS notifications_type_check;

ALTER TABLE public.notifications
  ADD CONSTRAINT notifications_type_check CHECK (type = ANY (ARRAY[
    'REGISTRATION_STATUS_CHANGE'::text,
    'EARNINGS_UPDATE'::text,
    'ACCOUNT_STATUS_CHANGE'::text,
    'SYNC_FAILURE'::text,
    'SYSTEM_ANNOUNCEMENT'::text,
    'PAYOUT_RECEIVED'::text,
    'LEAD_OFFER'::text,
    'LEAD_OVERDUE'::text,
    'LEAD_INSTALLED'::text,
    'LEAD_SUBMITTED_STATUS'::text,
    'TEAM_INVITATION'::text,
    'LEAD_TEAM_ASSIGNED'::text,
    'TEAM_LEAD_HANDOVER_REQUESTED'::text,
    'TEAM_LEAD_HANDOVER_ACCEPTED'::text,
    'TEAM_LEAD_HANDOVER_DECLINED'::text
  ]));

CREATE TABLE IF NOT EXISTS public.team_lead_handovers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  lead_id uuid NOT NULL REFERENCES public.inbound_leads (id) ON DELETE CASCADE,
  from_installer_id uuid NOT NULL REFERENCES public.agents (id),
  to_installer_id uuid NOT NULL REFERENCES public.agents (id),
  originating_agent_id uuid REFERENCES public.agents (id),
  original_responsible_installer_id uuid REFERENCES public.agents (id),
  reason text NOT NULL,
  status text NOT NULL DEFAULT 'pending'
    CHECK (status = ANY (ARRAY[
      'pending'::text,
      'accepted'::text,
      'declined'::text,
      'cancelled'::text,
      'expired'::text
    ])),
  preview_payload jsonb NOT NULL DEFAULT '{}'::jsonb,
  expires_at timestamptz NOT NULL DEFAULT (timezone('utc', now()) + interval '24 hours'),
  requested_at timestamptz NOT NULL DEFAULT timezone('utc', now()),
  responded_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT timezone('utc', now()),
  updated_at timestamptz NOT NULL DEFAULT timezone('utc', now()),
  CONSTRAINT team_lead_handovers_distinct_parties
    CHECK (from_installer_id <> to_installer_id),
  CONSTRAINT team_lead_handovers_reason_len
    CHECK (char_length(btrim(reason)) BETWEEN 3 AND 280)
);

CREATE UNIQUE INDEX IF NOT EXISTS team_lead_handovers_one_pending_per_lead
  ON public.team_lead_handovers (lead_id)
  WHERE status = 'pending';

CREATE INDEX IF NOT EXISTS team_lead_handovers_to_pending_idx
  ON public.team_lead_handovers (to_installer_id, requested_at DESC)
  WHERE status = 'pending';

CREATE INDEX IF NOT EXISTS team_lead_handovers_from_idx
  ON public.team_lead_handovers (from_installer_id, requested_at DESC);

COMMENT ON TABLE public.team_lead_handovers IS
  'Installer-to-installer handover requests for team-direct inbound leads. Accept is the only ownership transfer.';

ALTER TABLE public.team_lead_handovers ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.team_lead_handovers FORCE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Handover participants can read" ON public.team_lead_handovers;
CREATE POLICY "Handover participants can read"
  ON public.team_lead_handovers
  FOR SELECT
  TO authenticated
  USING (
    from_installer_id = auth.uid()
    OR to_installer_id = auth.uid()
    OR originating_agent_id = auth.uid()
  );

REVOKE ALL ON public.team_lead_handovers FROM PUBLIC, anon;
GRANT SELECT ON public.team_lead_handovers TO authenticated;
GRANT ALL ON public.team_lead_handovers TO service_role;

DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime'
  ) THEN
    IF NOT EXISTS (
      SELECT 1 FROM pg_publication_tables
      WHERE pubname = 'supabase_realtime'
        AND schemaname = 'public'
        AND tablename = 'team_lead_handovers'
    ) THEN
      ALTER PUBLICATION supabase_realtime ADD TABLE public.team_lead_handovers;
    END IF;
  END IF;
END
$$;

CREATE OR REPLACE FUNCTION public.is_team_direct_inbound_lead(
  p_source text,
  p_metadata jsonb,
  p_submitted_by uuid,
  p_attributed uuid,
  p_responsible uuid
)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT
    COALESCE(p_metadata->'teamRouting'->>'mode', '') = 'direct_assign'
    OR (
      p_source = 'agent_own'
      AND p_attributed IS NOT NULL
      AND p_responsible IS NOT NULL
      AND p_attributed IS DISTINCT FROM p_responsible
      AND COALESCE(p_submitted_by, p_attributed) IS DISTINCT FROM p_responsible
    );
$$;

CREATE OR REPLACE FUNCTION public.team_lead_handover_status_blocked(p_status text)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT p_status = ANY (ARRAY[
    'installed'::text,
    'cancelled'::text,
    'lost'::text,
    'expired'::text,
    'duplicate'::text,
    'rejected'::text
  ]);
$$;

CREATE OR REPLACE FUNCTION public.expire_stale_team_lead_handovers()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  n integer;
BEGIN
  UPDATE public.team_lead_handovers
  SET
    status = 'expired',
    responded_at = timezone('utc', now()),
    updated_at = timezone('utc', now())
  WHERE status = 'pending'
    AND expires_at <= timezone('utc', now());
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END;
$$;

REVOKE ALL ON FUNCTION public.expire_stale_team_lead_handovers() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.expire_stale_team_lead_handovers() TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.team_lead_handover_notify(
  p_agent_id uuid,
  p_type text,
  p_title text,
  p_message text,
  p_related_id uuid,
  p_metadata jsonb
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF p_agent_id IS NULL THEN
    RETURN;
  END IF;
  IF EXISTS (
    SELECT 1
    FROM public.notifications n
    WHERE n.agent_id = p_agent_id
      AND n.type = p_type
      AND n.related_id = p_related_id
      AND n.created_at > timezone('utc', now()) - interval '10 minutes'
  ) THEN
    RETURN;
  END IF;

  INSERT INTO public.notifications (
    agent_id, type, title, message, related_id, metadata
  ) VALUES (
    p_agent_id, p_type, p_title, p_message, p_related_id, coalesce(p_metadata, '{}'::jsonb)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.team_lead_handover_notify(uuid, text, text, text, uuid, jsonb)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.team_lead_handover_notify(uuid, text, text, text, uuid, jsonb)
  TO service_role;

CREATE OR REPLACE FUNCTION public.list_eligible_handover_installers(
  p_lead_id uuid,
  p_search text DEFAULT NULL
)
RETURNS TABLE (
  id uuid,
  name text,
  town text,
  area text,
  coverage_label text
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  uid uuid := auth.uid();
  q text := lower(nullif(btrim(coalesce(p_search, '')), ''));
  v_assigned uuid;
  v_source text;
  v_metadata jsonb;
  v_submitted uuid;
  v_attributed uuid;
  v_responsible uuid;
  v_status text;
BEGIN
  IF uid IS NULL THEN
    RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '42501';
  END IF;

  PERFORM public.expire_stale_team_lead_handovers();

  SELECT
    l.assigned_agent_id,
    l.source,
    l.metadata,
    l.submitted_by_agent_id,
    l.attributed_agent_id,
    l.responsible_installer_id,
    l.status
  INTO v_assigned, v_source, v_metadata, v_submitted, v_attributed, v_responsible, v_status
  FROM public.inbound_leads l
  WHERE l.id = p_lead_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'LEAD_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;
  IF v_assigned IS DISTINCT FROM uid THEN
    RAISE EXCEPTION 'NOT_CURRENT_HANDLER' USING ERRCODE = '42501';
  END IF;
  IF NOT public.is_team_direct_inbound_lead(
    v_source, v_metadata, v_submitted, v_attributed, v_responsible
  ) THEN
    RAISE EXCEPTION 'NOT_TEAM_LEAD' USING ERRCODE = '42501';
  END IF;
  IF public.team_lead_handover_status_blocked(v_status) THEN
    RAISE EXCEPTION 'LEAD_NOT_REASSIGNABLE' USING ERRCODE = 'P0001';
  END IF;

  RETURN QUERY
  SELECT
    a.id,
    a.name,
    a.town,
    a.area,
    NULLIF(btrim(concat_ws(' · ', NULLIF(a.town, ''), NULLIF(a.area, ''))), '')
  FROM public.agents a
  WHERE a.is_installer IS TRUE
    AND a.status = 'approved'
    AND a.id <> uid
    AND a.id IS DISTINCT FROM v_attributed
    AND a.id IS DISTINCT FROM v_submitted
    AND (
      q IS NULL
      OR position(q in lower(coalesce(a.name, ''))) > 0
      OR position(q in lower(coalesce(a.town, ''))) > 0
      OR position(q in lower(coalesce(a.area, ''))) > 0
    )
  ORDER BY a.name ASC NULLS LAST
  LIMIT 40;
END;
$$;

REVOKE ALL ON FUNCTION public.list_eligible_handover_installers(uuid, text)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_eligible_handover_installers(uuid, text)
  TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.request_team_lead_handover(
  p_lead_id uuid,
  p_to_installer_id uuid,
  p_reason text
)
RETURNS public.team_lead_handovers
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  uid uuid := auth.uid();
  v_reason text := btrim(coalesce(p_reason, ''));
  lead_row public.inbound_leads%ROWTYPE;
  to_row public.agents%ROWTYPE;
  from_name text;
  handover public.team_lead_handovers%ROWTYPE;
  preview jsonb;
BEGIN
  IF uid IS NULL THEN
    RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '42501';
  END IF;
  IF p_to_installer_id IS NULL OR p_to_installer_id = uid THEN
    RAISE EXCEPTION 'INSTALLER_NOT_ELIGIBLE' USING ERRCODE = 'P0001';
  END IF;
  IF char_length(v_reason) < 3 OR char_length(v_reason) > 280 THEN
    RAISE EXCEPTION 'REASON_REQUIRED' USING ERRCODE = 'P0001';
  END IF;

  PERFORM public.expire_stale_team_lead_handovers();
  PERFORM pg_advisory_xact_lock(hashtext('team_lead_handover:' || p_lead_id::text));

  SELECT * INTO lead_row FROM public.inbound_leads WHERE id = p_lead_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'LEAD_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;
  IF lead_row.assigned_agent_id IS DISTINCT FROM uid THEN
    RAISE EXCEPTION 'NOT_CURRENT_HANDLER' USING ERRCODE = '42501';
  END IF;
  IF NOT public.is_team_direct_inbound_lead(
    lead_row.source,
    lead_row.metadata,
    lead_row.submitted_by_agent_id,
    lead_row.attributed_agent_id,
    lead_row.responsible_installer_id
  ) THEN
    RAISE EXCEPTION 'NOT_TEAM_LEAD' USING ERRCODE = '42501';
  END IF;
  IF public.team_lead_handover_status_blocked(lead_row.status) THEN
    RAISE EXCEPTION 'LEAD_NOT_REASSIGNABLE' USING ERRCODE = 'P0001';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.team_lead_handovers h
    WHERE h.lead_id = p_lead_id AND h.status = 'pending'
  ) THEN
    RAISE EXCEPTION 'HANDOVER_PENDING' USING ERRCODE = 'P0001';
  END IF;

  SELECT * INTO to_row FROM public.agents WHERE id = p_to_installer_id;
  IF NOT FOUND
     OR to_row.is_installer IS NOT TRUE
     OR to_row.status IS DISTINCT FROM 'approved'
     OR to_row.id = lead_row.attributed_agent_id
     OR to_row.id = lead_row.submitted_by_agent_id
  THEN
    RAISE EXCEPTION 'INSTALLER_NOT_ELIGIBLE' USING ERRCODE = 'P0001';
  END IF;

  SELECT a.name INTO from_name FROM public.agents a WHERE a.id = uid;

  preview := jsonb_build_object(
    'product', lead_row.product,
    'town', lead_row.installation_town,
    'area', lead_row.installation_area,
    'packageLabel', coalesce(lead_row.plan_label, lead_row.preferred_package),
    'fromInstallerName', from_name,
    'reason', v_reason
  );

  INSERT INTO public.team_lead_handovers (
    lead_id,
    from_installer_id,
    to_installer_id,
    originating_agent_id,
    original_responsible_installer_id,
    reason,
    status,
    preview_payload
  ) VALUES (
    p_lead_id,
    uid,
    p_to_installer_id,
    coalesce(lead_row.attributed_agent_id, lead_row.submitted_by_agent_id),
    lead_row.responsible_installer_id,
    v_reason,
    'pending',
    preview
  )
  RETURNING * INTO handover;

  PERFORM public.team_lead_handover_notify(
    p_to_installer_id,
    'TEAM_LEAD_HANDOVER_REQUESTED',
    'Installation handover',
    coalesce(from_name, 'An installer') || ' asked you to take over a team installation.',
    handover.id,
    jsonb_build_object(
      'handoverId', handover.id,
      'leadId', p_lead_id,
      'kind', 'team_lead_handover'
    )
  );

  RETURN handover;
END;
$$;

REVOKE ALL ON FUNCTION public.request_team_lead_handover(uuid, uuid, text)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.request_team_lead_handover(uuid, uuid, text)
  TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.cancel_team_lead_handover(p_handover_id uuid)
RETURNS public.team_lead_handovers
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  uid uuid := auth.uid();
  handover public.team_lead_handovers%ROWTYPE;
BEGIN
  IF uid IS NULL THEN
    RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '42501';
  END IF;
  PERFORM public.expire_stale_team_lead_handovers();

  SELECT * INTO handover FROM public.team_lead_handovers WHERE id = p_handover_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'HANDOVER_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;
  IF handover.from_installer_id IS DISTINCT FROM uid THEN
    RAISE EXCEPTION 'NOT_SENDER' USING ERRCODE = '42501';
  END IF;
  IF handover.status = 'expired' THEN
    RAISE EXCEPTION 'HANDOVER_EXPIRED' USING ERRCODE = 'P0001';
  END IF;
  IF handover.status IS DISTINCT FROM 'pending' THEN
    RAISE EXCEPTION 'HANDOVER_NOT_PENDING' USING ERRCODE = 'P0001';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('team_lead_handover:' || handover.lead_id::text));

  UPDATE public.team_lead_handovers
  SET status = 'cancelled',
      responded_at = timezone('utc', now()),
      updated_at = timezone('utc', now())
  WHERE id = p_handover_id
  RETURNING * INTO handover;

  RETURN handover;
END;
$$;

REVOKE ALL ON FUNCTION public.cancel_team_lead_handover(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.cancel_team_lead_handover(uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.decline_team_lead_handover(p_handover_id uuid)
RETURNS public.team_lead_handovers
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  uid uuid := auth.uid();
  handover public.team_lead_handovers%ROWTYPE;
BEGIN
  IF uid IS NULL THEN
    RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '42501';
  END IF;
  PERFORM public.expire_stale_team_lead_handovers();

  SELECT * INTO handover FROM public.team_lead_handovers WHERE id = p_handover_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'HANDOVER_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;
  IF handover.to_installer_id IS DISTINCT FROM uid THEN
    RAISE EXCEPTION 'NOT_RECIPIENT' USING ERRCODE = '42501';
  END IF;
  IF handover.status = 'expired' THEN
    RAISE EXCEPTION 'HANDOVER_EXPIRED' USING ERRCODE = 'P0001';
  END IF;
  IF handover.status IS DISTINCT FROM 'pending' THEN
    RAISE EXCEPTION 'HANDOVER_NOT_PENDING' USING ERRCODE = 'P0001';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('team_lead_handover:' || handover.lead_id::text));

  UPDATE public.team_lead_handovers
  SET status = 'declined',
      responded_at = timezone('utc', now()),
      updated_at = timezone('utc', now())
  WHERE id = p_handover_id
  RETURNING * INTO handover;

  PERFORM public.team_lead_handover_notify(
    handover.from_installer_id,
    'TEAM_LEAD_HANDOVER_DECLINED',
    'Handover declined',
    'The installer declined this installation handover. You are still the handler.',
    handover.id,
    jsonb_build_object(
      'handoverId', handover.id,
      'leadId', handover.lead_id,
      'kind', 'team_lead_handover'
    )
  );

  RETURN handover;
END;
$$;

REVOKE ALL ON FUNCTION public.decline_team_lead_handover(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.decline_team_lead_handover(uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.accept_team_lead_handover(p_handover_id uuid)
RETURNS public.team_lead_handovers
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  uid uuid := auth.uid();
  handover public.team_lead_handovers%ROWTYPE;
  lead_row public.inbound_leads%ROWTYPE;
  to_name text;
  updated integer;
BEGIN
  IF uid IS NULL THEN
    RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '42501';
  END IF;
  PERFORM public.expire_stale_team_lead_handovers();

  SELECT * INTO handover FROM public.team_lead_handovers WHERE id = p_handover_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'HANDOVER_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;
  IF handover.to_installer_id IS DISTINCT FROM uid THEN
    RAISE EXCEPTION 'NOT_RECIPIENT' USING ERRCODE = '42501';
  END IF;
  IF handover.status = 'expired' THEN
    RAISE EXCEPTION 'HANDOVER_EXPIRED' USING ERRCODE = 'P0001';
  END IF;
  IF handover.status = 'accepted' THEN
    RAISE EXCEPTION 'ALREADY_ACCEPTED' USING ERRCODE = 'P0001';
  END IF;
  IF handover.status IS DISTINCT FROM 'pending' THEN
    RAISE EXCEPTION 'HANDOVER_NOT_PENDING' USING ERRCODE = 'P0001';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('team_lead_handover:' || handover.lead_id::text));

  SELECT * INTO lead_row FROM public.inbound_leads WHERE id = handover.lead_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'LEAD_NOT_FOUND' USING ERRCODE = 'P0002';
  END IF;
  IF lead_row.assigned_agent_id IS DISTINCT FROM handover.from_installer_id THEN
    RAISE EXCEPTION 'LEAD_STATE_CHANGED' USING ERRCODE = 'P0001';
  END IF;
  IF public.team_lead_handover_status_blocked(lead_row.status) THEN
    RAISE EXCEPTION 'LEAD_NOT_REASSIGNABLE' USING ERRCODE = 'P0001';
  END IF;

  UPDATE public.inbound_leads
  SET
    assigned_agent_id = handover.to_installer_id,
    metadata = coalesce(metadata, '{}'::jsonb) || jsonb_build_object(
      'teamHandover', jsonb_build_object(
        'handoverId', handover.id,
        'fromInstallerId', handover.from_installer_id,
        'toInstallerId', handover.to_installer_id,
        'acceptedAt', timezone('utc', now())
      )
    ),
    updated_at = timezone('utc', now())
  WHERE id = handover.lead_id
    AND assigned_agent_id = handover.from_installer_id;
  GET DIAGNOSTICS updated = ROW_COUNT;
  IF updated <> 1 THEN
    RAISE EXCEPTION 'LEAD_STATE_CHANGED' USING ERRCODE = 'P0001';
  END IF;

  -- Never rewrite historical stamps (trigger also preserves them).
  UPDATE public.inbound_leads
  SET
    attributed_agent_id = lead_row.attributed_agent_id,
    submitted_by_agent_id = lead_row.submitted_by_agent_id,
    responsible_installer_id = lead_row.responsible_installer_id
  WHERE id = handover.lead_id
    AND (
      attributed_agent_id IS DISTINCT FROM lead_row.attributed_agent_id
      OR submitted_by_agent_id IS DISTINCT FROM lead_row.submitted_by_agent_id
      OR responsible_installer_id IS DISTINCT FROM lead_row.responsible_installer_id
    );

  UPDATE public.team_lead_handovers
  SET status = 'accepted',
      responded_at = timezone('utc', now()),
      updated_at = timezone('utc', now())
  WHERE id = p_handover_id
  RETURNING * INTO handover;

  SELECT a.name INTO to_name FROM public.agents a WHERE a.id = uid;

  PERFORM public.team_lead_handover_notify(
    handover.from_installer_id,
    'TEAM_LEAD_HANDOVER_ACCEPTED',
    'Handover accepted',
    coalesce(to_name, 'The installer') || ' accepted the installation handover.',
    handover.id,
    jsonb_build_object(
      'handoverId', handover.id,
      'leadId', handover.lead_id,
      'kind', 'team_lead_handover'
    )
  );

  IF handover.originating_agent_id IS NOT NULL
     AND handover.originating_agent_id IS DISTINCT FROM handover.from_installer_id
     AND handover.originating_agent_id IS DISTINCT FROM handover.to_installer_id
  THEN
    PERFORM public.team_lead_handover_notify(
      handover.originating_agent_id,
      'TEAM_LEAD_HANDOVER_ACCEPTED',
      'Installer reassigned',
      coalesce(to_name, 'Another installer') || ' is now handling your customer.',
      handover.lead_id,
      jsonb_build_object(
        'handoverId', handover.id,
        'leadId', handover.lead_id,
        'kind', 'team_lead_handover'
      )
    );
  END IF;

  RETURN handover;
END;
$$;

REVOKE ALL ON FUNCTION public.accept_team_lead_handover(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.accept_team_lead_handover(uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.list_my_incoming_team_lead_handovers()
RETURNS SETOF public.team_lead_handovers
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  uid uuid := auth.uid();
BEGIN
  IF uid IS NULL THEN
    RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '42501';
  END IF;
  PERFORM public.expire_stale_team_lead_handovers();
  RETURN QUERY
  SELECT h.*
  FROM public.team_lead_handovers h
  WHERE h.to_installer_id = uid
    AND h.status = 'pending'
    AND h.expires_at > timezone('utc', now())
  ORDER BY h.requested_at DESC;
END;
$$;

REVOKE ALL ON FUNCTION public.list_my_incoming_team_lead_handovers() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_my_incoming_team_lead_handovers()
  TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.get_pending_team_lead_handover(p_lead_id uuid)
RETURNS public.team_lead_handovers
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  uid uuid := auth.uid();
  handover public.team_lead_handovers%ROWTYPE;
BEGIN
  IF uid IS NULL THEN
    RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '42501';
  END IF;
  PERFORM public.expire_stale_team_lead_handovers();
  SELECT h.* INTO handover
  FROM public.team_lead_handovers h
  WHERE h.lead_id = p_lead_id
    AND h.status = 'pending'
    AND (
      h.from_installer_id = uid
      OR h.to_installer_id = uid
      OR h.originating_agent_id = uid
    )
  LIMIT 1;
  RETURN handover;
END;
$$;

REVOKE ALL ON FUNCTION public.get_pending_team_lead_handover(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_pending_team_lead_handover(uuid)
  TO authenticated, service_role;

COMMIT;
