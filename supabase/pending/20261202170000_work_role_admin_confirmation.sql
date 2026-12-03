-- Distinguishes historical is_installer from Admin-confirmed / Admin-assigned roles.
-- Local pending only. Depends on 20261202160000 columns. Do not apply to production.

BEGIN;

ALTER TABLE public.agents
  ADD COLUMN IF NOT EXISTS work_role_confirmed_at timestamptz,
  ADD COLUMN IF NOT EXISTS work_role_confirmed_by uuid,
  ADD COLUMN IF NOT EXISTS work_role_confirmation_source text;

COMMENT ON COLUMN public.agents.work_role_confirmed_at IS
  'When Admin approved a user request or directly assigned the work role. Null = not officially established.';
COMMENT ON COLUMN public.agents.work_role_confirmed_by IS
  'agents.id of the Admin who confirmed or assigned the role.';
COMMENT ON COLUMN public.agents.work_role_confirmation_source IS
  'admin_approved = user request approved; admin_assigned = Admin Actions menu.';

ALTER TABLE public.agents
  DROP CONSTRAINT IF EXISTS agents_work_role_confirmation_source_chk;

ALTER TABLE public.agents
  ADD CONSTRAINT agents_work_role_confirmation_source_chk
  CHECK (
    work_role_confirmation_source IS NULL
    OR work_role_confirmation_source IN ('admin_approved', 'admin_assigned')
  );

CREATE OR REPLACE FUNCTION public.agents_protect_self_update()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  updater_is_admin boolean := false;
BEGIN
  IF coalesce(auth.role(), '') = 'service_role' THEN
    RETURN NEW;
  END IF;

  IF coalesce(current_setting('wam.work_role_rpc', true), '') = '1' THEN
    RETURN NEW;
  END IF;

  SELECT coalesce(is_admin, false)
  INTO updater_is_admin
  FROM public.agents
  WHERE id = auth.uid();

  IF coalesce(updater_is_admin, false) THEN
    RETURN NEW;
  END IF;

  IF auth.uid() IS NULL OR auth.uid() IS DISTINCT FROM OLD.id THEN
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
  NEW.requested_is_installer := OLD.requested_is_installer;
  NEW.work_role_onboarding_at := OLD.work_role_onboarding_at;
  NEW.pending_role_change_is_installer := OLD.pending_role_change_is_installer;
  NEW.pending_role_change_at := OLD.pending_role_change_at;
  NEW.work_role_confirmed_at := OLD.work_role_confirmed_at;
  NEW.work_role_confirmed_by := OLD.work_role_confirmed_by;
  NEW.work_role_confirmation_source := OLD.work_role_confirmation_source;

  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.submit_agent_work_role(p_is_installer boolean)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_row public.agents%ROWTYPE;
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_AUTHENTICATED', 'status', 401);
  END IF;
  IF p_is_installer IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'INVALID_ROLE', 'status', 400);
  END IF;

  SELECT * INTO v_row FROM public.agents WHERE id = v_uid;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'PROFILE_MISSING', 'status', 404);
  END IF;
  IF coalesce(v_row.is_admin, false) OR coalesce(v_row.is_super_admin, false) THEN
    RETURN jsonb_build_object('ok', true, 'skipped', true, 'reason', 'privileged');
  END IF;

  PERFORM set_config('wam.work_role_rpc', '1', true);

  -- Official role already established: only a different request stays pending.
  IF v_row.work_role_confirmed_at IS NOT NULL THEN
    IF coalesce(v_row.is_installer, false) IS NOT DISTINCT FROM p_is_installer THEN
      RETURN jsonb_build_object(
        'ok', true,
        'alreadyCompleted', true,
        'isInstaller', v_row.is_installer,
        'pendingChange', v_row.pending_role_change_is_installer
      );
    END IF;

    UPDATE public.agents
    SET
      requested_is_installer = p_is_installer,
      pending_role_change_is_installer = p_is_installer,
      pending_role_change_at = now(),
      updated_at = now()
    WHERE id = v_uid;

    RETURN jsonb_build_object(
      'ok', true,
      'matched', false,
      'isInstaller', v_row.is_installer,
      'pendingChange', p_is_installer
    );
  END IF;

  -- First selection, including a match to historical is_installer, awaits Admin.
  UPDATE public.agents
  SET
    requested_is_installer = p_is_installer,
    work_role_onboarding_at = now(),
    pending_role_change_is_installer = p_is_installer,
    pending_role_change_at = now(),
    updated_at = now()
  WHERE id = v_uid;

  RETURN jsonb_build_object(
    'ok', true,
    'matched', coalesce(v_row.is_installer, false) IS NOT DISTINCT FROM p_is_installer,
    'isInstaller', v_row.is_installer,
    'pendingChange', p_is_installer,
    'awaitingApproval', true
  );
END;
$$;

REVOKE ALL ON FUNCTION public.submit_agent_work_role(boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.submit_agent_work_role(boolean) TO authenticated;

COMMIT;
