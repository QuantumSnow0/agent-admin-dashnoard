-- Isolated handover state-machine tests (no production writes).
BEGIN;

CREATE EXTENSION IF NOT EXISTS pgcrypto;
DROP SCHEMA IF EXISTS phase2_handover_test CASCADE;
CREATE SCHEMA phase2_handover_test;

CREATE TABLE phase2_handover_test.agents (
  id uuid PRIMARY KEY,
  name text NOT NULL,
  status text NOT NULL DEFAULT 'approved',
  is_installer boolean NOT NULL DEFAULT false,
  town text
);

CREATE TABLE phase2_handover_test.inbound_leads (
  id uuid PRIMARY KEY,
  status text NOT NULL DEFAULT 'assigned',
  source text NOT NULL DEFAULT 'agent_own',
  product text NOT NULL DEFAULT 'airtel',
  assigned_agent_id uuid,
  submitted_by_agent_id uuid,
  attributed_agent_id uuid,
  responsible_installer_id uuid,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  customer_name text NOT NULL DEFAULT 'Grace',
  primary_phone text NOT NULL DEFAULT '0712345678'
);

CREATE TABLE phase2_handover_test.team_lead_handovers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  lead_id uuid NOT NULL,
  from_installer_id uuid NOT NULL,
  to_installer_id uuid NOT NULL,
  originating_agent_id uuid,
  original_responsible_installer_id uuid,
  reason text NOT NULL,
  status text NOT NULL DEFAULT 'pending',
  preview_payload jsonb NOT NULL DEFAULT '{}'::jsonb,
  expires_at timestamptz NOT NULL DEFAULT timezone('utc', now()) + interval '24 hours',
  requested_at timestamptz NOT NULL DEFAULT timezone('utc', now()),
  responded_at timestamptz
);

CREATE UNIQUE INDEX phase2_handover_one_pending
  ON phase2_handover_test.team_lead_handovers (lead_id)
  WHERE status = 'pending';

CREATE TABLE phase2_handover_test.notifications (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  agent_id uuid NOT NULL,
  type text NOT NULL,
  related_id uuid,
  created_at timestamptz NOT NULL DEFAULT timezone('utc', now())
);

CREATE OR REPLACE FUNCTION phase2_handover_test.jwt_uid()
RETURNS uuid LANGUAGE sql STABLE AS $$
  SELECT NULLIF(current_setting('request.jwt.claim.sub', true), '')::uuid;
$$;

CREATE OR REPLACE FUNCTION phase2_handover_test.set_jwt(p_sub uuid)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claim.sub', coalesce(p_sub::text, ''), true);
END;
$$;

CREATE OR REPLACE FUNCTION phase2_handover_test.request(
  p_lead uuid, p_to uuid, p_reason text
)
RETURNS uuid
LANGUAGE plpgsql AS $$
DECLARE
  uid uuid := phase2_handover_test.jwt_uid();
  hid uuid;
  lead_assigned uuid;
  lead_status text;
BEGIN
  IF uid IS NULL THEN RAISE EXCEPTION 'NOT_AUTHENTICATED'; END IF;
  SELECT assigned_agent_id, status INTO lead_assigned, lead_status
  FROM phase2_handover_test.inbound_leads WHERE id = p_lead;
  IF lead_assigned IS DISTINCT FROM uid THEN RAISE EXCEPTION 'NOT_CURRENT_HANDLER'; END IF;
  IF lead_status = 'installed' THEN RAISE EXCEPTION 'LEAD_NOT_REASSIGNABLE'; END IF;
  IF EXISTS (
    SELECT 1 FROM phase2_handover_test.team_lead_handovers
    WHERE lead_id = p_lead AND status = 'pending'
  ) THEN RAISE EXCEPTION 'HANDOVER_PENDING'; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM phase2_handover_test.agents
    WHERE id = p_to AND is_installer AND status = 'approved'
  ) THEN RAISE EXCEPTION 'INSTALLER_NOT_ELIGIBLE'; END IF;

  INSERT INTO phase2_handover_test.team_lead_handovers (
    lead_id, from_installer_id, to_installer_id, originating_agent_id,
    original_responsible_installer_id, reason, preview_payload
  )
  SELECT p_lead, uid, p_to, attributed_agent_id, responsible_installer_id, p_reason,
         jsonb_build_object('town','Meru','fromInstallerName','Bonface')
  FROM phase2_handover_test.inbound_leads WHERE id = p_lead
  RETURNING id INTO hid;

  INSERT INTO phase2_handover_test.notifications (agent_id, type, related_id)
  VALUES (p_to, 'TEAM_LEAD_HANDOVER_REQUESTED', hid);
  RETURN hid;
END;
$$;

CREATE OR REPLACE FUNCTION phase2_handover_test.accept(p_id uuid)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
  uid uuid := phase2_handover_test.jwt_uid();
  h phase2_handover_test.team_lead_handovers%ROWTYPE;
  updated integer;
BEGIN
  SELECT * INTO h FROM phase2_handover_test.team_lead_handovers WHERE id = p_id FOR UPDATE;
  IF h.to_installer_id IS DISTINCT FROM uid THEN RAISE EXCEPTION 'NOT_RECIPIENT'; END IF;
  IF h.status = 'expired' THEN RAISE EXCEPTION 'HANDOVER_EXPIRED'; END IF;
  IF h.status = 'accepted' THEN RAISE EXCEPTION 'ALREADY_ACCEPTED'; END IF;
  IF h.status IS DISTINCT FROM 'pending' THEN RAISE EXCEPTION 'HANDOVER_NOT_PENDING'; END IF;

  UPDATE phase2_handover_test.inbound_leads
  SET assigned_agent_id = h.to_installer_id
  WHERE id = h.lead_id AND assigned_agent_id = h.from_installer_id;
  GET DIAGNOSTICS updated = ROW_COUNT;
  IF updated <> 1 THEN RAISE EXCEPTION 'LEAD_STATE_CHANGED'; END IF;

  UPDATE phase2_handover_test.team_lead_handovers
  SET status = 'accepted', responded_at = timezone('utc', now())
  WHERE id = p_id;

  INSERT INTO phase2_handover_test.notifications (agent_id, type, related_id)
  VALUES (h.from_installer_id, 'TEAM_LEAD_HANDOVER_ACCEPTED', p_id);
  IF h.originating_agent_id IS NOT NULL THEN
    INSERT INTO phase2_handover_test.notifications (agent_id, type, related_id)
    VALUES (h.originating_agent_id, 'TEAM_LEAD_HANDOVER_ACCEPTED', h.lead_id);
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION phase2_handover_test.decline(p_id uuid)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
  uid uuid := phase2_handover_test.jwt_uid();
  h phase2_handover_test.team_lead_handovers%ROWTYPE;
BEGIN
  SELECT * INTO h FROM phase2_handover_test.team_lead_handovers WHERE id = p_id FOR UPDATE;
  IF h.to_installer_id IS DISTINCT FROM uid THEN RAISE EXCEPTION 'NOT_RECIPIENT'; END IF;
  IF h.status IS DISTINCT FROM 'pending' THEN RAISE EXCEPTION 'HANDOVER_NOT_PENDING'; END IF;
  UPDATE phase2_handover_test.team_lead_handovers
  SET status = 'declined', responded_at = timezone('utc', now())
  WHERE id = p_id;
END;
$$;

CREATE OR REPLACE FUNCTION phase2_handover_test.cancel(p_id uuid)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
  uid uuid := phase2_handover_test.jwt_uid();
  h phase2_handover_test.team_lead_handovers%ROWTYPE;
BEGIN
  SELECT * INTO h FROM phase2_handover_test.team_lead_handovers WHERE id = p_id FOR UPDATE;
  IF h.from_installer_id IS DISTINCT FROM uid THEN RAISE EXCEPTION 'NOT_SENDER'; END IF;
  IF h.status IS DISTINCT FROM 'pending' THEN RAISE EXCEPTION 'HANDOVER_NOT_PENDING'; END IF;
  UPDATE phase2_handover_test.team_lead_handovers
  SET status = 'cancelled', responded_at = timezone('utc', now())
  WHERE id = p_id;
END;
$$;

INSERT INTO phase2_handover_test.agents (id, name, is_installer, status)
VALUES
  ('f700b74d-ac1e-4033-85d0-840df1087698', 'Bonface', true, 'approved'),
  ('965fa42e-bfaf-4f0b-824d-e0042e1348c4', 'Martin', false, 'approved'),
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'Jane', true, 'approved'),
  ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb', 'PendingGuy', true, 'pending');

INSERT INTO phase2_handover_test.inbound_leads (
  id, assigned_agent_id, submitted_by_agent_id, attributed_agent_id, responsible_installer_id, metadata
) VALUES (
  '401c4ea5-d76d-4884-a3bc-86cb1233489a',
  'f700b74d-ac1e-4033-85d0-840df1087698',
  '965fa42e-bfaf-4f0b-824d-e0042e1348c4',
  '965fa42e-bfaf-4f0b-824d-e0042e1348c4',
  'f700b74d-ac1e-4033-85d0-840df1087698',
  '{"teamRouting":{"mode":"direct_assign"}}'::jsonb
);

-- Successful handover
DO $$
DECLARE hid uuid; attr uuid; assigned uuid; n int;
BEGIN
  PERFORM phase2_handover_test.set_jwt('f700b74d-ac1e-4033-85d0-840df1087698');
  hid := phase2_handover_test.request(
    '401c4ea5-d76d-4884-a3bc-86cb1233489a',
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
    'Too far from site'
  );
  -- Concurrent second request
  BEGIN
    PERFORM phase2_handover_test.request(
      '401c4ea5-d76d-4884-a3bc-86cb1233489a',
      'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
      'Again'
    );
    RAISE EXCEPTION 'FAIL concurrent request allowed';
  EXCEPTION WHEN others THEN
    IF SQLERRM NOT LIKE '%HANDOVER_PENDING%' THEN RAISE; END IF;
  END;
  -- Unauthorized recipient
  PERFORM phase2_handover_test.set_jwt('965fa42e-bfaf-4f0b-824d-e0042e1348c4');
  BEGIN
    PERFORM phase2_handover_test.accept(hid);
    RAISE EXCEPTION 'FAIL agent accepted';
  EXCEPTION WHEN others THEN
    IF SQLERRM NOT LIKE '%NOT_RECIPIENT%' THEN RAISE; END IF;
  END;
  PERFORM phase2_handover_test.set_jwt('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa');
  PERFORM phase2_handover_test.accept(hid);
  BEGIN
    PERFORM phase2_handover_test.accept(hid);
    RAISE EXCEPTION 'FAIL double accept';
  EXCEPTION WHEN others THEN
    IF SQLERRM NOT LIKE '%ALREADY_ACCEPTED%' THEN RAISE; END IF;
  END;
  SELECT assigned_agent_id, attributed_agent_id INTO assigned, attr
  FROM phase2_handover_test.inbound_leads
  WHERE id = '401c4ea5-d76d-4884-a3bc-86cb1233489a';
  IF assigned <> 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' THEN
    RAISE EXCEPTION 'FAIL assigned not transferred';
  END IF;
  IF attr <> '965fa42e-bfaf-4f0b-824d-e0042e1348c4' THEN
    RAISE EXCEPTION 'FAIL attribution rewritten';
  END IF;
  SELECT count(*) INTO n FROM phase2_handover_test.notifications
  WHERE type = 'TEAM_LEAD_HANDOVER_REQUESTED';
  IF n <> 1 THEN RAISE EXCEPTION 'FAIL request notify %', n; END IF;
END $$;

-- Decline keeps handler
INSERT INTO phase2_handover_test.inbound_leads (
  id, assigned_agent_id, submitted_by_agent_id, attributed_agent_id, responsible_installer_id, metadata
) VALUES (
  '7a75e20f-4d27-4b9c-b5da-5ffc4b0ffbf5',
  'f700b74d-ac1e-4033-85d0-840df1087698',
  '965fa42e-bfaf-4f0b-824d-e0042e1348c4',
  '965fa42e-bfaf-4f0b-824d-e0042e1348c4',
  'f700b74d-ac1e-4033-85d0-840df1087698',
  '{"teamRouting":{"mode":"direct_assign"}}'::jsonb
);

DO $$
DECLARE hid uuid; assigned uuid;
BEGIN
  PERFORM phase2_handover_test.set_jwt('f700b74d-ac1e-4033-85d0-840df1087698');
  hid := phase2_handover_test.request(
    '7a75e20f-4d27-4b9c-b5da-5ffc4b0ffbf5',
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
    'Need closer installer'
  );
  PERFORM phase2_handover_test.set_jwt('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa');
  PERFORM phase2_handover_test.decline(hid);
  SELECT assigned_agent_id INTO assigned FROM phase2_handover_test.inbound_leads
  WHERE id = '7a75e20f-4d27-4b9c-b5da-5ffc4b0ffbf5';
  IF assigned <> 'f700b74d-ac1e-4033-85d0-840df1087698' THEN
    RAISE EXCEPTION 'FAIL decline moved ownership';
  END IF;
END $$;

-- Sender cancel + unauthorized initiator + expired + installed
INSERT INTO phase2_handover_test.inbound_leads (
  id, assigned_agent_id, submitted_by_agent_id, attributed_agent_id, responsible_installer_id, status, metadata
) VALUES
(
  'cccccccc-cccc-cccc-cccc-cccccccccccc',
  'f700b74d-ac1e-4033-85d0-840df1087698',
  '965fa42e-bfaf-4f0b-824d-e0042e1348c4',
  '965fa42e-bfaf-4f0b-824d-e0042e1348c4',
  'f700b74d-ac1e-4033-85d0-840df1087698',
  'assigned',
  '{"teamRouting":{"mode":"direct_assign"}}'::jsonb
),
(
  'dddddddd-dddd-dddd-dddd-dddddddddddd',
  'f700b74d-ac1e-4033-85d0-840df1087698',
  '965fa42e-bfaf-4f0b-824d-e0042e1348c4',
  '965fa42e-bfaf-4f0b-824d-e0042e1348c4',
  'f700b74d-ac1e-4033-85d0-840df1087698',
  'installed',
  '{"teamRouting":{"mode":"direct_assign"}}'::jsonb
);

DO $$
DECLARE hid uuid;
BEGIN
  PERFORM phase2_handover_test.set_jwt('965fa42e-bfaf-4f0b-824d-e0042e1348c4');
  BEGIN
    PERFORM phase2_handover_test.request(
      'cccccccc-cccc-cccc-cccc-cccccccccccc',
      'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
      'Agent trying'
    );
    RAISE EXCEPTION 'FAIL agent initiated handover';
  EXCEPTION WHEN others THEN
    IF SQLERRM NOT LIKE '%NOT_CURRENT_HANDLER%' THEN RAISE; END IF;
  END;

  PERFORM phase2_handover_test.set_jwt('f700b74d-ac1e-4033-85d0-840df1087698');
  BEGIN
    PERFORM phase2_handover_test.request(
      'dddddddd-dddd-dddd-dddd-dddddddddddd',
      'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
      'Already installed'
    );
    RAISE EXCEPTION 'FAIL installed reassigned';
  EXCEPTION WHEN others THEN
    IF SQLERRM NOT LIKE '%LEAD_NOT_REASSIGNABLE%' THEN RAISE; END IF;
  END;

  hid := phase2_handover_test.request(
    'cccccccc-cccc-cccc-cccc-cccccccccccc',
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
    'Cancel me'
  );
  PERFORM phase2_handover_test.cancel(hid);

  INSERT INTO phase2_handover_test.team_lead_handovers (
    id, lead_id, from_installer_id, to_installer_id, originating_agent_id,
    original_responsible_installer_id, reason, status, expires_at
  ) VALUES (
    'eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee',
    'cccccccc-cccc-cccc-cccc-cccccccccccc',
    'f700b74d-ac1e-4033-85d0-840df1087698',
    'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
    '965fa42e-bfaf-4f0b-824d-e0042e1348c4',
    'f700b74d-ac1e-4033-85d0-840df1087698',
    'Expired',
    'expired',
    timezone('utc', now()) - interval '1 hour'
  );
  PERFORM phase2_handover_test.set_jwt('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa');
  BEGIN
    PERFORM phase2_handover_test.accept('eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee');
    RAISE EXCEPTION 'FAIL expired accepted';
  EXCEPTION WHEN others THEN
    IF SQLERRM NOT LIKE '%HANDOVER_EXPIRED%' AND SQLERRM NOT LIKE '%HANDOVER_NOT_PENDING%' THEN RAISE; END IF;
  END;
END $$;

ROLLBACK;
