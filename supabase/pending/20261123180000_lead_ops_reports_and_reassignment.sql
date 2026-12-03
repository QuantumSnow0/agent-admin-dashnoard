-- =============================================================================
-- Lead reassignment requests + shared issue reports
-- STATUS: PENDING — do NOT apply to production without explicit authorization.
-- Not under migrations/ to avoid accidental db push.
--
-- Does not change inbound_leads assignment, status, attribution, or dispatch.
-- Does not create lead_offers or call release/defer.
-- Installer cannot pick a replacement. WAM Admin reviews later.
-- =============================================================================

BEGIN;

-- Additive only: keep every type currently live on production, then add
-- LEAD_OPS_REASSIGNMENT and LEAD_OPS_ISSUE. Do not include undeployed
-- TEAM_LEAD_HANDOVER_* types here (those remain in the handover pending SQL).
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
    'LEAD_OPS_REASSIGNMENT'::text,
    'LEAD_OPS_ISSUE'::text
  ]));

CREATE TABLE IF NOT EXISTS public.lead_reassignment_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  lead_id uuid NOT NULL REFERENCES public.inbound_leads (id) ON DELETE CASCADE,
  requested_by_installer_id uuid NOT NULL REFERENCES public.agents (id),
  reason_id text NOT NULL,
  reason_label text NOT NULL,
  notes text,
  status text NOT NULL DEFAULT 'pending'
    CHECK (status = ANY (ARRAY[
      'pending'::text,
      'withdrawn'::text,
      'approved'::text,
      'declined'::text
    ])),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  withdrawn_at timestamptz,
  withdrawn_by uuid REFERENCES public.agents (id),
  decided_at timestamptz,
  decided_by uuid REFERENCES public.agents (id),
  decision_notes text
);

CREATE UNIQUE INDEX IF NOT EXISTS lead_reassignment_requests_one_pending
  ON public.lead_reassignment_requests (lead_id)
  WHERE status = 'pending';

CREATE INDEX IF NOT EXISTS lead_reassignment_requests_lead_created
  ON public.lead_reassignment_requests (lead_id, created_at DESC);

CREATE TABLE IF NOT EXISTS public.lead_issue_reports (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  lead_id uuid NOT NULL REFERENCES public.inbound_leads (id) ON DELETE CASCADE,
  reporter_id uuid NOT NULL REFERENCES public.agents (id),
  reporter_role text NOT NULL
    CHECK (reporter_role = ANY (ARRAY['agent'::text, 'installer'::text])),
  category_id text NOT NULL,
  category_label text NOT NULL,
  description text NOT NULL,
  status text NOT NULL DEFAULT 'open'
    CHECK (status = ANY (ARRAY[
      'open'::text,
      'under_review'::text,
      'resolved'::text
    ])),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  resolved_at timestamptz,
  resolved_by uuid REFERENCES public.agents (id),
  resolution_notes text
);

CREATE INDEX IF NOT EXISTS lead_issue_reports_lead_created
  ON public.lead_issue_reports (lead_id, created_at DESC);

CREATE TABLE IF NOT EXISTS public.lead_ops_audit (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  entity_type text NOT NULL,
  entity_id uuid NOT NULL,
  lead_id uuid NOT NULL,
  actor_id uuid,
  action text NOT NULL,
  payload jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS lead_ops_audit_lead_created
  ON public.lead_ops_audit (lead_id, created_at DESC);

ALTER TABLE public.lead_reassignment_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.lead_issue_reports ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.lead_ops_audit ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.lead_reassignment_requests FROM PUBLIC, anon;
REVOKE ALL ON TABLE public.lead_issue_reports FROM PUBLIC, anon;
REVOKE ALL ON TABLE public.lead_ops_audit FROM PUBLIC, anon;
GRANT SELECT ON TABLE public.lead_reassignment_requests TO authenticated;
GRANT SELECT ON TABLE public.lead_issue_reports TO authenticated;
GRANT SELECT ON TABLE public.lead_ops_audit TO authenticated;

DROP POLICY IF EXISTS "Participants read reassignment requests"
  ON public.lead_reassignment_requests;
CREATE POLICY "Participants read reassignment requests"
  ON public.lead_reassignment_requests
  FOR SELECT
  TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.inbound_leads l
      WHERE l.id = lead_id
        AND (
          l.assigned_agent_id = auth.uid()
          OR l.attributed_agent_id = auth.uid()
          OR l.submitted_by_agent_id = auth.uid()
          OR public.is_user_admin(auth.uid())
        )
    )
  );

DROP POLICY IF EXISTS "Participants read issue reports"
  ON public.lead_issue_reports;
CREATE POLICY "Participants read issue reports"
  ON public.lead_issue_reports
  FOR SELECT
  TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.inbound_leads l
      WHERE l.id = lead_id
        AND (
          l.assigned_agent_id = auth.uid()
          OR l.attributed_agent_id = auth.uid()
          OR l.submitted_by_agent_id = auth.uid()
          OR public.is_user_admin(auth.uid())
        )
    )
  );

DROP POLICY IF EXISTS "Participants read lead ops audit"
  ON public.lead_ops_audit;
CREATE POLICY "Participants read lead ops audit"
  ON public.lead_ops_audit
  FOR SELECT
  TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.inbound_leads l
      WHERE l.id = lead_id
        AND (
          l.assigned_agent_id = auth.uid()
          OR l.attributed_agent_id = auth.uid()
          OR l.submitted_by_agent_id = auth.uid()
          OR public.is_user_admin(auth.uid())
        )
    )
  );

CREATE OR REPLACE FUNCTION public.lead_ops_originator_id(p_lead public.inbound_leads)
RETURNS uuid
LANGUAGE sql
STABLE
AS $$
  SELECT COALESCE(p_lead.attributed_agent_id, p_lead.submitted_by_agent_id);
$$;

CREATE OR REPLACE FUNCTION public.lead_ops_is_safaricom(p_lead public.inbound_leads)
RETURNS boolean
LANGUAGE sql
STABLE
AS $$
  SELECT lower(btrim(COALESCE(p_lead.product, ''))) = 'safaricom';
$$;

CREATE OR REPLACE FUNCTION public.lead_ops_is_terminal(p_lead public.inbound_leads)
RETURNS boolean
LANGUAGE sql
STABLE
AS $$
  SELECT
    COALESCE(p_lead.status, '') = ANY (ARRAY[
      'installed', 'pending_install', 'approved', 'denied',
      'cancelled', 'lost', 'expired', 'duplicate', 'rejected'
    ])
    OR COALESCE(btrim(p_lead.metadata #>> '{operationalUnsuccessful,at}'), '') <> '';
$$;

CREATE OR REPLACE FUNCTION public.lead_ops_write_audit(
  p_entity_type text,
  p_entity_id uuid,
  p_lead_id uuid,
  p_actor_id uuid,
  p_action text,
  p_payload jsonb
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  INSERT INTO public.lead_ops_audit (
    entity_type, entity_id, lead_id, actor_id, action, payload
  ) VALUES (
    p_entity_type, p_entity_id, p_lead_id, p_actor_id, p_action,
    COALESCE(p_payload, '{}'::jsonb)
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.lead_ops_try_notify(
  p_agent_id uuid,
  p_type text,
  p_title text,
  p_message text,
  p_related_id uuid,
  p_metadata jsonb
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_agent_id IS NULL THEN
    RETURN false;
  END IF;
  INSERT INTO public.notifications (
    agent_id, type, title, message, related_id, metadata, is_read
  ) VALUES (
    p_agent_id, p_type, p_title, p_message, p_related_id,
    COALESCE(p_metadata, '{}'::jsonb), false
  );
  RETURN true;
EXCEPTION
  WHEN unique_violation THEN
    RETURN false;
  WHEN check_violation THEN
    RETURN false;
  WHEN OTHERS THEN
    RETURN false;
END;
$$;

CREATE OR REPLACE FUNCTION public.lead_ops_notify_admins(
  p_actor_id uuid,
  p_title text,
  p_message text,
  p_related_id uuid,
  p_metadata jsonb
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_admin uuid;
  v_count integer := 0;
BEGIN
  FOR v_admin IN
    SELECT a.id
    FROM public.agents a
    WHERE public.is_user_admin(a.id)
      AND a.id IS DISTINCT FROM p_actor_id
    ORDER BY a.id
    LIMIT 50
  LOOP
    IF public.lead_ops_try_notify(
      v_admin,
      'SYSTEM_ANNOUNCEMENT',
      p_title,
      p_message,
      p_related_id,
      jsonb_build_object('kind', 'wam_admin_lead_ops') || COALESCE(p_metadata, '{}'::jsonb)
    ) THEN
      v_count := v_count + 1;
    END IF;
  END LOOP;
  RETURN v_count;
END;
$$;

CREATE OR REPLACE FUNCTION public.request_lead_reassignment(
  p_lead_id uuid,
  p_reason_id text,
  p_notes text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_lead public.inbound_leads%ROWTYPE;
  v_reason text := lower(btrim(COALESCE(p_reason_id, '')));
  v_label text;
  v_notes text := nullif(btrim(COALESCE(p_notes, '')), '');
  v_existing public.lead_reassignment_requests%ROWTYPE;
  v_id uuid;
  v_origin uuid;
  v_notified boolean := false;
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_AUTHENTICATED', 'status', 401);
  END IF;
  SELECT * INTO v_lead FROM public.inbound_leads WHERE id = p_lead_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'LEAD_NOT_FOUND', 'status', 404);
  END IF;
  IF public.lead_ops_is_safaricom(v_lead) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'SAFARICOM_BLOCKED', 'status', 403);
  END IF;
  IF v_lead.assigned_agent_id IS DISTINCT FROM v_uid THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_CURRENT_INSTALLER', 'status', 403);
  END IF;
  IF public.lead_ops_originator_id(v_lead) = v_uid THEN
    RETURN jsonb_build_object('ok', false, 'error', 'AGENT_CANNOT_REQUEST', 'status', 403);
  END IF;
  IF public.lead_ops_is_terminal(v_lead) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'TERMINAL_LEAD', 'status', 409);
  END IF;
  v_label := CASE v_reason
    WHEN 'outside_coverage' THEN 'Outside my coverage area'
    WHEN 'installer_unavailable' THEN 'Installer unavailable'
    WHEN 'technical_difficulty' THEN 'Technical installation difficulty'
    WHEN 'other' THEN 'Other'
    ELSE NULL
  END;
  IF v_label IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'INVALID_REASON', 'status', 400);
  END IF;
  IF v_reason = 'other' AND v_notes IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOTES_REQUIRED', 'status', 400);
  END IF;

  SELECT * INTO v_existing
  FROM public.lead_reassignment_requests
  WHERE lead_id = p_lead_id AND status = 'pending';
  IF FOUND THEN
    RETURN jsonb_build_object(
      'ok', true,
      'idempotent', true,
      'requestId', v_existing.id,
      'status', v_existing.status,
      'assignedAgentId', v_lead.assigned_agent_id,
      'attributedAgentId', v_lead.attributed_agent_id,
      'notified', false
    );
  END IF;

  BEGIN
    INSERT INTO public.lead_reassignment_requests (
      lead_id, requested_by_installer_id, reason_id, reason_label, notes, status
    ) VALUES (
      p_lead_id, v_uid, v_reason, v_label, v_notes, 'pending'
    ) RETURNING id INTO v_id;
  EXCEPTION
    WHEN unique_violation THEN
      SELECT * INTO v_existing
      FROM public.lead_reassignment_requests
      WHERE lead_id = p_lead_id AND status = 'pending';
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent', true,
        'requestId', v_existing.id,
        'status', v_existing.status,
        'assignedAgentId', v_lead.assigned_agent_id,
        'attributedAgentId', v_lead.attributed_agent_id,
        'notified', false
      );
  END;

  PERFORM public.lead_ops_write_audit(
    'reassignment_request', v_id, p_lead_id, v_uid, 'requested',
    jsonb_build_object('reasonId', v_reason)
  );

  v_origin := public.lead_ops_originator_id(v_lead);
  IF v_origin IS NOT NULL AND v_origin IS DISTINCT FROM v_uid THEN
    v_notified := public.lead_ops_try_notify(
      v_origin,
      'LEAD_OPS_REASSIGNMENT',
      'Reassignment requested',
      'Your installer asked WAM Admin to reassign this customer. They remain assigned until admin reviews the request.',
      p_lead_id,
      jsonb_build_object(
        'kind', 'reassignment_request',
        'leadId', p_lead_id,
        'requestId', v_id,
        'event', 'requested',
        'status', 'pending'
      )
    );
  END IF;
  PERFORM public.lead_ops_notify_admins(
    v_uid,
    'Reassignment requested',
    'An installer requested WAM Admin reassignment for a customer lead.',
    p_lead_id,
    jsonb_build_object(
      'kind', 'wam_admin_lead_ops',
      'topic', 'reassignment_request',
      'leadId', p_lead_id,
      'requestId', v_id
    )
  );

  RETURN jsonb_build_object(
    'ok', true,
    'idempotent', false,
    'requestId', v_id,
    'status', 'pending',
    'assignedAgentId', v_lead.assigned_agent_id,
    'attributedAgentId', v_lead.attributed_agent_id,
    'leadStatus', v_lead.status,
    'notified', v_notified
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.withdraw_lead_reassignment(p_request_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_row public.lead_reassignment_requests%ROWTYPE;
  v_lead public.inbound_leads%ROWTYPE;
  v_origin uuid;
  v_notified boolean := false;
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_AUTHENTICATED', 'status', 401);
  END IF;
  SELECT * INTO v_row
  FROM public.lead_reassignment_requests
  WHERE id = p_request_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'REQUEST_NOT_FOUND', 'status', 404);
  END IF;
  SELECT * INTO v_lead FROM public.inbound_leads WHERE id = v_row.lead_id FOR UPDATE;
  IF v_row.requested_by_installer_id IS DISTINCT FROM v_uid
     OR v_lead.assigned_agent_id IS DISTINCT FROM v_uid THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_CURRENT_INSTALLER', 'status', 403);
  END IF;
  IF v_row.status <> 'pending' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_PENDING', 'status', 409);
  END IF;

  UPDATE public.lead_reassignment_requests
  SET status = 'withdrawn',
      withdrawn_at = now(),
      withdrawn_by = v_uid,
      updated_at = now()
  WHERE id = p_request_id AND status = 'pending';
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_PENDING', 'status', 409);
  END IF;

  PERFORM public.lead_ops_write_audit(
    'reassignment_request', p_request_id, v_row.lead_id, v_uid, 'withdrawn',
    '{}'::jsonb
  );

  v_origin := public.lead_ops_originator_id(v_lead);
  IF v_origin IS NOT NULL AND v_origin IS DISTINCT FROM v_uid THEN
    v_notified := public.lead_ops_try_notify(
      v_origin,
      'LEAD_OPS_REASSIGNMENT',
      'Reassignment request withdrawn',
      'Your installer withdrew the reassignment request. They are still assigned to this customer.',
      v_row.lead_id,
      jsonb_build_object(
        'kind', 'reassignment_request',
        'leadId', v_row.lead_id,
        'requestId', p_request_id,
        'event', 'withdrawn',
        'status', 'withdrawn'
      )
    );
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'requestId', p_request_id,
    'status', 'withdrawn',
    'assignedAgentId', v_lead.assigned_agent_id,
    'attributedAgentId', v_lead.attributed_agent_id,
    'leadStatus', v_lead.status,
    'notified', v_notified
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.submit_lead_issue_report(
  p_lead_id uuid,
  p_category_id text,
  p_description text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_lead public.inbound_leads%ROWTYPE;
  v_cat text := lower(btrim(COALESCE(p_category_id, '')));
  v_label text;
  v_desc text := btrim(COALESCE(p_description, ''));
  v_role text;
  v_origin uuid;
  v_id uuid;
  v_existing uuid;
  v_other uuid;
  v_notified boolean := false;
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_AUTHENTICATED', 'status', 401);
  END IF;
  SELECT * INTO v_lead FROM public.inbound_leads WHERE id = p_lead_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'LEAD_NOT_FOUND', 'status', 404);
  END IF;
  IF public.lead_ops_is_safaricom(v_lead) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'SAFARICOM_BLOCKED', 'status', 403);
  END IF;
  v_origin := public.lead_ops_originator_id(v_lead);
  IF v_lead.assigned_agent_id = v_uid THEN
    v_role := 'installer';
  ELSIF v_origin = v_uid THEN
    v_role := 'agent';
  ELSE
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_PARTICIPANT', 'status', 403);
  END IF;
  v_label := CASE v_cat
    WHEN 'incorrect_info' THEN 'Incorrect customer information'
    WHEN 'customer_complaint' THEN 'Customer complaint'
    WHEN 'technical_problem' THEN 'Technical problem'
    WHEN 'installation_difficulty' THEN 'Installation difficulty'
    WHEN 'other' THEN 'Other'
    ELSE NULL
  END;
  IF v_label IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'INVALID_CATEGORY', 'status', 400);
  END IF;
  IF char_length(v_desc) < 8 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'DESCRIPTION_REQUIRED', 'status', 400);
  END IF;

  SELECT r.id INTO v_existing
  FROM public.lead_issue_reports r
  WHERE r.lead_id = p_lead_id
    AND r.reporter_id = v_uid
    AND r.category_id = v_cat
    AND r.description = v_desc
    AND r.created_at > now() - interval '2 minutes'
  ORDER BY r.created_at DESC
  LIMIT 1;
  IF v_existing IS NOT NULL THEN
    RETURN jsonb_build_object(
      'ok', true,
      'idempotent', true,
      'reportId', v_existing,
      'status', 'open',
      'assignedAgentId', v_lead.assigned_agent_id,
      'leadStatus', v_lead.status,
      'notified', false
    );
  END IF;

  INSERT INTO public.lead_issue_reports (
    lead_id, reporter_id, reporter_role, category_id, category_label, description, status
  ) VALUES (
    p_lead_id, v_uid, v_role, v_cat, v_label, v_desc, 'open'
  ) RETURNING id INTO v_id;

  PERFORM public.lead_ops_write_audit(
    'issue_report', v_id, p_lead_id, v_uid, 'reported',
    jsonb_build_object('categoryId', v_cat, 'reporterRole', v_role)
  );

  v_other := CASE
    WHEN v_role = 'installer' THEN v_origin
    ELSE v_lead.assigned_agent_id
  END;
  IF v_other IS NOT NULL AND v_other IS DISTINCT FROM v_uid THEN
    v_notified := public.lead_ops_try_notify(
      v_other,
      'LEAD_OPS_ISSUE',
      'Issue reported',
      'A problem was reported on your shared customer lead. Open the lead to review it.',
      p_lead_id,
      jsonb_build_object(
        'kind', 'issue_report',
        'leadId', p_lead_id,
        'reportId', v_id,
        'event', 'reported',
        'status', 'open'
      )
    );
  END IF;
  PERFORM public.lead_ops_notify_admins(
    v_uid,
    'Issue reported',
    'A customer-lead issue was reported for WAM Admin review.',
    p_lead_id,
    jsonb_build_object(
      'kind', 'wam_admin_lead_ops',
      'topic', 'issue_report',
      'leadId', p_lead_id,
      'reportId', v_id
    )
  );

  RETURN jsonb_build_object(
    'ok', true,
    'idempotent', false,
    'reportId', v_id,
    'status', 'open',
    'reporterRole', v_role,
    'assignedAgentId', v_lead.assigned_agent_id,
    'leadStatus', v_lead.status,
    'notified', v_notified
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.list_lead_reassignment_requests(p_lead_id uuid)
RETURNS TABLE (
  id uuid,
  lead_id uuid,
  reason_id text,
  reason_label text,
  notes text,
  status text,
  created_at timestamptz,
  withdrawn_at timestamptz,
  requested_by_installer_id uuid
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_lead public.inbound_leads%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO v_lead FROM public.inbound_leads WHERE inbound_leads.id = p_lead_id;
  IF NOT FOUND THEN
    RETURN;
  END IF;
  IF v_lead.assigned_agent_id IS DISTINCT FROM v_uid
     AND public.lead_ops_originator_id(v_lead) IS DISTINCT FROM v_uid
     AND NOT public.is_user_admin(v_uid) THEN
    RAISE EXCEPTION 'NOT_PARTICIPANT' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
  SELECT
    r.id, r.lead_id, r.reason_id, r.reason_label, r.notes, r.status,
    r.created_at, r.withdrawn_at, r.requested_by_installer_id
  FROM public.lead_reassignment_requests r
  WHERE r.lead_id = p_lead_id
  ORDER BY r.created_at DESC
  LIMIT 20;
END;
$$;

CREATE OR REPLACE FUNCTION public.list_lead_issue_reports(p_lead_id uuid)
RETURNS TABLE (
  id uuid,
  lead_id uuid,
  category_id text,
  category_label text,
  description text,
  reporter_role text,
  reporter_name text,
  status text,
  created_at timestamptz
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_lead public.inbound_leads%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO v_lead FROM public.inbound_leads WHERE inbound_leads.id = p_lead_id;
  IF NOT FOUND THEN
    RETURN;
  END IF;
  IF v_lead.assigned_agent_id IS DISTINCT FROM v_uid
     AND public.lead_ops_originator_id(v_lead) IS DISTINCT FROM v_uid
     AND NOT public.is_user_admin(v_uid) THEN
    RAISE EXCEPTION 'NOT_PARTICIPANT' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
  SELECT
    r.id,
    r.lead_id,
    r.category_id,
    r.category_label,
    r.description,
    r.reporter_role,
    nullif(btrim(COALESCE(a.name, '')), ''),
    r.status,
    r.created_at
  FROM public.lead_issue_reports r
  LEFT JOIN public.agents a ON a.id = r.reporter_id
  WHERE r.lead_id = p_lead_id
  ORDER BY r.created_at DESC
  LIMIT 30;
END;
$$;

REVOKE ALL ON FUNCTION public.lead_ops_originator_id(public.inbound_leads) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.lead_ops_is_safaricom(public.inbound_leads) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.lead_ops_is_terminal(public.inbound_leads) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.lead_ops_write_audit(text, uuid, uuid, uuid, text, jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.lead_ops_try_notify(uuid, text, text, text, uuid, jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.lead_ops_notify_admins(uuid, text, text, uuid, jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.request_lead_reassignment(uuid, text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.withdraw_lead_reassignment(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.submit_lead_issue_report(uuid, text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.list_lead_reassignment_requests(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.list_lead_issue_reports(uuid) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.request_lead_reassignment(uuid, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.withdraw_lead_reassignment(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.submit_lead_issue_report(uuid, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.list_lead_reassignment_requests(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.list_lead_issue_reports(uuid) TO authenticated;

COMMENT ON TABLE public.lead_reassignment_requests IS
  'Installer requests for WAM Admin to reassign a lead. Does not change assignment until admin action.';
COMMENT ON TABLE public.lead_issue_reports IS
  'Shared issue reports for originating agent and current installer. Admin resolves later.';

COMMIT;
