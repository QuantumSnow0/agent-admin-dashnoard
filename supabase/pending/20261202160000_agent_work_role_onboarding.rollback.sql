-- Rollback for 20261202160000_agent_work_role_onboarding.sql
-- Restores agents_protect_self_update from 20261118160000 and handle_new_user
-- from 20260915180000. Do not run on production unless authorized.

BEGIN;

DROP FUNCTION IF EXISTS public.submit_agent_work_role(boolean);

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
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS TRIGGER AS $$
DECLARE
  place jsonb;
  v_airtel text;
  v_safaricom text;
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

  INSERT INTO public.agents (
    id, email, name, airtel_phone, safaricom_phone, town, area,
    working_place, working_place_updated_at, status, created_at
  )
  VALUES (
    NEW.id, NEW.email,
    COALESCE(NEW.raw_user_meta_data->>'name', NEW.raw_user_meta_data->>'full_name', ''),
    v_airtel, v_safaricom,
    COALESCE(NEW.raw_user_meta_data->>'town', NULL),
    COALESCE(NEW.raw_user_meta_data->>'area', NULL),
    place,
    CASE WHEN place IS NOT NULL THEN NOW() ELSE NULL END,
    'pending', NOW()
  )
  ON CONFLICT (id) DO UPDATE SET
    name = COALESCE(EXCLUDED.name, agents.name),
    email = EXCLUDED.email,
    working_place = COALESCE(EXCLUDED.working_place, agents.working_place),
    working_place_updated_at = COALESCE(
      EXCLUDED.working_place_updated_at,
      agents.working_place_updated_at
    );

  RETURN NEW;
EXCEPTION
  WHEN others THEN
    RAISE WARNING 'Error creating agent profile for user %: %', NEW.id, SQLERRM;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

ALTER TABLE public.agents
  DROP COLUMN IF EXISTS pending_role_change_at,
  DROP COLUMN IF EXISTS pending_role_change_is_installer,
  DROP COLUMN IF EXISTS work_role_onboarding_at,
  DROP COLUMN IF EXISTS requested_is_installer;

COMMIT;
