-- Disposable checks for Admin role confirmation stats (no production writes).

BEGIN;

CREATE SCHEMA IF NOT EXISTS phase2_role_confirm;
SET LOCAL search_path = phase2_role_confirm, public;

CREATE TABLE phase2_role_confirm.agents (
  id uuid PRIMARY KEY,
  status text NOT NULL DEFAULT 'approved',
  is_admin boolean NOT NULL DEFAULT false,
  is_super_admin boolean NOT NULL DEFAULT false,
  is_installer boolean NOT NULL DEFAULT true,
  requested_is_installer boolean,
  work_role_onboarding_at timestamptz,
  pending_role_change_is_installer boolean,
  work_role_confirmed_at timestamptz,
  work_role_confirmed_by uuid,
  work_role_confirmation_source text
);

CREATE FUNCTION phase2_role_confirm.submit(p_uid uuid, p_is_installer boolean)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_row phase2_role_confirm.agents%ROWTYPE;
BEGIN
  SELECT * INTO v_row FROM phase2_role_confirm.agents WHERE id = p_uid;
  IF coalesce(v_row.is_admin, false) OR coalesce(v_row.is_super_admin, false) THEN
    RETURN jsonb_build_object('ok', true, 'skipped', true);
  END IF;
  IF v_row.work_role_confirmed_at IS NOT NULL THEN
    IF coalesce(v_row.is_installer, false) IS NOT DISTINCT FROM p_is_installer THEN
      RETURN jsonb_build_object('ok', true, 'alreadyCompleted', true);
    END IF;
    UPDATE phase2_role_confirm.agents
    SET requested_is_installer = p_is_installer,
        pending_role_change_is_installer = p_is_installer
    WHERE id = p_uid;
    RETURN jsonb_build_object('ok', true, 'pendingChange', p_is_installer);
  END IF;
  UPDATE phase2_role_confirm.agents
  SET requested_is_installer = p_is_installer,
      work_role_onboarding_at = now(),
      pending_role_change_is_installer = p_is_installer
  WHERE id = p_uid;
  RETURN jsonb_build_object('ok', true, 'awaitingApproval', true);
END;
$$;

CREATE FUNCTION phase2_role_confirm.admin_approve(p_uid uuid, p_is_installer boolean, p_admin uuid)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  UPDATE phase2_role_confirm.agents
  SET is_installer = p_is_installer,
      requested_is_installer = p_is_installer,
      pending_role_change_is_installer = NULL,
      work_role_onboarding_at = coalesce(work_role_onboarding_at, now()),
      work_role_confirmed_at = now(),
      work_role_confirmed_by = p_admin,
      work_role_confirmation_source = 'admin_approved',
      status = 'approved'
  WHERE id = p_uid;
END;
$$;

CREATE FUNCTION phase2_role_confirm.admin_assign(p_uid uuid, p_is_installer boolean, p_admin uuid)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  UPDATE phase2_role_confirm.agents
  SET is_installer = p_is_installer,
      requested_is_installer = p_is_installer,
      pending_role_change_is_installer = NULL,
      work_role_onboarding_at = coalesce(work_role_onboarding_at, now()),
      work_role_confirmed_at = now(),
      work_role_confirmed_by = p_admin,
      work_role_confirmation_source = 'admin_assigned'
  WHERE id = p_uid;
END;
$$;

DO $$
DECLARE
  hist_inst uuid := gen_random_uuid();
  hist_inst2 uuid := gen_random_uuid();
  hist_agent uuid := gen_random_uuid();
  new_inst uuid := gen_random_uuid();
  new_agent uuid := gen_random_uuid();
  admin_id uuid := gen_random_uuid();
  r jsonb;
  n_inst int;
  n_agent int;
  n_select int;
  n_wait int;
BEGIN
  INSERT INTO phase2_role_confirm.agents (id, is_installer, status) VALUES
    (hist_inst, true, 'approved'),
    (hist_inst2, true, 'approved'),
    (hist_agent, false, 'approved');
  INSERT INTO phase2_role_confirm.agents (id, is_installer, status) VALUES
    (new_inst, false, 'pending'),
    (new_agent, false, 'pending');
  INSERT INTO phase2_role_confirm.agents (id, is_admin, is_installer) VALUES
    (admin_id, true, true);

  -- 1. Historical installer selects Installer: awaiting approval, is_installer unchanged.
  r := phase2_role_confirm.submit(hist_inst, true);
  IF r->>'awaitingApproval' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'scenario 1: matching historical installer must await Admin';
  END IF;

  -- 2. Historical installer selects Agent.
  r := phase2_role_confirm.submit(hist_inst2, false);
  IF (SELECT is_installer FROM phase2_role_confirm.agents WHERE id = hist_inst2) IS NOT TRUE THEN
    RAISE EXCEPTION 'scenario 2: pending request must not change is_installer';
  END IF;

  -- 3. Historical agent selects Agent.
  r := phase2_role_confirm.submit(hist_agent, false);
  IF (SELECT work_role_confirmed_at FROM phase2_role_confirm.agents WHERE id = hist_agent) IS NOT NULL THEN
    RAISE EXCEPTION 'scenario 3: matching agent must not auto-confirm';
  END IF;

  -- 4-5. New registrations.
  r := phase2_role_confirm.submit(new_inst, true);
  r := phase2_role_confirm.submit(new_agent, false);

  -- 12. Admin excluded.
  r := phase2_role_confirm.submit(admin_id, false);
  IF r->>'skipped' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'scenario 12: admin must skip';
  END IF;

  SELECT
    count(*) FILTER (
      WHERE work_role_confirmed_at IS NOT NULL AND is_installer AND NOT is_admin AND NOT is_super_admin
    ),
    count(*) FILTER (
      WHERE work_role_confirmed_at IS NOT NULL AND NOT is_installer AND NOT is_admin AND NOT is_super_admin
    ),
    count(*) FILTER (
      WHERE NOT is_admin AND NOT is_super_admin
        AND work_role_confirmed_at IS NULL
        AND requested_is_installer IS NULL
        AND pending_role_change_is_installer IS NULL
    ),
    count(*) FILTER (
      WHERE NOT is_admin AND NOT is_super_admin
        AND (
          pending_role_change_is_installer IS NOT NULL
          OR (work_role_confirmed_at IS NULL AND requested_is_installer IS NOT NULL)
        )
    )
  INTO n_inst, n_agent, n_select, n_wait
  FROM phase2_role_confirm.agents;

  IF n_inst <> 0 OR n_agent <> 0 THEN
    RAISE EXCEPTION 'pending requests must not count as approved roles: % %', n_inst, n_agent;
  END IF;
  IF n_wait < 5 THEN
    RAISE EXCEPTION 'scenarios 1-5 should await approval, got %', n_wait;
  END IF;

  -- 6. Approve installer request.
  PERFORM phase2_role_confirm.admin_approve(hist_inst, true, admin_id);
  -- 7. Approve agent request.
  PERFORM phase2_role_confirm.admin_approve(new_agent, false, admin_id);

  SELECT
    count(*) FILTER (
      WHERE work_role_confirmed_at IS NOT NULL AND is_installer AND NOT is_admin
    ),
    count(*) FILTER (
      WHERE work_role_confirmed_at IS NOT NULL AND NOT is_installer AND NOT is_admin
    )
  INTO n_inst, n_agent
  FROM phase2_role_confirm.agents;

  IF n_inst <> 1 THEN
    RAISE EXCEPTION 'scenario 6: expected 1 approved installer, got %', n_inst;
  END IF;
  IF n_agent <> 1 THEN
    RAISE EXCEPTION 'scenario 7: expected 1 approved agent, got %', n_agent;
  END IF;

  -- 8-9. Direct Admin assignment.
  PERFORM phase2_role_confirm.admin_assign(hist_inst2, true, admin_id);
  PERFORM phase2_role_confirm.admin_assign(hist_agent, false, admin_id);

  SELECT
    count(*) FILTER (
      WHERE work_role_confirmed_at IS NOT NULL AND is_installer AND NOT is_admin
    ),
    count(*) FILTER (
      WHERE work_role_confirmed_at IS NOT NULL AND NOT is_installer AND NOT is_admin
    )
  INTO n_inst, n_agent
  FROM phase2_role_confirm.agents;

  IF n_inst <> 2 THEN
    RAISE EXCEPTION 'scenario 8: expected 2 approved installers, got %', n_inst;
  END IF;
  IF n_agent <> 2 THEN
    RAISE EXCEPTION 'scenario 9: expected 2 approved agents, got %', n_agent;
  END IF;

  -- 10. Pending role change keeps confirmed installer count.
  UPDATE phase2_role_confirm.agents
  SET pending_role_change_is_installer = false,
      requested_is_installer = false
  WHERE id = hist_inst;
  SELECT count(*) FILTER (
    WHERE work_role_confirmed_at IS NOT NULL AND is_installer AND NOT is_admin
  ) INTO n_inst FROM phase2_role_confirm.agents;
  IF n_inst <> 2 THEN
    RAISE EXCEPTION 'scenario 10: pending change must not drop approved installer count';
  END IF;
  IF (SELECT is_installer FROM phase2_role_confirm.agents WHERE id = hist_inst) IS NOT TRUE THEN
    RAISE EXCEPTION 'scenario 10: operational is_installer must stay';
  END IF;

  -- 11. Reject pending change: counts unchanged.
  UPDATE phase2_role_confirm.agents
  SET pending_role_change_is_installer = NULL
  WHERE id = hist_inst;
  SELECT count(*) FILTER (
    WHERE work_role_confirmed_at IS NOT NULL AND is_installer AND NOT is_admin
  ) INTO n_inst FROM phase2_role_confirm.agents;
  IF n_inst <> 2 THEN
    RAISE EXCEPTION 'scenario 11: reject must not change approved counts';
  END IF;
END;
$$;

ROLLBACK;
