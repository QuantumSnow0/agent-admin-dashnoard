-- =============================================================================
-- LEAD_TEAM_ASSIGNED notification type
-- STATUS: PENDING — do NOT apply without explicit authorization.
--
-- Allows team-agent → installer direct-assign alerts to use the same push
-- channel/sound path as LEAD_OFFER (see send-push-notification), while keeping
-- a distinct type so the app opens lead details (not offer accept/decline).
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
    'LEAD_TEAM_ASSIGNED'::text
  ]));

COMMENT ON CONSTRAINT notifications_type_check ON public.notifications IS
  'Includes LEAD_TEAM_ASSIGNED for installer alerts on team-agent direct assigns (same push sound/channel as LEAD_OFFER).';

COMMIT;
