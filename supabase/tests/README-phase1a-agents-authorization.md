# Phase 1A — agents authorization tests

## Packaging (no database)

```bash
node --test supabase/tests/phase1a_agents_authorization_packaging.test.mjs
```

## Disposable behavioral harness

Requires a disposable Postgres (local Supabase recommended). **Do not run against production.**

```bash
# Start local stack when Docker is available
supabase start
supabase db query --local -f supabase/tests/phase1a_agents_authorization_disposable.sql
```

The disposable script creates and drops schema `phase1a_auth_test` only.

## Production apply (blocked until explicit approval)

Migration:

`supabase/migrations/20261118160000_agents_update_authorization_hardening.sql`

Do **not** run `supabase db push` / dashboard SQL apply until approved.
