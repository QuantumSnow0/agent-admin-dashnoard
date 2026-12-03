SELECT jsonb_object_agg(p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')', jsonb_build_object(
  'anon', has_function_privilege('anon', p.oid, 'EXECUTE'),
  'authenticated', has_function_privilege('authenticated', p.oid, 'EXECUTE')
)) AS grants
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
  );