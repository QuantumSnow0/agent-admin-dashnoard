-- =============================================================================
-- Phase 2 recruitment — Available Agents directory + targeted invite notify
-- STATUS: PENDING — do NOT apply to production without explicit authorization.
--
-- Depends on: 20261118220000 memberships/invitations (already applied).
-- Also supersedes pending 20261118240000 roster helper (included below).
--
-- Delivers:
--   1) list_available_agents_for_installer — safe public roster fields only
--   2) list_installer_team_roster — teammate identity for team UI
--   3) Duplicate pending targeted-invite prevention
--   4) TEAM_INVITATION notification type + insert-on-invite (no raw token)
--   5) accept/decline by invitation id (push/inbox without token in payload)
-- =============================================================================

BEGIN;

-- ---------------------------------------------------------------------------
-- 1) Notification type: allow TEAM_INVITATION
-- ---------------------------------------------------------------------------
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
    'TEAM_INVITATION'::text
  ]));

-- Invitation status: declined (invitee rejected)
ALTER TABLE public.installer_team_invitations
  DROP CONSTRAINT IF EXISTS installer_team_invitations_status_check;

ALTER TABLE public.installer_team_invitations
  ADD CONSTRAINT installer_team_invitations_status_check CHECK (
    status = ANY (ARRAY[
      'pending'::text,
      'accepted'::text,
      'revoked'::text,
      'expired'::text,
      'declined'::text
    ])
  );

-- One pending targeted invite per installer → agent
CREATE UNIQUE INDEX IF NOT EXISTS installer_team_invitations_one_pending_target
  ON public.installer_team_invitations (installer_id, invitee_agent_id)
  WHERE status = 'pending' AND invitee_agent_id IS NOT NULL;

-- ---------------------------------------------------------------------------
-- 2) Available agents directory (installer-only, non-private fields)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.list_available_agents_for_installer(
  p_search text DEFAULT NULL
)
RETURNS TABLE (
  id uuid,
  name text,
  town text,
  area text,
  coverage_label text,
  created_at timestamptz
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  uid uuid := auth.uid();
  q text := lower(nullif(btrim(coalesce(p_search, '')), ''));
BEGIN
  IF uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = '42501';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.agents a
    WHERE a.id = uid
      AND a.status = 'approved'
      AND coalesce(a.is_installer, false) = true
  ) THEN
    RAISE EXCEPTION 'Installer only' USING ERRCODE = '42501';
  END IF;

  RETURN QUERY
  SELECT
    a.id,
    a.name,
    a.town,
    a.area,
    COALESCE(
      NULLIF(btrim(a.working_place ->> 'name'), ''),
      NULLIF(btrim(concat_ws(', ', NULLIF(btrim(a.area), ''), NULLIF(btrim(a.town), ''))), ''),
      'Area not set'
    ) AS coverage_label,
    a.created_at
  FROM public.agents a
  WHERE a.status = 'approved'
    AND coalesce(a.is_installer, false) = false
    AND a.id <> uid
    AND NOT EXISTS (
      SELECT 1
      FROM public.installer_team_memberships m
      WHERE m.agent_id = a.id
        AND m.status = 'active'
    )
    AND (
      q IS NULL
      OR lower(coalesce(a.name, '')) LIKE '%' || q || '%'
      OR lower(coalesce(a.town, '')) LIKE '%' || q || '%'
      OR lower(coalesce(a.area, '')) LIKE '%' || q || '%'
      OR lower(coalesce(a.working_place ->> 'name', '')) LIKE '%' || q || '%'
    )
  ORDER BY a.name ASC NULLS LAST
  LIMIT 200;
END;
$$;

REVOKE ALL ON FUNCTION public.list_available_agents_for_installer(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.list_available_agents_for_installer(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.list_available_agents_for_installer(text) TO service_role;

COMMENT ON FUNCTION public.list_available_agents_for_installer(text) IS
  'Installer-only directory of approved unassigned non-installers. No phones/email/admin fields.';

-- ---------------------------------------------------------------------------
-- 3) Team roster profiles (for My Team identity UI)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.list_installer_team_roster(
  p_agent_ids uuid[] DEFAULT NULL
)
RETURNS TABLE (
  id uuid,
  name text,
  airtel_phone text,
  safaricom_phone text,
  status text,
  town text,
  area text,
  working_place jsonb,
  created_at timestamptz
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  uid uuid := auth.uid();
BEGIN
  IF uid IS NULL THEN
    RAISE EXCEPTION 'Not authenticated' USING ERRCODE = '42501';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.agents a
    WHERE a.id = uid AND coalesce(a.is_installer, false) = true
  ) AND NOT public.is_user_admin(uid) THEN
    RAISE EXCEPTION 'Installer only' USING ERRCODE = '42501';
  END IF;

  RETURN QUERY
  SELECT
    a.id,
    a.name,
    a.airtel_phone,
    a.safaricom_phone,
    a.status,
    a.town,
    a.area,
    a.working_place,
    a.created_at
  FROM public.agents a
  WHERE (
      EXISTS (
        SELECT 1 FROM public.installer_team_memberships m
        WHERE m.installer_id = uid AND m.agent_id = a.id
      )
      OR EXISTS (
        SELECT 1 FROM public.installer_team_invitations i
        WHERE i.installer_id = uid
          AND i.invitee_agent_id = a.id
          AND i.status = 'pending'
      )
      OR public.is_user_admin(uid)
    )
    AND (p_agent_ids IS NULL OR a.id = ANY (p_agent_ids));
END;
$$;

REVOKE ALL ON FUNCTION public.list_installer_team_roster(uuid[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.list_installer_team_roster(uuid[]) TO authenticated;
GRANT EXECUTE ON FUNCTION public.list_installer_team_roster(uuid[]) TO service_role;

-- ---------------------------------------------------------------------------
-- 4) Harden create invitation: duplicate pending targets
--     (keeps extensions.digest / gen_random_bytes qualifications)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.create_installer_team_invitation(
  p_invitee_agent_id uuid DEFAULT NULL,
  p_expires_in_hours integer DEFAULT 72
)
RETURNS TABLE (
  invitation_id uuid,
  token text,
  expires_at timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
  v_installer uuid := public._team_require_auth_uid();
  v_hours integer := GREATEST(1, LEAST(coalesce(p_expires_in_hours, 72), 168));
  v_token text;
  v_hash bytea;
  v_id uuid;
  v_exp timestamptz;
BEGIN
  PERFORM public._team_assert_installer(v_installer);

  IF p_invitee_agent_id IS NOT NULL THEN
    IF p_invitee_agent_id = v_installer THEN
      RAISE EXCEPTION 'Cannot invite yourself' USING ERRCODE = '22023';
    END IF;
    PERFORM public._team_assert_eligible_invitee(p_invitee_agent_id);

    IF EXISTS (
      SELECT 1 FROM public.installer_team_memberships m
      WHERE m.agent_id = p_invitee_agent_id AND m.status = 'active'
    ) THEN
      RAISE EXCEPTION 'AGENT_ALREADY_ON_TEAM: cannot invite an assigned agent'
        USING ERRCODE = 'P0001';
    END IF;

    IF EXISTS (
      SELECT 1 FROM public.installer_team_invitations i
      WHERE i.installer_id = v_installer
        AND i.invitee_agent_id = p_invitee_agent_id
        AND i.status = 'pending'
        AND i.expires_at > now()
    ) THEN
      RAISE EXCEPTION 'PENDING_INVITE_EXISTS: revoke the existing invite first'
        USING ERRCODE = 'P0001';
    END IF;
  END IF;

  v_token := encode(extensions.gen_random_bytes(32), 'hex');
  v_hash := public._team_hash_token(v_token);
  v_exp := now() + make_interval(hours => v_hours);

  INSERT INTO public.installer_team_invitations (
    installer_id, token_hash, invitee_agent_id, status, expires_at
  ) VALUES (
    v_installer, v_hash, p_invitee_agent_id, 'pending', v_exp
  )
  RETURNING id INTO v_id;

  invitation_id := v_id;
  token := v_token;
  expires_at := v_exp;
  RETURN NEXT;
END;
$$;

-- ---------------------------------------------------------------------------
-- 5) Notify invitee after targeted invite (never include raw token)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._team_notify_targeted_invitation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_installer_name text;
  v_title text;
  v_message text;
BEGIN
  IF NEW.invitee_agent_id IS NULL OR NEW.status IS DISTINCT FROM 'pending' THEN
    RETURN NEW;
  END IF;

  SELECT nullif(btrim(a.name), '') INTO v_installer_name
  FROM public.agents a WHERE a.id = NEW.installer_id;

  v_title := 'Team invitation';
  v_message := coalesce(v_installer_name, 'An installer')
    || ' invited you to join their WAM Apps team. Open to accept or decline.';

  BEGIN
    -- Idempotent: one unread TEAM_INVITATION per invitation id
    IF EXISTS (
      SELECT 1 FROM public.notifications n
      WHERE n.agent_id = NEW.invitee_agent_id
        AND n.type = 'TEAM_INVITATION'
        AND n.related_id = NEW.id
    ) THEN
      RETURN NEW;
    END IF;

    INSERT INTO public.notifications (
      agent_id, type, title, message, related_id, metadata, is_read
    ) VALUES (
      NEW.invitee_agent_id,
      'TEAM_INVITATION',
      v_title,
      v_message,
      NEW.id,
      jsonb_build_object(
        'invitationId', NEW.id,
        'installerId', NEW.installer_id,
        'installerName', coalesce(v_installer_name, 'Installer'),
        'expiresAt', NEW.expires_at,
        'actionUrl', 'wamapps://team-invite/' || NEW.id::text
      ),
      false
    );
  EXCEPTION WHEN OTHERS THEN
    -- Invitation must succeed even if notify fails
    RAISE WARNING 'team invite notify failed: %', SQLERRM;
  END;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_team_notify_targeted_invitation
  ON public.installer_team_invitations;
CREATE TRIGGER trg_team_notify_targeted_invitation
  AFTER INSERT ON public.installer_team_invitations
  FOR EACH ROW
  EXECUTE FUNCTION public._team_notify_targeted_invitation();

REVOKE ALL ON FUNCTION public._team_notify_targeted_invitation() FROM PUBLIC, anon, authenticated;

-- Mark related TEAM_INVITATION notifications read on terminal status
CREATE OR REPLACE FUNCTION public._team_cleanup_invitation_notifications()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.status IS NOT DISTINCT FROM OLD.status THEN
    RETURN NEW;
  END IF;
  IF NEW.status IN ('accepted', 'revoked', 'expired', 'declined') THEN
    UPDATE public.notifications
    SET is_read = true, read_at = coalesce(read_at, now())
    WHERE type = 'TEAM_INVITATION'
      AND related_id = NEW.id
      AND is_read = false;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_team_cleanup_invitation_notifications
  ON public.installer_team_invitations;
CREATE TRIGGER trg_team_cleanup_invitation_notifications
  AFTER UPDATE OF status ON public.installer_team_invitations
  FOR EACH ROW
  EXECUTE FUNCTION public._team_cleanup_invitation_notifications();

REVOKE ALL ON FUNCTION public._team_cleanup_invitation_notifications() FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 6) Expire sweep (no RAISE) — status flip persists for pending past expires_at
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.expire_stale_installer_team_invitations(
  p_invitation_id uuid DEFAULT NULL
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  n integer;
BEGIN
  UPDATE public.installer_team_invitations i
  SET status = 'expired'
  WHERE i.status = 'pending'
    AND i.expires_at <= now()
    AND (p_invitation_id IS NULL OR i.id = p_invitation_id);
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END;
$$;

REVOKE ALL ON FUNCTION public.expire_stale_installer_team_invitations(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.expire_stale_installer_team_invitations(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.expire_stale_installer_team_invitations(uuid) TO service_role;

-- ---------------------------------------------------------------------------
-- 7) Accept / decline by invitation id (no token in client for targeted path)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.accept_installer_team_invitation_by_id(
  p_invitation_id uuid
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  uid uuid := public._team_require_auth_uid();
  inv public.installer_team_invitations;
  v_membership_id uuid;
BEGIN
  PERFORM public._team_assert_eligible_invitee(uid);

  SELECT * INTO inv
  FROM public.installer_team_invitations
  WHERE id = p_invitation_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invitation not found' USING ERRCODE = 'P0002';
  END IF;

  IF inv.invitee_agent_id IS DISTINCT FROM uid THEN
    RAISE EXCEPTION 'Invitation is addressed to a different agent'
      USING ERRCODE = '42501';
  END IF;

  IF inv.status = 'revoked' THEN
    RAISE EXCEPTION 'Invitation has been revoked' USING ERRCODE = '22023';
  END IF;
  IF inv.status = 'declined' THEN
    RAISE EXCEPTION 'Invitation was declined' USING ERRCODE = '22023';
  END IF;
  IF inv.status = 'accepted' THEN
    RAISE EXCEPTION 'Invitation already accepted' USING ERRCODE = '22023';
  END IF;
  IF inv.status = 'expired' OR inv.expires_at <= now() THEN
    RAISE EXCEPTION 'Invitation has expired' USING ERRCODE = '22023';
  END IF;
  IF inv.status IS DISTINCT FROM 'pending' THEN
    RAISE EXCEPTION 'Invitation is not pending' USING ERRCODE = '22023';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.installer_team_memberships m
    WHERE m.agent_id = uid AND m.status = 'active'
  ) THEN
    RAISE EXCEPTION 'AGENT_ALREADY_ON_TEAM: admin transfer required'
      USING ERRCODE = 'P0001';
  END IF;

  INSERT INTO public.installer_team_memberships (
    installer_id, agent_id, status, source, started_at
  ) VALUES (
    inv.installer_id, uid, 'active', 'invite_accept', now()
  )
  RETURNING id INTO v_membership_id;

  UPDATE public.installer_team_invitations
  SET
    status = 'accepted',
    accepted_at = now(),
    accepted_by_agent_id = uid,
    invitee_agent_id = coalesce(invitee_agent_id, uid)
  WHERE id = inv.id;

  RETURN v_membership_id;
EXCEPTION
  WHEN unique_violation THEN
    RAISE EXCEPTION 'AGENT_ALREADY_ON_TEAM: admin transfer required'
      USING ERRCODE = 'P0001';
END;
$$;

REVOKE ALL ON FUNCTION public.accept_installer_team_invitation_by_id(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.accept_installer_team_invitation_by_id(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.accept_installer_team_invitation_by_id(uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.decline_installer_team_invitation(
  p_invitation_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  uid uuid := public._team_require_auth_uid();
  inv public.installer_team_invitations;
BEGIN
  SELECT * INTO inv
  FROM public.installer_team_invitations
  WHERE id = p_invitation_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invitation not found' USING ERRCODE = 'P0002';
  END IF;

  IF inv.invitee_agent_id IS DISTINCT FROM uid THEN
    RAISE EXCEPTION 'Not allowed to decline this invitation'
      USING ERRCODE = '42501';
  END IF;

  IF inv.status IS DISTINCT FROM 'pending' THEN
    RAISE EXCEPTION 'Only pending invitations can be declined'
      USING ERRCODE = '22023';
  END IF;

  IF inv.expires_at <= now() THEN
    UPDATE public.installer_team_invitations
    SET status = 'expired' WHERE id = inv.id;
    RAISE EXCEPTION 'Invitation has expired' USING ERRCODE = '22023';
  END IF;

  UPDATE public.installer_team_invitations
  SET status = 'declined', revoked_at = now()
  WHERE id = inv.id;
END;
$$;

REVOKE ALL ON FUNCTION public.decline_installer_team_invitation(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.decline_installer_team_invitation(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.decline_installer_team_invitation(uuid) TO service_role;

COMMIT;
