-- Disposable checks for Team Chat realtime topic parsing, monotonic
-- watermarks, and around-window selection. Does not write production data.

BEGIN;

CREATE SCHEMA IF NOT EXISTS phase2_team_chat_rt;
SET LOCAL search_path = phase2_team_chat_rt, public;

CREATE FUNCTION phase2_team_chat_rt.topic_conversation_id(p_topic text)
RETURNS uuid
LANGUAGE plpgsql
IMMUTABLE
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

CREATE TABLE phase2_team_chat_rt.receipts (
  conversation_id uuid NOT NULL,
  recipient_id uuid NOT NULL,
  last_delivered_at timestamptz NOT NULL,
  PRIMARY KEY (conversation_id, recipient_id)
);

CREATE FUNCTION phase2_team_chat_rt.advance(p_conv uuid, p_uid uuid, p_seen timestamptz)
RETURNS timestamptz LANGUAGE plpgsql AS $$
DECLARE v_existing timestamptz; v_next timestamptz;
BEGIN
  SELECT last_delivered_at INTO v_existing
  FROM phase2_team_chat_rt.receipts WHERE conversation_id = p_conv AND recipient_id = p_uid;
  v_next := GREATEST(COALESCE(v_existing, '-infinity'::timestamptz), p_seen);
  INSERT INTO phase2_team_chat_rt.receipts VALUES (p_conv, p_uid, v_next)
  ON CONFLICT (conversation_id, recipient_id) DO UPDATE
    SET last_delivered_at = GREATEST(phase2_team_chat_rt.receipts.last_delivered_at, EXCLUDED.last_delivered_at);
  RETURN v_next;
END;
$$;

CREATE TABLE phase2_team_chat_rt.messages (
  id uuid PRIMARY KEY,
  conversation_id uuid NOT NULL,
  created_at timestamptz NOT NULL
);

DO $$
DECLARE
  conv uuid := gen_random_uuid();
  uid uuid := gen_random_uuid();
  t1 timestamptz;
  t2 timestamptz;
  parsed uuid;
  around_count integer;
  m1 uuid := gen_random_uuid();
  m2 uuid := gen_random_uuid();
  m3 uuid := gen_random_uuid();
BEGIN
  parsed := phase2_team_chat_rt.topic_conversation_id('team-chat:' || conv::text);
  IF parsed IS DISTINCT FROM conv THEN
    RAISE EXCEPTION 'topic parser failed for valid conversation topic';
  END IF;
  parsed := phase2_team_chat_rt.topic_conversation_id('realtime:team-chat:' || conv::text);
  IF parsed IS DISTINCT FROM conv THEN
    RAISE EXCEPTION 'topic parser must accept realtime-prefixed private topics';
  END IF;
  IF phase2_team_chat_rt.topic_conversation_id('team-chat-typing-' || conv::text) IS NOT NULL THEN
    RAISE EXCEPTION 'legacy public typing topic must not parse';
  END IF;
  IF phase2_team_chat_rt.topic_conversation_id('team-chat:typing:' || conv::text) IS NOT NULL THEN
    RAISE EXCEPTION 'typing topic must not parse as a conversation';
  END IF;
  IF phase2_team_chat_rt.topic_conversation_id('team-chat:not-a-uuid') IS NOT NULL THEN
    RAISE EXCEPTION 'invalid uuid topic must be rejected';
  END IF;

  t1 := phase2_team_chat_rt.advance(conv, uid, '2026-12-01T10:00:00Z');
  t2 := phase2_team_chat_rt.advance(conv, uid, '2026-12-01T09:00:00Z');
  IF t2 <> t1 THEN
    RAISE EXCEPTION 'delivery watermark moved backwards';
  END IF;

  INSERT INTO phase2_team_chat_rt.messages VALUES
    (m1, conv, '2026-12-01T10:00:00Z'),
    (m2, conv, '2026-12-01T10:01:00Z'),
    (m3, conv, '2026-12-01T10:02:00Z');

  SELECT COUNT(*) INTO around_count
  FROM (
    SELECT * FROM (
      SELECT * FROM phase2_team_chat_rt.messages
      WHERE conversation_id = conv AND created_at < '2026-12-01T10:01:00Z'
      ORDER BY created_at DESC LIMIT 25
    ) older
    UNION ALL
    SELECT * FROM phase2_team_chat_rt.messages WHERE id = m2
    UNION ALL
    SELECT * FROM (
      SELECT * FROM phase2_team_chat_rt.messages
      WHERE conversation_id = conv AND created_at > '2026-12-01T10:01:00Z'
      ORDER BY created_at ASC LIMIT 15
    ) newer
  ) windowed;
  IF around_count <> 3 THEN
    RAISE EXCEPTION 'around-window should include older, pivot, newer';
  END IF;
END;
$$;

ROLLBACK;
