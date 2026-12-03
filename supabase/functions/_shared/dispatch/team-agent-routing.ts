/**
 * Team-agent lead routing plan (pure).
 *
 * Narrow integration point for submit-agent-inbound-lead.
 * Website create-inbound-lead must NOT call this — pool dispatch stays unchanged.
 *
 * Feature flag (edge): TEAM_AGENT_DIRECT_ROUTE=true enables new paths
 * for EVERY approved team agent (unassigned agents are blocked).
 * Default / unset → legacy_pool, except submitters listed in
 * TEAM_AGENT_DIRECT_ROUTE_PILOT_AGENT_IDS (comma/whitespace UUID allowlist).
 * Do not trust client-provided flags or installer IDs.
 */

export const UNASSIGNED_AGENT_SUBMIT_MESSAGE =
  "You need an assigned installer before submitting customer leads. Check your team invitations or contact WAM Admin.";

export const INSTALLER_INELIGIBLE_SUBMIT_MESSAGE =
  "Your assigned installer is not currently eligible to receive leads. Contact WAM Admin or wait until they are approved.";

export type TeamAgentRoutingInput = {
  /** Submitting agent auth.uid() */
  submitterId: string;
  submitterIsInstaller: boolean;
  submitterStatus: string;
  /** Active membership installer_id, else null */
  assignedInstallerId: string | null;
  assignedInstallerStatus: string | null;
  /** Deno.env TEAM_AGENT_DIRECT_ROUTE === "true" */
  featureEnabled: boolean;
};

export type TeamAgentRoutingPlan =
  | {
      mode: "legacy_pool";
      reason:
        | "feature_disabled"
        | "installer_personal_lead"
        | "submitter_not_approved";
    }
  | {
      mode: "direct_assign";
      installerId: string;
      attributedAgentId: string;
      reason: "active_team_membership";
    }
  | {
      mode: "blocked";
      reason:
        | "unassigned_agent_no_installer"
        | "installer_not_approved"
        | "installer_missing";
      errorMessage: string;
      code:
        | "TEAM_INSTALLER_REQUIRED"
        | "TEAM_INSTALLER_INELIGIBLE"
        | "TEAM_INSTALLER_MISSING";
    };

/**
 * Decide how an agent_own lead should be routed.
 * Does not touch commissions, wallets, or website sources.
 */
export function planTeamAgentLeadRouting(
  input: TeamAgentRoutingInput,
): TeamAgentRoutingPlan {
  if (input.submitterStatus !== "approved") {
    return { mode: "legacy_pool", reason: "submitter_not_approved" };
  }

  if (!input.featureEnabled) {
    return { mode: "legacy_pool", reason: "feature_disabled" };
  }

  // Installer-owned personal leads: keep existing pool dispatch (exclude self).
  if (input.submitterIsInstaller) {
    return { mode: "legacy_pool", reason: "installer_personal_lead" };
  }

  const installerId = input.assignedInstallerId?.trim() || null;
  if (!installerId) {
    return {
      mode: "blocked",
      reason: "unassigned_agent_no_installer",
      code: "TEAM_INSTALLER_REQUIRED",
      errorMessage: UNASSIGNED_AGENT_SUBMIT_MESSAGE,
    };
  }

  if (!input.assignedInstallerStatus) {
    return {
      mode: "blocked",
      reason: "installer_missing",
      code: "TEAM_INSTALLER_MISSING",
      errorMessage: INSTALLER_INELIGIBLE_SUBMIT_MESSAGE,
    };
  }

  if (input.assignedInstallerStatus !== "approved") {
    return {
      mode: "blocked",
      reason: "installer_not_approved",
      code: "TEAM_INSTALLER_INELIGIBLE",
      errorMessage: INSTALLER_INELIGIBLE_SUBMIT_MESSAGE,
    };
  }

  return {
    mode: "direct_assign",
    installerId,
    attributedAgentId: input.submitterId,
    reason: "active_team_membership",
  };
}

/** Build inbound_leads insert fields for a direct team assign. */
export function buildDirectAssignLeadFields(input: {
  installerId: string;
  attributedAgentId: string;
  nowIso: string;
}): {
  status: "assigned";
  assigned_agent_id: string;
  accepted_at: string;
  responsible_installer_id: string;
  attributed_agent_id: string;
  preferred_agent_id: null;
} {
  return {
    status: "assigned",
    assigned_agent_id: input.installerId,
    accepted_at: input.nowIso,
    // Explicit stamp: installer is assignee, submitting agent keeps attribution.
    // Trigger preserves explicit responsible_installer_id / attributed_agent_id.
    responsible_installer_id: input.installerId,
    attributed_agent_id: input.attributedAgentId,
    preferred_agent_id: null,
  };
}

export function isTeamAgentDirectRouteEnabled(
  envValue: string | undefined | null,
): boolean {
  return String(envValue ?? "").trim().toLowerCase() === "true";
}

const UUID_RE =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/** Parse server-only UUID allowlist. Invalid tokens are ignored. */
export function parseTeamAgentDirectRoutePilotIds(
  envValue: string | undefined | null,
): Set<string> {
  const ids = new Set<string>();
  for (const part of String(envValue ?? "").split(/[\s,;]+/)) {
    const id = part.trim().toLowerCase();
    if (UUID_RE.test(id)) ids.add(id);
  }
  return ids;
}

/**
 * Direct-routing gate for submit-agent-inbound-lead.
 * Global true → all submitters (do not enable until memberships exist).
 * Otherwise only explicitly allowlisted submitter UUIDs.
 */
export function isTeamAgentDirectRouteActiveForSubmitter(input: {
  globalFlag: string | undefined | null;
  pilotAgentIds: string | undefined | null;
  submitterId: string | undefined | null;
}): boolean {
  if (isTeamAgentDirectRouteEnabled(input.globalFlag)) return true;
  const submitterId = String(input.submitterId ?? "").trim().toLowerCase();
  if (!UUID_RE.test(submitterId)) return false;
  return parseTeamAgentDirectRoutePilotIds(input.pilotAgentIds).has(
    submitterId,
  );
}

/** Notification copy for installer — no customer PII in payload. */
export function buildTeamLeadInstallerNotifyCopy(input: {
  submitterName: string | null;
}): { title: string; message: string } {
  const who = input.submitterName?.trim() || "A team agent";
  return {
    title: "New Team Lead",
    message: `${who} has submitted a new customer lead assigned to you. Tap to view details.`,
  };
}
