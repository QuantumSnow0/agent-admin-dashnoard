import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const pendingPath = join(
  root,
  "pending/20261119142000_submit_team_agent_direct_lead.sql",
);
const sql = readFileSync(pendingPath, "utf8");
const submit = readFileSync(
  join(root, "functions/submit-agent-inbound-lead/index.ts"),
  "utf8",
);

test("atomic RPC pending file outside migrations/", () => {
  assert.ok(existsSync(pendingPath));
  assert.ok(
    !existsSync(
      join(root, "migrations/20261119142000_submit_team_agent_direct_lead.sql"),
    ),
  );
  assert.match(sql, /PENDING|do NOT apply/i);
});

test("RPC locks membership and stamps attribution", () => {
  assert.match(sql, /FOR UPDATE OF m/);
  assert.match(sql, /responsible_installer_id/);
  assert.match(sql, /attributed_agent_id/);
  assert.match(sql, /'assigned'/);
  assert.match(sql, /GRANT EXECUTE[\s\S]*TO service_role/);
  assert.doesNotMatch(sql, /GRANT EXECUTE[\s\S]*TO authenticated/);
});

test("edge function requires atomic RPC when flag on (no non-atomic fallback)", () => {
  assert.match(submit, /submit_team_agent_direct_lead/);
  assert.match(submit, /TEAM_DIRECT_ASSIGN_UNAVAILABLE/);
  assert.match(submit, /atomic: true/);
  assert.doesNotMatch(submit, /atomic: false/);
  assert.doesNotMatch(submit, /RPC not applied yet/);
  assert.doesNotMatch(submit, /non-atomic fallback/);
});
