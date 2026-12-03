-- =============================================================================
-- Private installer ↔ agent Team Chat (text-only)
-- STATUS: PENDING — do NOT apply without authorization. Not under migrations/.
-- Does not change leads, commissions, routing, or existing notification types
-- except additive TEAM_CHAT_MESSAGE.
-- =============================================================================

BEGIN;

ALTER TABLE public.notifications
  DROP CONSTRAINT IF EXISTS notifications_type_check;

ALTER TABLE public.notifications
  ADD CONSTRAINT notifications_type_check CHECK (type = ANY (ARRAY[
    'REGISTRATION_STATUS_CHANGE'::text,
    'EARNINGS_UPDATE'::text,
    'ACCOUNT_STATUS_CHANGE'::text,
    'SYNC_FAILURE'::text,
    'SYSTEM_ANNOUNCEMENT'::text,
    'PAYOUT_RECEIVED'::text,
    'LEAD_OFFER'::text,
    'LEAD_OVERDUE'::text,
    'LEAD_INSTALLED'::text,
    'LEAD_SUBMITTED_STATUS'::text,
    'TEAM_INVITATION'::text,
    'LEAD_TEAM_ASSIGNED'::text,
    'LEAD_OPS_REASSIGNMENT'::text,
    'LEAD_OPS_ISSUE'::text,
    'TEAM_CHAT_MESSAGE'::text
  ]));

CREATE TABLE IF NOT EXISTS public.team_chat_conversations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  installer_id uuid NOT NULL REFERENCES public.agents (id) ON DELETE RESTRICT,
  agent_id uuid NOT NULL REFERENCES public.agents (id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT team_chat_conversations_pair CHECK (installer_id <> agent_id)
);

COMMENT ON TABLE public.team_chat_conversations IS
  'One private installer–agent conversation. Access follows active team membership.';

CREATE UNIQUE INDEX IF NOT EXISTS team_chat_conversations_pair_uidx
  ON public.team_chat_conversations (installer_id, agent_id);

CREATE INDEX IF NOT EXISTS team_chat_conversations_agent_idx
  ON public.team_chat_conversations (agent_id);

CREATE TABLE IF NOT EXISTS public.team_chat_messages (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  conversation_id uuid NOT NULL REFERENCES public.team_chat_conversations (id) ON DELETE CASCADE,
  sender_id uuid NOT NULL REFERENCES public.agents (id) ON DELETE RESTRICT,
  body text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  client_idempotency_key text NOT NULL,
  CONSTRAINT team_chat_messages_body_len CHECK (
    char_length(btrim(body)) BETWEEN 1 AND 1000
  )
);

COMMENT ON TABLE public.team_chat_messages IS
  'Text-only team chat messages. Mutations via SECURITY DEFINER RPCs only.';

CREATE UNIQUE INDEX IF NOT EXISTS team_chat_messages_idempotency_uidx
  ON public.team_chat_messages (conversation_id, sender_id, client_idempotency_key);

CREATE INDEX IF NOT EXISTS team_chat_messages_conversation_created_idx
  ON public.team_chat_messages (conversation_id, created_at DESC);

CREATE TABLE IF NOT EXISTS public.team_chat_reads (
  conversation_id uuid NOT NULL REFERENCES public.team_chat_conversations (id) ON DELETE CASCADE,
  reader_id uuid NOT NULL REFERENCES public.agents (id) ON DELETE CASCADE,
  last_read_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (conversation_id, reader_id)
);

CREATE UNIQUE INDEX IF NOT EXISTS notifications_team_chat_message_recipient
  ON public.notifications (agent_id, ((metadata ->> 'messageId')))
  WHERE type = 'TEAM_CHAT_MESSAGE'
    AND COALESCE(metadata ->> 'messageId', '') <> '';

ALTER TABLE public.team_chat_conversations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.team_chat_messages ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.team_chat_reads ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.team_chat_conversations FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.team_chat_messages FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.team_chat_reads FROM PUBLIC, anon, authenticated;

GRANT SELECT ON TABLE public.team_chat_conversations TO authenticated;
GRANT SELECT ON TABLE public.team_chat_messages TO authenticated;
GRANT SELECT ON TABLE public.team_chat_reads TO authenticated;
GRANT ALL ON TABLE public.team_chat_conversations TO service_role;
GRANT ALL ON TABLE public.team_chat_messages TO service_role;
GRANT ALL ON TABLE public.team_chat_reads TO service_role;

CREATE OR REPLACE FUNCTION public.team_chat_active_pair(p_installer uuid, p_agent uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.installer_team_memberships m
    WHERE m.status = 'active'
      AND m.installer_id = p_installer
      AND m.agent_id = p_agent
      AND p_installer IS DISTINCT FROM p_agent
  );
$$;

DROP FUNCTION IF EXISTS public.team_chat_viewer_can_access(uuid, uuid);
DROP FUNCTION IF EXISTS public.team_chat_viewer_can_access(uuid);

CREATE OR REPLACE FUNCTION public.team_chat_viewer_can_access(p_conversation_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.team_chat_conversations c
    WHERE c.id = p_conversation_id
      AND auth.uid() IS NOT NULL
      AND (c.installer_id = auth.uid() OR c.agent_id = auth.uid())
      AND public.team_chat_active_pair(c.installer_id, c.agent_id)
  );
$$;

DROP POLICY IF EXISTS team_chat_conversations_select_active ON public.team_chat_conversations;
CREATE POLICY team_chat_conversations_select_active
  ON public.team_chat_conversations
  FOR SELECT
  TO authenticated
  USING (public.team_chat_viewer_can_access(id));

DROP POLICY IF EXISTS team_chat_messages_select_active ON public.team_chat_messages;
CREATE POLICY team_chat_messages_select_active
  ON public.team_chat_messages
  FOR SELECT
  TO authenticated
  USING (public.team_chat_viewer_can_access(conversation_id));

DROP POLICY IF EXISTS team_chat_reads_select_own ON public.team_chat_reads;
CREATE POLICY team_chat_reads_select_own
  ON public.team_chat_reads
  FOR SELECT
  TO authenticated
  USING (
    reader_id = auth.uid()
    AND public.team_chat_viewer_can_access(conversation_id)
  );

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
BEGIN
  IF p_agent_id IS NULL THEN
    RETURN false;
  END IF;
  INSERT INTO public.notifications (
    agent_id, type, title, message, related_id, metadata, is_read
  ) VALUES (
    p_agent_id,
    'TEAM_CHAT_MESSAGE',
    'New message from your team.',
    'Open Team Chat to read it.',
    p_related_id,
    COALESCE(p_metadata, '{}'::jsonb),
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

CREATE OR REPLACE FUNCTION public.open_team_chat_conversation(p_peer_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_installer uuid;
  v_agent uuid;
  v_id uuid;
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_AUTHENTICATED', 'status', 401);
  END IF;
  IF p_peer_id IS NULL OR p_peer_id = v_uid THEN
    RETURN jsonb_build_object('ok', false, 'error', 'INVALID_PEER', 'status', 400);
  END IF;

  SELECT m.installer_id, m.agent_id
  INTO v_installer, v_agent
  FROM public.installer_team_memberships m
  WHERE m.status = 'active'
    AND (
      (m.installer_id = v_uid AND m.agent_id = p_peer_id)
      OR (m.agent_id = v_uid AND m.installer_id = p_peer_id)
    )
  LIMIT 1;

  IF v_installer IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_TEAMMATES', 'status', 403);
  END IF;

  INSERT INTO public.team_chat_conversations (installer_id, agent_id)
  VALUES (v_installer, v_agent)
  ON CONFLICT (installer_id, agent_id) DO UPDATE
    SET installer_id = EXCLUDED.installer_id
  RETURNING id INTO v_id;

  RETURN jsonb_build_object(
    'ok', true,
    'conversationId', v_id,
    'installerId', v_installer,
    'agentId', v_agent
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.send_team_chat_message(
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

  BEGIN
    INSERT INTO public.team_chat_messages (
      conversation_id, sender_id, body, client_idempotency_key
    ) VALUES (
      p_conversation_id, v_uid, v_body, v_key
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
          'clientIdempotencyKey', v_row.client_idempotency_key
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
      'clientIdempotencyKey', v_row.client_idempotency_key
    )
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.list_team_chat_messages(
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

DROP FUNCTION IF EXISTS public.mark_team_chat_read(uuid);
DROP FUNCTION IF EXISTS public.mark_team_chat_read(uuid, timestamptz);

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

CREATE OR REPLACE FUNCTION public.list_team_chat_inbox()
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

REVOKE ALL ON FUNCTION public.team_chat_active_pair(uuid, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.team_chat_viewer_can_access(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.team_chat_try_notify(uuid, uuid, jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.open_team_chat_conversation(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.send_team_chat_message(uuid, text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.list_team_chat_messages(uuid, timestamptz, integer) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.mark_team_chat_read(uuid, timestamptz) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.list_team_chat_inbox() FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.team_chat_viewer_can_access(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.open_team_chat_conversation(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.send_team_chat_message(uuid, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.list_team_chat_messages(uuid, timestamptz, integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.mark_team_chat_read(uuid, timestamptz) TO authenticated;
GRANT EXECUTE ON FUNCTION public.list_team_chat_inbox() TO authenticated;

-- Realtime: enable INSERT events for conversation-scoped subscriptions.
-- Do not apply in production until authorized. Replica identity default is enough for INSERT.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
    BEGIN
      ALTER PUBLICATION supabase_realtime ADD TABLE public.team_chat_messages;
    EXCEPTION
      WHEN duplicate_object THEN
        NULL;
    END;
  END IF;
END $$;

COMMIT;
