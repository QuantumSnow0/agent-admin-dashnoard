import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const migration = readFileSync(
  join(root, "migrations", "20261118230000_inbound_leads_responsible_installer.sql"),
  "utf8",
);
const step1 = readFileSync(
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
    "20261118230000_inbound_leads_responsible_installer.rollback.sql",
  ),
  "utf8",
);
const assignRoute = readFileSync(
  join(
    dirname(fileURLToPath(import.meta.url)),
    "../../app/api/admin/agents/[id]/assign-installer/route.ts",
  ),
  "utf8",
);

const ddl = (sql) =>
  sql
    .split("\n")
    .filter((line) => !line.trim().startsWith("--"))
    .join("\n");

test("adds responsible_installer_id and attributed_agent_id", () => {
  assert.match(migration, /ADD COLUMN IF NOT EXISTS responsible_installer_id/);
  assert.match(migration, /ADD COLUMN IF NOT EXISTS attributed_agent_id/);
});

test("stamps on INSERT and UPDATE of assigned_agent_id", () => {
  assert.match(migration, /BEFORE INSERT OR UPDATE OF assigned_agent_id/);
});

test("original stamp is immutable on reassignment", () => {
  assert.match(
    migration,
    /IF OLD\.responsible_installer_id IS NOT NULL THEN[\s\S]*NEW\.responsible_installer_id := OLD\.responsible_installer_id/,
  );
});

test("installer SELECT uses stamp not live membership join", () => {
  const policyBlock =
    migration.match(
      /CREATE POLICY "Installers read responsible inbound leads"[\s\S]*?;/,
    )?.[0] ?? "";
  assert.match(policyBlock, /responsible_installer_id = auth\.uid\(\)/);
  assert.doesNotMatch(policyBlock, /installer_team_memberships/);
});

test("registration metrics use membership time windows", () => {
  assert.match(migration, /r\.created_at >= m\.started_at/);
  assert.match(migration, /coalesce\(m\.ended_at, 'infinity'::timestamptz\)/);
  assert.doesNotMatch(
    ddl(migration),
    /Registration counts require active membership/,
  );
});

test("no commission / dispatch routing changes", () => {
  const body = ddl(migration);
  assert.doesNotMatch(body, /commission_award/i);
  assert.doesNotMatch(body, /create_lead_offer/);
  assert.doesNotMatch(body, /dispatchLead/);
});

test("step1 revokes EXECUTE on internal helpers", () => {
  assert.match(
    step1,
    /REVOKE ALL ON FUNCTION public\._team_end_membership\(uuid, text\) FROM PUBLIC, anon, authenticated/,
  );
});

test("admin assign API requires admin and uses user-scoped RPC", () => {
  assert.match(assignRoute, /requireAdminApi/);
  assert.match(assignRoute, /auth\.supabase\.rpc/);
  assert.match(assignRoute, /admin_assign_agent_to_installer/);
  assert.match(assignRoute, /notifyAgentTeamAssignment/);
  // Notification after assignment success path
  assert.match(assignRoute, /membershipId/);
});

test("admin RPC itself requires is_user_admin", () => {
  assert.match(step1, /IF NOT public\.is_user_admin\(uid\)/);
  assert.match(step1, /admin_assign_agent_to_installer/);
});

test("rollback drops stamp columns", () => {
  assert.match(rollback, /DROP COLUMN IF EXISTS attributed_agent_id/);
  assert.match(rollback, /DROP COLUMN IF EXISTS responsible_installer_id/);
});
