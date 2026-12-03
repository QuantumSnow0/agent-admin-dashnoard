-- Bootstrap a production-like public.agents authorization surface on a
-- disposable database BEFORE applying the Phase 1A forward migration.
-- Not for production.

BEGIN;

CREATE SCHEMA IF NOT EXISTS auth;

CREATE OR REPLACE FUNCTION auth.uid()
RETURNS uuid
LANGUAGE sql
STABLE
AS $$
  SELECT NULLIF(current_setting('request.jwt.claim.sub', true), '')::uuid;
$$;

CREATE OR REPLACE FUNCTION auth.role()
RETURNS text
LANGUAGE sql
STABLE
AS $$
  SELECT coalesce(nullif(current_setting('request.jwt.claim.role', true), ''), '');
$$;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
    CREATE ROLE service_role NOLOGIN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
    CREATE ROLE authenticated NOLOGIN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
    CREATE ROLE anon NOLOGIN;
  END IF;
END;
$$;

DROP TABLE IF EXISTS public.agents CASCADE;

CREATE TABLE public.agents (
  id uuid PRIMARY KEY,
  name text NOT NULL,
  email text NOT NULL UNIQUE,
  status text NOT NULL DEFAULT 'approved',
  is_admin boolean NOT NULL DEFAULT false,
  is_super_admin boolean NOT NULL DEFAULT false,
  is_installer boolean NOT NULL DEFAULT true,
  lead_dispatch_scope text NOT NULL DEFAULT 'none',
  is_fallback_agent boolean NOT NULL DEFAULT false,
  fallback_priority integer NOT NULL DEFAULT 100,
  total_earnings integer NOT NULL DEFAULT 0,
  available_balance integer NOT NULL DEFAULT 0,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.agents ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.agents FORCE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION public.is_user_admin(check_user_id uuid)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  RETURN EXISTS (
    SELECT 1 FROM public.agents
    WHERE id = check_user_id AND is_admin = true
  );
END;
$$;

-- Pre-Phase-1A protect function (missing installer/super_admin locks)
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

DROP TRIGGER IF EXISTS trg_agents_protect_self_update ON public.agents;
CREATE TRIGGER trg_agents_protect_self_update
  BEFORE UPDATE ON public.agents
  FOR EACH ROW
  EXECUTE FUNCTION public.agents_protect_self_update();

CREATE POLICY "Admins can update all agents"
  ON public.agents
  FOR UPDATE
  USING (is_user_admin(auth.uid()))
  WITH CHECK (is_user_admin(auth.uid()));

CREATE POLICY "Agents can update own profile details"
  ON public.agents
  FOR UPDATE
  USING (auth.uid() = id AND status IN ('pending', 'approved'))
  WITH CHECK (auth.uid() = id AND status IN ('pending', 'approved'));

-- Insecure production-like policy (the bug Phase 1A fixes)
CREATE POLICY "Service role can update agents"
  ON public.agents
  FOR UPDATE
  TO public
  USING (true)
  WITH CHECK (true);

CREATE POLICY "Agents can view own profile"
  ON public.agents
  FOR SELECT
  USING (auth.uid() = id OR is_user_admin(auth.uid()));

CREATE POLICY "Admins can view all agents"
  ON public.agents
  FOR SELECT
  USING (is_user_admin(auth.uid()));

GRANT SELECT, INSERT, UPDATE, DELETE ON public.agents TO authenticated, anon, service_role;

COMMIT;
