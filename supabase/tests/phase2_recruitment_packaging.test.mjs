import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const sql = readFileSync(
  join(root, "pending/20261118234000_team_recruitment_directory_and_invite_notify.sql"),
  "utf8",
);

test("available agents RPC exposes only safe columns", () => {
  assert.match(sql, /list_available_agents_for_installer/);
  assert.match(sql, /coverage_label/);
  assert.doesNotMatch(
    sql.slice(sql.indexOf("list_available_agents_for_installer"), sql.indexOf("list_installer_team_roster")),
    /airtel_phone|safaricom_phone|email|is_super_admin|available_balance/,
  );
});

test("duplicate pending targeted invites are prevented", () => {
  assert.match(sql, /installer_team_invitations_one_pending_target/);
  assert.match(sql, /PENDING_INVITE_EXISTS/);
  assert.match(sql, /AGENT_ALREADY_ON_TEAM: cannot invite an assigned agent/);
});

test("TEAM_INVITATION notify never includes raw token", () => {
  assert.match(sql, /TEAM_INVITATION/);
  assert.match(sql, /_team_notify_targeted_invitation/);
  const notifyBody = sql.slice(
    sql.indexOf("_team_notify_targeted_invitation"),
    sql.indexOf("_team_cleanup_invitation_notifications"),
  );
  assert.doesNotMatch(notifyBody, /\btoken\b/);
  assert.match(notifyBody, /invitationId/);
  assert.match(notifyBody, /EXCEPTION WHEN OTHERS/);
});

test("accept/decline by invitation id for inbox/push", () => {
  assert.match(sql, /accept_installer_team_invitation_by_id/);
  assert.match(sql, /decline_installer_team_invitation/);
  assert.match(sql, /status = 'declined'/);
  assert.match(sql, /expire_stale_installer_team_invitations/);
});

test("pending file is not under migrations/", () => {
  assert.ok(sql.includes("PENDING"));
  assert.ok(sql.includes("do NOT apply"));
});
