-- Isolated authorization/concurrency tests for reassignment requests + issue reports.
-- Does not write public.inbound_leads, notifications, or lead_offers.
BEGIN;

CREATE EXTENSION IF NOT EXISTS pgcrypto;
DROP SCHEMA IF EXISTS phase2_lead_ops_test CASCADE;
CREATE SCHEMA phase2_lead_ops_test;

CREATE TABLE phase2_lead_ops_test.agents (
  id uuid PRIMARY KEY,
  name text NOT NULL,
  is_admin boolean NOT NULL DEFAULT false,
  is_installer boolean NOT NULL DEFAULT false
);

CREATE TABLE phase2_lead_ops_test.inbound_leads (
  id uuid PRIMARY KEY,
  status text NOT NULL DEFAULT 'assigned',
  source text NOT NULL DEFAULT 'agent_own',
  product text NOT NULL DEFAULT 'airtel',
  assigned_agent_id uuid,
  submitted_by_agent_id uuid,
  attributed_agent_id uuid,
  responsible_installer_id uuid,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb
);

CREATE TABLE phase2_lead_ops_test.lead_offers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  lead_id uuid NOT NULL
);

CREATE TABLE phase2_lead_ops_test.lead_reassignment_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  lead_id uuid NOT NULL,
  requested_by_installer_id uuid NOT NULL,
  reason_id text NOT NULL,
  notes text,
  status text NOT NULL DEFAULT 'pending',
  created_at timestamptz NOT NULL DEFAULT timezone('utc', now()),
  withdrawn_at timestamptz,
  withdrawn_by uuid
);

CREATE UNIQUE INDEX phase2_lead_ops_one_pending
  ON phase2_lead_ops_test.lead_reassignment_requests (lead_id)
  WHERE status = 'pending';

CREATE TABLE phase2_lead_ops_test.lead_issue_reports (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  lead_id uuid NOT NULL,
  reporter_id uuid NOT NULL,
  reporter_role text NOT NULL,
  category_id text NOT NULL,
  description text NOT NULL,
  status text NOT NULL DEFAULT 'open',
  created_at timestamptz NOT NULL DEFAULT timezone('utc', now())
);

CREATE TABLE phase2_lead_ops_test.notifications (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  agent_id uuid NOT NULL,
  type text NOT NULL,
  title text NOT NULL,
  message text NOT NULL,
  related_id uuid,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb
);

CREATE OR REPLACE FUNCTION phase2_lead_ops_test.jwt_uid()
RETURNS uuid LANGUAGE sql STABLE AS $$
  SELECT NULLIF(current_setting('request.jwt.claim.sub', true), '')::uuid;
$$;

CREATE OR REPLACE FUNCTION phase2_lead_ops_test.set_jwt(p_sub uuid)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claim.sub', coalesce(p_sub::text, ''), true);
END;
$$;

CREATE OR REPLACE FUNCTION phase2_lead_ops_test.originator(p_lead phase2_lead_ops_test.inbound_leads)
RETURNS uuid LANGUAGE sql STABLE AS $$
  SELECT COALESCE(p_lead.attributed_agent_id, p_lead.submitted_by_agent_id);
$$;

CREATE OR REPLACE FUNCTION phase2_lead_ops_test.request(p_lead uuid, p_reason text, p_notes text)
RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
  uid uuid := phase2_lead_ops_test.jwt_uid();
  lead_row phase2_lead_ops_test.inbound_leads%ROWTYPE;
  existing uuid;
  new_id uuid;
  origin uuid;
BEGIN
  IF uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_AUTHENTICATED');
  END IF;
  SELECT * INTO lead_row FROM phase2_lead_ops_test.inbound_leads WHERE id = p_lead FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'LEAD_NOT_FOUND');
  END IF;
  IF lower(lead_row.product) = 'safaricom' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'SAFARICOM_BLOCKED');
  END IF;
  IF lead_row.assigned_agent_id IS DISTINCT FROM uid THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_CURRENT_INSTALLER');
  END IF;
  IF phase2_lead_ops_test.originator(lead_row) = uid THEN
    RETURN jsonb_build_object('ok', false, 'error', 'AGENT_CANNOT_REQUEST');
  END IF;
  IF lead_row.status IN ('installed','pending_install','lost','cancelled')
     OR coalesce(lead_row.metadata #>> '{operationalUnsuccessful,at}', '') <> '' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'TERMINAL_LEAD');
  END IF;
  IF p_reason NOT IN ('outside_coverage','installer_unavailable','technical_difficulty','other') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'INVALID_REASON');
  END IF;
  IF p_reason = 'other' AND nullif(btrim(coalesce(p_notes,'')), '') IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOTES_REQUIRED');
  END IF;
  SELECT id INTO existing
  FROM phase2_lead_ops_test.lead_reassignment_requests
  WHERE lead_id = p_lead AND status = 'pending';
  IF existing IS NOT NULL THEN
    RETURN jsonb_build_object('ok', true, 'idempotent', true, 'requestId', existing);
  END IF;
  BEGIN
    INSERT INTO phase2_lead_ops_test.lead_reassignment_requests (
      lead_id, requested_by_installer_id, reason_id, notes
    ) VALUES (p_lead, uid, p_reason, nullif(btrim(coalesce(p_notes,'')), ''))
    RETURNING id INTO new_id;
  EXCEPTION
    WHEN unique_violation THEN
      SELECT id INTO existing
      FROM phase2_lead_ops_test.lead_reassignment_requests
      WHERE lead_id = p_lead AND status = 'pending';
      RETURN jsonb_build_object('ok', true, 'idempotent', true, 'requestId', existing);
  END;
  origin := phase2_lead_ops_test.originator(lead_row);
  IF origin IS NOT NULL AND origin IS DISTINCT FROM uid THEN
    INSERT INTO phase2_lead_ops_test.notifications (agent_id, type, title, message, related_id, metadata)
    VALUES (
      origin, 'LEAD_OPS_REASSIGNMENT', 'Reassignment requested',
      'Your installer asked WAM Admin to reassign this customer.',
      p_lead, jsonb_build_object('leadId', p_lead, 'requestId', new_id, 'event', 'requested')
    );
  END IF;
  RETURN jsonb_build_object('ok', true, 'idempotent', false, 'requestId', new_id);
END;
$$;

CREATE OR REPLACE FUNCTION phase2_lead_ops_test.withdraw(p_id uuid)
RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
  uid uuid := phase2_lead_ops_test.jwt_uid();
  req phase2_lead_ops_test.lead_reassignment_requests%ROWTYPE;
  lead_row phase2_lead_ops_test.inbound_leads%ROWTYPE;
BEGIN
  IF uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_AUTHENTICATED');
  END IF;
  SELECT * INTO req FROM phase2_lead_ops_test.lead_reassignment_requests WHERE id = p_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'REQUEST_NOT_FOUND');
  END IF;
  SELECT * INTO lead_row FROM phase2_lead_ops_test.inbound_leads WHERE id = req.lead_id FOR UPDATE;
  IF req.requested_by_installer_id IS DISTINCT FROM uid
     OR lead_row.assigned_agent_id IS DISTINCT FROM uid THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_CURRENT_INSTALLER');
  END IF;
  IF req.status <> 'pending' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_PENDING');
  END IF;
  UPDATE phase2_lead_ops_test.lead_reassignment_requests
  SET status = 'withdrawn', withdrawn_at = timezone('utc', now()), withdrawn_by = uid
  WHERE id = p_id AND status = 'pending';
  INSERT INTO phase2_lead_ops_test.notifications (agent_id, type, title, message, related_id, metadata)
  SELECT
    phase2_lead_ops_test.originator(lead_row),
    'LEAD_OPS_REASSIGNMENT',
    'Reassignment request withdrawn',
    'Your installer withdrew the reassignment request.',
    req.lead_id,
    jsonb_build_object('leadId', req.lead_id, 'requestId', p_id, 'event', 'withdrawn')
  WHERE phase2_lead_ops_test.originator(lead_row) IS NOT NULL
    AND phase2_lead_ops_test.originator(lead_row) IS DISTINCT FROM uid;
  RETURN jsonb_build_object('ok', true, 'status', 'withdrawn');
END;
$$;

CREATE OR REPLACE FUNCTION phase2_lead_ops_test.report(p_lead uuid, p_cat text, p_desc text)
RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
  uid uuid := phase2_lead_ops_test.jwt_uid();
  lead_row phase2_lead_ops_test.inbound_leads%ROWTYPE;
  origin uuid;
  role text;
  existing uuid;
  new_id uuid;
  other uuid;
BEGIN
  IF uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_AUTHENTICATED');
  END IF;
  SELECT * INTO lead_row FROM phase2_lead_ops_test.inbound_leads WHERE id = p_lead FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'LEAD_NOT_FOUND');
  END IF;
  IF lower(lead_row.product) = 'safaricom' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'SAFARICOM_BLOCKED');
  END IF;
  origin := phase2_lead_ops_test.originator(lead_row);
  IF lead_row.assigned_agent_id = uid THEN
    role := 'installer';
  ELSIF origin = uid THEN
    role := 'agent';
  ELSE
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_PARTICIPANT');
  END IF;
  IF p_cat NOT IN ('incorrect_info','customer_complaint','technical_problem','installation_difficulty','other') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'INVALID_CATEGORY');
  END IF;
  IF char_length(btrim(coalesce(p_desc,''))) < 8 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'DESCRIPTION_REQUIRED');
  END IF;
  SELECT id INTO existing
  FROM phase2_lead_ops_test.lead_issue_reports
  WHERE lead_id = p_lead AND reporter_id = uid AND category_id = p_cat
    AND description = btrim(p_desc)
    AND created_at > timezone('utc', now()) - interval '2 minutes'
  LIMIT 1;
  IF existing IS NOT NULL THEN
    RETURN jsonb_build_object('ok', true, 'idempotent', true, 'reportId', existing);
  END IF;
  INSERT INTO phase2_lead_ops_test.lead_issue_reports (
    lead_id, reporter_id, reporter_role, category_id, description
  ) VALUES (p_lead, uid, role, p_cat, btrim(p_desc))
  RETURNING id INTO new_id;
  other := CASE WHEN role = 'installer' THEN origin ELSE lead_row.assigned_agent_id END;
  IF other IS NOT NULL AND other IS DISTINCT FROM uid THEN
    INSERT INTO phase2_lead_ops_test.notifications (agent_id, type, title, message, related_id, metadata)
    VALUES (
      other, 'LEAD_OPS_ISSUE', 'Issue reported',
      'A problem was reported on your shared customer lead.',
      p_lead, jsonb_build_object('leadId', p_lead, 'reportId', new_id)
    );
  END IF;
  RETURN jsonb_build_object('ok', true, 'idempotent', false, 'reportId', new_id, 'reporterRole', role);
END;
$$;

INSERT INTO phase2_lead_ops_test.agents (id, name, is_installer, is_admin) VALUES
  ('22222222-2222-2222-2222-222222222222', 'Bonface', true, false),
  ('33333333-3333-3333-3333-333333333333', 'Martin', false, false),
  ('44444444-4444-4444-4444-444444444444', 'Other', true, false),
  ('55555555-5555-5555-5555-555555555555', 'Admin', true, true);

INSERT INTO phase2_lead_ops_test.inbound_leads
  (id, status, source, product, assigned_agent_id, attributed_agent_id, submitted_by_agent_id, responsible_installer_id, metadata)
VALUES
  (
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'assigned', 'agent_own', 'airtel',
    '22222222-2222-2222-2222-222222222222', '33333333-3333-3333-3333-333333333333',
    '33333333-3333-3333-3333-333333333333', '22222222-2222-2222-2222-222222222222',
    '{"teamRouting":{"mode":"direct_assign"}}'::jsonb
  ),
  (
    'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'assigned', 'agent_own', 'airtel',
    '22222222-2222-2222-2222-222222222222', '33333333-3333-3333-3333-333333333333',
    '33333333-3333-3333-3333-333333333333', '22222222-2222-2222-2222-222222222222',
    '{"teamRouting":{"mode":"direct_assign"},"operationalUnsuccessful":{"at":"2026-11-23T12:00:00Z"}}'::jsonb
  ),
  (
    'cccccccc-cccc-cccc-cccc-cccccccccccc', 'assigned', 'agent_own', 'safaricom',
    '22222222-2222-2222-2222-222222222222', '33333333-3333-3333-3333-333333333333',
    '33333333-3333-3333-3333-333333333333', '22222222-2222-2222-2222-222222222222',
    '{"teamRouting":{"mode":"direct_assign"}}'::jsonb
  );

DO $$
DECLARE
  installer uuid := '22222222-2222-2222-2222-222222222222';
  agent uuid := '33333333-3333-3333-3333-333333333333';
  other uuid := '44444444-4444-4444-4444-444444444444';
  team_lead uuid := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
  terminal uuid := 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';
  safari uuid := 'cccccccc-cccc-cccc-cccc-cccccccccccc';
  req jsonb;
  rid uuid;
  n int;
  assigned uuid;
  attributed uuid;
  offers int;
BEGIN
  PERFORM phase2_lead_ops_test.set_jwt(installer);
  req := phase2_lead_ops_test.request(team_lead, 'outside_coverage', NULL);
  IF req->>'ok' <> 'true' THEN RAISE EXCEPTION 'installer request failed %', req; END IF;
  rid := (req->>'requestId')::uuid;
  SELECT assigned_agent_id, attributed_agent_id INTO assigned, attributed
  FROM phase2_lead_ops_test.inbound_leads WHERE id = team_lead;
  IF assigned IS DISTINCT FROM installer OR attributed IS DISTINCT FROM agent THEN
    RAISE EXCEPTION 'assignment changed';
  END IF;
  req := phase2_lead_ops_test.request(team_lead, 'installer_unavailable', 'x');
  IF coalesce((req->>'idempotent')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'duplicate not idempotent %', req;
  END IF;

  PERFORM phase2_lead_ops_test.set_jwt(agent);
  req := phase2_lead_ops_test.request(team_lead, 'outside_coverage', NULL);
  IF req->>'error' NOT IN ('NOT_CURRENT_INSTALLER', 'AGENT_CANNOT_REQUEST') THEN
    RAISE EXCEPTION 'agent requested %', req;
  END IF;

  PERFORM phase2_lead_ops_test.set_jwt(other);
  req := phase2_lead_ops_test.request(team_lead, 'outside_coverage', NULL);
  IF req->>'error' <> 'NOT_CURRENT_INSTALLER' THEN
    RAISE EXCEPTION 'other installer requested %', req;
  END IF;
  req := phase2_lead_ops_test.withdraw(rid);
  IF req->>'error' <> 'NOT_CURRENT_INSTALLER' THEN
    RAISE EXCEPTION 'other installer withdrew %', req;
  END IF;

  PERFORM phase2_lead_ops_test.set_jwt(installer);
  req := phase2_lead_ops_test.request(terminal, 'outside_coverage', NULL);
  IF req->>'error' <> 'TERMINAL_LEAD' THEN RAISE EXCEPTION 'terminal %', req; END IF;
  req := phase2_lead_ops_test.request(safari, 'outside_coverage', NULL);
  IF req->>'error' <> 'SAFARICOM_BLOCKED' THEN RAISE EXCEPTION 'safari %', req; END IF;

  req := phase2_lead_ops_test.withdraw(rid);
  IF req->>'ok' <> 'true' THEN RAISE EXCEPTION 'withdraw failed %', req; END IF;
  SELECT assigned_agent_id INTO assigned FROM phase2_lead_ops_test.inbound_leads WHERE id = team_lead;
  IF assigned IS DISTINCT FROM installer THEN RAISE EXCEPTION 'withdraw changed assignment'; END IF;

  PERFORM phase2_lead_ops_test.set_jwt(agent);
  req := phase2_lead_ops_test.report(team_lead, 'incorrect_info', 'Phone number is wrong');
  IF req->>'ok' <> 'true' OR req->>'reporterRole' <> 'agent' THEN
    RAISE EXCEPTION 'agent report %', req;
  END IF;
  req := phase2_lead_ops_test.report(team_lead, 'incorrect_info', 'Phone number is wrong');
  IF coalesce((req->>'idempotent')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'dup report %', req;
  END IF;
  req := phase2_lead_ops_test.report(team_lead, 'other', 'short');
  IF req->>'error' <> 'DESCRIPTION_REQUIRED' THEN RAISE EXCEPTION 'short desc %', req; END IF;

  PERFORM phase2_lead_ops_test.set_jwt(installer);
  req := phase2_lead_ops_test.report(team_lead, 'technical_problem', 'Router would not power on');
  IF req->>'ok' <> 'true' THEN RAISE EXCEPTION 'installer report %', req; END IF;

  PERFORM phase2_lead_ops_test.set_jwt(other);
  req := phase2_lead_ops_test.report(team_lead, 'other', 'I should not see this lead');
  IF req->>'error' <> 'NOT_PARTICIPANT' THEN RAISE EXCEPTION 'unrelated report %', req; END IF;

  SELECT count(*) INTO n FROM phase2_lead_ops_test.lead_issue_reports WHERE lead_id = team_lead;
  IF n <> 2 THEN RAISE EXCEPTION 'expected 2 reports got %', n; END IF;
  IF EXISTS (SELECT 1 FROM phase2_lead_ops_test.lead_issue_reports WHERE status = 'resolved') THEN
    RAISE EXCEPTION 'participant resolved an issue';
  END IF;
  SELECT count(*) INTO offers FROM phase2_lead_ops_test.lead_offers;
  IF offers <> 0 THEN RAISE EXCEPTION 'pool offers created'; END IF;
  IF EXISTS (
    SELECT 1 FROM phase2_lead_ops_test.notifications
    WHERE message ~ '07[0-9]{8}' OR metadata::text ILIKE '%0712%'
  ) THEN
    RAISE EXCEPTION 'PII in notification payload';
  END IF;
  SELECT count(*) INTO n FROM phase2_lead_ops_test.notifications
  WHERE type = 'LEAD_OPS_REASSIGNMENT' AND agent_id = agent;
  IF n < 1 THEN RAISE EXCEPTION 'agent did not receive reassignment notice'; END IF;

  -- Concurrent duplicate: unique pending index returns idempotent, no second notify.
  PERFORM phase2_lead_ops_test.set_jwt(installer);
  INSERT INTO phase2_lead_ops_test.lead_reassignment_requests (
    lead_id, requested_by_installer_id, reason_id
  ) VALUES (team_lead, installer, 'outside_coverage');
  req := phase2_lead_ops_test.request(team_lead, 'installer_unavailable', NULL);
  IF coalesce((req->>'idempotent')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'unique pending race not idempotent %', req;
  END IF;
END $$;

DO $$
BEGIN
  CREATE ROLE phase2_ops_auth NOLOGIN NOSUPERUSER NOBYPASSRLS;
EXCEPTION
  WHEN duplicate_object THEN NULL;
END $$;

ALTER TABLE phase2_lead_ops_test.lead_issue_reports ENABLE ROW LEVEL SECURITY;
ALTER TABLE phase2_lead_ops_test.lead_issue_reports FORCE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS phase2_lead_ops_issue_select ON phase2_lead_ops_test.lead_issue_reports;
CREATE POLICY phase2_lead_ops_issue_select
  ON phase2_lead_ops_test.lead_issue_reports
  FOR SELECT
  TO phase2_ops_auth
  USING (
    EXISTS (
      SELECT 1 FROM phase2_lead_ops_test.inbound_leads l
      WHERE l.id = lead_id
        AND (
          l.assigned_agent_id = NULLIF(current_setting('request.jwt.claim.sub', true), '')::uuid
          OR l.attributed_agent_id = NULLIF(current_setting('request.jwt.claim.sub', true), '')::uuid
          OR l.submitted_by_agent_id = NULLIF(current_setting('request.jwt.claim.sub', true), '')::uuid
        )
    )
  );

GRANT USAGE ON SCHEMA phase2_lead_ops_test TO phase2_ops_auth;
GRANT SELECT ON phase2_lead_ops_test.lead_issue_reports TO phase2_ops_auth;
GRANT SELECT ON phase2_lead_ops_test.inbound_leads TO phase2_ops_auth;
REVOKE INSERT, UPDATE, DELETE ON phase2_lead_ops_test.lead_issue_reports FROM phase2_ops_auth;

DO $$
DECLARE
  n int;
  wrote boolean := false;
BEGIN
  PERFORM set_config('request.jwt.claim.sub', '44444444-4444-4444-4444-444444444444', true);
  EXECUTE 'SET LOCAL ROLE phase2_ops_auth';
  SELECT count(*) INTO n FROM phase2_lead_ops_test.lead_issue_reports;
  IF n <> 0 THEN
    RAISE EXCEPTION 'unrelated jwt role saw % reports', n;
  END IF;
  BEGIN
    INSERT INTO phase2_lead_ops_test.lead_issue_reports (
      lead_id, reporter_id, reporter_role, category_id, description
    ) VALUES (
      'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
      '44444444-4444-4444-4444-444444444444',
      'installer',
      'other',
      'Direct table write should fail'
    );
    wrote := true;
  EXCEPTION
    WHEN insufficient_privilege THEN
      wrote := false;
  END;
  IF wrote THEN
    RAISE EXCEPTION 'unrelated role inserted an issue report';
  END IF;
  EXECUTE 'RESET ROLE';

  PERFORM set_config('request.jwt.claim.sub', '22222222-2222-2222-2222-222222222222', true);
  EXECUTE 'SET LOCAL ROLE phase2_ops_auth';
  SELECT count(*) INTO n FROM phase2_lead_ops_test.lead_issue_reports;
  IF n < 1 THEN
    RAISE EXCEPTION 'current installer jwt role could not read reports';
  END IF;
  EXECUTE 'RESET ROLE';
END $$;

ROLLBACK;
