export type WorkRoleDirectoryRow = {
  status?: string | null;
  is_installer?: boolean | null;
  is_admin?: boolean | null;
  is_super_admin?: boolean | null;
  requested_is_installer?: boolean | null;
  pending_role_change_is_installer?: boolean | null;
  work_role_onboarding_at?: string | null;
  work_role_confirmed_at?: string | null;
  work_role_confirmation_source?: string | null;
};

export function isPrivilegedWorkRoleAccount(
  row: WorkRoleDirectoryRow | null | undefined,
): boolean {
  return Boolean(row?.is_admin || row?.is_super_admin);
}

export function hasOfficialWorkRole(row: WorkRoleDirectoryRow): boolean {
  return Boolean(row.work_role_confirmed_at);
}

export function requestedRoleLabel(
  requested: boolean | null | undefined,
): "Installer" | "Agent" | "Not provided" {
  if (typeof requested !== "boolean") return "Not provided";
  return requested ? "Installer" : "Agent";
}

export function approvedRoleLabel(
  isInstaller: boolean | null | undefined,
): "Installer" | "Agent" {
  return isInstaller === false ? "Agent" : "Installer";
}

export function pendingRequestedRole(
  row: WorkRoleDirectoryRow,
): boolean | null {
  if (typeof row.pending_role_change_is_installer === "boolean") {
    return row.pending_role_change_is_installer;
  }
  if (!hasOfficialWorkRole(row) && typeof row.requested_is_installer === "boolean") {
    return row.requested_is_installer;
  }
  return null;
}

export function hasPendingRoleRequest(row: WorkRoleDirectoryRow): boolean {
  if (isPrivilegedWorkRoleAccount(row)) return false;
  return pendingRequestedRole(row) != null;
}

export function isAwaitingRoleSelection(row: WorkRoleDirectoryRow): boolean {
  if (isPrivilegedWorkRoleAccount(row)) return false;
  if (hasOfficialWorkRole(row)) return false;
  return !hasPendingRoleRequest(row);
}

export function isAwaitingRoleApproval(row: WorkRoleDirectoryRow): boolean {
  return hasPendingRoleRequest(row);
}

export function isApprovedInstallerCountRow(row: WorkRoleDirectoryRow): boolean {
  return (
    !isPrivilegedWorkRoleAccount(row) &&
    hasOfficialWorkRole(row) &&
    row.is_installer === true
  );
}

export function isApprovedAgentCountRow(row: WorkRoleDirectoryRow): boolean {
  return (
    !isPrivilegedWorkRoleAccount(row) &&
    hasOfficialWorkRole(row) &&
    row.is_installer === false
  );
}

export function isNewAccountRegistration(row: { status: string }): boolean {
  return row.status === "pending";
}

export function isPendingRoleChangeRequest(row: WorkRoleDirectoryRow & {
  status: string;
}): boolean {
  if (row.status === "pending") return false;
  return hasPendingRoleRequest(row);
}

export function directoryRoleDisplay(row: WorkRoleDirectoryRow): {
  primary: string;
  secondary?: string;
} {
  if (isPrivilegedWorkRoleAccount(row)) {
    return { primary: "Admin" };
  }
  const pending = pendingRequestedRole(row);
  if (hasOfficialWorkRole(row)) {
    const official = row.is_installer === false ? "Agent — Approved" : "Installer — Approved";
    if (pending != null && pending !== row.is_installer) {
      return {
        primary: official,
        secondary: `Requested: ${pending ? "Installer" : "Agent"}`,
      };
    }
    return { primary: official };
  }
  if (pending != null) {
    return {
      primary: "Awaiting Role Approval",
      secondary: `Requested: ${pending ? "Installer" : "Agent"}`,
    };
  }
  return { primary: "Awaiting Role Selection" };
}

export function matchesApprovedRoleFilter(
  row: WorkRoleDirectoryRow,
  filter: string,
): boolean {
  if (!filter || filter === "all") return true;
  if (filter === "installer") return isApprovedInstallerCountRow(row);
  if (filter === "agent" || filter === "non_installer") {
    return isApprovedAgentCountRow(row);
  }
  if (filter === "awaiting_selection") return isAwaitingRoleSelection(row);
  if (filter === "awaiting_approval") return isAwaitingRoleApproval(row);
  return true;
}

export function summarizeWorkRoleCounts(rows: WorkRoleDirectoryRow[]): {
  installers: number;
  agents: number;
  awaitingSelection: number;
  awaitingApproval: number;
} {
  return rows.reduce(
    (acc, row) => {
      if (isApprovedInstallerCountRow(row)) acc.installers += 1;
      if (isApprovedAgentCountRow(row)) acc.agents += 1;
      if (isAwaitingRoleSelection(row)) acc.awaitingSelection += 1;
      if (isAwaitingRoleApproval(row)) acc.awaitingApproval += 1;
      return acc;
    },
    { installers: 0, agents: 0, awaitingSelection: 0, awaitingApproval: 0 },
  );
}
