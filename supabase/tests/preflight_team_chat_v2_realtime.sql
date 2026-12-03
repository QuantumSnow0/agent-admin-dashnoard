-- Read-only preflight before 20261201193000. No writes.
SELECT jsonb_build_object(
  'project_ok', true,
  'v2_ack', to_regprocedure('public.ack_team_chat_delivered(uuid,timestamptz)') IS NOT NULL,
  'v2_read', to_regprocedure('public.mark_team_chat_read(uuid,timestamptz)') IS NOT NULL,
  'v2_thread_state', to_regprocedure('public.get_team_chat_thread_state(uuid)') IS NOT NULL,
  'v2_inbox', to_regprocedure('public.list_team_chat_inbox()') IS NOT NULL,
  'notify_exists', to_regprocedure('public.team_chat_notify_status(uuid)') IS NOT NULL,
  'around_exists', to_regprocedure('public.list_team_chat_messages_around(uuid,uuid,integer,integer)') IS NOT NULL,
  'ack_already_broadcasts',
    CASE WHEN to_regprocedure('public.ack_team_chat_delivered(uuid,timestamptz)') IS NULL THEN false
         ELSE strpos(pg_get_functiondef('public.ack_team_chat_delivered(uuid,timestamptz)'::regprocedure), 'team_chat_notify_status') > 0
    END,
  'inbox_has_peer_delivered',
    CASE WHEN to_regprocedure('public.list_team_chat_inbox()') IS NULL THEN false
         ELSE strpos(pg_get_functiondef('public.list_team_chat_inbox()'::regprocedure), 'peer_delivered_at') > 0
    END,
  'receipts', to_regclass('public.team_chat_receipts') IS NOT NULL,
  'reads', to_regclass('public.team_chat_reads') IS NOT NULL,
  'realtime_schema', EXISTS (SELECT 1 FROM information_schema.schemata WHERE schema_name = 'realtime'),
  'realtime_messages', EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'realtime' AND table_name = 'messages'
  ),
  'realtime_send', EXISTS (
    SELECT 1 FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'realtime' AND p.proname = 'send'
  ),
  'realtime_topic', EXISTS (
    SELECT 1 FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE (n.nspname = 'realtime' AND p.proname = 'topic')
       OR (n.nspname = 'realtime' AND p.proname = 'topic' )
  ),
  'realtime_topic_fns', (
    SELECT COALESCE(jsonb_agg(n.nspname || '.' || p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')'), '[]'::jsonb)
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE p.proname IN ('topic', 'send')
      AND n.nspname IN ('realtime', 'public', 'extensions')
  ),
  'existing_realtime_policies', (
    SELECT COALESCE(jsonb_agg(pol.polname ORDER BY pol.polname), '[]'::jsonb)
    FROM pg_policy pol
    JOIN pg_class c ON c.oid = pol.polrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'realtime' AND c.relname = 'messages'
  ),
  'viewer_can_access', to_regprocedure('public.team_chat_viewer_can_access(uuid)') IS NOT NULL
) AS preflight;
