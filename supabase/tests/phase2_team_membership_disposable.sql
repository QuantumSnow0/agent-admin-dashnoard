-- Phase 2 Step 1 disposable behavioral harness.
-- Isolated schema phase2_team_test. Do NOT run against production.
--
-- Usage:
--   psql "postgresql://postgres:phase1a_test@127.0.0.1:54329/phase1a" -v ON_ERROR_STOP=1 \
--     -f supabase/tests/phase2_team_membership_disposable.sql

BEGIN;

CREATE EXTENSION IF NOT EXISTS pgcrypto;

DROP SCHEMA IF EXISTS phase2_team_test CASCADE;
CREATE SCHEMA phase2_team_test;

CREATE TABLE phase2_team_test.agents (
  id uuid PRIMARY KEY,
  name text NOT NULL,
  email text NOT NULL UNIQUE,
  status text NOT NULL DEFAULT 'approved',
  is_admin boolean NOT NULL DEFAULT false,
  is_installer boolean NOT NULL DEFAULT true
);

CREATE OR REPLACE FUNCTION phase2_team_test.jwt_uid()
RETURNS uuid LANGUAGE sql STABLE AS $$
  SELECT NULLIF(current_setting('request.jwt.claim.sub', true), '')::uuid;
$$;

CREATE OR REPLACE FUNCTION phase2_team_test.set_jwt(p_sub uuid)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claim.sub', coalesce(p_sub::text, ''), true);
END;
$$;

CREATE OR REPLACE FUNCTION phase2_team_test.is_user_admin(check_user_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = phase2_team_test
AS $$
  SELECT EXISTS (
    SELECT 1 FROM phase2_team_test.agents
    WHERE id = check_user_id AND is_admin = true
  );
$$;

-- Identity invariant under test: agents.id stands in for auth.uid().
CREATE TABLE phase2_team_test.installer_team_memberships (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  installer_id uuid NOT NULL REFERENCES phase2_team_test.agents (id),
  agent_id uuid NOT NULL REFERENCES phase2_team_test.agents (id),
  status text NOT NULL DEFAULT 'active'
    CHECK (status IN ('active', 'ended')),
  source text NOT NULL
    CHECK (source IN ('admin_assign', 'invite_accept', 'transfer')),
  started_at timestamptz NOT NULL DEFAULT now(),
  ended_at timestamptz,
  ended_reason text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT no_self CHECK (installer_id <> agent_id),
  CONSTRAINT ended_shape CHECK (
    (status = 'active' AND ended_at IS NULL)
    OR (status = 'ended' AND ended_at IS NOT NULL)
  )
);

CREATE UNIQUE INDEX phase2_one_active_agent
  ON phase2_team_test.installer_team_memberships (agent_id)
  WHERE status = 'active';

CREATE TABLE phase2_team_test.installer_team_invitations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  installer_id uuid NOT NULL REFERENCES phase2_team_test.agents (id),
  token_hash bytea NOT NULL,
  invitee_agent_id uuid REFERENCES phase2_team_test.agents (id),
  status text NOT NULL DEFAULT 'pending'
    CHECK (status IN ('pending', 'accepted', 'revoked', 'expired')),
  expires_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  accepted_at timestamptz,
  revoked_at timestamptz,
  accepted_by_agent_id uuid REFERENCES phase2_team_test.agents (id)
);

CREATE UNIQUE INDEX phase2_inv_token_hash
  ON phase2_team_test.installer_team_invitations (token_hash);

ALTER TABLE phase2_team_test.installer_team_memberships ENABLE ROW LEVEL SECURITY;
ALTER TABLE phase2_team_test.installer_team_memberships FORCE ROW LEVEL SECURITY;
ALTER TABLE phase2_team_test.installer_team_invitations ENABLE ROW LEVEL SECURITY;
ALTER TABLE phase2_team_test.installer_team_invitations FORCE ROW LEVEL SECURITY;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'phase2_team_rls') THEN
    CREATE ROLE phase2_team_rls NOLOGIN NOSUPERUSER NOBYPASSRLS;
  END IF;
END;
$$;

GRANT USAGE ON SCHEMA phase2_team_test TO phase2_team_rls;
GRANT SELECT ON phase2_team_test.installer_team_memberships TO phase2_team_rls;
GRANT SELECT ON phase2_team_test.installer_team_invitations TO phase2_team_rls;
GRANT EXECUTE ON FUNCTION phase2_team_test.jwt_uid() TO phase2_team_rls;
GRANT EXECUTE ON FUNCTION phase2_team_test.is_user_admin(uuid) TO phase2_team_rls;
GRANT EXECUTE ON FUNCTION phase2_team_test.set_jwt(uuid) TO phase2_team_rls;

CREATE POLICY memberships_select ON phase2_team_test.installer_team_memberships
  FOR SELECT TO phase2_team_rls
  USING (
    installer_id = phase2_team_test.jwt_uid()
    OR agent_id = phase2_team_test.jwt_uid()
    OR phase2_team_test.is_user_admin(phase2_team_test.jwt_uid())
  );

CREATE POLICY invitations_select ON phase2_team_test.installer_team_invitations
  FOR SELECT TO phase2_team_rls
  USING (
    installer_id = phase2_team_test.jwt_uid()
    OR invitee_agent_id = phase2_team_test.jwt_uid()
    OR accepted_by_agent_id = phase2_team_test.jwt_uid()
    OR phase2_team_test.is_user_admin(phase2_team_test.jwt_uid())
  );

-- No direct INSERT policies for authenticated-style clients (owner bypasses RLS
-- unless FORCE; FORCE is on, so only SECURITY DEFINER writers succeed).

CREATE OR REPLACE FUNCTION phase2_team_test.hash_token(p_token text)
RETURNS bytea LANGUAGE sql IMMUTABLE AS $$
  SELECT public.digest(convert_to(p_token, 'UTF8'), 'sha256');
$$;

CREATE OR REPLACE FUNCTION phase2_team_test.require_uid()
RETURNS uuid LANGUAGE plpgsql STABLE AS $$
DECLARE uid uuid := phase2_team_test.jwt_uid();
BEGIN
  IF uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = '42501';
  END IF;
  RETURN uid;
END;
$$;

CREATE OR REPLACE FUNCTION phase2_team_test.assert_installer(p_id uuid)
RETURNS void LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = phase2_team_test AS $$
DECLARE a phase2_team_test.agents;
BEGIN
  SELECT * INTO a FROM phase2_team_test.agents WHERE id = p_id;
  IF NOT FOUND OR a.status IS DISTINCT FROM 'approved' OR a.is_installer IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Caller is not an approved installer' USING ERRCODE = '42501';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION phase2_team_test.assert_eligible_invitee(p_id uuid)
RETURNS void LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = phase2_team_test AS $$
DECLARE a phase2_team_test.agents;
BEGIN
  SELECT * INTO a FROM phase2_team_test.agents WHERE id = p_id;
  IF NOT FOUND OR a.status IS DISTINCT FROM 'approved' THEN
    RAISE EXCEPTION 'Invitee must be an approved agent' USING ERRCODE = '42501';
  END IF;
  IF a.is_installer IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'Only non-installer agents may join a team via invitation'
      USING ERRCODE = '42501';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION phase2_team_test.end_membership(p_id uuid, p_reason text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = phase2_team_test AS $$
BEGIN
  UPDATE phase2_team_test.installer_team_memberships
  SET status = 'ended', ended_at = now(), ended_reason = p_reason, updated_at = now()
  WHERE id = p_id AND status = 'active';
END;
$$;

CREATE OR REPLACE FUNCTION phase2_team_test.create_invitation(
  p_invitee_agent_id uuid DEFAULT NULL,
  p_expires_in_hours integer DEFAULT 72
)
RETURNS TABLE (invitation_id uuid, token text, expires_at timestamptz)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = phase2_team_test, public AS $$
DECLARE
  v_installer uuid := phase2_team_test.require_uid();
  v_token text;
  v_hash bytea;
  v_id uuid;
  v_exp timestamptz;
BEGIN
  PERFORM phase2_team_test.assert_installer(v_installer);
  IF p_invitee_agent_id IS NOT NULL THEN
    PERFORM phase2_team_test.assert_eligible_invitee(p_invitee_agent_id);
  END IF;
  v_token := encode(public.gen_random_bytes(32), 'hex');
  v_hash := phase2_team_test.hash_token(v_token);
  v_exp := now() + make_interval(hours => GREATEST(1, LEAST(coalesce(p_expires_in_hours, 72), 168)));
  INSERT INTO phase2_team_test.installer_team_invitations (
    installer_id, token_hash, invitee_agent_id, status, expires_at
  ) VALUES (v_installer, v_hash, p_invitee_agent_id, 'pending', v_exp)
  RETURNING id INTO v_id;
  invitation_id := v_id; token := v_token; expires_at := v_exp;
  RETURN NEXT;
END;
$$;

CREATE OR REPLACE FUNCTION phase2_team_test.revoke_invitation(p_invitation_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = phase2_team_test AS $$
DECLARE
  uid uuid := phase2_team_test.require_uid();
  inv phase2_team_test.installer_team_invitations;
BEGIN
  SELECT * INTO inv FROM phase2_team_test.installer_team_invitations WHERE id = p_invitation_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Invitation not found' USING ERRCODE = 'P0002'; END IF;
  IF inv.installer_id IS DISTINCT FROM uid AND NOT phase2_team_test.is_user_admin(uid) THEN
    RAISE EXCEPTION 'Not allowed to revoke this invitation' USING ERRCODE = '42501';
  END IF;
  IF inv.status IS DISTINCT FROM 'pending' THEN
    RAISE EXCEPTION 'Only pending invitations can be revoked' USING ERRCODE = '22023';
  END IF;
  UPDATE phase2_team_test.installer_team_invitations
  SET status = 'revoked', revoked_at = now() WHERE id = p_invitation_id;
END;
$$;

CREATE OR REPLACE FUNCTION phase2_team_test.accept_invitation(p_token text)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = phase2_team_test AS $$
DECLARE
  uid uuid := phase2_team_test.require_uid();
  v_hash bytea;
  inv phase2_team_test.installer_team_invitations;
  v_membership_id uuid;
BEGIN
  PERFORM phase2_team_test.assert_eligible_invitee(uid);
  v_hash := phase2_team_test.hash_token(trim(p_token));
  SELECT * INTO inv FROM phase2_team_test.installer_team_invitations WHERE token_hash = v_hash FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Invitation not found' USING ERRCODE = 'P0002'; END IF;
  IF inv.status = 'revoked' THEN RAISE EXCEPTION 'Invitation has been revoked' USING ERRCODE = '22023'; END IF;
  IF inv.status = 'accepted' THEN RAISE EXCEPTION 'Invitation already accepted' USING ERRCODE = '22023'; END IF;
  IF inv.status = 'expired' OR inv.expires_at <= now() THEN
    UPDATE phase2_team_test.installer_team_invitations SET status = 'expired'
    WHERE id = inv.id AND status = 'pending';
    RAISE EXCEPTION 'Invitation has expired' USING ERRCODE = '22023';
  END IF;
  IF inv.invitee_agent_id IS NOT NULL AND inv.invitee_agent_id IS DISTINCT FROM uid THEN
    RAISE EXCEPTION 'Invitation is addressed to a different agent' USING ERRCODE = '42501';
  END IF;
  IF EXISTS (
    SELECT 1 FROM phase2_team_test.installer_team_memberships m
    WHERE m.agent_id = uid AND m.status = 'active'
  ) THEN
    RAISE EXCEPTION 'AGENT_ALREADY_ON_TEAM: admin transfer required' USING ERRCODE = 'P0001';
  END IF;
  INSERT INTO phase2_team_test.installer_team_memberships (
    installer_id, agent_id, status, source, started_at
  ) VALUES (inv.installer_id, uid, 'active', 'invite_accept', now())
  RETURNING id INTO v_membership_id;
  UPDATE phase2_team_test.installer_team_invitations
  SET status = 'accepted', accepted_at = now(), accepted_by_agent_id = uid,
      invitee_agent_id = coalesce(invitee_agent_id, uid)
  WHERE id = inv.id;
  RETURN v_membership_id;
EXCEPTION
  WHEN unique_violation THEN
    RAISE EXCEPTION 'AGENT_ALREADY_ON_TEAM: admin transfer required' USING ERRCODE = 'P0001';
END;
$$;

CREATE OR REPLACE FUNCTION phase2_team_test.admin_assign(
  p_agent_id uuid,
  p_installer_id uuid,
  p_force_transfer boolean DEFAULT false
)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = phase2_team_test AS $$
DECLARE
  uid uuid := phase2_team_test.require_uid();
  existing phase2_team_test.installer_team_memberships;
  v_id uuid;
  v_source text;
BEGIN
  IF NOT phase2_team_test.is_user_admin(uid) THEN
    RAISE EXCEPTION 'Admin only' USING ERRCODE = '42501';
  END IF;
  PERFORM phase2_team_test.assert_installer(p_installer_id);
  PERFORM phase2_team_test.assert_eligible_invitee(p_agent_id);
  SELECT * INTO existing FROM phase2_team_test.installer_team_memberships
  WHERE agent_id = p_agent_id AND status = 'active' FOR UPDATE;
  IF FOUND THEN
    IF existing.installer_id = p_installer_id THEN RETURN existing.id; END IF;
    IF NOT coalesce(p_force_transfer, false) THEN
      RAISE EXCEPTION 'AGENT_ALREADY_ON_TEAM: set force_transfer to reassign' USING ERRCODE = 'P0001';
    END IF;
    PERFORM phase2_team_test.end_membership(existing.id, 'admin_transfer');
    v_source := 'transfer';
  ELSE
    v_source := 'admin_assign';
  END IF;
  INSERT INTO phase2_team_test.installer_team_memberships (
    installer_id, agent_id, status, source, started_at
  ) VALUES (p_installer_id, p_agent_id, 'active', v_source, now())
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

-- Seed actors
-- I1, I2 installers; A1, A2, A3 non-installers; ADM admin; PEND pending; INST installer-as-invitee
INSERT INTO phase2_team_test.agents (id, name, email, status, is_admin, is_installer) VALUES
  ('11111111-1111-1111-1111-111111111111', 'Installer One', 'i1@test', 'approved', false, true),
  ('22222222-2222-2222-2222-222222222222', 'Installer Two', 'i2@test', 'approved', false, true),
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1', 'Agent One', 'a1@test', 'approved', false, false),
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa2', 'Agent Two', 'a2@test', 'approved', false, false),
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa3', 'Agent Three', 'a3@test', 'approved', false, false),
  ('dddddddd-dddd-dddd-dddd-dddddddddddd', 'Admin', 'adm@test', 'approved', true, true),
  ('eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee', 'Pending', 'pend@test', 'pending', false, false),
  ('ffffffff-ffff-ffff-ffff-ffffffffffff', 'Installer Not Eligible', 'inel@test', 'approved', false, true);

DO $$
DECLARE
  i1 uuid := '11111111-1111-1111-1111-111111111111';
  i2 uuid := '22222222-2222-2222-2222-222222222222';
  a1 uuid := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1';
  a2 uuid := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa2';
  a3 uuid := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa3';
  adm uuid := 'dddddddd-dddd-dddd-dddd-dddddddddddd';
  pend uuid := 'eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee';
  inel uuid := 'ffffffff-ffff-ffff-ffff-ffffffffffff';
  inv record;
  inv2 record;
  mid uuid;
  mid2 uuid;
  cnt integer;
  blocked boolean;
  seen_ids uuid[];
BEGIN
  -- Identity: agents.id is the JWT subject used as auth.uid() stand-in
  PERFORM phase2_team_test.set_jwt(a1);
  IF phase2_team_test.jwt_uid() IS DISTINCT FROM a1 THEN
    RAISE EXCEPTION 'FAIL identity: jwt_uid mismatch';
  END IF;

  -- 1) Installer creates open invitation
  PERFORM phase2_team_test.set_jwt(i1);
  SELECT * INTO inv FROM phase2_team_test.create_invitation(NULL, 72);
  IF inv.token IS NULL OR length(inv.token) < 64 THEN
    RAISE EXCEPTION 'FAIL 1: token too short';
  END IF;
  IF EXISTS (
    SELECT 1 FROM phase2_team_test.installer_team_invitations
    WHERE id = inv.invitation_id AND token_hash = convert_to(inv.token, 'UTF8')
  ) THEN
    RAISE EXCEPTION 'FAIL 1b: raw token stored instead of hash';
  END IF;

  -- 2) Eligible non-installer accepts open invite
  PERFORM phase2_team_test.set_jwt(a1);
  mid := phase2_team_test.accept_invitation(inv.token);
  SELECT count(*) INTO cnt FROM phase2_team_test.installer_team_memberships
  WHERE agent_id = a1 AND status = 'active' AND installer_id = i1;
  IF cnt <> 1 THEN RAISE EXCEPTION 'FAIL 2: membership not created'; END IF;

  -- 3) Uniqueness: second active membership blocked by accept
  PERFORM phase2_team_test.set_jwt(i2);
  SELECT * INTO inv2 FROM phase2_team_test.create_invitation(NULL, 72);
  PERFORM phase2_team_test.set_jwt(a1);
  blocked := false;
  BEGIN
    PERFORM phase2_team_test.accept_invitation(inv2.token);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE 'AGENT_ALREADY_ON_TEAM%' THEN blocked := true; ELSE RAISE; END IF;
  END;
  IF NOT blocked THEN RAISE EXCEPTION 'FAIL 3: accept auto-transferred or allowed second team'; END IF;

  -- 4) Admin assign without force_transfer refused
  PERFORM phase2_team_test.set_jwt(adm);
  blocked := false;
  BEGIN
    PERFORM phase2_team_test.admin_assign(a1, i2, false);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE 'AGENT_ALREADY_ON_TEAM%' THEN blocked := true; ELSE RAISE; END IF;
  END;
  IF NOT blocked THEN RAISE EXCEPTION 'FAIL 4: admin assign without force succeeded'; END IF;

  -- 5) Admin force transfer ends old, creates new; history preserved
  mid2 := phase2_team_test.admin_assign(a1, i2, true);
  SELECT count(*) INTO cnt FROM phase2_team_test.installer_team_memberships
  WHERE agent_id = a1 AND status = 'ended' AND installer_id = i1;
  IF cnt < 1 THEN RAISE EXCEPTION 'FAIL 5: prior membership not ended'; END IF;
  SELECT count(*) INTO cnt FROM phase2_team_test.installer_team_memberships
  WHERE id = mid2 AND status = 'active' AND installer_id = i2 AND source = 'transfer';
  IF cnt <> 1 THEN RAISE EXCEPTION 'FAIL 5b: transfer membership missing'; END IF;

  -- 6) Expired invitation
  PERFORM phase2_team_test.set_jwt(i1);
  SELECT * INTO inv FROM phase2_team_test.create_invitation(NULL, 1);
  UPDATE phase2_team_test.installer_team_invitations
  SET expires_at = now() - interval '1 minute' WHERE id = inv.invitation_id;
  PERFORM phase2_team_test.set_jwt(a2);
  blocked := false;
  BEGIN
    PERFORM phase2_team_test.accept_invitation(inv.token);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%expired%' THEN blocked := true; ELSE RAISE; END IF;
  END;
  IF NOT blocked THEN RAISE EXCEPTION 'FAIL 6: expired invite accepted'; END IF;

  -- 7) Revoked invitation
  PERFORM phase2_team_test.set_jwt(i1);
  SELECT * INTO inv FROM phase2_team_test.create_invitation(NULL, 72);
  PERFORM phase2_team_test.revoke_invitation(inv.invitation_id);
  PERFORM phase2_team_test.set_jwt(a2);
  blocked := false;
  BEGIN
    PERFORM phase2_team_test.accept_invitation(inv.token);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%revoked%' THEN blocked := true; ELSE RAISE; END IF;
  END;
  IF NOT blocked THEN RAISE EXCEPTION 'FAIL 7: revoked invite accepted'; END IF;

  -- 8) Pending agent rejected
  PERFORM phase2_team_test.set_jwt(i1);
  SELECT * INTO inv FROM phase2_team_test.create_invitation(NULL, 72);
  PERFORM phase2_team_test.set_jwt(pend);
  blocked := false;
  BEGIN
    PERFORM phase2_team_test.accept_invitation(inv.token);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%approved%' OR SQLERRM LIKE '%non-installer%' THEN blocked := true; ELSE RAISE; END IF;
  END;
  IF NOT blocked THEN RAISE EXCEPTION 'FAIL 8: pending agent accepted'; END IF;

  -- 9) Installer cannot accept as invitee
  PERFORM phase2_team_test.set_jwt(inel);
  blocked := false;
  BEGIN
    PERFORM phase2_team_test.accept_invitation(inv.token);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%non-installer%' THEN blocked := true; ELSE RAISE; END IF;
  END;
  IF NOT blocked THEN RAISE EXCEPTION 'FAIL 9: installer accepted invite'; END IF;

  -- 10) Targeted invite wrong agent rejected
  PERFORM phase2_team_test.set_jwt(i1);
  SELECT * INTO inv FROM phase2_team_test.create_invitation(a2, 72);
  PERFORM phase2_team_test.set_jwt(a3);
  blocked := false;
  BEGIN
    PERFORM phase2_team_test.accept_invitation(inv.token);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%different agent%' THEN blocked := true; ELSE RAISE; END IF;
  END;
  IF NOT blocked THEN RAISE EXCEPTION 'FAIL 10: wrong agent accepted targeted invite'; END IF;

  -- 11) Targeted invite correct agent ok
  PERFORM phase2_team_test.set_jwt(a2);
  mid := phase2_team_test.accept_invitation(inv.token);
  SELECT count(*) INTO cnt FROM phase2_team_test.installer_team_memberships
  WHERE agent_id = a2 AND installer_id = i1 AND status = 'active';
  IF cnt <> 1 THEN RAISE EXCEPTION 'FAIL 11: targeted accept failed'; END IF;

  -- 12) Concurrent-style double accept of same token
  PERFORM phase2_team_test.set_jwt(i1);
  SELECT * INTO inv FROM phase2_team_test.create_invitation(NULL, 72);
  PERFORM phase2_team_test.set_jwt(a3);
  mid := phase2_team_test.accept_invitation(inv.token);
  blocked := false;
  BEGIN
    PERFORM phase2_team_test.accept_invitation(inv.token);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%already accepted%' OR SQLERRM LIKE 'AGENT_ALREADY_ON_TEAM%' THEN
      blocked := true;
    ELSE
      RAISE;
    END IF;
  END;
  IF NOT blocked THEN RAISE EXCEPTION 'FAIL 12: double accept succeeded'; END IF;

  -- 13) RLS isolation: agent a2 cannot see a3 membership (non-superuser role)
  EXECUTE 'SET LOCAL ROLE phase2_team_rls';
  PERFORM phase2_team_test.set_jwt(a2);
  SELECT coalesce(array_agg(id), ARRAY[]::uuid[]) INTO seen_ids
  FROM phase2_team_test.installer_team_memberships;
  IF mid = ANY (seen_ids) THEN
    RAISE EXCEPTION 'FAIL 13: a2 can see a3 membership';
  END IF;

  -- 14) Installer i1 sees own roster members (a2)
  PERFORM phase2_team_test.set_jwt(i1);
  SELECT count(*) INTO cnt FROM phase2_team_test.installer_team_memberships
  WHERE status = 'active' AND agent_id = a2;
  IF cnt <> 1 THEN RAISE EXCEPTION 'FAIL 14: installer cannot see active member'; END IF;
  EXECUTE 'RESET ROLE';

  -- 15) Non-installer cannot create invitations
  PERFORM phase2_team_test.set_jwt(a2);
  blocked := false;
  BEGIN
    PERFORM phase2_team_test.create_invitation(NULL, 72);
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE '%installer%' THEN blocked := true; ELSE RAISE; END IF;
  END;
  IF NOT blocked THEN RAISE EXCEPTION 'FAIL 15: non-installer created invite'; END IF;

  -- 16) Unique index: direct insert of second active membership fails
  blocked := false;
  BEGIN
    INSERT INTO phase2_team_test.installer_team_memberships (
      installer_id, agent_id, status, source
    ) VALUES (i1, a2, 'active', 'admin_assign');
  EXCEPTION WHEN unique_violation THEN
    blocked := true;
  END;
  IF NOT blocked THEN RAISE EXCEPTION 'FAIL 16: unique active membership not enforced'; END IF;

  RAISE NOTICE 'Phase 2 Step 1 disposable team membership assertions PASSED (16 checks)';
END;
$$;

DROP SCHEMA phase2_team_test CASCADE;

COMMIT;
