-- Rollback for 20261118160000_agents_update_authorization_hardening.sql
-- WARNING: Restoring the pre-Phase-1A PUBLIC USING(true) policy reintroduces
-- the critical authorization hole. Prefer fixing forward, not rolling back to
-- the insecure policy.
--
-- Safe partial rollback: restore protect-function to pre-Phase-1A body (without
-- is_installer / is_super_admin locks) and DROP the service_role-scoped policy.
-- Do NOT recreate the PUBLIC USING(true) variant.

BEGIN;

DROP POLICY IF EXISTS "Service role can update agents" ON public.agents;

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

  IF auth.uid() = OLD.id THEN
    NEW.id := OLD.id;
    NEW.email := OLD.email;
    NEW.status := OLD.status;
    NEW.is_admin := OLD.is_admin;
    NEW.lead_dispatch_scope := OLD.lead_dispatch_scope;
    NEW.is_fallback_agent := OLD.is_fallback_agent;
    NEW.fallback_priority := OLD.fallback_priority;
    NEW.total_earnings := OLD.total_earnings;
    NEW.available_balance := OLD.available_balance;
    NEW.created_at := OLD.created_at;
  END IF;

  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

COMMENT ON FUNCTION public.agents_protect_self_update() IS
  'Locks status/admin/scope/balance/email on non-admin self profile updates.';

DROP TRIGGER IF EXISTS trg_agents_protect_self_update ON public.agents;
CREATE TRIGGER trg_agents_protect_self_update
  BEFORE UPDATE ON public.agents
  FOR EACH ROW
  EXECUTE FUNCTION public.agents_protect_self_update();

REVOKE EXECUTE ON FUNCTION public.agents_protect_self_update() FROM PUBLIC;

COMMIT;
