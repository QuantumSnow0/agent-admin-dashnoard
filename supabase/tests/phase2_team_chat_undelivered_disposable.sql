-- Disposable checks for undelivered backlog selection.
-- Does not write production data.

BEGIN;

CREATE SCHEMA IF NOT EXISTS phase2_team_chat_undelivered;
SET LOCAL search_path = phase2_team_chat_undelivered, public;

CREATE TABLE phase2_team_chat_undelivered.messages (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  conversation_id uuid NOT NULL,
  sender_id uuid NOT NULL,
  body text NOT NULL,
  created_at timestamptz NOT NULL
);

CREATE FUNCTION phase2_team_chat_undelivered.list_undelivered(
  p_viewer uuid,
  p_conversation_id uuid,
  p_after timestamptz,
  p_limit integer
)
RETURNS TABLE (id uuid, created_at timestamptz, sender_id uuid)
LANGUAGE sql AS $$
  SELECT m.id, m.created_at, m.sender_id
  FROM phase2_team_chat_undelivered.messages m
  WHERE m.conversation_id = p_conversation_id
    AND m.sender_id IS DISTINCT FROM p_viewer
    AND m.created_at > COALESCE(p_after, '-infinity'::timestamptz)
  ORDER BY m.created_at ASC
  LIMIT p_limit;
$$;

DO $$
DECLARE
  conv uuid := gen_random_uuid();
  viewer uuid := gen_random_uuid();
  peer uuid := gen_random_uuid();
  t0 timestamptz := '2026-12-02T10:00:00Z';
  n integer;
  first_at timestamptz;
  last_at timestamptz;
BEGIN
  INSERT INTO phase2_team_chat_undelivered.messages
    (conversation_id, sender_id, body, created_at)
  VALUES
    (conv, peer, 'm1', t0),
    (conv, peer, 'm2', t0 + interval '1 minute'),
    (conv, viewer, 'own', t0 + interval '2 minute'),
    (conv, peer, 'm3', t0 + interval '3 minute');

  SELECT COUNT(*), MIN(created_at), MAX(created_at)
  INTO n, first_at, last_at
  FROM phase2_team_chat_undelivered.list_undelivered(viewer, conv, t0, 50);

  IF n <> 2 THEN
    RAISE EXCEPTION 'expected 2 incoming after watermark, got %', n;
  END IF;
  IF first_at <> t0 + interval '1 minute' THEN
    RAISE EXCEPTION 'expected contiguous row after watermark';
  END IF;
  IF last_at <> t0 + interval '3 minute' THEN
    RAISE EXCEPTION 'own latest timestamp must not be used as delivery ack';
  END IF;

  SELECT COUNT(*) INTO n
  FROM phase2_team_chat_undelivered.list_undelivered(viewer, conv, t0 + interval '3 minute', 50);
  IF n <> 0 THEN
    RAISE EXCEPTION 'no rows after fully synchronized watermark';
  END IF;
END;
$$;

ROLLBACK;
