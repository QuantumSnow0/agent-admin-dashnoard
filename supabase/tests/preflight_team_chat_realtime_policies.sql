-- Read-only: inspect realtime.messages RLS and notify function bodies.
SELECT jsonb_build_object(
  'messages_rls', (
    SELECT c.relrowsecurity
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'realtime' AND c.relname = 'messages'
  ),
  'policies', (
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'name', pol.polname,
      'cmd', pol.polcmd,
      'roles', pol.polroles::regrole[],
      'qual', pg_get_expr(pol.polqual, pol.polrelid),
      'with_check', pg_get_expr(pol.polwithcheck, pol.polrelid)
    ) ORDER BY pol.polname), '[]'::jsonb)
    FROM pg_policy pol
    JOIN pg_class c ON c.oid = pol.polrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'realtime' AND c.relname = 'messages'
  ),
  'notify_def_has_private_true', strpos(pg_get_functiondef('public.team_chat_notify_status(uuid)'::regprocedure), ', true') > 0
    OR strpos(pg_get_functiondef('public.team_chat_notify_status(uuid)'::regprocedure), ',true') > 0,
  'topic_parser_def', pg_get_functiondef('public.team_chat_conversation_id_from_topic(text)'::regprocedure),
  'inbox_cols', (
    SELECT pg_get_function_result('public.list_team_chat_inbox()'::regprocedure)
  )
) AS detail;
