import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const migration = readFileSync(
  join(
    root,
    "migrations",
    "20261118220000_installer_team_memberships_and_invitations.sql",
  ),
  "utf8",
);
const rollback = readFileSync(
  join(
    root,
    "rollbacks",
    "20261118220000_installer_team_memberships_and_invitations.rollback.sql",
  ),
  "utf8",
);

test("migration creates membership and invitation tables", () => {
  assert.match(migration, /CREATE TABLE IF NOT EXISTS public\.installer_team_memberships/);
  assert.match(migration, /CREATE TABLE IF NOT EXISTS public\.installer_team_invitations/);
});

test("one active membership per agent unique index", () => {
  assert.match(
    migration,
    /installer_team_memberships_one_active_agent[\s\S]*WHERE status = 'active'/,
  );
});

test("tokens stored as hash only", () => {
  assert.match(migration, /token_hash bytea NOT NULL/);
  assert.match(
    migration,
    /digest\(convert_to\(p_token, 'UTF8'\), 'sha256'\)/,
  );
  assert.match(migration, /extensions\.gen_random_bytes\(32\)/);
  assert.match(migration, /extensions\.digest\(/);
  assert.doesNotMatch(migration, /raw_token text/);
});

test("internal SECURITY DEFINER helpers revoke client EXECUTE", () => {
  assert.match(
    migration,
    /REVOKE ALL ON FUNCTION public\._team_end_membership\(uuid, text\) FROM PUBLIC, anon, authenticated/,
  );
  assert.match(
    migration,
    /REVOKE ALL ON FUNCTION public\._team_agent_row\(uuid\) FROM PUBLIC, anon, authenticated/,
  );
});

test("accept refuses existing members without admin transfer", () => {
  assert.match(migration, /AGENT_ALREADY_ON_TEAM: admin transfer required/);
  assert.match(migration, /NEVER auto-transfers|never auto-transfers/i);
});

test("open invites require eligible non-installer", () => {
  assert.match(
    migration,
    /Only non-installer agents may join a team via invitation/,
  );
  assert.match(migration, /_team_assert_eligible_invitee/);
});

test("admin assign supports explicit force_transfer only", () => {
  assert.match(migration, /p_force_transfer boolean DEFAULT false/);
  assert.match(migration, /set force_transfer to reassign/);
});

test("no commission / wallet / payout split surface", () => {
  assert.doesNotMatch(migration, /commission_award/i);
  assert.doesNotMatch(migration, /team_wallet/i);
  assert.doesNotMatch(migration, /payout_split/i);
  assert.doesNotMatch(migration, /500.*200|200.*500/);
});

test("no lead attribution column in Step 1", () => {
  const ddl = migration
    .split("\n")
    .filter((line) => !line.trim().startsWith("--"))
    .join("\n");
  assert.doesNotMatch(ddl, /responsible_installer_id/);
  assert.doesNotMatch(ddl, /inbound_leads/);
  assert.doesNotMatch(ddl, /ALTER TABLE[\s\S]*inbound_leads/i);
});

test("rollback drops team objects only", () => {
  assert.match(rollback, /DROP TABLE IF EXISTS public\.installer_team_invitations/);
  assert.match(rollback, /DROP TABLE IF EXISTS public\.installer_team_memberships/);
  assert.doesNotMatch(rollback, /DROP TABLE.*\bagents\b/i);
  const ddl = rollback
    .split("\n")
    .filter((line) => !line.trim().startsWith("--"))
    .join("\n");
  assert.doesNotMatch(ddl, /commission/i);
});
