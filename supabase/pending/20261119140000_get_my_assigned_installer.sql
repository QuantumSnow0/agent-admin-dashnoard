-- =============================================================================
-- get_my_assigned_installer — Agent Homepage My Installer contact
-- STATUS: PENDING — do NOT apply to production without explicit authorization.
-- Not under migrations/ to avoid accidental db push.
--
-- Scope:
--   Authenticated team agent reads ONLY their active assigned installer's
--   contact fields (name, phones, working location). No emails, balances,
--   commissions, dispatch, or other agents' PII.
-- =============================================================================

BEGIN;

CREATE OR REPLACE FUNCTION public.get_my_assigned_installer()
RETURNS TABLE (
  installer_id uuid,
  name text,
  airtel_phone text,
  safaricom_phone text,
  town text,
  area text,
  working_place jsonb,
  membership_status text,
  started_at timestamptz
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
BEGIN
  -- Least privilege: caller identity only; no parameters to spoof another agent.
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated'
      USING ERRCODE = '42501';
  END IF;

  -- Zero rows = unassigned (or membership ended). Never raise for empty roster.
  RETURN QUERY
  SELECT
    a.id AS installer_id,
    a.name,
    a.airtel_phone,
    a.safaricom_phone,
    a.town,
    a.area,
    a.working_place,
    m.status AS membership_status,
    m.started_at
  FROM public.installer_team_memberships m
  INNER JOIN public.agents a
    ON a.id = m.installer_id
  WHERE m.agent_id = v_uid
    AND m.status = 'active'
    AND m.ended_at IS NULL
    -- Defender-in-depth: membership target must be an installer row.
    AND coalesce(a.is_installer, false) = true
  ORDER BY m.started_at DESC NULLS LAST
  LIMIT 1;
END;
$$;

-- Least-privilege EXECUTE: authenticated only (not PUBLIC / anon).
REVOKE ALL ON FUNCTION public.get_my_assigned_installer() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_my_assigned_installer() FROM anon;
REVOKE ALL ON FUNCTION public.get_my_assigned_installer() FROM authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_assigned_installer() TO authenticated;

COMMENT ON FUNCTION public.get_my_assigned_installer() IS
  'Agent Homepage: returns the calling agent''s active assigned installer contact fields (name/phones/location). Empty set when unassigned. SECURITY DEFINER; auth.uid()-scoped only.';

COMMIT;
