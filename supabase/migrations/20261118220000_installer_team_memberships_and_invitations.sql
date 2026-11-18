-- Phase 2 Step 1 — installer team memberships + invitations
-- Local / review only until explicitly approved for shared/production apply.
--
-- Scope:
--   - Membership roster (one active installer per agent)
--   - Secure invitations (unpredictable token, expiry, revoke)
--   - Transactional RPCs for create/revoke/accept/admin-assign/remove
--
-- Explicitly NOT in this migration:
--   - responsible_installer_id / lead attribution stamps
--   - UI, admin HTTP APIs, commission awards, wallets, payout splits
--   - Auto-transfer on invitation accept (forbidden; admin-controlled only)
--
-- Identity invariant (verified against existing RLS):
--   public.agents.id is the auth user id; auth.uid() = agents.id for the caller.

-- Supabase hosts pgcrypto in the extensions schema (not public).
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;

-- ---------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS public.installer_team_memberships (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  installer_id uuid NOT NULL REFERENCES public.agents (id) ON DELETE RESTRICT,
  agent_id uuid NOT NULL REFERENCES public.agents (id) ON DELETE RESTRICT,
  status text NOT NULL DEFAULT 'active'
    CHECK (status IN ('active', 'ended')),
  source text NOT NULL
    CHECK (source IN ('admin_assign', 'invite_accept', 'transfer')),
  started_at timestamptz NOT NULL DEFAULT now(),
  ended_at timestamptz,
  ended_reason text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT installer_team_memberships_no_self CHECK (installer_id <> agent_id),
  CONSTRAINT installer_team_memberships_ended_shape CHECK (
    (status = 'active' AND ended_at IS NULL)
    OR (status = 'ended' AND ended_at IS NOT NULL)
  )
);

COMMENT ON TABLE public.installer_team_memberships IS
  'Phase 2: installer ↔ agent team membership. At most one active membership per agent.';

CREATE UNIQUE INDEX IF NOT EXISTS installer_team_memberships_one_active_agent
  ON public.installer_team_memberships (agent_id)
  WHERE status = 'active';

CREATE INDEX IF NOT EXISTS installer_team_memberships_installer_active_idx
  ON public.installer_team_memberships (installer_id)
  WHERE status = 'active';

CREATE INDEX IF NOT EXISTS installer_team_memberships_agent_idx
  ON public.installer_team_memberships (agent_id);

CREATE TABLE IF NOT EXISTS public.installer_team_invitations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  installer_id uuid NOT NULL REFERENCES public.agents (id) ON DELETE CASCADE,
  -- sha256(raw_token); raw token returned only at creation time
  token_hash bytea NOT NULL,
  invitee_agent_id uuid REFERENCES public.agents (id) ON DELETE CASCADE,
  status text NOT NULL DEFAULT 'pending'
    CHECK (status IN ('pending', 'accepted', 'revoked', 'expired')),
  expires_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  accepted_at timestamptz,
  revoked_at timestamptz,
  accepted_by_agent_id uuid REFERENCES public.agents (id) ON DELETE SET NULL,
  CONSTRAINT installer_team_invitations_not_self CHECK (
    invitee_agent_id IS NULL OR invitee_agent_id <> installer_id
  )
);

COMMENT ON TABLE public.installer_team_invitations IS
  'Phase 2: team invitations. token_hash only; accept never auto-transfers existing members.';

CREATE UNIQUE INDEX IF NOT EXISTS installer_team_invitations_token_hash_uidx
  ON public.installer_team_invitations (token_hash);

CREATE INDEX IF NOT EXISTS installer_team_invitations_installer_pending_idx
  ON public.installer_team_invitations (installer_id)
  WHERE status = 'pending';

CREATE INDEX IF NOT EXISTS installer_team_invitations_invitee_pending_idx
  ON public.installer_team_invitations (invitee_agent_id)
  WHERE status = 'pending' AND invitee_agent_id IS NOT NULL;

-- ---------------------------------------------------------------------------
-- Privileges: no direct DML for clients; RPCs only
-- ---------------------------------------------------------------------------

ALTER TABLE public.installer_team_memberships ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.installer_team_invitations ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.installer_team_memberships FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.installer_team_invitations FROM PUBLIC, anon, authenticated;

GRANT SELECT ON TABLE public.installer_team_memberships TO authenticated;
GRANT SELECT ON TABLE public.installer_team_invitations TO authenticated;
GRANT ALL ON TABLE public.installer_team_memberships TO service_role;
GRANT ALL ON TABLE public.installer_team_invitations TO service_role;

-- ---------------------------------------------------------------------------
-- RLS (read isolation). Mutations go through SECURITY DEFINER RPCs.
-- ---------------------------------------------------------------------------

DROP POLICY IF EXISTS "Team memberships select own side or admin"
  ON public.installer_team_memberships;
CREATE POLICY "Team memberships select own side or admin"
  ON public.installer_team_memberships
  FOR SELECT
  TO authenticated
  USING (
    installer_id = auth.uid()
    OR agent_id = auth.uid()
    OR public.is_user_admin(auth.uid())
  );

DROP POLICY IF EXISTS "Team invitations select installer invitee or admin"
  ON public.installer_team_invitations;
CREATE POLICY "Team invitations select installer invitee or admin"
  ON public.installer_team_invitations
  FOR SELECT
  TO authenticated
  USING (
    installer_id = auth.uid()
    OR invitee_agent_id = auth.uid()
    OR accepted_by_agent_id = auth.uid()
    OR public.is_user_admin(auth.uid())
  );

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public._team_require_auth_uid()
RETURNS uuid
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
  uid uuid := auth.uid();
BEGIN
  IF uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated'
      USING ERRCODE = '42501';
  END IF;
  RETURN uid;
END;
$$;

CREATE OR REPLACE FUNCTION public._team_agent_row(p_id uuid)
RETURNS public.agents
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  row public.agents;
BEGIN
  SELECT * INTO row FROM public.agents WHERE id = p_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Agent not found'
      USING ERRCODE = 'P0002';
  END IF;
  RETURN row;
END;
$$;

CREATE OR REPLACE FUNCTION public._team_assert_installer(p_id uuid)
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
  IF a.status IS DISTINCT FROM 'approved' OR a.is_installer IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Caller is not an approved installer'
      USING ERRCODE = '42501';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public._team_assert_eligible_invitee(p_id uuid)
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
  IF a.status IS DISTINCT FROM 'approved' THEN
    RAISE EXCEPTION 'Invitee must be an approved agent'
      USING ERRCODE = '42501';
  END IF;
  IF a.is_installer IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'Only non-installer agents may join a team via invitation'
      USING ERRCODE = '42501';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public._team_hash_token(p_token text)
RETURNS bytea
LANGUAGE sql
IMMUTABLE
SET search_path = public, extensions
AS $$
  SELECT extensions.digest(convert_to(p_token, 'UTF8'), 'sha256');
$$;

-- ---------------------------------------------------------------------------
-- End membership (internal)
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public._team_end_membership(
  p_membership_id uuid,
  p_reason text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  UPDATE public.installer_team_memberships
  SET
    status = 'ended',
    ended_at = now(),
    ended_reason = p_reason,
    updated_at = now()
  WHERE id = p_membership_id
    AND status = 'active';
END;
$$;

-- Internal helpers: no client EXECUTE (SECURITY DEFINER must not be callable directly)
REVOKE ALL ON FUNCTION public._team_require_auth_uid() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._team_agent_row(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._team_assert_installer(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._team_assert_eligible_invitee(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._team_hash_token(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._team_end_membership(uuid, text) FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- RPC: create invitation (installer)
-- Returns raw token once; only token_hash is persisted.
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.create_installer_team_invitation(
  p_invitee_agent_id uuid DEFAULT NULL,
  p_expires_in_hours integer DEFAULT 72
)
RETURNS TABLE (
  invitation_id uuid,
  token text,
  expires_at timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_installer uuid := public._team_require_auth_uid();
  v_hours integer := GREATEST(1, LEAST(coalesce(p_expires_in_hours, 72), 168));
  v_token text;
  v_hash bytea;
  v_id uuid;
  v_exp timestamptz;
BEGIN
  PERFORM public._team_assert_installer(v_installer);

  IF p_invitee_agent_id IS NOT NULL THEN
    IF p_invitee_agent_id = v_installer THEN
      RAISE EXCEPTION 'Cannot invite yourself'
        USING ERRCODE = '22023';
    END IF;
    PERFORM public._team_assert_eligible_invitee(p_invitee_agent_id);
  END IF;

  v_token := encode(extensions.gen_random_bytes(32), 'hex');
  v_hash := public._team_hash_token(v_token);
  v_exp := now() + make_interval(hours => v_hours);

  INSERT INTO public.installer_team_invitations (
    installer_id, token_hash, invitee_agent_id, status, expires_at
  ) VALUES (
    v_installer, v_hash, p_invitee_agent_id, 'pending', v_exp
  )
  RETURNING id INTO v_id;

  invitation_id := v_id;
  token := v_token;
  expires_at := v_exp;
  RETURN NEXT;
END;
$$;

REVOKE ALL ON FUNCTION public.create_installer_team_invitation(uuid, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_installer_team_invitation(uuid, integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.create_installer_team_invitation(uuid, integer) TO service_role;

-- ---------------------------------------------------------------------------
-- RPC: revoke invitation (installer or admin)
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.revoke_installer_team_invitation(
  p_invitation_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  uid uuid := public._team_require_auth_uid();
  inv public.installer_team_invitations;
BEGIN
  SELECT * INTO inv
  FROM public.installer_team_invitations
  WHERE id = p_invitation_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invitation not found'
      USING ERRCODE = 'P0002';
  END IF;

  IF inv.installer_id IS DISTINCT FROM uid AND NOT public.is_user_admin(uid) THEN
    RAISE EXCEPTION 'Not allowed to revoke this invitation'
      USING ERRCODE = '42501';
  END IF;

  IF inv.status IS DISTINCT FROM 'pending' THEN
    RAISE EXCEPTION 'Only pending invitations can be revoked'
      USING ERRCODE = '22023';
  END IF;

  UPDATE public.installer_team_invitations
  SET status = 'revoked', revoked_at = now()
  WHERE id = p_invitation_id;
END;
$$;

REVOKE ALL ON FUNCTION public.revoke_installer_team_invitation(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.revoke_installer_team_invitation(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.revoke_installer_team_invitation(uuid) TO service_role;

-- ---------------------------------------------------------------------------
-- RPC: accept invitation
-- NEVER auto-transfers an agent who already has an active membership.
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.accept_installer_team_invitation(
  p_token text
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  uid uuid := public._team_require_auth_uid();
  v_hash bytea;
  inv public.installer_team_invitations;
  v_membership_id uuid;
BEGIN
  IF p_token IS NULL OR length(trim(p_token)) < 32 THEN
    RAISE EXCEPTION 'Invalid invitation token'
      USING ERRCODE = '22023';
  END IF;

  PERFORM public._team_assert_eligible_invitee(uid);

  v_hash := public._team_hash_token(trim(p_token));

  SELECT * INTO inv
  FROM public.installer_team_invitations
  WHERE token_hash = v_hash
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invitation not found'
      USING ERRCODE = 'P0002';
  END IF;

  IF inv.status = 'revoked' THEN
    RAISE EXCEPTION 'Invitation has been revoked'
      USING ERRCODE = '22023';
  END IF;

  IF inv.status = 'accepted' THEN
    RAISE EXCEPTION 'Invitation already accepted'
      USING ERRCODE = '22023';
  END IF;

  IF inv.status = 'expired' OR inv.expires_at <= now() THEN
    UPDATE public.installer_team_invitations
    SET status = 'expired'
    WHERE id = inv.id AND status = 'pending';
    RAISE EXCEPTION 'Invitation has expired'
      USING ERRCODE = '22023';
  END IF;

  IF inv.status IS DISTINCT FROM 'pending' THEN
    RAISE EXCEPTION 'Invitation is not pending'
      USING ERRCODE = '22023';
  END IF;

  IF inv.invitee_agent_id IS NOT NULL AND inv.invitee_agent_id IS DISTINCT FROM uid THEN
    RAISE EXCEPTION 'Invitation is addressed to a different agent'
      USING ERRCODE = '42501';
  END IF;

  IF inv.installer_id = uid THEN
    RAISE EXCEPTION 'Installers cannot accept their own invitations'
      USING ERRCODE = '42501';
  END IF;

  -- Hard rule: existing members require admin-controlled transfer
  IF EXISTS (
    SELECT 1
    FROM public.installer_team_memberships m
    WHERE m.agent_id = uid
      AND m.status = 'active'
  ) THEN
    RAISE EXCEPTION 'AGENT_ALREADY_ON_TEAM: admin transfer required'
      USING ERRCODE = 'P0001';
  END IF;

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

REVOKE ALL ON FUNCTION public.accept_installer_team_invitation(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.accept_installer_team_invitation(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.accept_installer_team_invitation(text) TO service_role;

-- ---------------------------------------------------------------------------
-- RPC: admin assign (direct; may transfer when p_force_transfer)
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.admin_assign_agent_to_installer(
  p_agent_id uuid,
  p_installer_id uuid,
  p_force_transfer boolean DEFAULT false
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  uid uuid := public._team_require_auth_uid();
  existing public.installer_team_memberships;
  v_id uuid;
  v_source text;
BEGIN
  IF NOT public.is_user_admin(uid) THEN
    RAISE EXCEPTION 'Admin only'
      USING ERRCODE = '42501';
  END IF;

  PERFORM public._team_assert_installer(p_installer_id);
  PERFORM public._team_assert_eligible_invitee(p_agent_id);

  IF p_agent_id = p_installer_id THEN
    RAISE EXCEPTION 'Agent and installer must differ'
      USING ERRCODE = '22023';
  END IF;

  SELECT * INTO existing
  FROM public.installer_team_memberships
  WHERE agent_id = p_agent_id
    AND status = 'active'
  FOR UPDATE;

  IF FOUND THEN
    IF existing.installer_id = p_installer_id THEN
      RETURN existing.id;
    END IF;
    IF NOT coalesce(p_force_transfer, false) THEN
      RAISE EXCEPTION 'AGENT_ALREADY_ON_TEAM: set force_transfer to reassign'
        USING ERRCODE = 'P0001';
    END IF;
    PERFORM public._team_end_membership(existing.id, 'admin_transfer');
    v_source := 'transfer';
  ELSE
    v_source := 'admin_assign';
  END IF;

  INSERT INTO public.installer_team_memberships (
    installer_id, agent_id, status, source, started_at
  ) VALUES (
    p_installer_id, p_agent_id, 'active', v_source, now()
  )
  RETURNING id INTO v_id;

  RETURN v_id;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_assign_agent_to_installer(uuid, uuid, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_assign_agent_to_installer(uuid, uuid, boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.admin_assign_agent_to_installer(uuid, uuid, boolean) TO service_role;

-- ---------------------------------------------------------------------------
-- RPC: installer removes agent from own team (end only; no transfer)
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.installer_remove_team_member(
  p_agent_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  uid uuid := public._team_require_auth_uid();
  m public.installer_team_memberships;
BEGIN
  PERFORM public._team_assert_installer(uid);

  SELECT * INTO m
  FROM public.installer_team_memberships
  WHERE installer_id = uid
    AND agent_id = p_agent_id
    AND status = 'active'
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Active membership not found'
      USING ERRCODE = 'P0002';
  END IF;

  PERFORM public._team_end_membership(m.id, 'installer_removed');
END;
$$;

REVOKE ALL ON FUNCTION public.installer_remove_team_member(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.installer_remove_team_member(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.installer_remove_team_member(uuid) TO service_role;

COMMENT ON FUNCTION public.create_installer_team_invitation(uuid, integer) IS
  'Phase 2: installer creates invitation; returns raw token once.';
COMMENT ON FUNCTION public.accept_installer_team_invitation(text) IS
  'Phase 2: eligible non-installer accepts invite; refuses if already on a team.';
COMMENT ON FUNCTION public.admin_assign_agent_to_installer(uuid, uuid, boolean) IS
  'Phase 2: admin direct assign; transfer only when force_transfer=true.';
