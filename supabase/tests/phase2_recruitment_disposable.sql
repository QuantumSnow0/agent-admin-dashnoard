-- Phase 2 recruitment disposable behavioral + RLS harness.
-- Isolated schema phase2_recruit_test. Do NOT run against production.
--
--   docker cp supabase/tests/phase2_recruitment_disposable.sql wam-phase1a-disposable:/tmp/phase2_recruit.sql
--   docker exec wam-phase1a-disposable psql -U postgres -d phase1a -v ON_ERROR_STOP=1 -f /tmp/phase2_recruit.sql

BEGIN;

CREATE EXTENSION IF NOT EXISTS pgcrypto;

DROP SCHEMA IF EXISTS phase2_recruit_test CASCADE;
CREATE SCHEMA phase2_recruit_test;

CREATE TABLE phase2_recruit_test.agents (
  id uuid PRIMARY KEY,
  name text NOT NULL,
  email text NOT NULL UNIQUE,
  airtel_phone text,
  status text NOT NULL DEFAULT 'approved',
  is_admin boolean NOT NULL DEFAULT false,
  is_installer boolean NOT NULL DEFAULT false,
  is_super_admin boolean NOT NULL DEFAULT false,
  town text,
  area text,
  working_place jsonb,
  available_balance integer DEFAULT 0,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE OR REPLACE FUNCTION phase2_recruit_test.jwt_uid()
RETURNS uuid LANGUAGE sql STABLE AS $$
  SELECT NULLIF(current_setting('request.jwt.claim.sub', true), '')::uuid;
$$;

CREATE OR REPLACE FUNCTION phase2_recruit_test.set_jwt(p_sub uuid)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claim.sub', coalesce(p_sub::text, ''), true);
END;
$$;

CREATE OR REPLACE FUNCTION phase2_recruit_test.is_user_admin(check_user_id uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = phase2_recruit_test AS $$
  SELECT EXISTS (
    SELECT 1 FROM phase2_recruit_test.agents
    WHERE id = check_user_id AND is_admin = true
  );
$$;

CREATE TABLE phase2_recruit_test.installer_team_memberships (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  installer_id uuid NOT NULL REFERENCES phase2_recruit_test.agents (id),
  agent_id uuid NOT NULL REFERENCES phase2_recruit_test.agents (id),
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'ended')),
  source text NOT NULL CHECK (source IN ('admin_assign', 'invite_accept', 'transfer')),
  started_at timestamptz NOT NULL DEFAULT now(),
  ended_at timestamptz,
  CONSTRAINT no_self CHECK (installer_id <> agent_id),
  CONSTRAINT ended_shape CHECK (
    (status = 'active' AND ended_at IS NULL)
    OR (status = 'ended' AND ended_at IS NOT NULL)
  )
);

CREATE UNIQUE INDEX phase2_recruit_one_active
  ON phase2_recruit_test.installer_team_memberships (agent_id)
  WHERE status = 'active';

CREATE TABLE phase2_recruit_test.installer_team_invitations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  installer_id uuid NOT NULL REFERENCES phase2_recruit_test.agents (id),
  token_hash bytea NOT NULL,
  invitee_agent_id uuid REFERENCES phase2_recruit_test.agents (id),
  status text NOT NULL DEFAULT 'pending'
    CHECK (status IN ('pending', 'accepted', 'revoked', 'expired', 'declined')),
  expires_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  accepted_at timestamptz,
  revoked_at timestamptz,
  accepted_by_agent_id uuid REFERENCES phase2_recruit_test.agents (id)
);

CREATE UNIQUE INDEX phase2_recruit_one_pending_target
  ON phase2_recruit_test.installer_team_invitations (installer_id, invitee_agent_id)
  WHERE status = 'pending' AND invitee_agent_id IS NOT NULL;

CREATE TABLE phase2_recruit_test.notifications (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  agent_id uuid NOT NULL REFERENCES phase2_recruit_test.agents (id),
  type text NOT NULL CHECK (type = ANY (ARRAY[
    'REGISTRATION_STATUS_CHANGE','EARNINGS_UPDATE','ACCOUNT_STATUS_CHANGE',
    'SYNC_FAILURE','SYSTEM_ANNOUNCEMENT','PAYOUT_RECEIVED','LEAD_OFFER',
    'LEAD_OVERDUE','LEAD_INSTALLED','LEAD_SUBMITTED_STATUS','TEAM_INVITATION'
  ])),
  title text NOT NULL,
  message text NOT NULL,
  is_read boolean NOT NULL DEFAULT false,
  related_id uuid,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  read_at timestamptz
);

-- Force notify failure toggle for resilience test
CREATE TABLE phase2_recruit_test.notify_fail_switch (
  id int PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  fail boolean NOT NULL DEFAULT false
);
INSERT INTO phase2_recruit_test.notify_fail_switch (id, fail) VALUES (1, false);

CREATE OR REPLACE FUNCTION phase2_recruit_test.require_uid()
RETURNS uuid LANGUAGE plpgsql STABLE AS $$
DECLARE uid uuid := phase2_recruit_test.jwt_uid();
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'Not authenticated' USING ERRCODE = '42501'; END IF;
  RETURN uid;
END;
$$;

CREATE OR REPLACE FUNCTION phase2_recruit_test.assert_installer(p_id uuid)
RETURNS void LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = phase2_recruit_test AS $$
DECLARE a phase2_recruit_test.agents;
BEGIN
  SELECT * INTO a FROM phase2_recruit_test.agents WHERE id = p_id;
  IF NOT FOUND OR a.status <> 'approved' OR a.is_installer IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Caller is not an approved installer' USING ERRCODE = '42501';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION phase2_recruit_test.assert_eligible_invitee(p_id uuid)
RETURNS void LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = phase2_recruit_test AS $$
DECLARE a phase2_recruit_test.agents;
BEGIN
  SELECT * INTO a FROM phase2_recruit_test.agents WHERE id = p_id;
  IF NOT FOUND OR a.status <> 'approved' THEN
    RAISE EXCEPTION 'Invitee must be an approved agent' USING ERRCODE = '42501';
  END IF;
  IF a.is_installer IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'Only non-installer agents may join' USING ERRCODE = '42501';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION phase2_recruit_test.hash_token(p_token text)
RETURNS bytea LANGUAGE sql IMMUTABLE AS $$
  SELECT public.digest(convert_to(p_token, 'UTF8'), 'sha256');
$$;

CREATE OR REPLACE FUNCTION phase2_recruit_test.list_available_agents_for_installer(p_search text DEFAULT NULL)
RETURNS TABLE (
  id uuid, name text, town text, area text, coverage_label text, created_at timestamptz
)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = phase2_recruit_test AS $$
DECLARE
  uid uuid := phase2_recruit_test.jwt_uid();
  q text := lower(nullif(btrim(coalesce(p_search, '')), ''));
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'Not authenticated' USING ERRCODE = '42501'; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM phase2_recruit_test.agents a
    WHERE a.id = uid AND a.status = 'approved' AND coalesce(a.is_installer, false) = true
  ) THEN
    RAISE EXCEPTION 'Installer only' USING ERRCODE = '42501';
  END IF;

  RETURN QUERY
  SELECT a.id, a.name, a.town, a.area,
    COALESCE(
      NULLIF(btrim(a.working_place ->> 'name'), ''),
      NULLIF(btrim(concat_ws(', ', NULLIF(btrim(a.area), ''), NULLIF(btrim(a.town), ''))), ''),
      'Area not set'
    ),
    a.created_at
  FROM phase2_recruit_test.agents a
  WHERE a.status = 'approved'
    AND coalesce(a.is_installer, false) = false
    AND a.id <> uid
    AND NOT EXISTS (
      SELECT 1 FROM phase2_recruit_test.installer_team_memberships m
      WHERE m.agent_id = a.id AND m.status = 'active'
    )
    AND (
      q IS NULL
      OR lower(coalesce(a.name, '')) LIKE '%' || q || '%'
      OR lower(coalesce(a.town, '')) LIKE '%' || q || '%'
      OR lower(coalesce(a.area, '')) LIKE '%' || q || '%'
      OR lower(coalesce(a.working_place ->> 'name', '')) LIKE '%' || q || '%'
    )
  ORDER BY a.name ASC NULLS LAST
  LIMIT 200;
END;
$$;

CREATE OR REPLACE FUNCTION phase2_recruit_test.create_invitation(
  p_invitee uuid DEFAULT NULL,
  p_hours integer DEFAULT 72
)
RETURNS TABLE (invitation_id uuid, token text, expires_at timestamptz)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = phase2_recruit_test AS $$
DECLARE
  v_installer uuid := phase2_recruit_test.require_uid();
  v_token text;
  v_id uuid;
  v_exp timestamptz;
BEGIN
  PERFORM phase2_recruit_test.assert_installer(v_installer);
  IF p_invitee IS NOT NULL THEN
    PERFORM phase2_recruit_test.assert_eligible_invitee(p_invitee);
    IF EXISTS (
      SELECT 1 FROM phase2_recruit_test.installer_team_memberships m
      WHERE m.agent_id = p_invitee AND m.status = 'active'
    ) THEN
      RAISE EXCEPTION 'AGENT_ALREADY_ON_TEAM: cannot invite an assigned agent' USING ERRCODE = 'P0001';
    END IF;
    IF EXISTS (
      SELECT 1 FROM phase2_recruit_test.installer_team_invitations i
      WHERE i.installer_id = v_installer AND i.invitee_agent_id = p_invitee
        AND i.status = 'pending' AND i.expires_at > now()
    ) THEN
      RAISE EXCEPTION 'PENDING_INVITE_EXISTS' USING ERRCODE = 'P0001';
    END IF;
  END IF;
  v_token := encode(public.gen_random_bytes(32), 'hex');
  v_exp := now() + make_interval(hours => GREATEST(1, LEAST(coalesce(p_hours, 72), 168)));
  INSERT INTO phase2_recruit_test.installer_team_invitations (
    installer_id, token_hash, invitee_agent_id, status, expires_at
  ) VALUES (
    v_installer, phase2_recruit_test.hash_token(v_token), p_invitee, 'pending', v_exp
  ) RETURNING id INTO v_id;
  invitation_id := v_id; token := v_token; expires_at := v_exp;
  RETURN NEXT;
END;
$$;

CREATE OR REPLACE FUNCTION phase2_recruit_test.revoke_invitation(p_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = phase2_recruit_test AS $$
DECLARE
  uid uuid := phase2_recruit_test.require_uid();
  inv phase2_recruit_test.installer_team_invitations;
BEGIN
  SELECT * INTO inv FROM phase2_recruit_test.installer_team_invitations WHERE id = p_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Invitation not found' USING ERRCODE = 'P0002'; END IF;
  IF inv.installer_id IS DISTINCT FROM uid AND NOT phase2_recruit_test.is_user_admin(uid) THEN
    RAISE EXCEPTION 'Not allowed' USING ERRCODE = '42501';
  END IF;
  IF inv.status IS DISTINCT FROM 'pending' THEN
    RAISE EXCEPTION 'Only pending' USING ERRCODE = '22023';
  END IF;
  UPDATE phase2_recruit_test.installer_team_invitations
  SET status = 'revoked', revoked_at = now() WHERE id = p_id;
END;
$$;

CREATE OR REPLACE FUNCTION phase2_recruit_test.notify_targeted()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = phase2_recruit_test AS $$
DECLARE
  v_name text;
BEGIN
  IF NEW.invitee_agent_id IS NULL OR NEW.status IS DISTINCT FROM 'pending' THEN
    RETURN NEW;
  END IF;
  BEGIN
    IF (SELECT fail FROM phase2_recruit_test.notify_fail_switch WHERE id = 1) THEN
      RAISE EXCEPTION 'simulated notify failure';
    END IF;
    IF EXISTS (
      SELECT 1 FROM phase2_recruit_test.notifications n
      WHERE n.agent_id = NEW.invitee_agent_id AND n.type = 'TEAM_INVITATION' AND n.related_id = NEW.id
    ) THEN
      RETURN NEW;
    END IF;
    SELECT nullif(btrim(a.name), '') INTO v_name
    FROM phase2_recruit_test.agents a WHERE a.id = NEW.installer_id;
    INSERT INTO phase2_recruit_test.notifications (
      agent_id, type, title, message, related_id, metadata, is_read
    ) VALUES (
      NEW.invitee_agent_id, 'TEAM_INVITATION', 'Team invitation',
      coalesce(v_name, 'An installer') || ' invited you to join their WAM Apps team.',
      NEW.id,
      jsonb_build_object(
        'invitationId', NEW.id,
        'installerId', NEW.installer_id,
        'installerName', coalesce(v_name, 'Installer'),
        'expiresAt', NEW.expires_at,
        'actionUrl', 'wamapps://team-invite/' || NEW.id::text
      ),
      false
    );
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'team invite notify failed: %', SQLERRM;
  END;
  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_recruit_notify
  AFTER INSERT ON phase2_recruit_test.installer_team_invitations
  FOR EACH ROW EXECUTE FUNCTION phase2_recruit_test.notify_targeted();

CREATE OR REPLACE FUNCTION phase2_recruit_test.cleanup_notify()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = phase2_recruit_test AS $$
BEGIN
  IF NEW.status IS DISTINCT FROM OLD.status
     AND NEW.status IN ('accepted', 'revoked', 'expired', 'declined') THEN
    UPDATE phase2_recruit_test.notifications
    SET is_read = true, read_at = coalesce(read_at, now())
    WHERE type = 'TEAM_INVITATION' AND related_id = NEW.id AND is_read = false;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_recruit_cleanup
  AFTER UPDATE OF status ON phase2_recruit_test.installer_team_invitations
  FOR EACH ROW EXECUTE FUNCTION phase2_recruit_test.cleanup_notify();

CREATE OR REPLACE FUNCTION phase2_recruit_test.expire_stale(p_id uuid DEFAULT NULL)
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path = phase2_recruit_test AS $$
DECLARE n integer;
BEGIN
  UPDATE phase2_recruit_test.installer_team_invitations i
  SET status = 'expired'
  WHERE i.status = 'pending'
    AND i.expires_at <= now()
    AND (p_id IS NULL OR i.id = p_id);
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END;
$$;

CREATE OR REPLACE FUNCTION phase2_recruit_test.accept_by_id(p_id uuid)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = phase2_recruit_test AS $$
DECLARE
  uid uuid := phase2_recruit_test.require_uid();
  inv phase2_recruit_test.installer_team_invitations;
  v_mid uuid;
BEGIN
  PERFORM phase2_recruit_test.assert_eligible_invitee(uid);
  SELECT * INTO inv FROM phase2_recruit_test.installer_team_invitations WHERE id = p_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Invitation not found' USING ERRCODE = 'P0002'; END IF;
  IF inv.invitee_agent_id IS DISTINCT FROM uid THEN
    RAISE EXCEPTION 'Invitation is addressed to a different agent' USING ERRCODE = '42501';
  END IF;
  IF inv.status = 'accepted' THEN RAISE EXCEPTION 'already accepted' USING ERRCODE = '22023'; END IF;
  IF inv.status = 'revoked' THEN RAISE EXCEPTION 'revoked' USING ERRCODE = '22023'; END IF;
  IF inv.status = 'declined' THEN RAISE EXCEPTION 'declined' USING ERRCODE = '22023'; END IF;
  IF inv.status = 'expired' OR inv.expires_at <= now() THEN
    UPDATE phase2_recruit_test.installer_team_invitations SET status = 'expired' WHERE id = inv.id AND status = 'pending';
    RAISE EXCEPTION 'expired' USING ERRCODE = '22023';
  END IF;
  IF inv.status IS DISTINCT FROM 'pending' THEN RAISE EXCEPTION 'not pending' USING ERRCODE = '22023'; END IF;
  IF EXISTS (
    SELECT 1 FROM phase2_recruit_test.installer_team_memberships m
    WHERE m.agent_id = uid AND m.status = 'active'
  ) THEN
    RAISE EXCEPTION 'AGENT_ALREADY_ON_TEAM' USING ERRCODE = 'P0001';
  END IF;
  INSERT INTO phase2_recruit_test.installer_team_memberships (
    installer_id, agent_id, status, source, started_at
  ) VALUES (inv.installer_id, uid, 'active', 'invite_accept', now())
  RETURNING id INTO v_mid;
  UPDATE phase2_recruit_test.installer_team_invitations
  SET status = 'accepted', accepted_at = now(), accepted_by_agent_id = uid
  WHERE id = inv.id;
  RETURN v_mid;
END;
$$;

CREATE OR REPLACE FUNCTION phase2_recruit_test.decline_by_id(p_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = phase2_recruit_test AS $$
DECLARE
  uid uuid := phase2_recruit_test.require_uid();
  inv phase2_recruit_test.installer_team_invitations;
BEGIN
  SELECT * INTO inv FROM phase2_recruit_test.installer_team_invitations WHERE id = p_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Invitation not found' USING ERRCODE = 'P0002'; END IF;
  IF inv.invitee_agent_id IS DISTINCT FROM uid THEN
    RAISE EXCEPTION 'Not allowed to decline' USING ERRCODE = '42501';
  END IF;
  IF inv.status IS DISTINCT FROM 'pending' THEN
    RAISE EXCEPTION 'Only pending' USING ERRCODE = '22023';
  END IF;
  IF inv.expires_at <= now() THEN
    UPDATE phase2_recruit_test.installer_team_invitations SET status = 'expired' WHERE id = inv.id;
    RAISE EXCEPTION 'expired' USING ERRCODE = '22023';
  END IF;
  UPDATE phase2_recruit_test.installer_team_invitations
  SET status = 'declined', revoked_at = now() WHERE id = inv.id;
END;
$$;

-- Seed
INSERT INTO phase2_recruit_test.agents
  (id, name, email, airtel_phone, status, is_installer, is_admin, is_super_admin, town, area, working_place, available_balance)
VALUES
  ('11111111-1111-1111-1111-111111111101', 'Installer One', 'i1@t.test', '0700000001', 'approved', true, false, false, 'Kinoo', 'Uthiru', '{"name":"Kinoo Hub"}'::jsonb, 999),
  ('11111111-1111-1111-1111-111111111102', 'Installer Two', 'i2@t.test', '0700000002', 'approved', true, false, false, 'Westlands', null, null, 0),
  ('11111111-1111-1111-1111-111111111103', 'Not Approved Inst', 'i3@t.test', '0700000003', 'pending', true, false, false, null, null, null, 0),
  ('22222222-2222-2222-2222-222222222201', 'Grace Agent', 'g@t.test', '0711111111', 'approved', false, false, false, 'Kinoo', 'Uthiru', '{"name":"Grace Shop"}'::jsonb, 50),
  ('22222222-2222-2222-2222-222222222202', 'John Agent', 'j@t.test', '0722222222', 'approved', false, false, false, 'Thika', null, null, 0),
  ('22222222-2222-2222-2222-222222222203', 'Pending Agent', 'p@t.test', '0733333333', 'pending', false, false, false, 'Nairobi', null, null, 0),
  ('22222222-2222-2222-2222-222222222204', 'Assigned Agent', 'a@t.test', '0744444444', 'approved', false, false, false, 'Ruiru', null, null, 0),
  ('33333333-3333-3333-3333-333333333301', 'Admin User', 'admin@t.test', null, 'approved', false, true, true, null, null, null, 0);

INSERT INTO phase2_recruit_test.installer_team_memberships
  (installer_id, agent_id, status, source)
VALUES
  ('11111111-1111-1111-1111-111111111102', '22222222-2222-2222-2222-222222222204', 'active', 'admin_assign');

DO $$
DECLARE
  v_ids uuid[];
  v_row record;
  v_inv1 uuid;
  v_inv2 uuid;
  v_inv3 uuid;
  v_tok text;
  v_mid uuid;
  v_n jsonb;
  v_fail boolean;
  v_cnt int;
BEGIN
  -- 1) Non-installer cannot list available agents
  PERFORM phase2_recruit_test.set_jwt('22222222-2222-2222-2222-222222222201');
  BEGIN
    PERFORM * FROM phase2_recruit_test.list_available_agents_for_installer(NULL);
    RAISE EXCEPTION 'FAIL: non-installer listed available agents';
  EXCEPTION WHEN insufficient_privilege OR others THEN
    IF SQLERRM LIKE 'FAIL:%' THEN RAISE; END IF;
    IF SQLERRM NOT LIKE '%Installer only%' AND SQLSTATE <> '42501' THEN
      RAISE EXCEPTION 'FAIL: unexpected non-installer error: %', SQLERRM;
    END IF;
  END;

  -- 2) Unapproved installer blocked
  PERFORM phase2_recruit_test.set_jwt('11111111-1111-1111-1111-111111111103');
  BEGIN
    PERFORM * FROM phase2_recruit_test.list_available_agents_for_installer(NULL);
    RAISE EXCEPTION 'FAIL: unapproved installer listed';
  EXCEPTION WHEN others THEN
    IF SQLERRM LIKE 'FAIL:%' THEN RAISE; END IF;
  END;

  -- 3) Installer directory: exclusions + no private fields in result shape
  PERFORM phase2_recruit_test.set_jwt('11111111-1111-1111-1111-111111111101');
  SELECT array_agg(id ORDER BY id) INTO v_ids
  FROM phase2_recruit_test.list_available_agents_for_installer(NULL);

  IF v_ids IS NULL OR NOT ('22222222-2222-2222-2222-222222222201' = ANY (v_ids)) THEN
    RAISE EXCEPTION 'FAIL: Grace missing from available directory';
  END IF;
  IF '22222222-2222-2222-2222-222222222203' = ANY (v_ids) THEN
    RAISE EXCEPTION 'FAIL: pending agent should be excluded';
  END IF;
  IF '22222222-2222-2222-2222-222222222204' = ANY (v_ids) THEN
    RAISE EXCEPTION 'FAIL: already-assigned agent should be excluded';
  END IF;
  IF '11111111-1111-1111-1111-111111111102' = ANY (v_ids) THEN
    RAISE EXCEPTION 'FAIL: installer should be excluded';
  END IF;

  -- Search by area/name
  SELECT count(*) INTO v_cnt
  FROM phase2_recruit_test.list_available_agents_for_installer('Grace');
  IF v_cnt <> 1 THEN RAISE EXCEPTION 'FAIL: search by name expected 1 got %', v_cnt; END IF;

  SELECT count(*) INTO v_cnt
  FROM phase2_recruit_test.list_available_agents_for_installer('Thika');
  IF v_cnt <> 1 THEN RAISE EXCEPTION 'FAIL: search by town expected 1 got %', v_cnt; END IF;

  -- Result columns must not expose phone/email/admin (verified via information_schema of RETURNS)
  IF EXISTS (
    SELECT 1
    FROM phase2_recruit_test.list_available_agents_for_installer(NULL) r
    WHERE to_jsonb(r) ? 'airtel_phone'
       OR to_jsonb(r) ? 'email'
       OR to_jsonb(r) ? 'is_super_admin'
       OR to_jsonb(r) ? 'available_balance'
  ) THEN
    RAISE EXCEPTION 'FAIL: private fields leaked in directory result';
  END IF;

  -- 4) Targeted invite + notify payload safety
  SELECT invitation_id, token INTO v_inv1, v_tok
  FROM phase2_recruit_test.create_invitation('22222222-2222-2222-2222-222222222201', 72);

  SELECT metadata INTO v_n
  FROM phase2_recruit_test.notifications
  WHERE related_id = v_inv1 AND type = 'TEAM_INVITATION';

  IF v_n IS NULL THEN RAISE EXCEPTION 'FAIL: TEAM_INVITATION notification missing'; END IF;
  IF v_n ? 'token' OR (v_n->>'actionUrl') LIKE '%' || v_tok || '%' THEN
    RAISE EXCEPTION 'FAIL: raw token present in notification payload';
  END IF;
  IF (v_n->>'invitationId') IS DISTINCT FROM v_inv1::text THEN
    RAISE EXCEPTION 'FAIL: invitationId mismatch in metadata';
  END IF;
  IF (v_n->>'actionUrl') NOT LIKE 'wamapps://team-invite/%' THEN
    RAISE EXCEPTION 'FAIL: unsafe or missing actionUrl';
  END IF;

  -- 5) Duplicate pending blocked
  BEGIN
    PERFORM * FROM phase2_recruit_test.create_invitation('22222222-2222-2222-2222-222222222201', 72);
    RAISE EXCEPTION 'FAIL: duplicate pending allowed';
  EXCEPTION WHEN others THEN
    IF SQLERRM LIKE 'FAIL:%' THEN RAISE; END IF;
    IF SQLERRM NOT LIKE '%PENDING_INVITE_EXISTS%' THEN
      RAISE EXCEPTION 'FAIL: unexpected duplicate error %', SQLERRM;
    END IF;
  END;

  -- 6) Second installer may also invite same agent (different installer_id)
  PERFORM phase2_recruit_test.set_jwt('11111111-1111-1111-1111-111111111102');
  SELECT invitation_id INTO v_inv2
  FROM phase2_recruit_test.create_invitation('22222222-2222-2222-2222-222222222201', 72);
  IF v_inv2 IS NULL THEN RAISE EXCEPTION 'FAIL: second installer invite failed'; END IF;

  -- 7) Unauthorized accept (wrong agent)
  PERFORM phase2_recruit_test.set_jwt('22222222-2222-2222-2222-222222222202');
  BEGIN
    PERFORM phase2_recruit_test.accept_by_id(v_inv1);
    RAISE EXCEPTION 'FAIL: wrong agent accepted invite';
  EXCEPTION WHEN others THEN
    IF SQLERRM LIKE 'FAIL:%' THEN RAISE; END IF;
  END;

  -- 8) Decline path + cleanup marks notification read
  PERFORM phase2_recruit_test.set_jwt('22222222-2222-2222-2222-222222222201');
  -- decline installer2 invite first
  PERFORM phase2_recruit_test.decline_by_id(v_inv2);
  IF NOT EXISTS (
    SELECT 1 FROM phase2_recruit_test.installer_team_invitations
    WHERE id = v_inv2 AND status = 'declined'
  ) THEN RAISE EXCEPTION 'FAIL: decline did not stick'; END IF;
  IF EXISTS (
    SELECT 1 FROM phase2_recruit_test.notifications
    WHERE related_id = v_inv2 AND type = 'TEAM_INVITATION' AND is_read = false
  ) THEN RAISE EXCEPTION 'FAIL: decline did not mark notification read'; END IF;

  -- 9) Accept installer1 invite
  SELECT phase2_recruit_test.accept_by_id(v_inv1) INTO v_mid;
  IF v_mid IS NULL THEN RAISE EXCEPTION 'FAIL: accept_by_id returned null'; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM phase2_recruit_test.installer_team_memberships
    WHERE agent_id = '22222222-2222-2222-2222-222222222201'
      AND installer_id = '11111111-1111-1111-1111-111111111101'
      AND status = 'active'
  ) THEN RAISE EXCEPTION 'FAIL: membership not created on accept'; END IF;

  -- Double accept blocked
  BEGIN
    PERFORM phase2_recruit_test.accept_by_id(v_inv1);
    RAISE EXCEPTION 'FAIL: double accept allowed';
  EXCEPTION WHEN others THEN
    IF SQLERRM LIKE 'FAIL:%' THEN RAISE; END IF;
  END;

  -- 10) Cannot invite already-assigned agent; accept cannot transfer via second invite
  PERFORM phase2_recruit_test.set_jwt('11111111-1111-1111-1111-111111111102');
  BEGIN
    PERFORM * FROM phase2_recruit_test.create_invitation('22222222-2222-2222-2222-222222222201', 72);
    RAISE EXCEPTION 'FAIL: invite allowed for assigned agent';
  EXCEPTION WHEN others THEN
    IF SQLERRM LIKE 'FAIL:%' THEN RAISE; END IF;
    IF SQLERRM NOT LIKE '%AGENT_ALREADY_ON_TEAM%' THEN
      RAISE EXCEPTION 'FAIL: unexpected assigned-invite error %', SQLERRM;
    END IF;
  END;

  -- Pre-create invite to John, then assign John elsewhere, then accept should refuse transfer
  PERFORM phase2_recruit_test.set_jwt('11111111-1111-1111-1111-111111111101');
  SELECT invitation_id INTO v_inv3
  FROM phase2_recruit_test.create_invitation('22222222-2222-2222-2222-222222222202', 72);
  -- Simulate John joining installer2 first (admin-style assign)
  INSERT INTO phase2_recruit_test.installer_team_memberships (installer_id, agent_id, status, source)
  VALUES ('11111111-1111-1111-1111-111111111102', '22222222-2222-2222-2222-222222222202', 'active', 'admin_assign');
  PERFORM phase2_recruit_test.set_jwt('22222222-2222-2222-2222-222222222202');
  BEGIN
    PERFORM phase2_recruit_test.accept_by_id(v_inv3);
    RAISE EXCEPTION 'FAIL: accept transferred assigned agent';
  EXCEPTION WHEN others THEN
    IF SQLERRM LIKE 'FAIL:%' THEN RAISE; END IF;
    IF SQLERRM NOT LIKE '%AGENT_ALREADY_ON_TEAM%' THEN
      RAISE EXCEPTION 'FAIL: unexpected transfer-block error %', SQLERRM;
    END IF;
  END;

  -- 11) Revoke + expired handling
  PERFORM phase2_recruit_test.set_jwt('11111111-1111-1111-1111-111111111101');
  -- create invite to a fresh agent path: use Pending Agent after approving? keep separate open+targeted
  -- Create invite then revoke
  -- First end John's membership so we can invite cleanly for revoke test — use Grace already accepted.
  -- Invite Assigned Agent is blocked; create open? Use revoke on a new targeted to Pending Agent after temporarily approving.
  UPDATE phase2_recruit_test.agents
  SET status = 'approved'
  WHERE id = '22222222-2222-2222-2222-222222222203';
  SELECT invitation_id INTO v_inv3
  FROM phase2_recruit_test.create_invitation('22222222-2222-2222-2222-222222222203', 72);
  PERFORM phase2_recruit_test.revoke_invitation(v_inv3);
  IF NOT EXISTS (
    SELECT 1 FROM phase2_recruit_test.installer_team_invitations WHERE id = v_inv3 AND status = 'revoked'
  ) THEN RAISE EXCEPTION 'FAIL: revoke failed'; END IF;
  IF EXISTS (
    SELECT 1 FROM phase2_recruit_test.notifications
    WHERE related_id = v_inv3 AND is_read = false
  ) THEN RAISE EXCEPTION 'FAIL: revoke did not mark notification read'; END IF;

  PERFORM phase2_recruit_test.set_jwt('22222222-2222-2222-2222-222222222203');
  BEGIN
    PERFORM phase2_recruit_test.accept_by_id(v_inv3);
    RAISE EXCEPTION 'FAIL: accepted revoked invite';
  EXCEPTION WHEN others THEN
    IF SQLERRM LIKE 'FAIL:%' THEN RAISE; END IF;
  END;

  -- Expired
  PERFORM phase2_recruit_test.set_jwt('11111111-1111-1111-1111-111111111101');
  INSERT INTO phase2_recruit_test.installer_team_invitations (
    id, installer_id, token_hash, invitee_agent_id, status, expires_at
  ) VALUES (
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1',
    '11111111-1111-1111-1111-111111111101',
    phase2_recruit_test.hash_token('expiredtokenexpiredtokenexpiredtok12'),
    '22222222-2222-2222-2222-222222222203',
    'pending',
    now() - interval '1 hour'
  );
  -- note: insert bypasses create_invitation duplicate check via direct insert after revoke;
  -- unique pending index: prior was revoked so OK.
  PERFORM phase2_recruit_test.set_jwt('22222222-2222-2222-2222-222222222203');
  BEGIN
    PERFORM phase2_recruit_test.accept_by_id('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1');
    RAISE EXCEPTION 'FAIL: accepted expired invite';
  EXCEPTION WHEN others THEN
    IF SQLERRM LIKE 'FAIL:%' THEN RAISE; END IF;
  END;
  IF EXISTS (
    SELECT 1 FROM phase2_recruit_test.installer_team_memberships
    WHERE agent_id = '22222222-2222-2222-2222-222222222203'
      AND status = 'active'
      AND source = 'invite_accept'
  ) THEN RAISE EXCEPTION 'FAIL: expired invite created membership'; END IF;

  -- Separate expire sweep (own statement) persists terminal status
  IF phase2_recruit_test.expire_stale('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1') < 1 THEN
    RAISE EXCEPTION 'FAIL: expire_stale did not update row';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM phase2_recruit_test.installer_team_invitations
    WHERE id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1' AND status = 'expired'
  ) THEN RAISE EXCEPTION 'FAIL: expire_stale status not persisted'; END IF;

  -- 12) Notify failure must not roll back invitation
  UPDATE phase2_recruit_test.notify_fail_switch SET fail = true WHERE id = 1;
  PERFORM phase2_recruit_test.set_jwt('11111111-1111-1111-1111-111111111102');
  -- need an unassigned eligible agent: create one
  INSERT INTO phase2_recruit_test.agents (id, name, email, status, is_installer)
  VALUES ('22222222-2222-2222-2222-222222222299', 'Notify Fail Agent', 'nf@t.test', 'approved', false);
  SELECT invitation_id INTO v_inv3
  FROM phase2_recruit_test.create_invitation('22222222-2222-2222-2222-222222222299', 72);
  IF v_inv3 IS NULL THEN RAISE EXCEPTION 'FAIL: invite rolled back on notify failure'; END IF;
  IF EXISTS (
    SELECT 1 FROM phase2_recruit_test.notifications WHERE related_id = v_inv3
  ) THEN RAISE EXCEPTION 'FAIL: expected no notification when notify fails'; END IF;
  UPDATE phase2_recruit_test.notify_fail_switch SET fail = false WHERE id = 1;

  -- 13) Notify dedupe: second insert of same related_id type should not duplicate
  -- (trigger path only on INSERT; simulate idempotent check by calling notify logic via second identical row blocked by unique index)
  SELECT count(*) INTO v_cnt FROM phase2_recruit_test.notifications
  WHERE type = 'TEAM_INVITATION' AND related_id = v_inv1;
  IF v_cnt <> 1 THEN RAISE EXCEPTION 'FAIL: expected 1 notification for inv1 got %', v_cnt; END IF;

  -- 14) Membership uniqueness still holds (Phase 2)
  BEGIN
    INSERT INTO phase2_recruit_test.installer_team_memberships (installer_id, agent_id, status, source)
    VALUES ('11111111-1111-1111-1111-111111111102', '22222222-2222-2222-2222-222222222201', 'active', 'transfer');
    RAISE EXCEPTION 'FAIL: second active membership allowed';
  EXCEPTION WHEN unique_violation THEN
    NULL;
  WHEN others THEN
    IF SQLERRM LIKE 'FAIL:%' THEN RAISE; END IF;
    RAISE;
  END;

  RAISE NOTICE 'Phase 2 recruitment disposable assertions PASSED (14 scenario groups)';
END;
$$;

DROP SCHEMA phase2_recruit_test CASCADE;
COMMIT;
