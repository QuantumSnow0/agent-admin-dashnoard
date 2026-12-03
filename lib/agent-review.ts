export type AgentReviewAction =
  | "approve"
  | "reject"
  | "approve_role_change"
  | "reject_role_change"
  | "change_role"
  | "correct_requested_role";

export type AgentReviewCurrent = {
  status: string;
  is_installer: boolean | null;
  requested_is_installer: boolean | null;
  pending_role_change_is_installer: boolean | null;
  work_role_onboarding_at?: string | null;
  work_role_confirmed_at?: string | null;
};

export type AgentReviewOptions = {
  confirmedBy?: string | null;
};

export const WORK_ROLE_PATCH_COLUMNS = [
  "requested_is_installer",
  "pending_role_change_is_installer",
  "pending_role_change_at",
  "work_role_onboarding_at",
  "work_role_confirmed_at",
  "work_role_confirmed_by",
  "work_role_confirmation_source",
] as const;

export function withoutWorkRoleColumns(
  patch: Record<string, unknown>,
): Record<string, unknown> {
  const next = { ...patch };
  for (const key of WORK_ROLE_PATCH_COLUMNS) {
    delete next[key];
  }
  return next;
}

export function isMissingColumnError(message: string | undefined): boolean {
  if (!message) return false;
  return /column|schema cache|does not exist/i.test(message);
}

export function isAgentReviewAction(
  value: unknown,
): value is AgentReviewAction {
  return (
    value === "approve" ||
    value === "reject" ||
    value === "approve_role_change" ||
    value === "reject_role_change" ||
    value === "change_role" ||
    value === "correct_requested_role"
  );
}

function markOfficialRole(
  patch: Record<string, unknown>,
  nextInstaller: boolean,
  source: "admin_approved" | "admin_assigned",
  now: string,
  confirmedBy?: string | null,
  onboardingAt?: string | null,
) {
  patch.is_installer = nextInstaller;
  patch.requested_is_installer = nextInstaller;
  patch.pending_role_change_is_installer = null;
  patch.pending_role_change_at = null;
  patch.work_role_onboarding_at = onboardingAt ?? now;
  patch.work_role_confirmed_at = now;
  patch.work_role_confirmed_by = confirmedBy ?? null;
  patch.work_role_confirmation_source = source;
}

export function buildAgentReviewPatch(
  current: AgentReviewCurrent,
  action: AgentReviewAction,
  isInstaller?: boolean,
  options: AgentReviewOptions = {},
): { error: string } | { patch: Record<string, unknown> } {
  const now = new Date().toISOString();
  const patch: Record<string, unknown> = { updated_at: now };

  if (action === "reject") {
    patch.status = "rejected";
    return { patch };
  }

  if (action === "correct_requested_role") {
    if (typeof isInstaller !== "boolean") {
      return { error: "is_installer is required" };
    }
    patch.requested_is_installer = isInstaller;
    patch.pending_role_change_is_installer = isInstaller;
    patch.pending_role_change_at = now;
    return { patch };
  }

  if (action === "approve") {
    const nextInstaller =
      typeof isInstaller === "boolean"
        ? isInstaller
        : typeof current.requested_is_installer === "boolean"
          ? current.requested_is_installer
          : current.is_installer !== false;
    patch.status = "approved";
    patch.lead_dispatch_scope = "none";
    markOfficialRole(
      patch,
      nextInstaller,
      "admin_approved",
      now,
      options.confirmedBy,
      current.work_role_onboarding_at,
    );
    return { patch };
  }

  if (action === "approve_role_change") {
    const nextInstaller =
      typeof isInstaller === "boolean"
        ? isInstaller
        : typeof current.pending_role_change_is_installer === "boolean"
          ? current.pending_role_change_is_installer
          : current.requested_is_installer;
    if (typeof nextInstaller !== "boolean") {
      return { error: "No role change to approve" };
    }
    markOfficialRole(
      patch,
      nextInstaller,
      "admin_approved",
      now,
      options.confirmedBy,
      current.work_role_onboarding_at,
    );
    return { patch };
  }

  if (action === "change_role") {
    if (typeof isInstaller !== "boolean") {
      return { error: "is_installer is required" };
    }
    markOfficialRole(
      patch,
      isInstaller,
      "admin_assigned",
      now,
      options.confirmedBy,
      current.work_role_onboarding_at,
    );
    return { patch };
  }

  patch.pending_role_change_is_installer = null;
  patch.pending_role_change_at = null;
  if (!current.work_role_confirmed_at) {
    patch.requested_is_installer = null;
    patch.work_role_onboarding_at = null;
  }
  return { patch };
}
