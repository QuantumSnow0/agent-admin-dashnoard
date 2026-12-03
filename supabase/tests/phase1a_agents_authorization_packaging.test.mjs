/**
 * Packaging / static regressions for Phase 1A agents authorization hardening.
 * Runs without a database.
 *
 *   node --test supabase/tests/phase1a_agents_authorization_packaging.test.mjs
 */
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { describe, it } from "node:test";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const migration = readFileSync(
  join(root, "migrations", "20261118160000_agents_update_authorization_hardening.sql"),
  "utf8",
);
const rollback = readFileSync(
  join(root, "migrations", "20261118160000_agents_update_authorization_hardening.rollback.sql"),
  "utf8",
);
const disposable = readFileSync(
  join(root, "tests", "phase1a_agents_authorization_disposable.sql"),
  "utf8",
);

describe("Phase 1A agents authorization packaging", () => {
  it("drops the mis-scoped policy before recreating", () => {
    assert.match(migration, /DROP POLICY IF EXISTS "Service role can update agents" ON public\.agents/);
    const dropAt = migration.indexOf('DROP POLICY IF EXISTS "Service role can update agents"');
    const createAt = migration.indexOf('CREATE POLICY "Service role can update agents"');
    assert.ok(dropAt >= 0 && createAt > dropAt);
  });

  it("scopes recreated service policy to service_role only", () => {
    const createBlock = migration.slice(
      migration.indexOf('CREATE POLICY "Service role can update agents"'),
    );
    const end = createBlock.indexOf(";");
    const stmt = createBlock.slice(0, end);
    assert.match(stmt, /TO service_role/);
    assert.doesNotMatch(stmt, /TO PUBLIC/i);
    assert.doesNotMatch(stmt, /TO authenticated/i);
    assert.doesNotMatch(stmt, /TO anon/i);
  });

  it("protect function freezes is_installer and is_super_admin", () => {
    assert.match(migration, /NEW\.is_installer\s*:=\s*OLD\.is_installer/);
    assert.match(migration, /NEW\.is_super_admin\s*:=\s*OLD\.is_super_admin/);
    assert.match(migration, /NEW\.is_admin\s*:=\s*OLD\.is_admin/);
    assert.match(migration, /NEW\.status\s*:=\s*OLD\.status/);
    assert.match(migration, /NEW\.total_earnings\s*:=\s*OLD\.total_earnings/);
    assert.match(migration, /NEW\.available_balance\s*:=\s*OLD\.available_balance/);
  });

  it("rejects cross-account updates for unprivileged callers", () => {
    assert.match(
      migration,
      /Not allowed to update another agent profile/,
    );
    assert.match(migration, /auth\.uid\(\) IS DISTINCT FROM OLD\.id/);
  });

  it("preserves admin and service_role bypass paths", () => {
    assert.match(migration, /auth\.role\(\).*service_role/s);
    assert.match(migration, /updater_is_admin/);
    assert.match(migration, /is_admin/);
  });

  it("does not touch earnings, commissions, or team tables", () => {
    assert.doesNotMatch(migration, /recalculate_agent_airtel_earnings/);
    assert.doesNotMatch(migration, /commission_rates_config/);
    assert.doesNotMatch(migration, /installer_team_membership/);
    assert.doesNotMatch(migration, /approved_amount_kes/);
  });

  it("rollback file refuses to recreate PUBLIC USING\(true\) hole", () => {
    assert.doesNotMatch(rollback, /TO PUBLIC/i);
    assert.doesNotMatch(
      rollback,
      /CREATE POLICY "Service role can update agents"[\s\S]*USING\s*\(\s*true\s*\)/,
    );
  });

  it("disposable harness covers the six required cases", () => {
    assert.match(disposable, /FAIL 1:/);
    assert.match(disposable, /FAIL 2:/);
    assert.match(disposable, /FAIL 3:/);
    assert.match(disposable, /FAIL 4:/);
    assert.match(disposable, /FAIL 5:/);
    assert.match(disposable, /FAIL 6/);
    assert.match(disposable, /DROP SCHEMA phase1a_auth_test CASCADE/);
  });
});
