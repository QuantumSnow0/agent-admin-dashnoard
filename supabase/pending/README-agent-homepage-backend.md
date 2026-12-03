# Pending: Agent Homepage + team-agent routing backend

**Do not apply / deploy without explicit authorization.**

| File | Purpose |
|---|---|
| `20261119140000_get_my_assigned_installer.sql` | Agent reads assigned installer contact |
| `20261119141000_lead_team_assigned_notification.sql` | Allow `LEAD_TEAM_ASSIGNED` notification type |
| `20261119142000_submit_team_agent_direct_lead.sql` | Atomic membership-lock + direct lead insert (service_role) |
| Edge: `submit-agent-inbound-lead` + `send-push-notification` | Direct route + inbound lead sound (flag gated) |

## Feature flag

`TEAM_AGENT_DIRECT_ROUTE` — **default OFF**.

| Flag | Behavior |
|---|---|
| OFF | Legacy pool for all agent_own submits (incl. unassigned) |
| ON | Team agent + eligible installer → direct assign; unassigned/ineligible → **403 block** (no insert); installer personal → legacy pool |

Website `create-inbound-lead` is never gated by this flag.

## Apply order (when approved)

Linked project `olaounggwgxpbenmuvnl` only. Prefer `db query -f`, not `db push`.

```bash
cd admin-dashboard
supabase db query --linked -f supabase/pending/20261119140000_get_my_assigned_installer.sql
supabase db query --linked -f supabase/pending/20261119141000_lead_team_assigned_notification.sql
supabase db query --linked -f supabase/pending/20261119142000_submit_team_agent_direct_lead.sql
supabase functions deploy send-push-notification --project-ref olaounggwgxpbenmuvnl
supabase functions deploy submit-agent-inbound-lead --project-ref olaounggwgxpbenmuvnl
# Later, only after smoke with flag off:
# supabase secrets set TEAM_AGENT_DIRECT_ROUTE=true --project-ref olaounggwgxpbenmuvnl
```

## Notification sound

Team assigns use type `LEAD_TEAM_ASSIGNED` but push through **`wam_lead_offers_v9`** + **`lead_push_alert`** — same as inbound `LEAD_OFFER`. No new native sound file; **no rebuild required** for sound/channel reuse. Invitation sounds unchanged.

Physical-device sound verification is a manual step after deploy.
