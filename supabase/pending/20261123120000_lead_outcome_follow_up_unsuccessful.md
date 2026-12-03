# PENDING DEPLOY — lead-outcome Follow Up / Unsuccessful

STATUS: Implemented locally. **Do not deploy until explicit approval.**

## Root causes addressed

- Team-direct Unsuccessful leads were still able to hit `defer` / `release` / `dispatchLead`.
- JWT assignment was checked only on read; zero-row updates returned success and could notify.
- Status patches rewrote attribution columns from a stale snapshot.
- Duplicate Contacted/Follow Up notifies on retry.
- Follow Up / Unsuccessful were gated only in the app.

## Local PostgreSQL verification (disposable Docker Postgres 16)

Passed `phase2_lead_operational_outcome_disposable.sql` after applying this pending SQL on an isolated cluster (not production). Concurrent Follow Up then Unsuccessful serialized to intact metadata (`teamRouting` kept, follow-up cleared, no `lead_offers`).

Idempotency callback compare was corrected to timestamptz (not text).

## Atomic RPC required

Yes. Deploy this SQL **before** enabling the actions:

- `admin-dashboard/supabase/pending/20261123140000_lead_operational_outcome_rpc.sql`

Contains:

- `apply_lead_operational_outcome` (`SELECT FOR UPDATE`, metadata-only, no attribution writes)
- Trigger `inbound_leads_protect_team_unsuccessful` (assignment/status lock; admin clears `operationalUnsuccessful` first)
- Unique index on operational `outcomeKey` notifications

Until that SQL is applied, the Edge Function returns **503** for Follow Up / Unsuccessful (no unsafe fallback).

## Server / client flags

- Function secret `LEAD_OPERATIONAL_OUTCOMES_ENABLED` default **unset/false**. Rejects Follow Up / Unsuccessful regardless of app build.
- App `EXPO_PUBLIC_LEAD_OPERATIONAL_OUTCOMES` remains presentation-only.
- Contacted / Installed are not tied to this flag.

## Activity limitation

Active Follow Up / Unsuccessful events use recorded `metadata.*.at` plus `reasonLabel`. Cleared follow-ups are not a history log (superseded `operationalFollowUp` is a single object). No fabricated timestamps.

## Deploy order (after approval)

1. App build with Follow Up / Unsuccessful **disabled** in the sheet (already the local default).
2. SQL file above (RPC + trigger + notify index).
3. Deploy Edge Function files listed below **with flag still false**.
4. Confirm Contacted / Installed / inbound release still work.
5. Set `LEAD_OPERATIONAL_OUTCOMES_ENABLED=true` on the function.
6. Ship app with `EXPO_PUBLIC_LEAD_OPERATIONAL_OUTCOMES=true`.

## Files that would need deployment

1. `admin-dashboard/supabase/pending/20261123140000_lead_operational_outcome_rpc.sql`
2. `admin-dashboard/supabase/functions/lead-outcome/index.ts`
3. `admin-dashboard/supabase/functions/_shared/dispatch/lead-operational-outcome.ts`
4. App presentation files only in step 6
