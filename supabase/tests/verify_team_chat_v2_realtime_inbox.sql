-- Read-only production postcheck for 20261201193000_team_chat_v2_realtime_inbox.sql
SELECT jsonb_build_object(
  'functions', (
    SELECT jsonb_agg(jsonb_build_object('name', p.proname, 'args', pg_get_function_identity_arguments(p.oid)) ORDER BY p.proname, 2)
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname IN (
        'ack_team_chat_delivered',
        'mark_team_chat_read',
        'team_chat_notify_status',
        'team_chat_conversation_id_from_topic',
        'team_chat_message_payload',
        'list_team_chat_messages_around',
        'send_team_chat_message',
        'search_team_chat_messages',
        'list_team_chat_inbox',
        'team_chat_viewer_can_access',
        'team_chat_try_notify'
      )
  ),
  'ack_broadcasts', strpos(pg_get_functiondef('public.ack_team_chat_delivered(uuid,timestamptz)'::regprocedure), 'team_chat_notify_status') > 0,
  'read_broadcasts', strpos(pg_get_functiondef('public.mark_team_chat_read(uuid,timestamptz)'::regprocedure), 'team_chat_notify_status') > 0,
  'ack_monotonic', strpos(pg_get_functiondef('public.ack_team_chat_delivered(uuid,timestamptz)'::regprocedure), 'GREATEST') > 0,
  'read_monotonic', strpos(pg_get_functiondef('public.mark_team_chat_read(uuid,timestamptz)'::regprocedure), 'GREATEST') > 0,
  'notify_uses_realtime_send', strpos(pg_get_functiondef('public.team_chat_notify_status(uuid)'::regprocedure), 'realtime.send') > 0,
  'notify_private_true', strpos(pg_get_functiondef('public.team_chat_notify_status(uuid)'::regprocedure), 'true') > 0,
  'topic_parser_prefix', strpos(pg_get_functiondef('public.team_chat_conversation_id_from_topic(text)'::regprocedure), 'team-chat:') > 0,
  'around_checks_access', strpos(pg_get_functiondef('public.list_team_chat_messages_around(uuid,uuid,integer,integer)'::regprocedure), 'team_chat_viewer_can_access') > 0,
  'send_idempotency', strpos(pg_get_functiondef('public.send_team_chat_message(uuid,text,text,uuid)'::regprocedure), 'unique_violation') > 0
    AND strpos(pg_get_functiondef('public.send_team_chat_message(uuid,text,text,uuid)'::regprocedure), 'team_chat_message_payload') > 0,
  'search_reply_preview', strpos(pg_get_functiondef('public.search_team_chat_messages(uuid,text,integer)'::regprocedure), 'reply_preview') > 0
    AND strpos(pg_get_functiondef('public.search_team_chat_messages(uuid,text,integer)'::regprocedure), 'team_chat_viewer_can_access') > 0,
  'inbox_last_message_id', EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'information_schema' AND table_name = 'dummy'
  ) OR strpos(pg_get_functiondef('public.list_team_chat_inbox()'::regprocedure), 'last_message_id') > 0,
  'inbox_peer_delivered', strpos(pg_get_functiondef('public.list_team_chat_inbox()'::regprocedure), 'peer_delivered_at') > 0,
  'inbox_peer_read', strpos(pg_get_functiondef('public.list_team_chat_inbox()'::regprocedure), 'peer_read_at') > 0,
  'mute_guard', strpos(pg_get_functiondef('public.team_chat_try_notify(uuid,uuid,jsonb)'::regprocedure), 'team_chat_mutes') > 0,
  'type_has_team_chat', strpos(pg_get_constraintdef((SELECT oid FROM pg_constraint WHERE conrelid = 'public.notifications'::regclass AND conname = 'notifications_type_check')), 'TEAM_CHAT_MESSAGE') > 0,
  'type_has_lead_offer', strpos(pg_get_constraintdef((SELECT oid FROM pg_constraint WHERE conrelid = 'public.notifications'::regclass AND conname = 'notifications_type_check')), 'LEAD_OFFER') > 0,
  'tables', jsonb_build_object(
    'messages', to_regclass('public.team_chat_messages') IS NOT NULL,
    'reads', to_regclass('public.team_chat_reads') IS NOT NULL,
    'receipts', to_regclass('public.team_chat_receipts') IS NOT NULL,
    'mutes', to_regclass('public.team_chat_mutes') IS NOT NULL
  ),
  'rls', (
    SELECT jsonb_object_agg(c.relname, c.relrowsecurity)
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public'
      AND c.relname IN ('team_chat_messages','team_chat_reads','team_chat_receipts','team_chat_mutes','team_chat_conversations')
  ),
  'realtime_policies', (
    SELECT COALESCE(jsonb_agg(pol.polname ORDER BY pol.polname), '[]'::jsonb)
    FROM pg_policy pol
    JOIN pg_class c ON c.oid = pol.polrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'realtime' AND c.relname = 'messages'
      AND pol.polname IN ('team_chat_realtime_select','team_chat_realtime_insert')
  ),
  'realtime_schema', EXISTS (SELECT 1 FROM information_schema.schemata WHERE schema_name = 'realtime'),
  'realtime_messages_table', EXISTS (
    SELECT 1 FROM information_schema.tables
    WHERE table_schema = 'realtime' AND table_name = 'messages'
  )
) AS check;