-- Disposable harness: get_my_assigned_installer authorization + empty set.
-- Isolated schema phase2_installer_contact_test. Do NOT run against production.
--
-- Usage (when local Postgres disposable is up):
--   docker cp supabase/tests/phase2_get_my_assigned_installer_disposable.sql wam-phase1a-disposable:/tmp/gmai.sql
--   docker exec wam-phase1a-disposable psql -U postgres -d phase1a -v ON_ERROR_STOP=1 -f /tmp/gmai.sql

BEGIN;

CREATE EXTENSION IF NOT EXISTS pgcrypto;

DROP SCHEMA IF EXISTS phase2_installer_contact_test CASCADE;
CREATE SCHEMA phase2_installer_contact_test;

CREATE TABLE phase2_installer_contact_test.agents (
  id uuid PRIMARY KEY,
  name text NOT NULL,
  email text NOT NULL UNIQUE,
  airtel_phone text,
  safaricom_phone text,
  town text,
  area text,
  working_place jsonb,
  status text NOT NULL DEFAULT 'approved',
  is_installer boolean NOT NULL DEFAULT false,
  available_balance numeric NOT NULL DEFAULT 0,
  is_super_admin boolean NOT NULL DEFAULT false
);

CREATE TABLE phase2_installer_contact_test.installer_team_memberships (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  installer_id uuid NOT NULL REFERENCES phase2_installer_contact_test.agents (id),
  agent_id uuid NOT NULL REFERENCES phase2_installer_contact_test.agents (id),
  status text NOT NULL DEFAULT 'active'
    CHECK (status IN ('active', 'ended')),
  started_at timestamptz NOT NULL DEFAULT now(),
  ended_at timestamptz,
  CONSTRAINT no_self CHECK (installer_id <> agent_id)
);

CREATE OR REPLACE FUNCTION phase2_installer_contact_test.jwt_uid()
RETURNS uuid LANGUAGE sql STABLE AS $$
  SELECT NULLIF(current_setting('request.jwt.claim.sub', true), '')::uuid;
$$;

CREATE OR REPLACE FUNCTION phase2_installer_contact_test.set_jwt(p_sub uuid)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claim.sub', coalesce(p_sub::text, ''), true);
END;
$$;

-- Mirror of pending public.get_my_assigned_installer (schema-local).
CREATE OR REPLACE FUNCTION phase2_installer_contact_test.get_my_assigned_installer()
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
SET search_path = phase2_installer_contact_test, pg_temp
AS $$
DECLARE
  v_uid uuid := phase2_installer_contact_test.jwt_uid();
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = '42501';
  END IF;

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
  FROM phase2_installer_contact_test.installer_team_memberships m
  INNER JOIN phase2_installer_contact_test.agents a
    ON a.id = m.installer_id
  WHERE m.agent_id = v_uid
    AND m.status = 'active'
    AND m.ended_at IS NULL
    AND coalesce(a.is_installer, false) = true
  ORDER BY m.started_at DESC NULLS LAST
  LIMIT 1;
END;
$$;

REVOKE ALL ON FUNCTION phase2_installer_contact_test.get_my_assigned_installer() FROM PUBLIC;

DO $$
DECLARE
  installer uuid := gen_random_uuid();
  agent_a uuid := gen_random_uuid();
  agent_b uuid := gen_random_uuid();
  other_installer uuid := gen_random_uuid();
  rows_count int;
  got_name text;
  got_phone text;
  got_id uuid;
BEGIN
  INSERT INTO phase2_installer_contact_test.agents
    (id, name, email, airtel_phone, town, area, working_place, is_installer, available_balance, is_super_admin)
  VALUES
    (installer, 'Installer One', 'i1@test.local', '254711000001', 'Kinoo', 'Kiambu',
     '{"name":"Kinoo"}'::jsonb, true, 99999, true),
    (other_installer, 'Installer Two', 'i2@test.local', '254711000099', 'Thika', NULL, NULL, true, 1, false),
    (agent_a, 'Agent A', 'a@test.local', '254722000001', 'Kikuyu', NULL, NULL, false, 50, false),
    (agent_b, 'Agent B', 'b@test.local', '254722000002', 'Ruiru', NULL, NULL, false, 50, false);

  INSERT INTO phase2_installer_contact_test.installer_team_memberships
    (installer_id, agent_id, status, started_at, ended_at)
  VALUES
    (installer, agent_a, 'active', now(), NULL),
    (other_installer, agent_b, 'ended', now() - interval '7 days', now());

  -- Unauthenticated → error
  PERFORM phase2_installer_contact_test.set_jwt(NULL);
  BEGIN
    PERFORM * FROM phase2_installer_contact_test.get_my_assigned_installer();
    RAISE EXCEPTION 'expected auth failure';
  EXCEPTION WHEN insufficient_privilege OR SQLSTATE '42501' THEN
    NULL;
  END;

  -- Assigned agent sees only their installer contact fields
  PERFORM phase2_installer_contact_test.set_jwt(agent_a);
  SELECT g.installer_id, g.name, g.airtel_phone
    INTO got_id, got_name, got_phone
  FROM phase2_installer_contact_test.get_my_assigned_installer() g;
  IF got_id IS DISTINCT FROM installer THEN
    RAISE EXCEPTION 'expected installer %, got %', installer, got_id;
  END IF;
  IF got_name IS DISTINCT FROM 'Installer One' THEN
    RAISE EXCEPTION 'unexpected name %', got_name;
  END IF;
  IF got_phone IS DISTINCT FROM '254711000001' THEN
    RAISE EXCEPTION 'unexpected phone %', got_phone;
  END IF;

  -- Must not leak balance / super-admin (columns absent from return)
  SELECT count(*) INTO rows_count
  FROM phase2_installer_contact_test.get_my_assigned_installer();
  IF rows_count <> 1 THEN
    RAISE EXCEPTION 'expected 1 row, got %', rows_count;
  END IF;

  -- Agent B (ended membership) → empty
  PERFORM phase2_installer_contact_test.set_jwt(agent_b);
  SELECT count(*) INTO rows_count
  FROM phase2_installer_contact_test.get_my_assigned_installer();
  IF rows_count <> 0 THEN
    RAISE EXCEPTION 'ended membership should return empty, got %', rows_count;
  END IF;

  -- Agent cannot see other_installer via agent_a session
  PERFORM phase2_installer_contact_test.set_jwt(agent_a);
  SELECT count(*) INTO rows_count
  FROM phase2_installer_contact_test.get_my_assigned_installer() g
  WHERE g.installer_id = other_installer;
  IF rows_count <> 0 THEN
    RAISE EXCEPTION 'leaked other installer';
  END IF;

  RAISE NOTICE 'phase2_get_my_assigned_installer_disposable: OK';
END $$;

ROLLBACK;
