export type WorkRoleApprovalAction =
  | "approve"
  | "reject"
  | "approve_role_change"
  | "reject_role_change"
  | "change_role"
  | "correct_requested_role";

export type WorkRoleApprovedCopyReason = "first" | "change";

export function shouldSendWorkRoleApprovalNotification(input: {
  action: WorkRoleApprovalAction;
  alreadyConfirmed: boolean;
  previousIsInstaller: boolean | null;
  nextIsInstaller: boolean | undefined;
}): boolean {
  if (
    input.action !== "approve" &&
    input.action !== "approve_role_change" &&
    input.action !== "change_role"
  ) {
    return false;
  }
  if (typeof input.nextIsInstaller !== "boolean") return false;
  if (
    input.alreadyConfirmed &&
    input.previousIsInstaller === input.nextIsInstaller
  ) {
    return false;
  }
  return true;
}

export function workRoleApprovedCopyReason(input: {
  action: WorkRoleApprovalAction;
  alreadyConfirmed: boolean;
  previousIsInstaller?: boolean | null;
  nextIsInstaller?: boolean;
}): WorkRoleApprovedCopyReason {
  if (input.action === "approve_role_change") return "change";
  if (input.action === "change_role" && input.alreadyConfirmed) return "change";
  if (
    input.alreadyConfirmed &&
    typeof input.nextIsInstaller === "boolean" &&
    input.previousIsInstaller !== input.nextIsInstaller
  ) {
    return "change";
  }
  return "first";
}

export function workRoleApprovedCopy(input: {
  isInstaller: boolean;
  reason: WorkRoleApprovedCopyReason;
}): { title: string; message: string } {
  const role = input.isInstaller ? "Installer" : "Agent";
  if (input.reason === "change") {
    return {
      title: `Your new ${role} role has been approved!`,
      message: `Your WAM Apps role is now ${role}. You can now access your ${role} features.`,
    };
  }
  return {
    title: `Your ${role} role has been approved!`,
    message: `Your WAM Apps account is ready. You can now access your ${role} features.`,
  };
}
