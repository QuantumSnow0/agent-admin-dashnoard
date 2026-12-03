-- =============================================================================
-- apply_lead_operational_outcome + team Unsuccessful lock
-- STATUS: PENDING — do NOT apply to production without explicit authorization.
-- Not under migrations/ to avoid accidental db push.
--
-- Atomic Follow Up / Unsuccessful (SELECT FOR UPDATE).
-- Trigger blocks assignment/status changes on team-direct Unsuccessful leads.
-- Admin correction: clear metadata.operationalUnsuccessful first, then reassign.
-- =============================================================================

BEGIN;

CREATE OR REPLACE FUNCTION public.inbound_lead_has_operational_unsuccessful(p_metadata jsonb)
RETURNS boolean
LANGUAGE sql
STABLE
AS $$
  SELECT
    COALESCE(btrim(p_metadata #>> '{operationalUnsuccessful,at}'), '') <> '';
$$;

CREATE OR REPLACE FUNCTION public.inbound_lead_is_team_direct(p_lead public.inbound_leads)
RETURNS boolean
LANGUAGE sql
STABLE
AS $$
  SELECT
    COALESCE(p_lead.metadata #>> '{teamRouting,mode}', '') = 'direct_assign'
    OR (
      COALESCE(p_lead.source, '') = 'agent_own'
      AND COALESCE(p_lead.attributed_agent_id, p_lead.submitted_by_agent_id) IS NOT NULL
      AND p_lead.responsible_installer_id IS NOT NULL
      AND COALESCE(p_lead.attributed_agent_id, p_lead.submitted_by_agent_id)
          IS DISTINCT FROM p_lead.responsible_installer_id
    );
$$;

CREATE OR REPLACE FUNCTION public.inbound_leads_protect_team_unsuccessful()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  IF NOT public.inbound_lead_is_team_direct(OLD) THEN
    RETURN NEW;
  END IF;
  IF NOT public.inbound_lead_has_operational_unsuccessful(OLD.metadata) THEN
    RETURN NEW;
  END IF;
  -- Authorized admin correction: remove the unsuccessful stamp, then change assignment.
  IF NOT public.inbound_lead_has_operational_unsuccessful(NEW.metadata) THEN
    RETURN NEW;
  END IF;
  IF NEW.assigned_agent_id IS DISTINCT FROM OLD.assigned_agent_id
     OR NEW.status IS DISTINCT FROM OLD.status
     OR NEW.accepted_at IS DISTINCT FROM OLD.accepted_at
     OR NEW.kyc_outcome IS DISTINCT FROM OLD.kyc_outcome
     OR NEW.call_initiated_at IS DISTINCT FROM OLD.call_initiated_at
     OR NEW.kyc_started_at IS DISTINCT FROM OLD.kyc_started_at
     OR NEW.kyc_completed_at IS DISTINCT FROM OLD.kyc_completed_at
     OR NEW.installed_at IS DISTINCT FROM OLD.installed_at
     OR NEW.preferred_agent_id IS DISTINCT FROM OLD.preferred_agent_id
  THEN
    RAISE EXCEPTION 'Unsuccessful team leads cannot be changed by the installer. Ask WAM Admin.'
      USING ERRCODE = 'P0001';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS inbound_leads_protect_team_unsuccessful ON public.inbound_leads;
CREATE TRIGGER inbound_leads_protect_team_unsuccessful
  BEFORE UPDATE ON public.inbound_leads
  FOR EACH ROW
  EXECUTE FUNCTION public.inbound_leads_protect_team_unsuccessful();

CREATE OR REPLACE FUNCTION public.apply_lead_operational_outcome(
  p_lead_id uuid,
  p_actor_id uuid,
  p_action text,
  p_reason_id text DEFAULT NULL,
  p_notes text DEFAULT NULL,
  p_callback_at timestamptz DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  lead public.inbound_leads%ROWTYPE;
  v_now timestamptz := clock_timestamp();
  v_meta jsonb;
  v_follow jsonb;
  v_unsuccessful jsonb;
  v_same boolean := false;
  v_at text;
  v_notes text := btrim(COALESCE(p_notes, ''));
  v_reason text := btrim(COALESCE(p_reason_id, ''));
  v_label text;
  v_key text;
BEGIN
  IF p_action NOT IN ('follow_up', 'unsuccessful') THEN
    RETURN jsonb_build_object('ok', false, 'status', 400, 'error', 'Unsupported action', 'dispatch', false);
  END IF;

  SELECT * INTO lead
  FROM public.inbound_leads
  WHERE id = p_lead_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'status', 404, 'error', 'Lead not found', 'dispatch', false);
  END IF;

  IF lead.assigned_agent_id IS DISTINCT FROM p_actor_id THEN
    RETURN jsonb_build_object('ok', false, 'status', 403, 'error', 'Not your lead', 'dispatch', false);
  END IF;

  v_meta := COALESCE(lead.metadata, '{}'::jsonb);

  IF p_action = 'follow_up' THEN
    IF public.inbound_lead_has_operational_unsuccessful(v_meta)
       OR lead.status IN (
         'installed', 'pending_install', 'approved', 'denied',
         'cancelled', 'lost', 'expired', 'duplicate', 'rejected'
       )
    THEN
      RETURN jsonb_build_object(
        'ok', false, 'status', 409,
        'error', 'This lead can no longer be set to Follow Up',
        'dispatch', false
      );
    END IF;
    IF v_reason NOT IN ('no_answer', 'call_back_later', 'customer_busy', 'visit_needed', 'other') THEN
      RETURN jsonb_build_object('ok', false, 'status', 400, 'error', 'Choose a valid follow-up reason', 'dispatch', false);
    END IF;
    IF v_reason = 'other' AND char_length(v_notes) < 3 THEN
      RETURN jsonb_build_object('ok', false, 'status', 400, 'error', 'Add a note for Other', 'dispatch', false);
    END IF;

    v_label := CASE v_reason
      WHEN 'no_answer' THEN 'No Answer'
      WHEN 'call_back_later' THEN 'Call Back Later'
      WHEN 'customer_busy' THEN 'Customer Busy'
      WHEN 'visit_needed' THEN 'Site Visit Needed'
      ELSE 'Other'
    END;
    v_follow := v_meta -> 'operationalFollowUp';
    v_same :=
      v_follow IS NOT NULL
      AND COALESCE(v_follow ->> 'clearedAt', '') = ''
      AND v_follow ->> 'reasonId' = v_reason
      AND COALESCE(v_follow ->> 'notes', '') = v_notes
      AND (
        (p_callback_at IS NULL AND COALESCE(v_follow ->> 'callbackAt', '') IN ('', 'null'))
        OR (
          p_callback_at IS NOT NULL
          AND NULLIF(v_follow ->> 'callbackAt', 'null') IS NOT NULL
          AND (v_follow ->> 'callbackAt')::timestamptz IS NOT DISTINCT FROM p_callback_at
        )
      );
    v_at := CASE WHEN v_same THEN v_follow ->> 'at' ELSE v_now::text END;
    v_key := 'follow_up:' || v_at;
    v_meta := v_meta || jsonb_build_object(
      'operationalFollowUp', jsonb_build_object(
        'reasonId', v_reason,
        'reasonLabel', v_label,
        'callbackAt', to_jsonb(p_callback_at),
        'notes', NULLIF(v_notes, ''),
        'at', v_at,
        'byAgentId', p_actor_id::text
      )
    );

    UPDATE public.inbound_leads
    SET
      callback_at = p_callback_at,
      metadata = v_meta,
      updated_at = v_now
    WHERE id = p_lead_id
      AND assigned_agent_id = p_actor_id;

    IF NOT FOUND THEN
      RETURN jsonb_build_object('ok', false, 'status', 409, 'error', 'Lead changed, retry', 'dispatch', false, 'committed', false);
    END IF;

    RETURN jsonb_build_object(
      'ok', true,
      'status', 200,
      'leadStatus', lead.status,
      'callbackAt', p_callback_at,
      'idempotent', v_same,
      'notify', NOT v_same,
      'outcomeKey', v_key,
      'committed', true,
      'dispatch', false
    );
  END IF;

  -- unsuccessful
  IF lead.status IN ('installed', 'pending_install', 'approved') THEN
    RETURN jsonb_build_object(
      'ok', false, 'status', 409,
      'error', 'An installed lead cannot be marked unsuccessful here',
      'dispatch', false
    );
  END IF;
  IF v_reason NOT IN ('not_interested', 'wrong_number', 'outside_coverage', 'installation_failed', 'other') THEN
    RETURN jsonb_build_object('ok', false, 'status', 400, 'error', 'Choose a valid unsuccessful reason', 'dispatch', false);
  END IF;
  IF v_reason = 'other' AND char_length(v_notes) < 3 THEN
    RETURN jsonb_build_object('ok', false, 'status', 400, 'error', 'Add a note for Other', 'dispatch', false);
  END IF;

  v_label := CASE v_reason
    WHEN 'not_interested' THEN 'Customer Denied / Not Interested'
    WHEN 'wrong_number' THEN 'Wrong Number'
    WHEN 'outside_coverage' THEN 'Outside Coverage'
    WHEN 'installation_failed' THEN 'Installation Failed'
    ELSE 'Other'
  END;
  v_unsuccessful := v_meta -> 'operationalUnsuccessful';
  v_same :=
    v_unsuccessful IS NOT NULL
    AND v_unsuccessful ->> 'reasonId' = v_reason
    AND COALESCE(v_unsuccessful ->> 'notes', '') = v_notes;
  v_at := CASE WHEN v_same THEN v_unsuccessful ->> 'at' ELSE v_now::text END;
  v_key := 'unsuccessful:' || v_at;
  v_meta := v_meta || jsonb_build_object(
    'operationalUnsuccessful', jsonb_build_object(
      'reasonId', v_reason,
      'reasonLabel', v_label,
      'notes', NULLIF(v_notes, ''),
      'at', v_at,
      'byAgentId', p_actor_id::text
    )
  );
  IF COALESCE(v_meta #>> '{operationalFollowUp,at}', '') <> ''
     AND COALESCE(v_meta #>> '{operationalFollowUp,clearedAt}', '') = '' THEN
    v_meta := jsonb_set(
      v_meta,
      '{operationalFollowUp}',
      (v_meta -> 'operationalFollowUp')
        || jsonb_build_object(
          'clearedAt', v_now::text,
          'clearedBy', p_actor_id::text,
          'clearedReason', 'unsuccessful'
        ),
      true
    );
  END IF;

  UPDATE public.inbound_leads
  SET
    metadata = v_meta,
    updated_at = v_now
  WHERE id = p_lead_id
    AND assigned_agent_id = p_actor_id;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'status', 409, 'error', 'Lead changed, retry', 'dispatch', false, 'committed', false);
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'status', 200,
    'leadStatus', lead.status,
    'idempotent', v_same,
    'notify', NOT v_same,
    'outcomeKey', v_key,
    'committed', true,
    'dispatch', false
  );
END;
$$;

REVOKE ALL ON FUNCTION public.apply_lead_operational_outcome(uuid, uuid, text, text, text, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.apply_lead_operational_outcome(uuid, uuid, text, text, text, timestamptz) TO service_role;

CREATE UNIQUE INDEX IF NOT EXISTS notifications_operational_outcome_key
  ON public.notifications (agent_id, related_id, ((metadata ->> 'outcomeKey')))
  WHERE type = 'LEAD_SUBMITTED_STATUS'
    AND metadata ->> 'kind' = 'operational_status'
    AND COALESCE(metadata ->> 'outcomeKey', '') <> '';

COMMIT;
