-- =============================================================================
-- Team Chat 2.0 follow-up: private Realtime status/typing, reply payload,
-- around-message fetch, inbox last-message ticks.
-- STATUS: PENDING — do NOT apply without authorization. Not under migrations/.
-- Additive. Does not rewrite 20261201190000_team_chat_v2.sql.
-- Does not change notification types, mute skip, or watermark monotonicity.
-- Execution: after 20261201190000_team_chat_v2.sql
-- =============================================================================
-- Why this is necessary:
-- 1. Receipts/reads are not in supabase_realtime; senders never learn ticks live.
--    Broadcast a wakeup only AFTER ack/read RPCs persist a watermark.
--    Clients must re-fetch get_team_chat_thread_state (server-authoritative).
-- 2. send_team_chat_message omits reply preview, so optimistic quotes disappear.
-- 3. Search cannot jump into unloaded history without an around-message RPC.
-- 4. list_team_chat_inbox lacks last_message_id and peer watermarks for list ticks.
-- 5. Typing used unauthorized public channels.
-- =============================================================================

BEGIN;

CREATE OR REPLACE FUNCTION public.team_chat_conversation_id_from_topic(p_topic text)
RETURNS uuid
LANGUAGE plpgsql
IMMUTABLE
SET search_path = public, pg_temp
AS $$
DECLARE
  v_topic text := btrim(COALESCE(p_topic, ''));
  v_match text[];
BEGIN
  IF v_topic IS NULL OR v_topic = '' THEN
    RETURN NULL;
  END IF;
  IF v_topic LIKE '%team-chat:typing:%' THEN
    RETURN NULL;
  END IF;
  v_match := regexp_match(
    v_topic,
    'team-chat:([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})'
  );
  IF v_match IS NULL OR v_match[1] IS NULL THEN
    RETURN NULL;
  END IF;
  RETURN v_match[1]::uuid;
END;
$$;

CREATE OR REPLACE FUNCTION public.team_chat_notify_status(p_conversation_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF p_conversation_id IS NULL THEN
    RETURN;
  END IF;
  BEGIN
    PERFORM realtime.send(
      jsonb_build_object(
        'kind', 'watermark',
        'conversationId', p_conversation_id
      ),
      'status',
      'team-chat:' || p_conversation_id::text,
      true
    );
  EXCEPTION
    WHEN undefined_function THEN
      NULL;
    WHEN undefined_object THEN
      NULL;
    WHEN OTHERS THEN
      NULL;
  END;
END;
$$;

CREATE OR REPLACE FUNCTION public.team_chat_message_payload(p_row public.team_chat_messages)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_preview text;
  v_sender uuid;
BEGIN
  IF p_row.reply_to_message_id IS NOT NULL THEN
    SELECT left(r.body, 80), r.sender_id
    INTO v_preview, v_sender
    FROM public.team_chat_messages r
    WHERE r.id = p_row.reply_to_message_id
      AND r.conversation_id = p_row.conversation_id;
  END IF;
  RETURN jsonb_build_object(
    'id', p_row.id,
    'conversationId', p_row.conversation_id,
    'senderId', p_row.sender_id,
    'body', p_row.body,
    'createdAt', p_row.created_at,
    'clientIdempotencyKey', p_row.client_idempotency_key,
    'replyToMessageId', p_row.reply_to_message_id,
    'replyPreview', v_preview,
    'replySenderId', v_sender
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

  IF v_existing IS DISTINCT FROM v_next THEN
    PERFORM public.team_chat_notify_status(p_conversation_id);
  END IF;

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

  IF v_existing IS DISTINCT FROM v_next THEN
    PERFORM public.team_chat_notify_status(p_conversation_id);
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'lastReadAt', v_next,
    'unchanged', v_existing IS NOT DISTINCT FROM v_next
  );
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
        'message', public.team_chat_message_payload(v_row)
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
    'message', public.team_chat_message_payload(v_row)
  );
END;
$$;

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
  client_idempotency_key text,
  reply_to_message_id uuid,
  reply_preview text,
  reply_sender_id uuid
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
  SELECT
    m.id,
    m.conversation_id,
    m.sender_id,
    m.body,
    m.created_at,
    m.client_idempotency_key,
    m.reply_to_message_id,
    CASE WHEN r.id IS NULL THEN NULL ELSE left(r.body, 80) END,
    r.sender_id
  FROM public.team_chat_messages m
  LEFT JOIN public.team_chat_messages r
    ON r.id = m.reply_to_message_id
   AND r.conversation_id = m.conversation_id
  WHERE m.conversation_id = p_conversation_id
    AND (
      m.body ILIKE v_like ESCAPE '\'
      OR to_tsvector('simple', m.body) @@ websearch_to_tsquery('simple', v_q)
    )
  ORDER BY m.created_at DESC
  LIMIT v_limit;
END;
$$;

CREATE OR REPLACE FUNCTION public.list_team_chat_messages_around(
  p_conversation_id uuid,
  p_message_id uuid,
  p_before_limit integer DEFAULT 25,
  p_after_limit integer DEFAULT 15
)
RETURNS TABLE (
  id uuid,
  conversation_id uuid,
  sender_id uuid,
  body text,
  created_at timestamptz,
  client_idempotency_key text,
  reply_to_message_id uuid,
  reply_preview text,
  reply_sender_id uuid
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_at timestamptz;
  v_before integer := LEAST(GREATEST(COALESCE(p_before_limit, 25), 1), 40);
  v_after integer := LEAST(GREATEST(COALESCE(p_after_limit, 15), 1), 40);
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '42501';
  END IF;
  IF NOT public.team_chat_viewer_can_access(p_conversation_id) THEN
    RAISE EXCEPTION 'NOT_TEAMMATES' USING ERRCODE = '42501';
  END IF;

  SELECT m.created_at INTO v_at
  FROM public.team_chat_messages m
  WHERE m.id = p_message_id
    AND m.conversation_id = p_conversation_id;
  IF v_at IS NULL THEN
    RETURN;
  END IF;

  RETURN QUERY
  WITH windowed AS (
    SELECT * FROM (
      SELECT m.*
      FROM public.team_chat_messages m
      WHERE m.conversation_id = p_conversation_id
        AND m.created_at < v_at
      ORDER BY m.created_at DESC
      LIMIT v_before
    ) older
    UNION ALL
    SELECT m.*
    FROM public.team_chat_messages m
    WHERE m.id = p_message_id
      AND m.conversation_id = p_conversation_id
    UNION ALL
    SELECT * FROM (
      SELECT m.*
      FROM public.team_chat_messages m
      WHERE m.conversation_id = p_conversation_id
        AND m.created_at > v_at
      ORDER BY m.created_at ASC
      LIMIT v_after
    ) newer
  )
  SELECT
    w.id,
    w.conversation_id,
    w.sender_id,
    w.body,
    w.created_at,
    w.client_idempotency_key,
    w.reply_to_message_id,
    CASE WHEN r.id IS NULL THEN NULL ELSE left(r.body, 80) END,
    r.sender_id
  FROM windowed w
  LEFT JOIN public.team_chat_messages r
    ON r.id = w.reply_to_message_id
   AND r.conversation_id = w.conversation_id
  ORDER BY w.created_at DESC;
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
  last_message_id uuid,
  peer_delivered_at timestamptz,
  peer_read_at timestamptz,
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
    lm.id AS last_message_id,
    rec.last_delivered_at AS peer_delivered_at,
    rd.last_read_at AS peer_read_at,
    COALESCE(uc.unread_count, 0)::integer AS unread_count
  FROM pairs p
  LEFT JOIN public.team_chat_conversations c
    ON c.installer_id = p.installer_id AND c.agent_id = p.agent_id
  LEFT JOIN public.agents a
    ON a.id = CASE WHEN v_uid = p.installer_id THEN p.agent_id ELSE p.installer_id END
  LEFT JOIN LATERAL (
    SELECT m.id, m.body, m.created_at, m.sender_id
    FROM public.team_chat_messages m
    WHERE c.id IS NOT NULL AND m.conversation_id = c.id
    ORDER BY m.created_at DESC
    LIMIT 1
  ) lm ON true
  LEFT JOIN LATERAL (
    SELECT d.last_delivered_at
    FROM public.team_chat_receipts d
    WHERE c.id IS NOT NULL
      AND d.conversation_id = c.id
      AND d.recipient_id = CASE
        WHEN v_uid = p.installer_id THEN p.agent_id
        ELSE p.installer_id
      END
  ) rec ON true
  LEFT JOIN LATERAL (
    SELECT r.last_read_at
    FROM public.team_chat_reads r
    WHERE c.id IS NOT NULL
      AND r.conversation_id = c.id
      AND r.reader_id = CASE
        WHEN v_uid = p.installer_id THEN p.agent_id
        ELSE p.installer_id
      END
  ) rd ON true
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

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM information_schema.schemata WHERE schema_name = 'realtime')
     AND EXISTS (
       SELECT 1 FROM information_schema.tables
       WHERE table_schema = 'realtime' AND table_name = 'messages'
     )
  THEN
    EXECUTE $p$
      DROP POLICY IF EXISTS team_chat_realtime_select ON realtime.messages;
      DROP POLICY IF EXISTS team_chat_realtime_insert ON realtime.messages;
      CREATE POLICY team_chat_realtime_select
        ON realtime.messages
        FOR SELECT
        TO authenticated
        USING (
          public.team_chat_viewer_can_access(
            public.team_chat_conversation_id_from_topic(realtime.topic())
          )
        );
      CREATE POLICY team_chat_realtime_insert
        ON realtime.messages
        FOR INSERT
        TO authenticated
        WITH CHECK (
          public.team_chat_viewer_can_access(
            public.team_chat_conversation_id_from_topic(realtime.topic())
          )
        );
    $p$;
  END IF;
END $$;

REVOKE ALL ON FUNCTION public.team_chat_conversation_id_from_topic(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.team_chat_notify_status(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.team_chat_message_payload(public.team_chat_messages) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.search_team_chat_messages(uuid, text, integer) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.list_team_chat_messages_around(uuid, uuid, integer, integer) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.list_team_chat_inbox() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.send_team_chat_message(uuid, text, text, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.ack_team_chat_delivered(uuid, timestamptz) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.mark_team_chat_read(uuid, timestamptz) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.team_chat_conversation_id_from_topic(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.search_team_chat_messages(uuid, text, integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.list_team_chat_messages_around(uuid, uuid, integer, integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.list_team_chat_inbox() TO authenticated;
GRANT EXECUTE ON FUNCTION public.send_team_chat_message(uuid, text, text, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.ack_team_chat_delivered(uuid, timestamptz) TO authenticated;
GRANT EXECUTE ON FUNCTION public.mark_team_chat_read(uuid, timestamptz) TO authenticated;

COMMIT;
