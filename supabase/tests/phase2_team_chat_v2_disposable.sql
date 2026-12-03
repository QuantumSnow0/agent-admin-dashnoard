-- Disposable security checks for Team Chat 2.0 helpers.
-- Does not write production data. Run only on a disposable/local database.

BEGIN;

CREATE SCHEMA IF NOT EXISTS phase2_team_chat_v2;
SET LOCAL search_path = phase2_team_chat_v2, public;

CREATE TABLE phase2_team_chat_v2.messages (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  conversation_id uuid NOT NULL,
  body text NOT NULL,
  reply_to_message_id uuid
);

CREATE FUNCTION phase2_team_chat_v2.enforce_reply()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE v_conv uuid;
BEGIN
  IF NEW.reply_to_message_id IS NULL THEN RETURN NEW; END IF;
  SELECT conversation_id INTO v_conv FROM phase2_team_chat_v2.messages WHERE id = NEW.reply_to_message_id;
  IF v_conv IS NULL OR v_conv IS DISTINCT FROM NEW.conversation_id THEN
    RAISE EXCEPTION 'REPLY_CROSS_CONVERSATION';
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER trg_reply BEFORE INSERT ON phase2_team_chat_v2.messages
FOR EACH ROW EXECUTE FUNCTION phase2_team_chat_v2.enforce_reply();

CREATE TABLE phase2_team_chat_v2.mutes (
  conversation_id uuid NOT NULL,
  agent_id uuid NOT NULL,
  PRIMARY KEY (conversation_id, agent_id)
);

CREATE TABLE phase2_team_chat_v2.receipts (
  conversation_id uuid NOT NULL,
  recipient_id uuid NOT NULL,
  last_delivered_at timestamptz NOT NULL,
  PRIMARY KEY (conversation_id, recipient_id)
);

CREATE FUNCTION phase2_team_chat_v2.advance_delivery(p_conv uuid, p_uid uuid, p_seen timestamptz)
RETURNS timestamptz LANGUAGE plpgsql AS $$
DECLARE v_existing timestamptz; v_next timestamptz;
BEGIN
  SELECT last_delivered_at INTO v_existing
  FROM phase2_team_chat_v2.receipts WHERE conversation_id = p_conv AND recipient_id = p_uid;
  v_next := GREATEST(COALESCE(v_existing, '-infinity'::timestamptz), p_seen);
  INSERT INTO phase2_team_chat_v2.receipts VALUES (p_conv, p_uid, v_next)
  ON CONFLICT (conversation_id, recipient_id) DO UPDATE
    SET last_delivered_at = GREATEST(phase2_team_chat_v2.receipts.last_delivered_at, EXCLUDED.last_delivered_at);
  RETURN v_next;
END;
$$;

DO $$
DECLARE
  conv_a uuid := gen_random_uuid();
  conv_b uuid := gen_random_uuid();
  msg_a uuid;
  uid uuid := gen_random_uuid();
  t1 timestamptz;
  t2 timestamptz;
BEGIN
  INSERT INTO phase2_team_chat_v2.messages (conversation_id, body)
  VALUES (conv_a, 'hello') RETURNING id INTO msg_a;

  INSERT INTO phase2_team_chat_v2.messages (conversation_id, body, reply_to_message_id)
  VALUES (conv_a, 'reply', msg_a);

  BEGIN
    INSERT INTO phase2_team_chat_v2.messages (conversation_id, body, reply_to_message_id)
    VALUES (conv_b, 'bad', msg_a);
    RAISE EXCEPTION 'expected cross-conversation reply to fail';
  EXCEPTION WHEN others THEN
    IF SQLERRM NOT LIKE '%REPLY_CROSS_CONVERSATION%' THEN RAISE; END IF;
  END;

  t1 := phase2_team_chat_v2.advance_delivery(conv_a, uid, '2026-11-24T10:00:00Z');
  t2 := phase2_team_chat_v2.advance_delivery(conv_a, uid, '2026-11-24T09:00:00Z');
  IF t2 < t1 THEN
    RAISE EXCEPTION 'delivery watermark moved backwards';
  END IF;

  INSERT INTO phase2_team_chat_v2.mutes VALUES (conv_a, uid);
  IF NOT EXISTS (
    SELECT 1 FROM phase2_team_chat_v2.mutes WHERE conversation_id = conv_a AND agent_id = uid
  ) THEN
    RAISE EXCEPTION 'mute row missing';
  END IF;
END;
$$;

DROP SCHEMA phase2_team_chat_v2 CASCADE;
COMMIT;
