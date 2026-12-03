import {
  UNASSIGNED_AGENT_SUBMIT_MESSAGE,
  buildDirectAssignLeadFields,
  buildTeamLeadInstallerNotifyCopy,
  isTeamAgentDirectRouteActiveForSubmitter,
  isTeamAgentDirectRouteEnabled,
  parseTeamAgentDirectRoutePilotIds,
  planTeamAgentLeadRouting,
} from "./team-agent-routing.ts";

function assert(condition: unknown, message: string) {
  if (!condition) throw new Error(message);
}

const base = {
  submitterId: "agent-1",
  submitterIsInstaller: false,
  submitterStatus: "approved",
  assignedInstallerId: "installer-1" as string | null,
  assignedInstallerStatus: "approved" as string | null,
  featureEnabled: true,
};

assert(
  planTeamAgentLeadRouting({ ...base, featureEnabled: false }).mode ===
    "legacy_pool",
  "feature off → legacy pool",
);

assert(
  planTeamAgentLeadRouting({
    ...base,
    submitterIsInstaller: true,
  }).mode === "legacy_pool",
  "installer personal lead → legacy pool",
);

{
  const plan = planTeamAgentLeadRouting({
    ...base,
    assignedInstallerId: null,
  });
  assert(plan.mode === "blocked", "unassigned agent → blocked (not pool)");
  if (plan.mode === "blocked") {
    assert(plan.code === "TEAM_INSTALLER_REQUIRED", "code TEAM_INSTALLER_REQUIRED");
    assert(
      plan.errorMessage === UNASSIGNED_AGENT_SUBMIT_MESSAGE,
      "helpful unassigned message",
    );
  }
}

{
  const plan = planTeamAgentLeadRouting({
    ...base,
    assignedInstallerStatus: "pending",
  });
  assert(plan.mode === "blocked", "unapproved installer → blocked");
  if (plan.mode === "blocked") {
    assert(plan.code === "TEAM_INSTALLER_INELIGIBLE", "ineligible code");
  }
}

{
  const plan = planTeamAgentLeadRouting(base);
  assert(plan.mode === "direct_assign", "active membership → direct_assign");
  if (plan.mode === "direct_assign") {
    assert(plan.installerId === "installer-1", "installer id");
    assert(plan.attributedAgentId === "agent-1", "attributed submitter");
  }
}

{
  const fields = buildDirectAssignLeadFields({
    installerId: "installer-1",
    attributedAgentId: "agent-1",
    nowIso: "2026-11-19T12:00:00.000Z",
  });
  assert(fields.status === "assigned", "status assigned");
  assert(fields.assigned_agent_id === "installer-1", "assignee is installer");
  assert(
    fields.responsible_installer_id === "installer-1",
    "responsible stamp is installer",
  );
  assert(
    fields.attributed_agent_id === "agent-1",
    "attribution keeps submitting agent",
  );
}

{
  const copy = buildTeamLeadInstallerNotifyCopy({
    submitterName: "Grace Achieng",
  });
  assert(copy.title === "New Team Lead", "notify title");
  assert(copy.message.includes("Grace Achieng"), "notify names submitter");
  assert(!copy.message.toLowerCase().includes("phone"), "no phone in copy");
}

assert(isTeamAgentDirectRouteEnabled(undefined) === false, "flag unset");
assert(isTeamAgentDirectRouteEnabled("true") === true, "flag true");
assert(isTeamAgentDirectRouteEnabled("false") === false, "flag false");

const PILOT_A = "11111111-1111-1111-1111-111111111111";
const PILOT_B = "22222222-2222-2222-2222-222222222222";
const OTHER = "33333333-3333-3333-3333-333333333333";

{
  const parsed = parseTeamAgentDirectRoutePilotIds(
    `${PILOT_A}, not-a-uuid\n${PILOT_B.toUpperCase()};true`,
  );
  assert(parsed.size === 2, "pilot parser keeps only UUIDs");
  assert(parsed.has(PILOT_A), "pilot a");
  assert(parsed.has(PILOT_B), "pilot b case-normalized");
}

assert(
  isTeamAgentDirectRouteActiveForSubmitter({
    globalFlag: undefined,
    pilotAgentIds: PILOT_A,
    submitterId: PILOT_A,
  }) === true,
  "allowlisted agent uses direct-routing rules",
);

assert(
  isTeamAgentDirectRouteActiveForSubmitter({
    globalFlag: "",
    pilotAgentIds: PILOT_A,
    submitterId: OTHER,
  }) === false,
  "non-pilot agent keeps legacy gate",
);

assert(
  isTeamAgentDirectRouteActiveForSubmitter({
    globalFlag: "true",
    pilotAgentIds: "",
    submitterId: OTHER,
  }) === true,
  "global true still enables all submitters",
);

assert(
  isTeamAgentDirectRouteActiveForSubmitter({
    globalFlag: "false",
    pilotAgentIds: `${PILOT_A},${OTHER}`,
    submitterId: "not-from-client",
  }) === false,
  "non-uuid submitter never matches allowlist",
);

{
  const enabled = isTeamAgentDirectRouteActiveForSubmitter({
    globalFlag: undefined,
    pilotAgentIds: PILOT_A,
    submitterId: PILOT_A,
  });
  const planAssigned = planTeamAgentLeadRouting({
    ...base,
    submitterId: PILOT_A,
    featureEnabled: enabled,
  });
  assert(planAssigned.mode === "direct_assign", "pilot + membership → direct");

  const planUnassigned = planTeamAgentLeadRouting({
    ...base,
    submitterId: PILOT_A,
    assignedInstallerId: null,
    featureEnabled: enabled,
  });
  assert(planUnassigned.mode === "blocked", "pilot without membership → block");

  const planOther = planTeamAgentLeadRouting({
    ...base,
    submitterId: OTHER,
    assignedInstallerId: null,
    featureEnabled: isTeamAgentDirectRouteActiveForSubmitter({
      globalFlag: undefined,
      pilotAgentIds: PILOT_A,
      submitterId: OTHER,
    }),
  });
  assert(planOther.mode === "legacy_pool", "non-pilot unassigned → legacy pool");
}

console.log("team-agent-routing.test.ts: ok");
