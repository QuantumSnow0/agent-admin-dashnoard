-- Phase 1A disposable behavioral harness.
-- Creates schema phase1a_auth_test, exercises the SAME policy/function logic as
-- the production migration, then DROPs the schema.
--
-- Safe to run on any disposable Postgres. Do NOT point at production unless
-- you explicitly accept creating/dropping schema phase1a_auth_test.
--
-- Usage (local):
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/phase1a_agents_authorization_disposable.sql
-- Or with supabase local after `supabase start`:
--   supabase db query --local -f supabase/tests/phase1a_agents_authorization_disposable.sql

BEGIN;

DROP SCHEMA IF EXISTS phase1a_auth_test CASCADE;
CREATE SCHEMA phase1a_auth_test;

CREATE TABLE phase1a_auth_test.agents (
  id uuid PRIMARY KEY,
  name text NOT NULL,
  email text NOT NULL UNIQUE,
  status text NOT NULL DEFAULT 'approved',
  is_admin boolean NOT NULL DEFAULT false,
  is_super_admin boolean NOT NULL DEFAULT false,
  is_installer boolean NOT NULL DEFAULT true,
  lead_dispatch_scope text NOT NULL DEFAULT 'none',
  is_fallback_agent boolean NOT NULL DEFAULT false,
  fallback_priority integer NOT NULL DEFAULT 100,
  total_earnings integer NOT NULL DEFAULT 0,
  available_balance integer NOT NULL DEFAULT 0,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE phase1a_auth_test.agents ENABLE ROW LEVEL SECURITY;
-- Force RLS even for the table owner so assertions are meaningful in this harness.
ALTER TABLE phase1a_auth_test.agents FORCE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION phase1a_auth_test.is_user_admin(check_user_id uuid)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = phase1a_auth_test
AS $$
BEGIN
  RETURN EXISTS (
    SELECT 1 FROM phase1a_auth_test.agents
    WHERE id = check_user_id AND is_admin = true
  );
END;
$$;

-- Claim helpers (avoid depending on Supabase auth.uid() stubs in plain Postgres)
CREATE OR REPLACE FUNCTION phase1a_auth_test.jwt_uid()
RETURNS uuid
LANGUAGE sql
STABLE
AS $$
  SELECT NULLIF(current_setting('request.jwt.claim.sub', true), '')::uuid;
$$;

CREATE OR REPLACE FUNCTION phase1a_auth_test.jwt_role()
RETURNS text
LANGUAGE sql
STABLE
AS $$
  SELECT coalesce(nullif(current_setting('request.jwt.claim.role', true), ''), '');
$$;

CREATE OR REPLACE FUNCTION phase1a_auth_test.agents_protect_self_update()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = phase1a_auth_test
AS $$
DECLARE
  updater_is_admin boolean := false;
  caller uuid := phase1a_auth_test.jwt_uid();
BEGIN
  IF phase1a_auth_test.jwt_role() = 'service_role' THEN
    RETURN NEW;
  END IF;

  SELECT coalesce(is_admin, false)
  INTO updater_is_admin
  FROM phase1a_auth_test.agents
  WHERE id = caller;

  IF coalesce(updater_is_admin, false) THEN
    RETURN NEW;
  END IF;

  IF caller IS NULL OR caller IS DISTINCT FROM OLD.id THEN
    RAISE EXCEPTION 'Not allowed to update another agent profile'
      USING ERRCODE = '42501';
  END IF;

  NEW.id := OLD.id;
  NEW.email := OLD.email;
  NEW.status := OLD.status;
  NEW.is_admin := OLD.is_admin;
  NEW.is_super_admin := OLD.is_super_admin;
  NEW.is_installer := OLD.is_installer;
  NEW.lead_dispatch_scope := OLD.lead_dispatch_scope;
  NEW.is_fallback_agent := OLD.is_fallback_agent;
  NEW.fallback_priority := OLD.fallback_priority;
  NEW.total_earnings := OLD.total_earnings;
  NEW.available_balance := OLD.available_balance;
  NEW.created_at := OLD.created_at;
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_agents_protect_self_update
  BEFORE UPDATE ON phase1a_auth_test.agents
  FOR EACH ROW
  EXECUTE FUNCTION phase1a_auth_test.agents_protect_self_update();

CREATE POLICY "Admins can update all agents"
  ON phase1a_auth_test.agents
  FOR UPDATE
  USING (phase1a_auth_test.is_user_admin(phase1a_auth_test.jwt_uid()))
  WITH CHECK (phase1a_auth_test.is_user_admin(phase1a_auth_test.jwt_uid()));

CREATE POLICY "Agents can update own profile details"
  ON phase1a_auth_test.agents
  FOR UPDATE
  USING (phase1a_auth_test.jwt_uid() = id AND status IN ('pending', 'approved'))
  WITH CHECK (phase1a_auth_test.jwt_uid() = id AND status IN ('pending', 'approved'));

-- Correct Phase 1A shape (NOT PUBLIC). On disposable DBs without a
-- service_role role, create it if missing so TO service_role is valid.
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
    CREATE ROLE service_role NOLOGIN;
  END IF;
END;
$$;

CREATE POLICY "Service role can update agents"
  ON phase1a_auth_test.agents
  FOR UPDATE
  TO service_role
  USING (true)
  WITH CHECK (true);

-- Also allow SELECT for test assertions under RLS
CREATE POLICY "Agents can view own profile"
  ON phase1a_auth_test.agents
  FOR SELECT
  USING (
    phase1a_auth_test.jwt_uid() = id
    OR phase1a_auth_test.is_user_admin(phase1a_auth_test.jwt_uid())
  );

INSERT INTO phase1a_auth_test.agents (id, name, email, status, is_admin, is_super_admin, is_installer)
VALUES
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'Agent A', 'a@example.test', 'approved', false, false, false),
  ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'Agent B', 'b@example.test', 'approved', false, false, true),
  ('cccccccc-cccc-cccc-cccc-cccccccccccc', 'Admin C', 'c@example.test', 'approved', true, false, true);

-- Helper: set JWT claims used by auth.uid()/auth.role() in Supabase
CREATE OR REPLACE FUNCTION phase1a_auth_test.set_jwt(p_sub uuid, p_role text DEFAULT 'authenticated')
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
  PERFORM set_config('request.jwt.claim.sub', p_sub::text, true);
  PERFORM set_config('request.jwt.claim.role', p_role, true);
END;
$$;

DO $$
DECLARE
  user_a uuid := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
  user_b uuid := 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';
  admin_u uuid := 'cccccccc-cccc-cccc-cccc-cccccccccccc';
  v_name text;
  v_installer boolean;
  v_admin boolean;
  v_super boolean;
  v_rows integer;
BEGIN
  -- 1) Ordinary user updates permitted personal profile information
  PERFORM phase1a_auth_test.set_jwt(user_a);
  UPDATE phase1a_auth_test.agents SET name = 'Agent A Updated' WHERE id = user_a;
  SELECT name INTO v_name FROM phase1a_auth_test.agents WHERE id = user_a;
  IF v_name IS DISTINCT FROM 'Agent A Updated' THEN
    RAISE EXCEPTION 'FAIL 1: own name update';
  END IF;

  -- 2) Ordinary user cannot change another user's profile
  BEGIN
    UPDATE phase1a_auth_test.agents SET name = 'Hacked B' WHERE id = user_b;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
  EXCEPTION WHEN insufficient_privilege OR OTHERS THEN
    v_rows := -1; -- treated as blocked
  END;
  SELECT name INTO v_name FROM phase1a_auth_test.agents WHERE id = user_b;
  IF v_name IS DISTINCT FROM 'Agent B' OR (v_rows > 0) THEN
    RAISE EXCEPTION 'FAIL 2: cross-user update name=% rows=%', v_name, v_rows;
  END IF;

  -- 3) Cannot self-promote to installer
  UPDATE phase1a_auth_test.agents SET is_installer = true WHERE id = user_a;
  SELECT is_installer INTO v_installer FROM phase1a_auth_test.agents WHERE id = user_a;
  IF v_installer IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL 3: is_installer elevated';
  END IF;

  -- 4) Cannot self-grant admin privileges
  UPDATE phase1a_auth_test.agents SET is_admin = true, is_super_admin = true WHERE id = user_a;
  SELECT is_admin, is_super_admin INTO v_admin, v_super FROM phase1a_auth_test.agents WHERE id = user_a;
  IF v_admin OR v_super THEN
    RAISE EXCEPTION 'FAIL 4: privilege elevation';
  END IF;

  -- 5) Admin operations remain functional
  PERFORM phase1a_auth_test.set_jwt(admin_u);
  UPDATE phase1a_auth_test.agents
  SET is_installer = true, name = 'Agent A by Admin'
  WHERE id = user_a;
  SELECT name, is_installer INTO v_name, v_installer
  FROM phase1a_auth_test.agents WHERE id = user_a;
  IF v_name IS DISTINCT FROM 'Agent A by Admin' OR v_installer IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL 5: admin update';
  END IF;

  -- 6) Policy must be service_role-scoped (not public/anon/authenticated)
  IF EXISTS (
    SELECT 1 FROM pg_policies
    WHERE schemaname = 'phase1a_auth_test'
      AND tablename = 'agents'
      AND policyname = 'Service role can update agents'
      AND (
        roles::text ILIKE '%public%'
        OR roles::text ILIKE '%anon%'
        OR roles::text ILIKE '%authenticated%'
      )
  ) THEN
    RAISE EXCEPTION 'FAIL 6: service policy still broad';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_policies
    WHERE schemaname = 'phase1a_auth_test'
      AND tablename = 'agents'
      AND policyname = 'Service role can update agents'
      AND roles::text ILIKE '%service_role%'
  ) THEN
    RAISE EXCEPTION 'FAIL 6b: service_role policy missing';
  END IF;

  RAISE NOTICE 'Phase 1A disposable authorization assertions PASSED';
END;
$$;

DROP SCHEMA phase1a_auth_test CASCADE;

COMMIT;
