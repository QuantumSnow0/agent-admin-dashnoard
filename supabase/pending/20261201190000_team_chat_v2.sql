-- =============================================================================
-- Team Chat 2.0: delivery watermark, replies, search, mute
-- STATUS: PENDING — do NOT apply without authorization. Not under migrations/.
-- Additive only. Does not drop Team Chat tables, rewrite applied migrations,
-- change notification types, or alter lead-offer / lead-ops paths.
-- Execution: after 20261201180000_team_chat_whatsapp_push.sql
-- =============================================================================

BEGIN;

ALTER TABLE public.team_chat_messages
  ADD COLUMN IF NOT EXISTS reply_to_message_id uuid
    REFERENCES public.team_chat_messages (id) ON DELETE SET NULL;

CREATE INDEX IF NOT EXISTS team_chat_messages_reply_idx
  ON public.team_chat_messages (reply_to_message_id)
  WHERE reply_to_message_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS team_chat_messages_body_search_idx
  ON public.team_chat_messages
  USING gin (to_tsvector('simple', body));

CREATE OR REPLACE FUNCTION public.team_chat_enforce_reply_same_conversation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
DECLARE
  v_conv uuid;
BEGIN
  IF NEW.reply_to_message_id IS NULL THEN
    RETURN NEW;
  END IF;
  SELECT m.conversation_id INTO v_conv
  FROM public.team_chat_messages m
  WHERE m.id = NEW.reply_to_message_id;
  IF v_conv IS NULL OR v_conv IS DISTINCT FROM NEW.conversation_id THEN
    RAISE EXCEPTION 'REPLY_CROSS_CONVERSATION' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_team_chat_reply_same_conversation ON public.team_chat_messages;
CREATE TRIGGER trg_team_chat_reply_same_conversation
  BEFORE INSERT OR UPDATE OF reply_to_message_id
  ON public.team_chat_messages
  FOR EACH ROW
  EXECUTE FUNCTION public.team_chat_enforce_reply_same_conversation();

CREATE TABLE IF NOT EXISTS public.team_chat_receipts (
  conversation_id uuid NOT NULL REFERENCES public.team_chat_conversations (id) ON DELETE CASCADE,
  recipient_id uuid NOT NULL REFERENCES public.agents (id) ON DELETE CASCADE,
  last_delivered_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (conversation_id, recipient_id)
);

COMMENT ON TABLE public.team_chat_receipts IS
  'Monotonic per-conversation delivery watermark. App sync ack only — not push tickets.';

CREATE TABLE IF NOT EXISTS public.team_chat_mutes (
  conversation_id uuid NOT NULL REFERENCES public.team_chat_conversations (id) ON DELETE CASCADE,
  agent_id uuid NOT NULL REFERENCES public.agents (id) ON DELETE CASCADE,
  muted_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (conversation_id, agent_id)
);

COMMENT ON TABLE public.team_chat_mutes IS
  'Per-user mute for one Team Chat conversation. Messages still persist.';

ALTER TABLE public.team_chat_receipts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.team_chat_mutes ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.team_chat_receipts FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.team_chat_mutes FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.team_chat_receipts TO authenticated;
GRANT SELECT ON TABLE public.team_chat_mutes TO authenticated;
GRANT ALL ON TABLE public.team_chat_receipts TO service_role;
GRANT ALL ON TABLE public.team_chat_mutes TO service_role;

DROP POLICY IF EXISTS team_chat_receipts_select_own ON public.team_chat_receipts;
CREATE POLICY team_chat_receipts_select_own
  ON public.team_chat_receipts
  FOR SELECT
  TO authenticated
  USING (
    public.team_chat_viewer_can_access(conversation_id)
    AND (
      recipient_id = auth.uid()
      OR EXISTS (
        SELECT 1
        FROM public.team_chat_conversations c
        WHERE c.id = conversation_id
          AND (c.installer_id = auth.uid() OR c.agent_id = auth.uid())
      )
    )
  );

DROP POLICY IF EXISTS team_chat_mutes_select_own ON public.team_chat_mutes;
CREATE POLICY team_chat_mutes_select_own
  ON public.team_chat_mutes
  FOR SELECT
  TO authenticated
  USING (
    agent_id = auth.uid()
    AND public.team_chat_viewer_can_access(conversation_id)
  );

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

CREATE OR REPLACE FUNCTION public.get_team_chat_thread_state(p_conversation_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_peer uuid;
  v_read timestamptz;
  v_delivered timestamptz;
  v_muted boolean := false;
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_AUTHENTICATED', 'status', 401);
  END IF;
  IF NOT public.team_chat_viewer_can_access(p_conversation_id) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_TEAMMATES', 'status', 403);
  END IF;

  SELECT CASE WHEN c.installer_id = v_uid THEN c.agent_id ELSE c.installer_id END
  INTO v_peer
  FROM public.team_chat_conversations c
  WHERE c.id = p_conversation_id;

  SELECT r.last_read_at INTO v_read
  FROM public.team_chat_reads r
  WHERE r.conversation_id = p_conversation_id AND r.reader_id = v_peer;

  SELECT d.last_delivered_at INTO v_delivered
  FROM public.team_chat_receipts d
  WHERE d.conversation_id = p_conversation_id AND d.recipient_id = v_peer;

  SELECT true INTO v_muted
  FROM public.team_chat_mutes m
  WHERE m.conversation_id = p_conversation_id AND m.agent_id = v_uid;

  RETURN jsonb_build_object(
    'ok', true,
    'peerId', v_peer,
    'peerReadAt', v_read,
    'peerDeliveredAt', v_delivered,
    'muted', COALESCE(v_muted, false)
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.set_team_chat_muted(
  p_conversation_id uuid,
  p_muted boolean
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_AUTHENTICATED', 'status', 401);
  END IF;
  IF NOT public.team_chat_viewer_can_access(p_conversation_id) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_TEAMMATES', 'status', 403);
  END IF;
  IF COALESCE(p_muted, false) THEN
    INSERT INTO public.team_chat_mutes (conversation_id, agent_id)
    VALUES (p_conversation_id, v_uid)
    ON CONFLICT (conversation_id, agent_id) DO NOTHING;
  ELSE
    DELETE FROM public.team_chat_mutes
    WHERE conversation_id = p_conversation_id AND agent_id = v_uid;
  END IF;
  RETURN jsonb_build_object('ok', true, 'muted', COALESCE(p_muted, false));
END;
$$;

CREATE OR REPLACE FUNCTION public.search_team_chat_messages(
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

DROP FUNCTION IF EXISTS public.list_team_chat_messages(uuid, timestamptz, integer);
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
  v_limit integer := LEAST(GREATEST(COALESCE(p_limit, 30), 1), 50);
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'NOT_AUTHENTICATED' USING ERRCODE = '42501';
  END IF;
  IF NOT public.team_chat_viewer_can_access(p_conversation_id) THEN
    RAISE EXCEPTION 'NOT_TEAMMATES' USING ERRCODE = '42501';
  END IF;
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
    AND (p_before IS NULL OR m.created_at < p_before)
  ORDER BY m.created_at DESC
  LIMIT v_limit;
END;
$$;

DROP FUNCTION IF EXISTS public.send_team_chat_message(uuid, text, text);
CREATE FUNCTION public.send_team_chat_message(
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

CREATE OR REPLACE FUNCTION public.team_chat_try_notify(
  p_agent_id uuid,
  p_related_id uuid,
  p_metadata jsonb
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_mid uuid;
  v_body text;
  v_name text;
  v_preview text;
  v_title text;
  v_meta jsonb;
BEGIN
  IF p_agent_id IS NULL THEN
    RETURN false;
  END IF;

  IF p_related_id IS NOT NULL AND EXISTS (
    SELECT 1
    FROM public.team_chat_mutes mu
    WHERE mu.conversation_id = p_related_id
      AND mu.agent_id = p_agent_id
  ) THEN
    RETURN false;
  END IF;

  BEGIN
    v_mid := NULLIF(btrim(COALESCE(p_metadata->>'messageId', '')), '')::uuid;
  EXCEPTION
    WHEN invalid_text_representation THEN
      v_mid := NULL;
  END;

  IF v_mid IS NOT NULL THEN
    SELECT btrim(m.body), NULLIF(btrim(a.name), '')
    INTO v_body, v_name
    FROM public.team_chat_messages m
    INNER JOIN public.team_chat_conversations c ON c.id = m.conversation_id
    INNER JOIN public.agents a ON a.id = m.sender_id
    WHERE m.id = v_mid
      AND m.sender_id IS DISTINCT FROM p_agent_id
      AND (c.agent_id = p_agent_id OR c.installer_id = p_agent_id)
      AND (p_related_id IS NULL OR c.id = p_related_id);
  END IF;

  IF v_body IS NULL OR v_body = '' THEN
    RETURN false;
  END IF;

  IF char_length(v_body) > 120 THEN
    v_preview := rtrim(left(v_body, 120)) || '…';
  ELSE
    v_preview := v_body;
  END IF;

  v_title := COALESCE(v_name, 'Team Chat');
  v_meta := COALESCE(p_metadata, '{}'::jsonb) || jsonb_strip_nulls(
    jsonb_build_object(
      'senderName', v_name,
      'preview', v_preview
    )
  );

  INSERT INTO public.notifications (
    agent_id, type, title, message, related_id, metadata, is_read
  ) VALUES (
    p_agent_id,
    'TEAM_CHAT_MESSAGE',
    v_title,
    v_preview,
    p_related_id,
    v_meta,
    false
  );
  RETURN true;
EXCEPTION
  WHEN unique_violation THEN
    RETURN false;
  WHEN check_violation THEN
    RETURN false;
  WHEN OTHERS THEN
    RETURN false;
END;
$$;

REVOKE ALL ON FUNCTION public.team_chat_enforce_reply_same_conversation() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.ack_team_chat_delivered(uuid, timestamptz) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_team_chat_thread_state(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.set_team_chat_muted(uuid, boolean) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.search_team_chat_messages(uuid, text, integer) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.list_team_chat_messages(uuid, timestamptz, integer) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.send_team_chat_message(uuid, text, text, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.team_chat_try_notify(uuid, uuid, jsonb) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION public.ack_team_chat_delivered(uuid, timestamptz) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_team_chat_thread_state(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.set_team_chat_muted(uuid, boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.search_team_chat_messages(uuid, text, integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.list_team_chat_messages(uuid, timestamptz, integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.send_team_chat_message(uuid, text, text, uuid) TO authenticated;

COMMIT;
