-- Phase 2 Step 2 disposable: immutable original-team attribution + INSERT stamp.
BEGIN;

CREATE EXTENSION IF NOT EXISTS pgcrypto;
DROP SCHEMA IF EXISTS phase2_attr_test CASCADE;
CREATE SCHEMA phase2_attr_test;

CREATE TABLE phase2_attr_test.agents (
  id uuid PRIMARY KEY,
  name text NOT NULL,
  status text NOT NULL DEFAULT 'approved',
  is_admin boolean NOT NULL DEFAULT false,
  is_installer boolean NOT NULL DEFAULT true
);

CREATE TABLE phase2_attr_test.installer_team_memberships (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  installer_id uuid NOT NULL REFERENCES phase2_attr_test.agents(id),
  agent_id uuid NOT NULL REFERENCES phase2_attr_test.agents(id),
  status text NOT NULL CHECK (status IN ('active', 'ended')),
  started_at timestamptz NOT NULL DEFAULT now(),
  ended_at timestamptz
);

CREATE UNIQUE INDEX phase2_attr_one_active
  ON phase2_attr_test.installer_team_memberships (agent_id)
  WHERE status = 'active';

CREATE TABLE phase2_attr_test.inbound_leads (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  status text NOT NULL DEFAULT 'offered',
  assigned_agent_id uuid REFERENCES phase2_attr_test.agents(id),
  responsible_installer_id uuid REFERENCES phase2_attr_test.agents(id),
  attributed_agent_id uuid REFERENCES phase2_attr_test.agents(id),
  customer_name text NOT NULL DEFAULT 'Test'
);

CREATE TABLE phase2_attr_test.customer_registrations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  agent_id uuid NOT NULL REFERENCES phase2_attr_test.agents(id),
  status text NOT NULL,
  commission_exempt boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE OR REPLACE FUNCTION phase2_attr_test.jwt_uid()
RETURNS uuid LANGUAGE sql STABLE AS $$
  SELECT NULLIF(current_setting('request.jwt.claim.sub', true), '')::uuid;
$$;

CREATE OR REPLACE FUNCTION phase2_attr_test.set_jwt(p_sub uuid)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claim.sub', coalesce(p_sub::text, ''), true);
END;
$$;

CREATE OR REPLACE FUNCTION phase2_attr_test.resolve_responsible_installer_id(p_agent_id uuid)
RETURNS uuid
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = phase2_attr_test AS $$
DECLARE
  v_installer uuid;
  v_is_installer boolean;
BEGIN
  IF p_agent_id IS NULL THEN RETURN NULL; END IF;
  SELECT is_installer INTO v_is_installer FROM phase2_attr_test.agents WHERE id = p_agent_id;
  IF NOT FOUND THEN RETURN NULL; END IF;
  IF coalesce(v_is_installer, false) THEN RETURN NULL; END IF;
  SELECT m.installer_id INTO v_installer
  FROM phase2_attr_test.installer_team_memberships m
  WHERE m.agent_id = p_agent_id AND m.status = 'active' LIMIT 1;
  RETURN v_installer;
END;
$$;

CREATE OR REPLACE FUNCTION phase2_attr_test.trg_stamp()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = phase2_attr_test AS $$
DECLARE v_installer uuid;
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.assigned_agent_id IS NULL THEN RETURN NEW; END IF;
    IF NEW.responsible_installer_id IS NOT NULL THEN
      IF NEW.attributed_agent_id IS NULL THEN
        NEW.attributed_agent_id := NEW.assigned_agent_id;
      END IF;
      RETURN NEW;
    END IF;
    v_installer := phase2_attr_test.resolve_responsible_installer_id(NEW.assigned_agent_id);
    IF v_installer IS NOT NULL THEN
      NEW.responsible_installer_id := v_installer;
      NEW.attributed_agent_id := NEW.assigned_agent_id;
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.assigned_agent_id IS NOT DISTINCT FROM OLD.assigned_agent_id THEN
    RETURN NEW;
  END IF;
  IF NEW.assigned_agent_id IS NULL THEN
    NEW.responsible_installer_id := OLD.responsible_installer_id;
    NEW.attributed_agent_id := OLD.attributed_agent_id;
    RETURN NEW;
  END IF;
  IF OLD.responsible_installer_id IS NOT NULL THEN
    NEW.responsible_installer_id := OLD.responsible_installer_id;
    NEW.attributed_agent_id := OLD.attributed_agent_id;
    RETURN NEW;
  END IF;
  v_installer := phase2_attr_test.resolve_responsible_installer_id(NEW.assigned_agent_id);
  IF v_installer IS NOT NULL THEN
    NEW.responsible_installer_id := v_installer;
    NEW.attributed_agent_id := NEW.assigned_agent_id;
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_stamp
  BEFORE INSERT OR UPDATE OF assigned_agent_id ON phase2_attr_test.inbound_leads
  FOR EACH ROW EXECUTE FUNCTION phase2_attr_test.trg_stamp();

ALTER TABLE phase2_attr_test.inbound_leads ENABLE ROW LEVEL SECURITY;
ALTER TABLE phase2_attr_test.inbound_leads FORCE ROW LEVEL SECURITY;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'phase2_attr_rls') THEN
    CREATE ROLE phase2_attr_rls NOLOGIN NOSUPERUSER NOBYPASSRLS;
  END IF;
END;
$$;

GRANT USAGE ON SCHEMA phase2_attr_test TO phase2_attr_rls;
GRANT SELECT ON phase2_attr_test.inbound_leads TO phase2_attr_rls;
GRANT EXECUTE ON FUNCTION phase2_attr_test.jwt_uid() TO phase2_attr_rls;
GRANT EXECUTE ON FUNCTION phase2_attr_test.set_jwt(uuid) TO phase2_attr_rls;

CREATE POLICY assigned_read ON phase2_attr_test.inbound_leads
  FOR SELECT TO phase2_attr_rls
  USING (assigned_agent_id = phase2_attr_test.jwt_uid());

CREATE POLICY installer_stamp_read ON phase2_attr_test.inbound_leads
  FOR SELECT TO phase2_attr_rls
  USING (responsible_installer_id = phase2_attr_test.jwt_uid());

INSERT INTO phase2_attr_test.agents (id, name, is_installer) VALUES
  ('11111111-1111-1111-1111-111111111111', 'Installer One', true),
  ('22222222-2222-2222-2222-222222222222', 'Installer Two', true),
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1', 'Agent One', false),
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa2', 'Agent Two', false),
  ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb1', 'Solo Installer', true);

INSERT INTO phase2_attr_test.installer_team_memberships (installer_id, agent_id, status, started_at)
VALUES (
  '11111111-1111-1111-1111-111111111111',
  'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1',
  'active',
  now() - interval '30 days'
);

INSERT INTO phase2_attr_test.inbound_leads (id, status)
VALUES
  ('c1111111-1111-1111-1111-111111111111', 'offered'),
  ('c2222222-2222-2222-2222-222222222222', 'offered'),
  ('c3333333-3333-3333-3333-333333333333', 'offered');

DO $$
DECLARE
  i1 uuid := '11111111-1111-1111-1111-111111111111';
  i2 uuid := '22222222-2222-2222-2222-222222222222';
  a1 uuid := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1';
  a2 uuid := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa2';
  solo uuid := 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb1';
  lead1 uuid := 'c1111111-1111-1111-1111-111111111111';
  lead2 uuid := 'c2222222-2222-2222-2222-222222222222';
  lead3 uuid := 'c3333333-3333-3333-3333-333333333333';
  lead_ins uuid;
  stamp uuid;
  attr uuid;
  cnt integer;
BEGIN
  -- 1) First team-agent assign stamps original installer + attributed agent
  UPDATE phase2_attr_test.inbound_leads
  SET assigned_agent_id = a1, status = 'assigned' WHERE id = lead1;
  SELECT responsible_installer_id, attributed_agent_id INTO stamp, attr
  FROM phase2_attr_test.inbound_leads WHERE id = lead1;
  IF stamp IS DISTINCT FROM i1 OR attr IS DISTINCT FROM a1 THEN
    RAISE EXCEPTION 'FAIL 1: stamp=% attr=%', stamp, attr;
  END IF;

  -- 2) Solo installer assign leaves stamp NULL
  UPDATE phase2_attr_test.inbound_leads
  SET assigned_agent_id = solo, status = 'assigned' WHERE id = lead2;
  SELECT responsible_installer_id INTO stamp FROM phase2_attr_test.inbound_leads WHERE id = lead2;
  IF stamp IS NOT NULL THEN RAISE EXCEPTION 'FAIL 2: solo stamped'; END IF;

  -- 3) Unassign keeps original stamp
  UPDATE phase2_attr_test.inbound_leads
  SET assigned_agent_id = NULL, status = 'offered' WHERE id = lead1;
  SELECT responsible_installer_id, attributed_agent_id INTO stamp, attr
  FROM phase2_attr_test.inbound_leads WHERE id = lead1;
  IF stamp IS DISTINCT FROM i1 OR attr IS DISTINCT FROM a1 THEN
    RAISE EXCEPTION 'FAIL 3: stamp lost on unassign';
  END IF;

  -- 4) Membership transfer does not rewrite stamp
  UPDATE phase2_attr_test.installer_team_memberships
  SET status = 'ended', ended_at = now() WHERE agent_id = a1 AND status = 'active';
  INSERT INTO phase2_attr_test.installer_team_memberships (installer_id, agent_id, status)
  VALUES (i2, a1, 'active');
  SELECT responsible_installer_id INTO stamp FROM phase2_attr_test.inbound_leads WHERE id = lead1;
  IF stamp IS DISTINCT FROM i1 THEN RAISE EXCEPTION 'FAIL 4: transfer rewrote stamp'; END IF;

  -- 5) Reassign owner to agent under i2 — stamp stays i1 (no silent expose to i2)
  INSERT INTO phase2_attr_test.installer_team_memberships (installer_id, agent_id, status)
  VALUES (i2, a2, 'active');
  UPDATE phase2_attr_test.inbound_leads
  SET assigned_agent_id = a2, status = 'assigned' WHERE id = lead1;
  SELECT responsible_installer_id, attributed_agent_id INTO stamp, attr
  FROM phase2_attr_test.inbound_leads WHERE id = lead1;
  IF stamp IS DISTINCT FROM i1 OR attr IS DISTINCT FROM a1 THEN
    RAISE EXCEPTION 'FAIL 5: reassign changed original attribution stamp=% attr=%', stamp, attr;
  END IF;

  -- 6) INSERT with assigned_agent_id already set stamps correctly
  INSERT INTO phase2_attr_test.inbound_leads (id, status, assigned_agent_id)
  VALUES ('c4444444-4444-4444-4444-444444444444', 'assigned', a1)
  RETURNING id, responsible_installer_id, attributed_agent_id INTO lead_ins, stamp, attr;
  IF stamp IS DISTINCT FROM i2 OR attr IS DISTINCT FROM a1 THEN
    -- a1 is now on i2 after transfer
    RAISE EXCEPTION 'FAIL 6: INSERT path stamp=% attr=% expected i2/a1', stamp, attr;
  END IF;

  -- 7) RLS: i2 cannot see lead1 (still stamped i1)
  EXECUTE 'SET LOCAL ROLE phase2_attr_rls';
  PERFORM phase2_attr_test.set_jwt(i2);
  SELECT count(*) INTO cnt FROM phase2_attr_test.inbound_leads WHERE id = lead1;
  IF cnt <> 0 THEN RAISE EXCEPTION 'FAIL 7: i2 sees historical i1 lead'; END IF;

  -- 8) i1 still sees lead1 via original stamp
  PERFORM phase2_attr_test.set_jwt(i1);
  SELECT count(*) INTO cnt FROM phase2_attr_test.inbound_leads WHERE id = lead1;
  IF cnt <> 1 THEN RAISE EXCEPTION 'FAIL 8: i1 lost historical lead'; END IF;

  -- 9) Current assignee a2 can read via assigned_agent_id
  PERFORM phase2_attr_test.set_jwt(a2);
  SELECT count(*) INTO cnt FROM phase2_attr_test.inbound_leads WHERE id = lead1;
  IF cnt <> 1 THEN RAISE EXCEPTION 'FAIL 9: current assignee cannot read'; END IF;

  -- 10) i2 can see INSERT-stamped lead under their team
  PERFORM phase2_attr_test.set_jwt(i2);
  SELECT count(*) INTO cnt FROM phase2_attr_test.inbound_leads WHERE id = lead_ins;
  IF cnt <> 1 THEN RAISE EXCEPTION 'FAIL 10: i2 cannot see insert-stamped lead'; END IF;

  EXECUTE 'RESET ROLE';

  -- 11) Historical registration window: created during i1 membership still counts after end
  INSERT INTO phase2_attr_test.customer_registrations (agent_id, status, created_at)
  VALUES (a1, 'installed', now() - interval '10 days');
  -- a1 membership with i1 ended; window still overlaps created_at
  SELECT count(*) INTO cnt
  FROM phase2_attr_test.customer_registrations r
  WHERE r.agent_id = a1 AND r.status = 'installed'
    AND EXISTS (
      SELECT 1 FROM phase2_attr_test.installer_team_memberships m
      WHERE m.installer_id = i1 AND m.agent_id = a1
        AND r.created_at >= m.started_at
        AND r.created_at < coalesce(m.ended_at, 'infinity'::timestamptz)
    );
  IF cnt <> 1 THEN RAISE EXCEPTION 'FAIL 11: historical registration window broken'; END IF;

  -- 12) Registration after leaving i1 does not count for i1
  INSERT INTO phase2_attr_test.customer_registrations (agent_id, status, created_at)
  VALUES (a1, 'installed', now() + interval '1 minute');
  SELECT count(*) INTO cnt
  FROM phase2_attr_test.customer_registrations r
  WHERE r.agent_id = a1 AND r.status = 'installed'
    AND r.created_at > now()
    AND EXISTS (
      SELECT 1 FROM phase2_attr_test.installer_team_memberships m
      WHERE m.installer_id = i1 AND m.agent_id = a1
        AND r.created_at >= m.started_at
        AND r.created_at < coalesce(m.ended_at, 'infinity'::timestamptz)
    );
  IF cnt <> 0 THEN RAISE EXCEPTION 'FAIL 12: post-membership reg counted for old installer'; END IF;

  RAISE NOTICE 'Phase 2 Step 2 responsible_installer assertions PASSED (12 checks)';
END;
$$;

DROP SCHEMA phase2_attr_test CASCADE;
COMMIT;
