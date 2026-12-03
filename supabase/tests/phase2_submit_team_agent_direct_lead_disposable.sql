-- Disposable: atomic team-agent direct lead insert under transfer race.
-- Isolated schema. Do NOT run against production.
--
-- docker cp .../phase2_submit_team_agent_direct_lead_disposable.sql wam-phase1a-disposable:/tmp/direct.sql
-- docker exec wam-phase1a-disposable psql -U postgres -d phase1a -v ON_ERROR_STOP=1 -f /tmp/direct.sql

BEGIN;

CREATE EXTENSION IF NOT EXISTS pgcrypto;

DROP SCHEMA IF EXISTS phase2_direct_lead_test CASCADE;
CREATE SCHEMA phase2_direct_lead_test;

CREATE TABLE phase2_direct_lead_test.agents (
  id uuid PRIMARY KEY,
  name text NOT NULL,
  status text NOT NULL DEFAULT 'approved',
  is_installer boolean NOT NULL DEFAULT false
);

CREATE TABLE phase2_direct_lead_test.installer_team_memberships (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  installer_id uuid NOT NULL REFERENCES phase2_direct_lead_test.agents(id),
  agent_id uuid NOT NULL REFERENCES phase2_direct_lead_test.agents(id),
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active','ended')),
  started_at timestamptz NOT NULL DEFAULT now(),
  ended_at timestamptz,
  CONSTRAINT no_self CHECK (installer_id <> agent_id)
);

CREATE TABLE phase2_direct_lead_test.inbound_leads (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  source text NOT NULL,
  product text NOT NULL,
  status text NOT NULL,
  county text,
  installation_town text,
  installation_area text,
  delivery_landmark text,
  customer_name text,
  primary_phone text,
  alternate_phone text,
  email text,
  preferred_package text,
  visit_date text,
  visit_time text,
  dedupe_phone_key text,
  submitted_by_agent_id uuid,
  assigned_agent_id uuid,
  accepted_at timestamptz,
  responsible_installer_id uuid,
  attributed_agent_id uuid,
  preferred_agent_id uuid,
  metadata jsonb
);

CREATE OR REPLACE FUNCTION phase2_direct_lead_test.submit_team_agent_direct_lead(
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
RETURNS TABLE (lead_id uuid, installer_id uuid)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = phase2_direct_lead_test, pg_temp
AS $$
DECLARE
  v_installer_id uuid;
  v_installer_status text;
  v_is_installer boolean;
  v_lead_id uuid;
  v_now timestamptz := now();
BEGIN
  SELECT m.installer_id INTO v_installer_id
  FROM phase2_direct_lead_test.installer_team_memberships m
  WHERE m.agent_id = p_submitter_id
    AND m.status = 'active'
    AND m.ended_at IS NULL
  ORDER BY m.started_at DESC NULLS LAST
  LIMIT 1
  FOR UPDATE OF m;

  IF v_installer_id IS NULL THEN
    RAISE EXCEPTION 'TEAM_INSTALLER_REQUIRED: need installer' USING ERRCODE = 'P0001';
  END IF;

  SELECT a.is_installer, a.status INTO v_is_installer, v_installer_status
  FROM phase2_direct_lead_test.agents a WHERE a.id = v_installer_id FOR SHARE;

  IF NOT coalesce(v_is_installer, false) OR v_installer_status IS DISTINCT FROM 'approved' THEN
    RAISE EXCEPTION 'TEAM_INSTALLER_INELIGIBLE: bad installer' USING ERRCODE = 'P0001';
  END IF;

  INSERT INTO phase2_direct_lead_test.inbound_leads (
    source, product, status, county, installation_town, installation_area,
    delivery_landmark, customer_name, primary_phone, alternate_phone, email,
    preferred_package, visit_date, visit_time, dedupe_phone_key,
    submitted_by_agent_id, assigned_agent_id, accepted_at,
    responsible_installer_id, attributed_agent_id, preferred_agent_id, metadata
  ) VALUES (
    'agent_own', 'airtel', 'assigned', p_county, p_installation_town, p_installation_area,
    p_delivery_landmark, p_customer_name, p_primary_phone, p_alternate_phone, p_email,
    p_preferred_package, p_visit_date, p_visit_time, p_dedupe_phone_key,
    p_submitter_id, v_installer_id, v_now,
    v_installer_id, p_submitter_id, NULL, coalesce(p_metadata, '{}'::jsonb)
  ) RETURNING id INTO v_lead_id;

  lead_id := v_lead_id;
  installer_id := v_installer_id;
  RETURN NEXT;
END;
$$;

DO $$
DECLARE
  inst_a uuid := gen_random_uuid();
  inst_b uuid := gen_random_uuid();
  agent_x uuid := gen_random_uuid();
  got_inst uuid;
  got_lead uuid;
  cnt int;
BEGIN
  INSERT INTO phase2_direct_lead_test.agents(id, name, status, is_installer) VALUES
    (inst_a, 'Inst A', 'approved', true),
    (inst_b, 'Inst B', 'approved', true),
    (agent_x, 'Agent X', 'approved', false);

  INSERT INTO phase2_direct_lead_test.installer_team_memberships(installer_id, agent_id, status)
  VALUES (inst_a, agent_x, 'active');

  -- Happy path
  SELECT s.lead_id, s.installer_id INTO got_lead, got_inst
  FROM phase2_direct_lead_test.submit_team_agent_direct_lead(
    agent_x, 'Cust', '254700000001', 'c@t.local', 'Kinoo', NULL, 'Pin', 'Kiambu',
    'standard', '2026-11-20', '10:00 AM', '254700000001', NULL, '{}'::jsonb
  ) s;

  IF got_inst IS DISTINCT FROM inst_a THEN
    RAISE EXCEPTION 'expected installer A';
  END IF;
  IF got_lead IS NULL THEN RAISE EXCEPTION 'missing lead'; END IF;

  SELECT count(*) INTO cnt FROM phase2_direct_lead_test.inbound_leads
  WHERE id = got_lead AND attributed_agent_id = agent_x
    AND responsible_installer_id = inst_a AND assigned_agent_id = inst_a
    AND status = 'assigned';
  IF cnt <> 1 THEN RAISE EXCEPTION 'stamp mismatch'; END IF;

  -- Transfer: end A, activate B, next submit goes to B (historical A lead unchanged)
  UPDATE phase2_direct_lead_test.installer_team_memberships
  SET status = 'ended', ended_at = now()
  WHERE agent_id = agent_x AND installer_id = inst_a;

  INSERT INTO phase2_direct_lead_test.installer_team_memberships(installer_id, agent_id, status)
  VALUES (inst_b, agent_x, 'active');

  SELECT s.installer_id INTO got_inst
  FROM phase2_direct_lead_test.submit_team_agent_direct_lead(
    agent_x, 'Cust2', '254700000002', 'c2@t.local', 'Kinoo', NULL, 'Pin', 'Kiambu',
    'premium', '2026-11-21', '11:00 AM', '254700000002', NULL, '{}'::jsonb
  ) s;
  IF got_inst IS DISTINCT FROM inst_b THEN RAISE EXCEPTION 'expected installer B after transfer'; END IF;

  SELECT responsible_installer_id INTO got_inst
  FROM phase2_direct_lead_test.inbound_leads WHERE primary_phone = '254700000001';
  IF got_inst IS DISTINCT FROM inst_a THEN
    RAISE EXCEPTION 'historical attribution rewritten';
  END IF;

  -- Unassigned after ending B
  UPDATE phase2_direct_lead_test.installer_team_memberships
  SET status = 'ended', ended_at = now()
  WHERE agent_id = agent_x AND status = 'active';

  BEGIN
    PERFORM * FROM phase2_direct_lead_test.submit_team_agent_direct_lead(
      agent_x, 'Cust3', '254700000003', 'c3@t.local', 'Kinoo', NULL, 'Pin', 'Kiambu',
      'standard', '2026-11-22', '12:00 PM', '254700000003', NULL, '{}'::jsonb
    );
    RAISE EXCEPTION 'expected TEAM_INSTALLER_REQUIRED';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
    IF SQLERRM NOT LIKE 'TEAM_INSTALLER_REQUIRED%' THEN
      RAISE EXCEPTION 'unexpected: %', SQLERRM;
    END IF;
  END;

  -- Deactivated installer
  INSERT INTO phase2_direct_lead_test.installer_team_memberships(installer_id, agent_id, status)
  VALUES (inst_a, agent_x, 'active');
  UPDATE phase2_direct_lead_test.agents SET status = 'banned' WHERE id = inst_a;

  BEGIN
    PERFORM * FROM phase2_direct_lead_test.submit_team_agent_direct_lead(
      agent_x, 'Cust4', '254700000004', 'c4@t.local', 'Kinoo', NULL, 'Pin', 'Kiambu',
      'standard', '2026-11-23', '1:00 PM', '254700000004', NULL, '{}'::jsonb
    );
    RAISE EXCEPTION 'expected TEAM_INSTALLER_INELIGIBLE';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
    IF SQLERRM NOT LIKE 'TEAM_INSTALLER_INELIGIBLE%' THEN
      RAISE EXCEPTION 'unexpected: %', SQLERRM;
    END IF;
  END;

  RAISE NOTICE 'phase2_submit_team_agent_direct_lead_disposable: OK';
END $$;

ROLLBACK;
