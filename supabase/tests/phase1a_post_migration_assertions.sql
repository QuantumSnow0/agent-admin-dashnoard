-- Behavioral assertions AFTER Phase 1A forward migration on disposable DB.
-- Expects bootstrap + migration already applied to public.agents.

\set ON_ERROR_STOP on

DO $$
DECLARE
  user_a uuid := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
  user_b uuid := 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';
  admin_u uuid := 'cccccccc-cccc-cccc-cccc-cccccccccccc';
  v_name text;
  v_installer boolean;
  v_admin boolean;
  v_super boolean;
  v_rows integer;
  v_roles text;
BEGIN
  DELETE FROM public.agents WHERE id IN (user_a, user_b, admin_u);

  -- Inserts as table owner / migration role (bypass for seed only)
  INSERT INTO public.agents (id, name, email, status, is_admin, is_super_admin, is_installer)
  VALUES
    (user_a, 'Agent A', 'phase1a-a@example.test', 'approved', false, false, false),
    (user_b, 'Agent B', 'phase1a-b@example.test', 'approved', false, false, true),
    (admin_u, 'Admin C', 'phase1a-admin@example.test', 'approved', true, false, true);

  -- 1) Ordinary profile update
  PERFORM set_config('request.jwt.claim.sub', user_a::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
  UPDATE public.agents SET name = 'Agent A Updated' WHERE id = user_a;
  SELECT name INTO v_name FROM public.agents WHERE id = user_a;
  IF v_name IS DISTINCT FROM 'Agent A Updated' THEN
    RAISE EXCEPTION 'FAIL 1: ordinary profile update';
  END IF;

  -- 2) Cross-user update denied
  BEGIN
    UPDATE public.agents SET name = 'Hacked B' WHERE id = user_b;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
  EXCEPTION WHEN insufficient_privilege OR OTHERS THEN
    v_rows := -1;
  END;
  SELECT name INTO v_name FROM public.agents WHERE id = user_b;
  IF v_name IS DISTINCT FROM 'Agent B' OR v_rows > 0 THEN
    RAISE EXCEPTION 'FAIL 2: cross-user update name=% rows=%', v_name, v_rows;
  END IF;

  -- 3) Installer self-promotion blocked
  UPDATE public.agents SET is_installer = true WHERE id = user_a;
  SELECT is_installer INTO v_installer FROM public.agents WHERE id = user_a;
  IF v_installer IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL 3: installer self-promotion';
  END IF;

  -- 4) Super-admin / admin self-promotion blocked
  UPDATE public.agents SET is_admin = true, is_super_admin = true WHERE id = user_a;
  SELECT is_admin, is_super_admin INTO v_admin, v_super FROM public.agents WHERE id = user_a;
  IF v_admin OR v_super THEN
    RAISE EXCEPTION 'FAIL 4: privilege self-promotion';
  END IF;

  -- 5) Admin operations still work
  PERFORM set_config('request.jwt.claim.sub', admin_u::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
  UPDATE public.agents SET is_installer = true, name = 'Agent A by Admin' WHERE id = user_a;
  SELECT name, is_installer INTO v_name, v_installer FROM public.agents WHERE id = user_a;
  IF v_name IS DISTINCT FROM 'Agent A by Admin' OR v_installer IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL 5: admin update';
  END IF;

  -- 6) Service-role policy scoped correctly + service_role JWT bypass works
  SELECT roles::text INTO v_roles
  FROM pg_policies
  WHERE schemaname = 'public'
    AND tablename = 'agents'
    AND policyname = 'Service role can update agents';

  IF v_roles IS NULL OR v_roles ILIKE '%public%' OR v_roles ILIKE '%anon%' OR v_roles ILIKE '%authenticated%' THEN
    RAISE EXCEPTION 'FAIL 6a: service policy roles=%', v_roles;
  END IF;
  IF v_roles NOT ILIKE '%service_role%' THEN
    RAISE EXCEPTION 'FAIL 6b: service_role missing from roles=%', v_roles;
  END IF;

  PERFORM set_config('request.jwt.claim.sub', user_b::text, true);
  PERFORM set_config('request.jwt.claim.role', 'service_role', true);
  UPDATE public.agents SET name = 'Service Touched B' WHERE id = user_b;
  SELECT name INTO v_name FROM public.agents WHERE id = user_b;
  IF v_name IS DISTINCT FROM 'Service Touched B' THEN
    RAISE EXCEPTION 'FAIL 6c: service_role update failed';
  END IF;

  -- Protect function mentions new locks
  IF position('is_installer' IN pg_get_functiondef('public.agents_protect_self_update()'::regprocedure)) = 0
     OR position('is_super_admin' IN pg_get_functiondef('public.agents_protect_self_update()'::regprocedure)) = 0 THEN
    RAISE EXCEPTION 'FAIL 7: protect function missing new locks';
  END IF;

  DELETE FROM public.agents WHERE id IN (user_a, user_b, admin_u);
  RAISE NOTICE 'Phase 1A post-migration assertions PASSED';
END;
$$;
