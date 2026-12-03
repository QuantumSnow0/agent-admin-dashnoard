-- Rollback 20261201193000_team_chat_v2_realtime_inbox.sql
-- Restores Team Chat 2.0 RPC bodies from 20261201190000_team_chat_v2.sql
-- plus original list_team_chat_inbox / mark_team_chat_read.
-- Does not drop chat tables or v2 receipts/mutes/reply columns.

BEGIN;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM information_schema.schemata WHERE schema_name = 'realtime')
     AND EXISTS (
       SELECT 1 FROM information_schema.tables
       WHERE table_schema = 'realtime' AND table_name = 'messages'
     )
  THEN
    EXECUTE 'DROP POLICY IF EXISTS team_chat_realtime_select ON realtime.messages';
    EXECUTE 'DROP POLICY IF EXISTS team_chat_realtime_insert ON realtime.messages';
  END IF;
END $$;

DROP FUNCTION IF EXISTS public.list_team_chat_messages_around(uuid, uuid, integer, integer);
DROP FUNCTION IF EXISTS public.team_chat_notify_status(uuid);
DROP FUNCTION IF EXISTS public.team_chat_message_payload(public.team_chat_messages);
DROP FUNCTION IF EXISTS public.team_chat_conversation_id_from_topic(text);

DROP FUNCTION IF EXISTS public.search_team_chat_messages(uuid, text, integer);
CREATE FUNCTION public.search_team_chat_messages(
  p_conversation_id uuid,
  p_query text,
  p_limit integer DEFAULT 20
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
  v_q text := btrim(COALESCE(p_query, ''));
  v_like text;
  v_limit integer := LEAST(GREATEST(COALESCE(p_limit, 20), 1), 30);
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '42501';
  END IF;
  IF NOT public.team_chat_viewer_can_access(p_conversation_id) THEN
    RAISE EXCEPTION 'NOT_TEAMMATES' USING ERRCODE = '42501';
  END IF;
  IF char_length(v_q) < 2 THEN
    RETURN;
  END IF;
  v_like := '%' || replace(replace(replace(v_q, '\', '\\'), '%', '\%'), '_', '\_') || '%';
  RETURN QUERY
  SELECT m.id, m.conversation_id, m.sender_id, m.body, m.created_at, m.client_idempotency_key
  FROM public.team_chat_messages m
  WHERE m.conversation_id = p_conversation_id
    AND (
      m.body ILIKE v_like ESCAPE '\'
      OR to_tsvector('simple', m.body) @@ websearch_to_tsquery('simple', v_q)
    )
  ORDER BY m.created_at DESC
  LIMIT v_limit;
END;
$$;

DROP FUNCTION IF EXISTS public.list_team_chat_inbox();
CREATE FUNCTION public.list_team_chat_inbox()
RETURNS TABLE (
  peer_id uuid,
  peer_name text,
  peer_role text,
  conversation_id uuid,
  last_message_preview text,
  last_message_at timestamptz,
  last_sender_id uuid,
  unread_count integer
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '42501';
  END IF;

  RETURN QUERY
  WITH pairs AS (
    SELECT m.installer_id, m.agent_id, m.started_at
    FROM public.installer_team_memberships m
    WHERE m.status = 'active'
      AND (m.installer_id = v_uid OR m.agent_id = v_uid)
  )
  SELECT
    CASE WHEN v_uid = p.installer_id THEN p.agent_id ELSE p.installer_id END AS peer_id,
    nullif(btrim(COALESCE(a.name, '')), '') AS peer_name,
    CASE WHEN v_uid = p.installer_id THEN 'agent' ELSE 'installer' END AS peer_role,
    c.id AS conversation_id,
    lm.body AS last_message_preview,
    lm.created_at AS last_message_at,
    lm.sender_id AS last_sender_id,
    COALESCE(uc.unread_count, 0)::integer AS unread_count
  FROM pairs p
  LEFT JOIN public.team_chat_conversations c
    ON c.installer_id = p.installer_id AND c.agent_id = p.agent_id
  LEFT JOIN public.agents a
    ON a.id = CASE WHEN v_uid = p.installer_id THEN p.agent_id ELSE p.installer_id END
  LEFT JOIN LATERAL (
    SELECT m.body, m.created_at, m.sender_id
    FROM public.team_chat_messages m
    WHERE c.id IS NOT NULL AND m.conversation_id = c.id
    ORDER BY m.created_at DESC
    LIMIT 1
  ) lm ON true
  LEFT JOIN LATERAL (
    SELECT COUNT(*)::integer AS unread_count
    FROM public.team_chat_messages m
    LEFT JOIN public.team_chat_reads r
      ON r.conversation_id = m.conversation_id AND r.reader_id = v_uid
    WHERE c.id IS NOT NULL
      AND m.conversation_id = c.id
      AND m.sender_id IS DISTINCT FROM v_uid
      AND m.created_at > COALESCE(r.last_read_at, '-infinity'::timestamptz)
  ) uc ON true
  ORDER BY COALESCE(lm.created_at, p.started_at) DESC;
END;
$$;

CREATE OR REPLACE FUNCTION public.send_team_chat_message(
  p_conversation_id uuid,
  p_body text,
  p_idempotency_key text,
  p_reply_to_message_id uuid DEFAULT NULL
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
  v_reply uuid := p_reply_to_message_id;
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

  SELECT * INTO v_conv
  FROM public.team_chat_conversations
  WHERE id = p_conversation_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'CONVERSATION_NOT_FOUND', 'status', 404);
  END IF;
  IF v_conv.installer_id IS DISTINCT FROM v_uid
     AND v_conv.agent_id IS DISTINCT FROM v_uid THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_PARTICIPANT', 'status', 403);
  END IF;
  IF NOT public.team_chat_active_pair(v_conv.installer_id, v_conv.agent_id) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'MEMBERSHIP_ENDED', 'status', 403);
  END IF;

  IF v_reply IS NOT NULL THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.team_chat_messages r
      WHERE r.id = v_reply AND r.conversation_id = p_conversation_id
    ) THEN
      RETURN jsonb_build_object('ok', false, 'error', 'REPLY_CROSS_CONVERSATION', 'status', 400);
    END IF;
  END IF;

  BEGIN
    INSERT INTO public.team_chat_messages (
      conversation_id, sender_id, body, client_idempotency_key, reply_to_message_id
    ) VALUES (
      p_conversation_id, v_uid, v_body, v_key, v_reply
    ) RETURNING * INTO v_row;
  EXCEPTION
    WHEN unique_violation THEN
      SELECT * INTO v_row
      FROM public.team_chat_messages
      WHERE conversation_id = p_conversation_id
        AND sender_id = v_uid
        AND client_idempotency_key = v_key;
      RETURN jsonb_build_object(
        'ok', true,
        'idempotent', true,
        'message', jsonb_build_object(
          'id', v_row.id,
          'conversationId', v_row.conversation_id,
          'senderId', v_row.sender_id,
          'body', v_row.body,
          'createdAt', v_row.created_at,
          'clientIdempotencyKey', v_row.client_idempotency_key,
          'replyToMessageId', v_row.reply_to_message_id
        )
      );
  END;

  v_other := CASE WHEN v_uid = v_conv.installer_id THEN v_conv.agent_id ELSE v_conv.installer_id END;
  PERFORM public.team_chat_try_notify(
    v_other,
    p_conversation_id,
    jsonb_build_object(
      'kind', 'team_chat',
      'conversationId', p_conversation_id,
      'messageId', v_row.id,
      'senderId', v_uid
    )
  );

  RETURN jsonb_build_object(
    'ok', true,
    'idempotent', false,
    'message', jsonb_build_object(
      'id', v_row.id,
      'conversationId', v_row.conversation_id,
      'senderId', v_row.sender_id,
      'body', v_row.body,
      'createdAt', v_row.created_at,
      'clientIdempotencyKey', v_row.client_idempotency_key,
      'replyToMessageId', v_row.reply_to_message_id
    )
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.ack_team_chat_delivered(
  p_conversation_id uuid,
  p_last_seen_at timestamptz
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_existing timestamptz;
  v_seen timestamptz;
  v_next timestamptz;
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_AUTHENTICATED', 'status', 401);
  END IF;
  IF p_last_seen_at IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'INVALID_WATERMARK', 'status', 400);
  END IF;
  IF p_last_seen_at > clock_timestamp() THEN
    RETURN jsonb_build_object('ok', false, 'error', 'FUTURE_WATERMARK', 'status', 400);
  END IF;
  IF NOT public.team_chat_viewer_can_access(p_conversation_id) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_TEAMMATES', 'status', 403);
  END IF;

  SELECT MAX(m.created_at)
  INTO v_seen
  FROM public.team_chat_messages m
  WHERE m.conversation_id = p_conversation_id
    AND m.sender_id IS DISTINCT FROM v_uid
    AND m.created_at <= p_last_seen_at;

  IF v_seen IS NULL THEN
    RETURN jsonb_build_object('ok', true, 'unchanged', true);
  END IF;

  SELECT r.last_delivered_at
  INTO v_existing
  FROM public.team_chat_receipts r
  WHERE r.conversation_id = p_conversation_id
    AND r.recipient_id = v_uid;

  v_next := GREATEST(COALESCE(v_existing, '-infinity'::timestamptz), v_seen);

  INSERT INTO public.team_chat_receipts (conversation_id, recipient_id, last_delivered_at)
  VALUES (p_conversation_id, v_uid, v_next)
  ON CONFLICT (conversation_id, recipient_id) DO UPDATE
    SET last_delivered_at = EXCLUDED.last_delivered_at
    WHERE public.team_chat_receipts.last_delivered_at IS DISTINCT FROM EXCLUDED.last_delivered_at;

  RETURN jsonb_build_object(
    'ok', true,
    'lastDeliveredAt', v_next,
    'unchanged', v_existing IS NOT DISTINCT FROM v_next
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.mark_team_chat_read(
  p_conversation_id uuid,
  p_last_seen_at timestamptz
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_existing timestamptz;
  v_seen timestamptz;
  v_next timestamptz;
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_AUTHENTICATED', 'status', 401);
  END IF;
  IF p_last_seen_at IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'INVALID_WATERMARK', 'status', 400);
  END IF;
  IF p_last_seen_at > clock_timestamp() THEN
    RETURN jsonb_build_object('ok', false, 'error', 'FUTURE_WATERMARK', 'status', 400);
  END IF;
  IF NOT public.team_chat_viewer_can_access(p_conversation_id) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_TEAMMATES', 'status', 403);
  END IF;

  SELECT MAX(m.created_at)
  INTO v_seen
  FROM public.team_chat_messages m
  WHERE m.conversation_id = p_conversation_id
    AND m.created_at <= p_last_seen_at;

  IF v_seen IS NULL THEN
    RETURN jsonb_build_object('ok', true, 'unchanged', true);
  END IF;

  SELECT r.last_read_at
  INTO v_existing
  FROM public.team_chat_reads r
  WHERE r.conversation_id = p_conversation_id
    AND r.reader_id = v_uid;

  v_next := GREATEST(COALESCE(v_existing, '-infinity'::timestamptz), v_seen);

  INSERT INTO public.team_chat_reads (conversation_id, reader_id, last_read_at)
  VALUES (p_conversation_id, v_uid, v_next)
  ON CONFLICT (conversation_id, reader_id) DO UPDATE
    SET last_read_at = EXCLUDED.last_read_at
    WHERE public.team_chat_reads.last_read_at IS DISTINCT FROM EXCLUDED.last_read_at;

  RETURN jsonb_build_object(
    'ok', true,
    'lastReadAt', v_next,
    'unchanged', v_existing IS NOT DISTINCT FROM v_next
  );
END;
$$;

REVOKE ALL ON FUNCTION public.search_team_chat_messages(uuid, text, integer) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.list_team_chat_inbox() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.send_team_chat_message(uuid, text, text, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.ack_team_chat_delivered(uuid, timestamptz) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.mark_team_chat_read(uuid, timestamptz) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.search_team_chat_messages(uuid, text, integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.list_team_chat_inbox() TO authenticated;
GRANT EXECUTE ON FUNCTION public.send_team_chat_message(uuid, text, text, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.ack_team_chat_delivered(uuid, timestamptz) TO authenticated;
GRANT EXECUTE ON FUNCTION public.mark_team_chat_read(uuid, timestamptz) TO authenticated;

COMMIT;
