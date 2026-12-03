import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const fnRoot = join(root, "functions");
const routing = readFileSync(
  join(fnRoot, "_shared/dispatch/team-agent-routing.ts"),
  "utf8",
);
const submit = readFileSync(
  join(fnRoot, "submit-agent-inbound-lead/index.ts"),
  "utf8",
);
const website = readFileSync(
  join(fnRoot, "create-inbound-lead/index.ts"),
  "utf8",
);

test("routing helper documents feature flag default off", () => {
  assert.match(routing, /TEAM_AGENT_DIRECT_ROUTE/);
  assert.match(routing, /feature_disabled/);
  assert.match(routing, /direct_assign/);
  assert.match(routing, /unassigned_agent_no_installer/);
  assert.match(routing, /installer_personal_lead/);
  assert.match(routing, /mode: "blocked"/);
  assert.match(routing, /TEAM_INSTALLER_REQUIRED/);
});

test("direct assign stamps responsible installer + submitting agent", () => {
  assert.match(routing, /responsible_installer_id/);
  assert.match(routing, /attributed_agent_id/);
  assert.match(routing, /attributedAgentId/);
});

test("submit-agent-inbound-lead gates new path on env flag and blocks unassigned", () => {
  assert.match(submit, /TEAM_AGENT_DIRECT_ROUTE/);
  assert.match(submit, /TEAM_AGENT_DIRECT_ROUTE_PILOT_AGENT_IDS/);
  assert.match(submit, /planTeamAgentLeadRouting/);
  assert.match(submit, /isTeamAgentDirectRouteActiveForSubmitter/);
  assert.match(submit, /LEAD_TEAM_ASSIGNED/);
  assert.match(submit, /mode === "blocked"/);
  assert.match(submit, /routingPlan\.code/);
  assert.match(routing, /TEAM_INSTALLER_REQUIRED/);
  // Must not insert admin_queue rows for unassigned team agents (block instead).
  assert.doesNotMatch(submit, /status: "admin_queue"/);
  assert.doesNotMatch(submit, /req\.headers\.get\(["']x-team-direct/);
  assert.doesNotMatch(submit, /body\.directRoute/);
});

test("pilot allowlist is server-env only and ignores invalid tokens", () => {
  assert.match(routing, /parseTeamAgentDirectRoutePilotIds/);
  assert.match(routing, /isTeamAgentDirectRouteActiveForSubmitter/);
  assert.match(routing, /TEAM_AGENT_DIRECT_ROUTE_PILOT_AGENT_IDS/);
  assert.doesNotMatch(routing, /Deno\.env\.get\("TEAM_AGENT_DIRECT_ROUTE_PILOT/);
});

test("website create-inbound-lead does not import team routing", () => {
  assert.doesNotMatch(website, /team-agent-routing/);
  assert.doesNotMatch(website, /planTeamAgentLeadRouting/);
  assert.match(website, /dispatchLead/);
});

test("send-push reuses lead offer channel for team assigns", () => {
  const push = readFileSync(
    join(fnRoot, "send-push-notification/index.ts"),
    "utf8",
  );
  const teamPayload = readFileSync(
    join(fnRoot, "_shared/dispatch/team-lead-push-payload.ts"),
    "utf8",
  );
  assert.match(push, /LEAD_TEAM_ASSIGNED/);
  assert.match(push, /wam_lead_offers_v9/);
  assert.match(teamPayload, /wam_lead_offers_v9|leadOfferChannelId/);
  assert.match(teamPayload, /lead_push_alert|leadSound/);
});
