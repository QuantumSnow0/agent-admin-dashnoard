-- Rollback Team Chat 2.0 additive objects. Does not drop chat history tables.

BEGIN;

DROP TRIGGER IF EXISTS trg_team_chat_reply_same_conversation ON public.team_chat_messages;
DROP FUNCTION IF EXISTS public.team_chat_enforce_reply_same_conversation();
DROP FUNCTION IF EXISTS public.ack_team_chat_delivered(uuid, timestamptz);
DROP FUNCTION IF EXISTS public.get_team_chat_thread_state(uuid);
DROP FUNCTION IF EXISTS public.set_team_chat_muted(uuid, boolean);
DROP FUNCTION IF EXISTS public.search_team_chat_messages(uuid, text, integer);

DROP FUNCTION IF EXISTS public.send_team_chat_message(uuid, text, text, uuid);
DROP FUNCTION IF EXISTS public.list_team_chat_messages(uuid, timestamptz, integer);

-- Restore pre-v2 list/send signatures (reply columns ignored).
CREATE FUNCTION public.list_team_chat_messages(
  p_conversation_id uuid,
  p_before timestamptz DEFAULT NULL,
  p_limit integer DEFAULT 30
)
RETURNS TABLE (
  id uuid,
  conversation_id uuid,
  sender_id uuid,
  body text,
  created_at timestamptz,
  client_idempotency_key text
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_limit integer := LEAST(GREATEST(COALESCE(p_limit, 30), 1), 50);
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '42501';
  END IF;
  IF NOT public.team_chat_viewer_can_access(p_conversation_id) THEN
    RAISE EXCEPTION 'NOT_TEAMMATES' USING ERRCODE = '42501';
  END IF;
  RETURN QUERY
  SELECT m.id, m.conversation_id, m.sender_id, m.body, m.created_at, m.client_idempotency_key
  FROM public.team_chat_messages m
  WHERE m.conversation_id = p_conversation_id
    AND (p_before IS NULL OR m.created_at < p_before)
  ORDER BY m.created_at DESC
  LIMIT v_limit;
END;
$$;

CREATE FUNCTION public.send_team_chat_message(
  p_conversation_id uuid,
  p_body text,
  p_idempotency_key text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_conv public.team_chat_conversations%ROWTYPE;
  v_body text := btrim(COALESCE(p_body, ''));
  v_key text := btrim(COALESCE(p_idempotency_key, ''));
  v_row public.team_chat_messages%ROWTYPE;
  v_other uuid;
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_AUTHENTICATED', 'status', 401);
  END IF;
  IF v_key = '' OR char_length(v_key) > 80 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'INVALID_IDEMPOTENCY', 'status', 400);
  END IF;
  IF v_body = '' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'EMPTY_MESSAGE', 'status', 400);
  END IF;
  IF char_length(v_body) > 1000 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'MESSAGE_TOO_LONG', 'status', 400);
  END IF;
  SELECT * INTO v_conv FROM public.team_chat_conversations WHERE id = p_conversation_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'CONVERSATION_NOT_FOUND', 'status', 404);
  END IF;
  IF v_conv.installer_id IS DISTINCT FROM v_uid AND v_conv.agent_id IS DISTINCT FROM v_uid THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_PARTICIPANT', 'status', 403);
  END IF;
  IF NOT public.team_chat_active_pair(v_conv.installer_id, v_conv.agent_id) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'MEMBERSHIP_ENDED', 'status', 403);
  END IF;
  BEGIN
    INSERT INTO public.team_chat_messages (conversation_id, sender_id, body, client_idempotency_key)
    VALUES (p_conversation_id, v_uid, v_body, v_key)
    RETURNING * INTO v_row;
  EXCEPTION WHEN unique_violation THEN
    SELECT * INTO v_row FROM public.team_chat_messages
    WHERE conversation_id = p_conversation_id AND sender_id = v_uid AND client_idempotency_key = v_key;
    RETURN jsonb_build_object('ok', true, 'idempotent', true, 'message', jsonb_build_object(
      'id', v_row.id, 'conversationId', v_row.conversation_id, 'senderId', v_row.sender_id,
      'body', v_row.body, 'createdAt', v_row.created_at, 'clientIdempotencyKey', v_row.client_idempotency_key
    ));
  END;
  v_other := CASE WHEN v_uid = v_conv.installer_id THEN v_conv.agent_id ELSE v_conv.installer_id END;
  PERFORM public.team_chat_try_notify(
    v_other, p_conversation_id,
    jsonb_build_object('kind', 'team_chat', 'conversationId', p_conversation_id, 'messageId', v_row.id, 'senderId', v_uid)
  );
  RETURN jsonb_build_object('ok', true, 'idempotent', false, 'message', jsonb_build_object(
    'id', v_row.id, 'conversationId', v_row.conversation_id, 'senderId', v_row.sender_id,
    'body', v_row.body, 'createdAt', v_row.created_at, 'clientIdempotencyKey', v_row.client_idempotency_key
  ));
END;
$$;

DROP TABLE IF EXISTS public.team_chat_mutes;
DROP TABLE IF EXISTS public.team_chat_receipts;
DROP INDEX IF EXISTS public.team_chat_messages_body_search_idx;
DROP INDEX IF EXISTS public.team_chat_messages_reply_idx;
ALTER TABLE public.team_chat_messages DROP COLUMN IF EXISTS reply_to_message_id;

GRANT EXECUTE ON FUNCTION public.list_team_chat_messages(uuid, timestamptz, integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.send_team_chat_message(uuid, text, text) TO authenticated;
REVOKE ALL ON FUNCTION public.team_chat_try_notify(uuid, uuid, jsonb) FROM PUBLIC, anon, authenticated;

COMMIT;
