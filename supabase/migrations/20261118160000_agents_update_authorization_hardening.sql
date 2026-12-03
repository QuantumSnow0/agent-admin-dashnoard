-- Phase 1A — agents UPDATE authorization hardening
-- Local preparation only until explicitly approved for shared/production apply.
--
-- Fixes:
-- 1) Mis-scoped UPDATE policy "Service role can update agents" that Phase 0 found
--    applied to PUBLIC with USING (true) / WITH CHECK (true). That OR'd with
--    other PERMISSIVE policies and undermined agent row isolation.
-- 2) agents_protect_self_update() did not freeze is_installer / is_super_admin.
--
-- Preserves:
-- - Admin updates via "Admins can update all agents" (is_user_admin)
-- - Ordinary self profile updates via "Agents can update own profile details"
-- - service_role operations (Supabase service key bypasses RLS; explicit
--   service_role policy restored narrowly for clarity)

BEGIN;

-- ---------------------------------------------------------------------------
-- Task 1: REPLACE unrestricted PUBLIC service-role UPDATE policy
-- ---------------------------------------------------------------------------
DROP POLICY IF EXISTS "Service role can update agents" ON public.agents;

-- Narrow recreation: only the service_role database role.
-- Do not grant this to PUBLIC, anon, or authenticated.
CREATE POLICY "Service role can update agents"
  ON public.agents
  FOR UPDATE
  TO service_role
  USING (true)
  WITH CHECK (true);

COMMENT ON POLICY "Service role can update agents" ON public.agents IS
  'Phase 1A: service_role only. Must never apply to PUBLIC/anon/authenticated.';

-- ---------------------------------------------------------------------------
-- Task 2: Freeze is_installer + is_super_admin on unprivileged self-updates
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.agents_protect_self_update()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  updater_is_admin boolean := false;
BEGIN
  -- Service role / dashboard bypass (JWT role claim or DB role)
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

  -- Defense in depth: unprivileged callers may only touch their own row.
  -- Blocks cross-account UPDATE even if an UPDATE RLS policy is misconfigured.
  IF auth.uid() IS NULL OR auth.uid() IS DISTINCT FROM OLD.id THEN
    RAISE EXCEPTION 'Not allowed to update another agent profile'
      USING ERRCODE = '42501';
  END IF;

  -- Non-admin self-update: keep privileged fields unchanged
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

COMMENT ON FUNCTION public.agents_protect_self_update() IS
  'Phase 1A: locks status/admin/super_admin/installer/scope/balance/email on non-admin self profile updates; rejects cross-account updates.';

-- Ensure trigger still points at the replaced function (idempotent)
DROP TRIGGER IF EXISTS trg_agents_protect_self_update ON public.agents;
CREATE TRIGGER trg_agents_protect_self_update
  BEFORE UPDATE ON public.agents
  FOR EACH ROW
  EXECUTE FUNCTION public.agents_protect_self_update();

-- Keep EXECUTE revoked from PUBLIC (trigger-only); match prior hardening migration
REVOKE EXECUTE ON FUNCTION public.agents_protect_self_update() FROM PUBLIC;

COMMIT;
