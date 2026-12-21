-- Auto-approve pending non-installer agents when they accept a valid
-- invitation from an approved installer (by short code or legacy token).
-- Banned / rejected accounts remain blocked.

CREATE OR REPLACE FUNCTION public._team_assert_invite_accept_eligible(p_id uuid)
RETURNS void
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  a public.agents;
BEGIN
  a := public._team_agent_row(p_id);
  IF a.status NOT IN ('approved', 'pending') THEN
    RAISE EXCEPTION 'Only pending or approved agents may accept a team invitation'
      USING ERRCODE = '42501';
  END IF;
  IF a.is_installer IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'Only non-installer agents may join a team via invitation'
      USING ERRCODE = '42501';
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public._team_assert_invite_accept_eligible(uuid) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.accept_installer_team_invitation_by_code(
  p_code text
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  uid uuid := public._team_require_auth_uid();
  v_code text := public._team_normalize_short_code(p_code);
  inv public.installer_team_invitations;
  v_membership_id uuid;
BEGIN
  PERFORM public._team_invite_code_rate_limit('user:' || uid::text);
  PERFORM public._team_assert_invite_accept_eligible(uid);

  IF v_code IS NULL THEN
    RAISE EXCEPTION 'Invalid invitation code' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO inv
  FROM public.installer_team_invitations
  WHERE short_code = v_code
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invitation not found' USING ERRCODE = 'P0002';
  END IF;

  IF inv.invitee_agent_id IS NOT NULL AND inv.invitee_agent_id IS DISTINCT FROM uid THEN
    RAISE EXCEPTION 'Invitation is addressed to a different agent'
      USING ERRCODE = '42501';
  END IF;

  IF inv.status = 'revoked' THEN
    RAISE EXCEPTION 'Invitation has been revoked' USING ERRCODE = '22023';
  END IF;
  IF inv.status = 'declined' THEN
    RAISE EXCEPTION 'Invitation was declined' USING ERRCODE = '22023';
  END IF;
  IF inv.status = 'accepted' THEN
    RAISE EXCEPTION 'Invitation already accepted' USING ERRCODE = '22023';
  END IF;
  IF inv.status = 'expired' OR inv.expires_at <= now() THEN
    UPDATE public.installer_team_invitations
    SET status = 'expired'
    WHERE id = inv.id AND status = 'pending';
    RAISE EXCEPTION 'Invitation has expired' USING ERRCODE = '22023';
  END IF;
  IF inv.status IS DISTINCT FROM 'pending' THEN
    RAISE EXCEPTION 'Invitation is not pending' USING ERRCODE = '22023';
  END IF;
  IF inv.installer_id = uid THEN
    RAISE EXCEPTION 'Installers cannot accept their own invitations'
      USING ERRCODE = '42501';
  END IF;

  -- Ensure the inviting installer is still an approved installer
  PERFORM public._team_assert_installer(inv.installer_id);

  IF EXISTS (
    SELECT 1 FROM public.installer_team_memberships m
    WHERE m.agent_id = uid AND m.status = 'active'
  ) THEN
    RAISE EXCEPTION 'AGENT_ALREADY_ON_TEAM: admin transfer required'
      USING ERRCODE = 'P0001';
  END IF;

  -- Auto-approve pending recruits invited by an approved installer
  UPDATE public.agents
  SET status = 'approved'
  WHERE id = uid AND status = 'pending';

  INSERT INTO public.installer_team_memberships (
    installer_id, agent_id, status, source, started_at
  ) VALUES (
    inv.installer_id, uid, 'active', 'invite_accept', now()
  )
  RETURNING id INTO v_membership_id;

  UPDATE public.installer_team_invitations
  SET
    status = 'accepted',
    accepted_at = now(),
    accepted_by_agent_id = uid,
    invitee_agent_id = coalesce(invitee_agent_id, uid)
  WHERE id = inv.id;

  RETURN v_membership_id;
EXCEPTION
  WHEN unique_violation THEN
    RAISE EXCEPTION 'AGENT_ALREADY_ON_TEAM: admin transfer required'
      USING ERRCODE = 'P0001';
END;
$$;

REVOKE ALL ON FUNCTION public.accept_installer_team_invitation_by_code(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.accept_installer_team_invitation_by_code(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.accept_installer_team_invitation_by_code(text) TO service_role;
