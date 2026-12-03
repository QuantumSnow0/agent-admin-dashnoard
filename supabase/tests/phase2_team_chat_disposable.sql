-- Isolated Team Chat authorization tests. No public schema writes.
BEGIN;

CREATE EXTENSION IF NOT EXISTS pgcrypto;
DROP SCHEMA IF EXISTS phase2_team_chat_test CASCADE;
CREATE SCHEMA phase2_team_chat_test;

CREATE TABLE phase2_team_chat_test.installer_team_memberships (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  installer_id uuid NOT NULL,
  agent_id uuid NOT NULL,
  status text NOT NULL,
  started_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE phase2_team_chat_test.agents (
  id uuid PRIMARY KEY,
  name text NOT NULL
);

CREATE TABLE phase2_team_chat_test.conversations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  installer_id uuid NOT NULL,
  agent_id uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (installer_id, agent_id)
);

CREATE TABLE phase2_team_chat_test.messages (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  conversation_id uuid NOT NULL REFERENCES phase2_team_chat_test.conversations(id),
  sender_id uuid NOT NULL,
  body text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  client_idempotency_key text NOT NULL,
  UNIQUE (conversation_id, sender_id, client_idempotency_key),
  CONSTRAINT body_len CHECK (char_length(btrim(body)) BETWEEN 1 AND 1000)
);

CREATE TABLE phase2_team_chat_test.reads (
  conversation_id uuid NOT NULL,
  reader_id uuid NOT NULL,
  last_read_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (conversation_id, reader_id)
);

CREATE TABLE phase2_team_chat_test.notifications (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  agent_id uuid NOT NULL,
  type text NOT NULL,
  title text NOT NULL,
  message text NOT NULL,
  related_id uuid,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb
);

CREATE UNIQUE INDEX phase2_team_chat_notify_uidx
  ON phase2_team_chat_test.notifications (agent_id, ((metadata ->> 'messageId')))
  WHERE type = 'TEAM_CHAT_MESSAGE' AND COALESCE(metadata ->> 'messageId', '') <> '';

CREATE OR REPLACE FUNCTION phase2_team_chat_test.jwt_uid()
RETURNS uuid LANGUAGE sql STABLE AS $$
  SELECT NULLIF(current_setting('request.jwt.claim.sub', true), '')::uuid;
$$;

CREATE OR REPLACE FUNCTION phase2_team_chat_test.set_jwt(p_sub uuid)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claim.sub', coalesce(p_sub::text, ''), true);
END;
$$;

CREATE OR REPLACE FUNCTION phase2_team_chat_test.active_pair(p_installer uuid, p_agent uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = phase2_team_chat_test, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1 FROM phase2_team_chat_test.installer_team_memberships m
    WHERE m.status = 'active' AND m.installer_id = p_installer AND m.agent_id = p_agent
      AND p_installer IS DISTINCT FROM p_agent
  );
$$;

CREATE OR REPLACE FUNCTION phase2_team_chat_test.can_access(p_conversation_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = phase2_team_chat_test, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1 FROM phase2_team_chat_test.conversations c
    WHERE c.id = p_conversation_id
      AND phase2_team_chat_test.jwt_uid() IS NOT NULL
      AND (c.installer_id = phase2_team_chat_test.jwt_uid()
        OR c.agent_id = phase2_team_chat_test.jwt_uid())
      AND phase2_team_chat_test.active_pair(c.installer_id, c.agent_id)
  );
$$;

CREATE OR REPLACE FUNCTION phase2_team_chat_test.open_conversation(p_peer_id uuid)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  v_uid uuid := phase2_team_chat_test.jwt_uid();
  v_installer uuid;
  v_agent uuid;
  v_id uuid;
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_AUTHENTICATED');
  END IF;
  IF p_peer_id IS NULL OR p_peer_id = v_uid THEN
    RETURN jsonb_build_object('ok', false, 'error', 'INVALID_PEER');
  END IF;
  SELECT m.installer_id, m.agent_id INTO v_installer, v_agent
  FROM phase2_team_chat_test.installer_team_memberships m
  WHERE m.status = 'active'
    AND ((m.installer_id = v_uid AND m.agent_id = p_peer_id)
      OR (m.agent_id = v_uid AND m.installer_id = p_peer_id))
  LIMIT 1;
  IF v_installer IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_TEAMMATES');
  END IF;
  INSERT INTO phase2_team_chat_test.conversations (installer_id, agent_id)
  VALUES (v_installer, v_agent)
  ON CONFLICT (installer_id, agent_id) DO UPDATE SET installer_id = EXCLUDED.installer_id
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('ok', true, 'conversationId', v_id);
END;
$$;

CREATE OR REPLACE FUNCTION phase2_team_chat_test.send_message(
  p_conversation_id uuid, p_body text, p_idempotency_key text
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  v_uid uuid := phase2_team_chat_test.jwt_uid();
  v_conv phase2_team_chat_test.conversations%ROWTYPE;
  v_body text := btrim(COALESCE(p_body, ''));
  v_key text := btrim(COALESCE(p_idempotency_key, ''));
  v_row phase2_team_chat_test.messages%ROWTYPE;
  v_other uuid;
BEGIN
  IF v_uid IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_AUTHENTICATED');
  END IF;
  IF v_key = '' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'INVALID_IDEMPOTENCY');
  END IF;
  IF v_body = '' THEN
    RETURN jsonb_build_object('ok', false, 'error', 'EMPTY_MESSAGE');
  END IF;
  IF char_length(v_body) > 1000 THEN
    RETURN jsonb_build_object('ok', false, 'error', 'MESSAGE_TOO_LONG');
  END IF;
  SELECT * INTO v_conv FROM phase2_team_chat_test.conversations WHERE id = p_conversation_id;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'CONVERSATION_NOT_FOUND');
  END IF;
  IF v_conv.installer_id IS DISTINCT FROM v_uid AND v_conv.agent_id IS DISTINCT FROM v_uid THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_PARTICIPANT');
  END IF;
  IF NOT phase2_team_chat_test.active_pair(v_conv.installer_id, v_conv.agent_id) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'MEMBERSHIP_ENDED');
  END IF;
  BEGIN
    INSERT INTO phase2_team_chat_test.messages (conversation_id, sender_id, body, client_idempotency_key)
    VALUES (p_conversation_id, v_uid, v_body, v_key)
    RETURNING * INTO v_row;
  EXCEPTION WHEN unique_violation THEN
    SELECT * INTO v_row FROM phase2_team_chat_test.messages
    WHERE conversation_id = p_conversation_id AND sender_id = v_uid AND client_idempotency_key = v_key;
    RETURN jsonb_build_object('ok', true, 'idempotent', true, 'id', v_row.id);
  END;
  v_other := CASE WHEN v_uid = v_conv.installer_id THEN v_conv.agent_id ELSE v_conv.installer_id END;
  BEGIN
    INSERT INTO phase2_team_chat_test.notifications (agent_id, type, title, message, related_id, metadata)
    VALUES (
      v_other, 'TEAM_CHAT_MESSAGE', 'New message from your team.', 'Open Team Chat to read it.',
      p_conversation_id,
      jsonb_build_object('conversationId', p_conversation_id, 'messageId', v_row.id, 'senderId', v_uid)
    );
  EXCEPTION WHEN unique_violation THEN
    NULL;
  END;
  RETURN jsonb_build_object('ok', true, 'idempotent', false, 'id', v_row.id, 'senderId', v_row.sender_id);
END;
$$;

CREATE OR REPLACE FUNCTION phase2_team_chat_test.list_messages(p_conversation_id uuid)
RETURNS TABLE (id uuid, sender_id uuid, body text, created_at timestamptz)
LANGUAGE plpgsql STABLE AS $$
DECLARE v_uid uuid := phase2_team_chat_test.jwt_uid();
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION 'NOT_AUTHENTICATED'; END IF;
  IF NOT phase2_team_chat_test.can_access(p_conversation_id) THEN
    RAISE EXCEPTION 'NOT_TEAMMATES';
  END IF;
  RETURN QUERY
  SELECT m.id, m.sender_id, m.body, m.created_at
  FROM phase2_team_chat_test.messages m
  WHERE m.conversation_id = p_conversation_id
  ORDER BY m.created_at ASC;
END;
$$;

CREATE OR REPLACE FUNCTION phase2_team_chat_test.mark_read(
  p_conversation_id uuid,
  p_last_seen_at timestamptz
)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  v_uid uuid := phase2_team_chat_test.jwt_uid();
  v_existing timestamptz;
  v_seen timestamptz;
  v_next timestamptz;
BEGIN
  IF v_uid IS NULL THEN RETURN jsonb_build_object('ok', false, 'error', 'NOT_AUTHENTICATED'); END IF;
  IF p_last_seen_at IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'INVALID_WATERMARK');
  END IF;
  IF p_last_seen_at > clock_timestamp() THEN
    RETURN jsonb_build_object('ok', false, 'error', 'FUTURE_WATERMARK');
  END IF;
  IF NOT phase2_team_chat_test.can_access(p_conversation_id) THEN
    RETURN jsonb_build_object('ok', false, 'error', 'NOT_TEAMMATES');
  END IF;
  SELECT MAX(m.created_at) INTO v_seen
  FROM phase2_team_chat_test.messages m
  WHERE m.conversation_id = p_conversation_id
    AND m.created_at <= p_last_seen_at;
  IF v_seen IS NULL THEN
    RETURN jsonb_build_object('ok', true, 'unchanged', true);
  END IF;
  SELECT r.last_read_at INTO v_existing
  FROM phase2_team_chat_test.reads r
  WHERE r.conversation_id = p_conversation_id AND r.reader_id = v_uid;
  v_next := GREATEST(COALESCE(v_existing, '-infinity'::timestamptz), v_seen);
  INSERT INTO phase2_team_chat_test.reads (conversation_id, reader_id, last_read_at)
  VALUES (p_conversation_id, v_uid, v_next)
  ON CONFLICT (conversation_id, reader_id) DO UPDATE
    SET last_read_at = EXCLUDED.last_read_at;
  RETURN jsonb_build_object('ok', true, 'lastReadAt', v_next);
END;
$$;

CREATE OR REPLACE FUNCTION phase2_team_chat_test.unread_count(p_conversation_id uuid, p_uid uuid)
RETURNS integer LANGUAGE sql STABLE AS $$
  SELECT COUNT(*)::integer
  FROM phase2_team_chat_test.messages m
  LEFT JOIN phase2_team_chat_test.reads r
    ON r.conversation_id = m.conversation_id AND r.reader_id = p_uid
  WHERE m.conversation_id = p_conversation_id
    AND m.sender_id IS DISTINCT FROM p_uid
    AND m.created_at > COALESCE(r.last_read_at, '-infinity'::timestamptz);
$$;

DO $$
DECLARE
  installer uuid := '11111111-1111-1111-1111-111111111111';
  agent uuid := '22222222-2222-2222-2222-222222222222';
  agent2 uuid := '33333333-3333-3333-3333-333333333333';
  other_installer uuid := '44444444-4444-4444-4444-444444444444';
  outsider uuid := '55555555-5555-5555-5555-555555555555';
  conv uuid;
  conv2 uuid;
  first_id uuid;
  retry_id uuid;
  listed int;
  t1 timestamptz;
  t2 timestamptz;
  watermark timestamptz;
  visible_count int;
BEGIN
  INSERT INTO phase2_team_chat_test.agents (id, name) VALUES
    (installer, 'Installer One'),
    (agent, 'Agent One'),
    (agent2, 'Agent Two'),
    (other_installer, 'Installer Two'),
    (outsider, 'Outsider');

  INSERT INTO phase2_team_chat_test.installer_team_memberships (installer_id, agent_id, status)
  VALUES (installer, agent, 'active'), (installer, agent2, 'active');

  PERFORM phase2_team_chat_test.set_jwt(installer);
  conv := (phase2_team_chat_test.open_conversation(agent) ->> 'conversationId')::uuid;
  IF conv IS NULL THEN RAISE EXCEPTION 'installer could not open agent chat'; END IF;
  IF (phase2_team_chat_test.open_conversation(agent) ->> 'conversationId')::uuid IS DISTINCT FROM conv THEN
    RAISE EXCEPTION 'duplicate conversation created';
  END IF;
  IF phase2_team_chat_test.open_conversation(other_installer) ->> 'error' IS DISTINCT FROM 'NOT_TEAMMATES' THEN
    RAISE EXCEPTION 'installer-to-installer should be denied';
  END IF;

  PERFORM phase2_team_chat_test.set_jwt(agent);
  IF (phase2_team_chat_test.open_conversation(installer) ->> 'conversationId')::uuid IS DISTINCT FROM conv THEN
    RAISE EXCEPTION 'agent should reopen the same conversation';
  END IF;
  IF phase2_team_chat_test.open_conversation(agent2) ->> 'error' IS DISTINCT FROM 'NOT_TEAMMATES' THEN
    RAISE EXCEPTION 'agent-to-agent should be denied';
  END IF;

  PERFORM phase2_team_chat_test.set_jwt(outsider);
  IF phase2_team_chat_test.open_conversation(installer) ->> 'error' IS DISTINCT FROM 'NOT_TEAMMATES' THEN
    RAISE EXCEPTION 'outsider should be denied';
  END IF;

  PERFORM phase2_team_chat_test.set_jwt(installer);
  first_id := (phase2_team_chat_test.send_message(conv, 'Hello Martin', 'key-1') ->> 'id')::uuid;
  retry_id := (phase2_team_chat_test.send_message(conv, 'Hello Martin', 'key-1') ->> 'id')::uuid;
  IF first_id IS DISTINCT FROM retry_id THEN
    RAISE EXCEPTION 'retry created a duplicate message';
  END IF;
  IF (SELECT count(*) FROM phase2_team_chat_test.notifications WHERE agent_id = agent) <> 1 THEN
    RAISE EXCEPTION 'retried send should not duplicate push rows';
  END IF;
  IF phase2_team_chat_test.send_message(conv, '   ', 'key-empty') ->> 'error' IS DISTINCT FROM 'EMPTY_MESSAGE' THEN
    RAISE EXCEPTION 'empty message should fail';
  END IF;
  IF phase2_team_chat_test.send_message(conv, repeat('x', 1001), 'key-long') ->> 'error' IS DISTINCT FROM 'MESSAGE_TOO_LONG' THEN
    RAISE EXCEPTION 'oversize message should fail';
  END IF;

  PERFORM phase2_team_chat_test.set_jwt(agent);
  IF phase2_team_chat_test.unread_count(conv, agent) <> 1 THEN
    RAISE EXCEPTION 'agent unread should increase for installer message';
  END IF;
  IF phase2_team_chat_test.unread_count(conv, installer) <> 0 THEN
    RAISE EXCEPTION 'own messages must not count as unread';
  END IF;
  SELECT m.created_at INTO t1
  FROM phase2_team_chat_test.messages m
  WHERE m.id = first_id;
  PERFORM phase2_team_chat_test.mark_read(conv, t1);
  IF phase2_team_chat_test.unread_count(conv, agent) <> 0 THEN
    RAISE EXCEPTION 'opening chat should clear displayed unread';
  END IF;
  IF phase2_team_chat_test.mark_read(conv, t1 - interval '1 hour') ->> 'ok' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'older watermark should be accepted as a no-op advance';
  END IF;
  SELECT r.last_read_at INTO watermark
  FROM phase2_team_chat_test.reads r
  WHERE r.conversation_id = conv AND r.reader_id = agent;
  IF watermark IS DISTINCT FROM t1 THEN
    RAISE EXCEPTION 'older timestamp must not move watermark backward';
  END IF;

  PERFORM phase2_team_chat_test.set_jwt(installer);
  PERFORM phase2_team_chat_test.send_message(conv, 'Concurrent A', 'key-ca');
  PERFORM phase2_team_chat_test.send_message(conv, 'Concurrent B', 'key-cb');
  UPDATE phase2_team_chat_test.messages
    SET created_at = clock_timestamp()
    WHERE client_idempotency_key = 'key-ca';
  UPDATE phase2_team_chat_test.messages
    SET created_at = clock_timestamp()
    WHERE client_idempotency_key = 'key-cb';
  SELECT MIN(m.created_at), MAX(m.created_at) INTO t1, t2
  FROM phase2_team_chat_test.messages m
  WHERE m.client_idempotency_key IN ('key-ca', 'key-cb');
  PERFORM phase2_team_chat_test.set_jwt(agent);
  PERFORM phase2_team_chat_test.mark_read(conv, t1);
  IF phase2_team_chat_test.unread_count(conv, agent) < 1 THEN
    RAISE EXCEPTION 'concurrent later message must stay unread';
  END IF;
  IF phase2_team_chat_test.mark_read(conv, clock_timestamp() + interval '1 day') ->> 'error' IS DISTINCT FROM 'FUTURE_WATERMARK' THEN
    RAISE EXCEPTION 'future timestamp should be rejected';
  END IF;
  IF phase2_team_chat_test.unread_count(conv, agent) < 1 THEN
    RAISE EXCEPTION 'future timestamp must not clear unread';
  END IF;
  PERFORM phase2_team_chat_test.mark_read(conv, t2);
  IF phase2_team_chat_test.unread_count(conv, agent) <> 0 THEN
    RAISE EXCEPTION 'displayed latest message should clear remaining unread';
  END IF;

  ALTER TABLE phase2_team_chat_test.messages ENABLE ROW LEVEL SECURITY;
  ALTER TABLE phase2_team_chat_test.messages FORCE ROW LEVEL SECURITY;
  DROP POLICY IF EXISTS phase2_team_chat_messages_select ON phase2_team_chat_test.messages;
  CREATE POLICY phase2_team_chat_messages_select
    ON phase2_team_chat_test.messages
    FOR SELECT
    USING (phase2_team_chat_test.can_access(conversation_id));

  DROP ROLE IF EXISTS phase2_team_chat_auth;
  CREATE ROLE phase2_team_chat_auth NOLOGIN;
  GRANT USAGE ON SCHEMA phase2_team_chat_test TO phase2_team_chat_auth;
  GRANT SELECT ON phase2_team_chat_test.messages TO phase2_team_chat_auth;
  REVOKE ALL ON FUNCTION phase2_team_chat_test.active_pair(uuid, uuid) FROM PUBLIC, phase2_team_chat_auth;
  GRANT EXECUTE ON FUNCTION phase2_team_chat_test.can_access(uuid) TO phase2_team_chat_auth;

  IF has_function_privilege('phase2_team_chat_auth', 'phase2_team_chat_test.active_pair(uuid,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'active_pair must not be executable by authenticated';
  END IF;
  IF has_function_privilege('phase2_team_chat_auth', 'phase2_team_chat_test.can_access(uuid)', 'EXECUTE') IS NOT TRUE THEN
    RAISE EXCEPTION 'can_access must be executable by authenticated';
  END IF;

  PERFORM phase2_team_chat_test.set_jwt(agent);
  EXECUTE 'SET LOCAL ROLE phase2_team_chat_auth';
  EXECUTE 'SELECT count(*) FROM phase2_team_chat_test.messages WHERE conversation_id = $1'
    INTO visible_count USING conv;
  EXECUTE 'RESET ROLE';
  IF visible_count < 1 THEN
    RAISE EXCEPTION 'authorized SELECT RLS should return active-pair messages';
  END IF;

  PERFORM phase2_team_chat_test.set_jwt(outsider);
  EXECUTE 'SET LOCAL ROLE phase2_team_chat_auth';
  EXECUTE 'SELECT count(*) FROM phase2_team_chat_test.messages WHERE conversation_id = $1'
    INTO visible_count USING conv;
  EXECUTE 'RESET ROLE';
  IF visible_count <> 0 THEN
    RAISE EXCEPTION 'unauthorized SELECT RLS should hide messages';
  END IF;

  PERFORM phase2_team_chat_test.set_jwt(agent2);
  EXECUTE 'SET LOCAL ROLE phase2_team_chat_auth';
  EXECUTE 'SELECT count(*) FROM phase2_team_chat_test.messages WHERE conversation_id = $1'
    INTO visible_count USING conv;
  EXECUTE 'RESET ROLE';
  IF visible_count <> 0 THEN
    RAISE EXCEPTION 'other-team-agent SELECT RLS should hide this conversation';
  END IF;

  PERFORM phase2_team_chat_test.set_jwt(agent2);
  IF phase2_team_chat_test.send_message(conv, 'impersonate', 'key-imp') ->> 'error' IS DISTINCT FROM 'NOT_PARTICIPANT' THEN
    RAISE EXCEPTION 'non-participant send should fail';
  END IF;
  BEGIN
    PERFORM * FROM phase2_team_chat_test.list_messages(conv);
    RAISE EXCEPTION 'other agent should not list foreign history';
  EXCEPTION WHEN others THEN
    IF SQLERRM NOT LIKE '%NOT_TEAMMATES%' THEN RAISE; END IF;
  END;

  PERFORM phase2_team_chat_test.set_jwt(installer);
  PERFORM phase2_team_chat_test.send_message(conv, 'Second', 'key-2');

  UPDATE phase2_team_chat_test.installer_team_memberships
    SET status = 'ended' WHERE installer_id = installer AND agent_id = agent;

  PERFORM phase2_team_chat_test.set_jwt(agent);
  IF phase2_team_chat_test.send_message(conv, 'after leave', 'key-3') ->> 'error' IS DISTINCT FROM 'MEMBERSHIP_ENDED' THEN
    RAISE EXCEPTION 'former membership should lose send';
  END IF;
  BEGIN
    PERFORM * FROM phase2_team_chat_test.list_messages(conv);
    RAISE EXCEPTION 'former agent should not read old chat';
  EXCEPTION WHEN others THEN
    IF SQLERRM NOT LIKE '%NOT_TEAMMATES%' THEN RAISE; END IF;
  END;

  INSERT INTO phase2_team_chat_test.installer_team_memberships (installer_id, agent_id, status)
  VALUES (other_installer, agent, 'active');
  PERFORM phase2_team_chat_test.set_jwt(agent);
  conv2 := (phase2_team_chat_test.open_conversation(other_installer) ->> 'conversationId')::uuid;
  IF conv2 IS NULL OR conv2 = conv THEN
    RAISE EXCEPTION 'new installer must get a new conversation';
  END IF;
  BEGIN
    SELECT count(*) INTO listed FROM phase2_team_chat_test.list_messages(conv);
    RAISE EXCEPTION 'new installer pair must not see previous history';
  EXCEPTION WHEN others THEN
    IF SQLERRM NOT LIKE '%NOT_TEAMMATES%' THEN RAISE; END IF;
  END;
  IF (SELECT count(*) FROM phase2_team_chat_test.messages WHERE conversation_id = conv) < 2 THEN
    RAISE EXCEPTION 'historical messages must be retained';
  END IF;

  PERFORM phase2_team_chat_test.set_jwt(outsider);
  IF phase2_team_chat_test.mark_read(conv, now() - interval '1 second') ->> 'error' IS DISTINCT FROM 'NOT_TEAMMATES' THEN
    RAISE EXCEPTION 'outsider must not alter read state';
  END IF;

  PERFORM phase2_team_chat_test.set_jwt(agent);
  EXECUTE 'SET LOCAL ROLE phase2_team_chat_auth';
  EXECUTE 'SELECT count(*) FROM phase2_team_chat_test.messages WHERE conversation_id = $1'
    INTO visible_count USING conv;
  EXECUTE 'RESET ROLE';
  IF visible_count <> 0 THEN
    RAISE EXCEPTION 'former member SELECT RLS should hide messages after membership end';
  END IF;

  RESET ROLE;
  REVOKE ALL ON SCHEMA phase2_team_chat_test FROM phase2_team_chat_auth;
  REVOKE ALL ON TABLE phase2_team_chat_test.messages FROM phase2_team_chat_auth;
  REVOKE ALL ON FUNCTION phase2_team_chat_test.can_access(uuid) FROM phase2_team_chat_auth;
  DROP ROLE IF EXISTS phase2_team_chat_auth;

  RAISE NOTICE 'phase2_team_chat_disposable: PASS';
END $$;

DROP SCHEMA phase2_team_chat_test CASCADE;
COMMIT;
