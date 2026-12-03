-- Rollback WhatsApp-style Team Chat notification copy to generic OS text.
-- Does not drop TEAM_CHAT_MESSAGE or the unique messageId index.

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

REVOKE ALL ON FUNCTION public.team_chat_try_notify(uuid, uuid, jsonb) FROM PUBLIC, anon, authenticated;

COMMIT;
