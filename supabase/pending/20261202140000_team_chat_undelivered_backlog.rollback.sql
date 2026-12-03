-- Rollback for 20261202140000_team_chat_undelivered_backlog.sql
-- Restores inbox / thread state from 20261201193000. Do not run on production unless authorized.

BEGIN;

DROP FUNCTION IF EXISTS public.list_team_chat_undelivered(uuid, timestamptz, integer);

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

REVOKE ALL ON FUNCTION public.get_team_chat_thread_state(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.list_team_chat_inbox() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_team_chat_thread_state(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.list_team_chat_inbox() TO authenticated;

COMMIT;
