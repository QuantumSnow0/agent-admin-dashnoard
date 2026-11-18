-- Rollback for 20261118220000_installer_team_memberships_and_invitations.sql
-- Drops Phase 2 Step 1 RPCs and tables. Does NOT touch commissions, leads, or agents columns.
-- Prefer fix-forward when membership rows already exist in shared environments.

BEGIN;

DROP FUNCTION IF EXISTS public.installer_remove_team_member(uuid);
DROP FUNCTION IF EXISTS public.admin_assign_agent_to_installer(uuid, uuid, boolean);
DROP FUNCTION IF EXISTS public.accept_installer_team_invitation(text);
DROP FUNCTION IF EXISTS public.revoke_installer_team_invitation(uuid);
DROP FUNCTION IF EXISTS public.create_installer_team_invitation(uuid, integer);
DROP FUNCTION IF EXISTS public._team_end_membership(uuid, text);
DROP FUNCTION IF EXISTS public._team_hash_token(text);
DROP FUNCTION IF EXISTS public._team_assert_eligible_invitee(uuid);
DROP FUNCTION IF EXISTS public._team_assert_installer(uuid);
DROP FUNCTION IF EXISTS public._team_agent_row(uuid);
DROP FUNCTION IF EXISTS public._team_require_auth_uid();

DROP TABLE IF EXISTS public.installer_team_invitations CASCADE;
DROP TABLE IF EXISTS public.installer_team_memberships CASCADE;

COMMIT;
