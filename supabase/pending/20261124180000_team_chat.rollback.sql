-- Review only. Drops Team Chat objects. Does not delete unrelated notifications
-- except TEAM_CHAT_MESSAGE rows. Restores live notification types without TEAM_CHAT_MESSAGE.

BEGIN;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_publication WHERE pubname = 'supabase_realtime') THEN
    BEGIN
      ALTER PUBLICATION supabase_realtime DROP TABLE public.team_chat_messages;
    EXCEPTION
      WHEN undefined_object THEN
        NULL;
      WHEN OTHERS THEN
        NULL;
    END;
  END IF;
END $$;

DROP FUNCTION IF EXISTS public.list_team_chat_inbox();
DROP FUNCTION IF EXISTS public.mark_team_chat_read(uuid);
DROP FUNCTION IF EXISTS public.mark_team_chat_read(uuid, timestamptz);
DROP FUNCTION IF EXISTS public.list_team_chat_messages(uuid, timestamptz, integer);
DROP FUNCTION IF EXISTS public.send_team_chat_message(uuid, text, text);
DROP FUNCTION IF EXISTS public.open_team_chat_conversation(uuid);
DROP FUNCTION IF EXISTS public.team_chat_try_notify(uuid, uuid, jsonb);
DROP FUNCTION IF EXISTS public.team_chat_viewer_can_access(uuid);
DROP FUNCTION IF EXISTS public.team_chat_viewer_can_access(uuid, uuid);
DROP FUNCTION IF EXISTS public.team_chat_active_pair(uuid, uuid);

DROP TABLE IF EXISTS public.team_chat_reads;
DROP TABLE IF EXISTS public.team_chat_messages;
DROP TABLE IF EXISTS public.team_chat_conversations;

DROP INDEX IF EXISTS public.notifications_team_chat_message_recipient;
DELETE FROM public.notifications WHERE type = 'TEAM_CHAT_MESSAGE';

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
    'LEAD_OPS_ISSUE'::text
  ]));

COMMIT;
