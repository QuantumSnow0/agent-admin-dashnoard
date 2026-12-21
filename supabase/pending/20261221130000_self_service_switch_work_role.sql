-- Allow approved non-admin users to switch their own work role
-- between Agent (is_installer = false) and Installer (is_installer = true).

CREATE OR REPLACE FUNCTION public.switch_agent_work_role(p_is_installer boolean)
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

  SELECT * INTO v_row FROM public.agents WHERE id = v_uid FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'PROFILE_MISSING', 'status', 404);
  END IF;
  IF v_row.status IS DISTINCT FROM 'approved' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'ACCOUNT_NOT_APPROVED', 'status', 403);
  END IF;

  PERFORM set_config('wam.work_role_rpc', '1', true);

  UPDATE public.agents
  SET
    is_installer = p_is_installer,
    requested_is_installer = p_is_installer,
    pending_role_change_is_installer = NULL,
    pending_role_change_at = NULL,
    work_role_onboarding_at = coalesce(work_role_onboarding_at, now()),
    work_role_confirmed_at = coalesce(work_role_confirmed_at, now()),
    updated_at = now()
  WHERE id = v_uid;

  RETURN jsonb_build_object(
    'ok', true,
    'isInstaller', p_is_installer
  );
END;
$$;

REVOKE ALL ON FUNCTION public.switch_agent_work_role(boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.switch_agent_work_role(boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.switch_agent_work_role(boolean) TO service_role;
