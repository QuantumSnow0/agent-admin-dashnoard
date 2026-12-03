# Pending: Team recruitment directory + invite notify

**File:** `20261118234000_team_recruitment_directory_and_invite_notify.sql`  
**Do not apply** until explicitly authorized. Not under `migrations/` to avoid accidental `db push`.

> Renamed from invalid `20261118250000` (hour 25) to `20261118234000` (after applied `…230000`).

## Why production is required

| Capability | Blocked without this SQL |
|---|---|
| Available Agents directory | `agents` RLS is self/admin only |
| Teammate name/phone on My Team | same RLS gap (`list_installer_team_roster`) |
| Push + in-app TEAM_INVITATION | type CHECK + notify trigger |
| Accept/Decline from inbox without raw token | new RPCs by invitation id |
| Duplicate pending targeted invites | unique index + create RPC guard |
| Persist expired status | `expire_stale_installer_team_invitations` |

## Apply (when approved)

Linked project must be `olaounggwgxpbenmuvnl` only. Do **not** use `supabase db push`.

```bash
cd admin-dashboard
supabase db query --linked -f supabase/pending/20261118234000_team_recruitment_directory_and_invite_notify.sql
```

### Post-apply verification (read-only)

```bash
supabase db query --linked "SELECT to_regprocedure('public.list_available_agents_for_installer(text)') IS NOT NULL AS avail, to_regprocedure('public.accept_installer_team_invitation_by_id(uuid)') IS NOT NULL AS accept_by_id, to_regprocedure('public.expire_stale_installer_team_invitations(uuid)') IS NOT NULL AS expire_sweep;"

supabase db query --linked "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid='public.notifications'::regclass AND conname='notifications_type_check';"

supabase db query --linked "SELECT indexname FROM pg_indexes WHERE indexname='installer_team_invitations_one_pending_target';"

supabase db query --linked "SELECT tgname FROM pg_trigger WHERE tgname IN ('trg_team_notify_targeted_invitation','trg_team_cleanup_invitation_notifications');"

supabase db query --linked "SELECT pol.polname FROM pg_policy pol JOIN pg_class c ON c.oid=pol.polrelid WHERE c.relname='agents' AND pol.polname='Service role can update agents'; SELECT tgname FROM pg_trigger WHERE tgname IN ('trg_agents_protect_self_update','trg_inbound_leads_stamp_responsible_installer');"
```

Push: existing `send-push-notification` generic (non-`LEAD_OFFER`) path supports `TEAM_INVITATION`. Metadata uses `invitationId` / `actionUrl` only — never raw tokens.

## Local tests

```bash
node --test supabase/tests/phase2_recruitment_packaging.test.mjs
docker cp supabase/tests/phase2_recruitment_disposable.sql wam-phase1a-disposable:/tmp/phase2_recruit.sql
docker exec wam-phase1a-disposable psql -U postgres -d phase1a -v ON_ERROR_STOP=1 -f /tmp/phase2_recruit.sql
```

## App already prepared

WAM Apps client calls these RPCs and degrades with honest empty/error states until this SQL is live.
