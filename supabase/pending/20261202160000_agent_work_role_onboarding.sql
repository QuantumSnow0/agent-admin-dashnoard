-- Self-registration work-role request + one-time confirmation.
-- Local pending only. Do not apply to production until authorized.
-- requested_* is never authoritative; is_installer remains admin-assigned.

BEGIN;

ALTER TABLE public.agents
  ADD COLUMN IF NOT EXISTS requested_is_installer boolean,
  ADD COLUMN IF NOT EXISTS work_role_onboarding_at timestamptz,
  ADD COLUMN IF NOT EXISTS pending_role_change_is_installer boolean,
  ADD COLUMN IF NOT EXISTS pending_role_change_at timestamptz;

COMMENT ON COLUMN public.agents.requested_is_installer IS
  'User-requested Installer (true) or Agent (false). Not a permission.';
COMMENT ON COLUMN public.agents.work_role_onboarding_at IS
  'When the user completed the one-time work-role screen.';
COMMENT ON COLUMN public.agents.pending_role_change_is_installer IS
  'Requested change from the currently approved is_installer. Null = none.';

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
  v_match boolean;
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
  -- Skip only admin / super-admin. Existing is_installer is not confirmation.
  IF coalesce(v_row.is_admin, false) OR coalesce(v_row.is_super_admin, false) THEN
    RETURN jsonb_build_object('ok', true, 'skipped', true, 'reason', 'privileged');
  END IF;
  IF v_row.work_role_onboarding_at IS NOT NULL THEN
    RETURN jsonb_build_object(
      'ok', true,
      'alreadyCompleted', true,
      'isInstaller', v_row.is_installer,
      'pendingChange', v_row.pending_role_change_is_installer
    );
  END IF;

  v_match := (coalesce(v_row.is_installer, false) = p_is_installer);

  PERFORM set_config('wam.work_role_rpc', '1', true);

  IF v_match THEN
    UPDATE public.agents
    SET
      requested_is_installer = p_is_installer,
      work_role_onboarding_at = now(),
      pending_role_change_is_installer = NULL,
      pending_role_change_at = NULL,
      updated_at = now()
    WHERE id = v_uid;
    RETURN jsonb_build_object(
      'ok', true,
      'matched', true,
      'isInstaller', p_is_installer,
      'pendingChange', NULL
    );
  END IF;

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
    'matched', false,
    'isInstaller', v_row.is_installer,
    'pendingChange', p_is_installer
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  place jsonb;
  v_airtel text;
  v_safaricom text;
  v_requested boolean;
BEGIN
  v_airtel := NULLIF(btrim(COALESCE(NEW.raw_user_meta_data->>'airtel_phone', '')), '');
  v_safaricom := NULLIF(btrim(COALESCE(NEW.raw_user_meta_data->>'safaricom_phone', '')), '');

  IF v_airtel IS NULL AND v_safaricom IS NULL THEN
    RETURN NEW;
  END IF;

  place := CASE
    WHEN jsonb_typeof(NEW.raw_user_meta_data->'working_place') = 'object'
      THEN NEW.raw_user_meta_data->'working_place'
    ELSE NULL
  END;

  v_requested := CASE
    WHEN NEW.raw_user_meta_data->>'requested_is_installer' = 'true' THEN true
    WHEN NEW.raw_user_meta_data->>'requested_is_installer' = 'false' THEN false
    ELSE NULL
  END;

  INSERT INTO public.agents (
    id,
    email,
    name,
    airtel_phone,
    safaricom_phone,
    town,
    area,
    working_place,
    working_place_updated_at,
    status,
    is_installer,
    requested_is_installer,
    work_role_onboarding_at,
    created_at
  )
  VALUES (
    NEW.id,
    NEW.email,
    COALESCE(NEW.raw_user_meta_data->>'name', NEW.raw_user_meta_data->>'full_name', ''),
    v_airtel,
    v_safaricom,
    COALESCE(NEW.raw_user_meta_data->>'town', NULL),
    COALESCE(NEW.raw_user_meta_data->>'area', NULL),
    place,
    CASE WHEN place IS NOT NULL THEN NOW() ELSE NULL END,
    'pending',
    false,
    v_requested,
    CASE WHEN v_requested IS NOT NULL THEN NOW() ELSE NULL END,
    NOW()
  )
  ON CONFLICT (id) DO UPDATE SET
    name = COALESCE(EXCLUDED.name, agents.name),
    email = EXCLUDED.email,
    working_place = COALESCE(EXCLUDED.working_place, agents.working_place),
    working_place_updated_at = COALESCE(
      EXCLUDED.working_place_updated_at,
      agents.working_place_updated_at
    ),
    requested_is_installer = COALESCE(
      EXCLUDED.requested_is_installer,
      agents.requested_is_installer
    ),
    work_role_onboarding_at = COALESCE(
      agents.work_role_onboarding_at,
      EXCLUDED.work_role_onboarding_at
    );

  RETURN NEW;
EXCEPTION
  WHEN others THEN
    RAISE WARNING 'Error creating agent profile for user %: %', NEW.id, SQLERRM;
    RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.submit_agent_work_role(boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.submit_agent_work_role(boolean) TO authenticated;

COMMIT;
