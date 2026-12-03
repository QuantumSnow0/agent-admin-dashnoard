-- =============================================================================
-- Team Chat WhatsApp-style push / in-app copy
-- STATUS: PENDING — do NOT apply without authorization. Not under migrations/.
-- Replaces team_chat_try_notify title/body only. Does not change lead-offer
-- notifications, routing, or Team Chat access rules.
-- Unique (agent_id, messageId) index and send-path idempotency are unchanged.
-- send-push-notification already uses notifications.title / message on wam_alerts.
-- =============================================================================

BEGIN;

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

  -- Do not notify a body the recipient is not authorized to see.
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

REVOKE ALL ON FUNCTION public.team_chat_try_notify(uuid, uuid, jsonb) FROM PUBLIC, anon, authenticated;

COMMIT;
