-- =============================================================================
-- Atomic team-agent direct lead insert (membership lock + attribution stamps)
-- STATUS: PENDING — do NOT apply without explicit authorization.
--
-- Called by submit-agent-inbound-lead when TEAM_AGENT_DIRECT_ROUTE=true.
-- Guarantees: under concurrent transfer/end-membership, either
--   - lead is stamped to the installer locked in this transaction, or
--   - function raises TEAM_INSTALLER_* and no lead row is created.
-- Does NOT create lead_offers or touch website dispatch / commissions.
-- Notification insert remains in the Edge Function (non-blocking).
-- =============================================================================

BEGIN;

CREATE OR REPLACE FUNCTION public.submit_team_agent_direct_lead(
  p_submitter_id uuid,
  p_customer_name text,
  p_primary_phone text,
  p_email text,
  p_installation_town text,
  p_installation_area text,
  p_delivery_landmark text,
  p_county text,
  p_preferred_package text,
  p_visit_date text,
  p_visit_time text,
  p_dedupe_phone_key text,
  p_alternate_phone text,
  p_metadata jsonb
)
RETURNS TABLE (
  lead_id uuid,
  installer_id uuid
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_installer_id uuid;
  v_installer_status text;
  v_is_installer boolean;
  v_lead_id uuid;
  v_now timestamptz := now();
BEGIN
  IF p_submitter_id IS NULL THEN
    RAISE EXCEPTION 'TEAM_INSTALLER_REQUIRED: missing submitter'
      USING ERRCODE = '42501';
  END IF;

  -- Serialize concurrent submits/transfers for this agent.
  SELECT m.installer_id
    INTO v_installer_id
  FROM public.installer_team_memberships m
  WHERE m.agent_id = p_submitter_id
    AND m.status = 'active'
    AND m.ended_at IS NULL
  ORDER BY m.started_at DESC NULLS LAST
  LIMIT 1
  FOR UPDATE OF m;

  IF v_installer_id IS NULL THEN
    RAISE EXCEPTION 'TEAM_INSTALLER_REQUIRED: You need an assigned installer before submitting customer leads. Check your team invitations or contact WAM Admin.'
      USING ERRCODE = 'P0001';
  END IF;

  SELECT a.is_installer, a.status
    INTO v_is_installer, v_installer_status
  FROM public.agents a
  WHERE a.id = v_installer_id
  FOR SHARE;

  IF NOT coalesce(v_is_installer, false) THEN
    RAISE EXCEPTION 'TEAM_INSTALLER_MISSING: Your assigned installer is not currently eligible to receive leads. Contact WAM Admin or wait until they are approved.'
      USING ERRCODE = 'P0001';
  END IF;

  IF v_installer_status IS DISTINCT FROM 'approved' THEN
    RAISE EXCEPTION 'TEAM_INSTALLER_INELIGIBLE: Your assigned installer is not currently eligible to receive leads. Contact WAM Admin or wait until they are approved.'
      USING ERRCODE = 'P0001';
  END IF;

  INSERT INTO public.inbound_leads (
    source,
    product,
    status,
    county,
    installation_town,
    installation_area,
    delivery_landmark,
    customer_name,
    primary_phone,
    alternate_phone,
    email,
    preferred_package,
    visit_date,
    visit_time,
    dedupe_phone_key,
    submitted_by_agent_id,
    assigned_agent_id,
    accepted_at,
    responsible_installer_id,
    attributed_agent_id,
    preferred_agent_id,
    metadata
  ) VALUES (
    'agent_own',
    'airtel',
    'assigned',
    nullif(btrim(p_county), ''),
    btrim(p_installation_town),
    nullif(btrim(p_installation_area), ''),
    btrim(p_delivery_landmark),
    btrim(p_customer_name),
    btrim(p_primary_phone),
    nullif(btrim(coalesce(p_alternate_phone, '')), ''),
    btrim(p_email),
    lower(btrim(p_preferred_package)),
    CASE
      WHEN nullif(btrim(p_visit_date), '') IS NULL THEN NULL
      ELSE nullif(btrim(p_visit_date), '')::date
    END,
    nullif(btrim(p_visit_time), ''),
    p_dedupe_phone_key,
    p_submitter_id,
    v_installer_id,
    v_now,
    v_installer_id,
    p_submitter_id,
    NULL,
    coalesce(p_metadata, '{}'::jsonb) || jsonb_build_object(
      'teamRouting', jsonb_build_object(
        'mode', 'direct_assign',
        'reason', 'active_team_membership',
        'atomic', true
      )
    )
  )
  RETURNING id INTO v_lead_id;

  lead_id := v_lead_id;
  installer_id := v_installer_id;
  RETURN NEXT;
END;
$$;

REVOKE ALL ON FUNCTION public.submit_team_agent_direct_lead(
  uuid, text, text, text, text, text, text, text, text, text, text, text, text, jsonb
) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.submit_team_agent_direct_lead(
  uuid, text, text, text, text, text, text, text, text, text, text, text, text, jsonb
) FROM anon, authenticated;
GRANT EXECUTE ON FUNCTION public.submit_team_agent_direct_lead(
  uuid, text, text, text, text, text, text, text, text, text, text, text, text, jsonb
) TO service_role;

COMMENT ON FUNCTION public.submit_team_agent_direct_lead IS
  'Atomic team-agent → installer direct lead insert with membership row lock. service_role only. No pool offers.';

COMMIT;
