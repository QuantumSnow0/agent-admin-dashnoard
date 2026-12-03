-- Disposable checks for work-role onboarding (no production writes).

BEGIN;

CREATE SCHEMA IF NOT EXISTS phase2_work_role;
SET LOCAL search_path = phase2_work_role, public;

CREATE TABLE phase2_work_role.agents (
  id uuid PRIMARY KEY,
  is_admin boolean NOT NULL DEFAULT false,
  is_super_admin boolean NOT NULL DEFAULT false,
  is_installer boolean NOT NULL DEFAULT false,
  requested_is_installer boolean,
  work_role_onboarding_at timestamptz,
  pending_role_change_is_installer boolean
);

CREATE FUNCTION phase2_work_role.submit(p_uid uuid, p_is_installer boolean)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_row phase2_work_role.agents%ROWTYPE; v_match boolean;
BEGIN
  SELECT * INTO v_row FROM phase2_work_role.agents WHERE id = p_uid;
  IF coalesce(v_row.is_admin, false) OR coalesce(v_row.is_super_admin, false) THEN
    RETURN jsonb_build_object('ok', true, 'skipped', true);
  END IF;
  IF v_row.work_role_onboarding_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', true, 'alreadyCompleted', true);
  END IF;
  v_match := (coalesce(v_row.is_installer, false) = p_is_installer);
  IF v_match THEN
    UPDATE phase2_work_role.agents
    SET requested_is_installer = p_is_installer,
        work_role_onboarding_at = now(),
        pending_role_change_is_installer = NULL
    WHERE id = p_uid;
    RETURN jsonb_build_object('ok', true, 'matched', true);
  END IF;
  UPDATE phase2_work_role.agents
  SET requested_is_installer = p_is_installer,
      work_role_onboarding_at = now(),
      pending_role_change_is_installer = p_is_installer
  WHERE id = p_uid;
  RETURN jsonb_build_object('ok', true, 'matched', false, 'pendingChange', p_is_installer);
END;
$$;

DO $$
DECLARE
  installer uuid := gen_random_uuid();
  agent uuid := gen_random_uuid();
  admin uuid := gen_random_uuid();
  r jsonb;
  pending boolean;
  onboard timestamptz;
  approved boolean;
BEGIN
  INSERT INTO phase2_work_role.agents (id, is_installer) VALUES (installer, true);
  INSERT INTO phase2_work_role.agents (id, is_installer) VALUES (agent, false);
  INSERT INTO phase2_work_role.agents (id, is_admin, is_installer) VALUES (admin, true, true);

  r := phase2_work_role.submit(installer, true);
  IF r->>'matched' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'existing installer confirmation should match';
  END IF;
  SELECT is_installer, pending_role_change_is_installer, work_role_onboarding_at
  INTO approved, pending, onboard
  FROM phase2_work_role.agents WHERE id = installer;
  IF approved IS NOT TRUE OR pending IS NOT NULL OR onboard IS NULL THEN
    RAISE EXCEPTION 'matching confirmation must preserve installer role';
  END IF;

  r := phase2_work_role.submit(agent, true);
  IF r->>'matched' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'agent requesting installer should not auto-grant';
  END IF;
  SELECT is_installer, pending_role_change_is_installer
  INTO approved, pending
  FROM phase2_work_role.agents WHERE id = agent;
  IF approved IS NOT FALSE OR pending IS NOT TRUE THEN
    RAISE EXCEPTION 'role change must stay pending without changing is_installer';
  END IF;

  r := phase2_work_role.submit(admin, false);
  IF r->>'skipped' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'admin must skip work-role selection';
  END IF;
END;
$$;

ROLLBACK;
