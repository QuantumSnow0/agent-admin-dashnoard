import assert from "node:assert/strict";
import { readFileSync, existsSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const pendingPath = join(
  root,
  "pending/20261119140000_get_my_assigned_installer.sql",
);
const sql = readFileSync(pendingPath, "utf8");
const ddl = sql
  .split("\n")
  .filter((line) => !line.trim().startsWith("--"))
  .join("\n");

test("pending file exists outside migrations/", () => {
  assert.ok(existsSync(pendingPath));
  assert.ok(!existsSync(join(root, "migrations/20261119140000_get_my_assigned_installer.sql")));
  assert.match(sql, /PENDING|do NOT apply/i);
});

test("function is SECURITY DEFINER with locked search_path", () => {
  assert.match(ddl, /SECURITY DEFINER/);
  assert.match(ddl, /SET search_path = public,\s*pg_temp/);
  assert.match(ddl, /auth\.uid\(\)/);
});

test("scopes to caller active membership only", () => {
  assert.match(ddl, /m\.agent_id = v_uid/);
  assert.match(ddl, /m\.status = 'active'/);
  assert.match(ddl, /is_installer/);
  assert.doesNotMatch(ddl, /p_agent_id|p_installer_id/);
});

test("exposes only contact / location fields", () => {
  const returns = ddl.slice(
    ddl.indexOf("RETURNS TABLE"),
    ddl.indexOf("LANGUAGE plpgsql"),
  );
  assert.match(returns, /installer_id/);
  assert.match(returns, /name text/);
  assert.match(returns, /airtel_phone/);
  assert.match(returns, /safaricom_phone/);
  assert.match(returns, /working_place/);
  assert.doesNotMatch(returns, /email|available_balance|is_super_admin|commission/i);
});

test("least-privilege EXECUTE grants", () => {
  assert.match(ddl, /REVOKE ALL ON FUNCTION public\.get_my_assigned_installer\(\) FROM PUBLIC/);
  assert.match(ddl, /REVOKE ALL ON FUNCTION public\.get_my_assigned_installer\(\) FROM anon/);
  assert.match(
    ddl,
    /GRANT EXECUTE ON FUNCTION public\.get_my_assigned_installer\(\) TO authenticated/,
  );
});

test("no commission / dispatch / payout side effects", () => {
  assert.doesNotMatch(ddl, /commission|payout|dispatchLead|create_lead_offer/i);
});
