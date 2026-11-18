# Phase 2 Step 1 — team membership & invitations tests

## Packaging (no database)

```bash
node --test supabase/tests/phase2_team_membership_packaging.test.mjs
```

## Disposable behavioral harness

Uses isolated schema `phase2_team_test` (created and dropped in-script).

```bash
# Existing disposable Postgres from Phase 1A (example):
docker exec -i wam-phase1a-disposable psql -U postgres -d phase1a -v ON_ERROR_STOP=1 < supabase/tests/phase2_team_membership_disposable.sql
```

Or:

```bash
psql "postgresql://postgres:phase1a_test@127.0.0.1:54329/phase1a" -v ON_ERROR_STOP=1 -f supabase/tests/phase2_team_membership_disposable.sql
```

**Do not** run against production. **Do not** `supabase db push`.

## Forward migrations (not applied)

Step 1: `supabase/migrations/20261118220000_installer_team_memberships_and_invitations.sql`  
Step 2: `supabase/migrations/20261118230000_inbound_leads_responsible_installer.sql`

Rollbacks (outside `migrations/`):

- `supabase/rollbacks/20261118220000_installer_team_memberships_and_invitations.rollback.sql`
- `supabase/rollbacks/20261118230000_inbound_leads_responsible_installer.rollback.sql`

## Step 2 packaging + disposable

```bash
node --test supabase/tests/phase2_responsible_installer_packaging.test.mjs
docker cp supabase/tests/phase2_responsible_installer_disposable.sql wam-phase1a-disposable:/tmp/phase2_attr.sql
docker exec wam-phase1a-disposable psql -U postgres -d phase1a -v ON_ERROR_STOP=1 -f /tmp/phase2_attr.sql
```
