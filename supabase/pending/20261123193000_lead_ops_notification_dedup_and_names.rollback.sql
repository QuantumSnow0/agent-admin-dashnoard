-- Review only. Destructive restore of pre-dedup notify_admins + list RPC.
-- Does not delete lead_ops_audit or report/request rows.

BEGIN;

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

DROP FUNCTION IF EXISTS public.list_lead_reassignment_requests(uuid);

CREATE FUNCTION public.list_lead_reassignment_requests(p_lead_id uuid)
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

REVOKE ALL ON FUNCTION public.lead_ops_notify_admins(uuid, text, text, uuid, jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.list_lead_reassignment_requests(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_lead_reassignment_requests(uuid) TO authenticated;

COMMIT;
