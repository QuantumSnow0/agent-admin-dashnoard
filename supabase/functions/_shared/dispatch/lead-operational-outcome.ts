/**
 * Team/installer operational outcomes for lead-outcome.
 * Follow Up and Unsuccessful must never unassign or call dispatchLead.
 */

export const FOLLOW_UP_REASON_IDS = [
  "no_answer",
  "call_back_later",
  "customer_busy",
  "visit_needed",
  "other",
] as const;

export const UNSUCCESSFUL_REASON_IDS = [
  "not_interested",
  "wrong_number",
  "outside_coverage",
  "installation_failed",
  "other",
] as const;

export const FOLLOW_UP_REASON_LABELS: Record<
  (typeof FOLLOW_UP_REASON_IDS)[number],
  string
> = {
  no_answer: "No Answer",
  call_back_later: "Call Back Later",
  customer_busy: "Customer Busy",
  visit_needed: "Site Visit Needed",
  other: "Other",
};

export const UNSUCCESSFUL_REASON_LABELS: Record<
  (typeof UNSUCCESSFUL_REASON_IDS)[number],
  string
> = {
  not_interested: "Customer Denied / Not Interested",
  wrong_number: "Wrong Number",
  outside_coverage: "Outside Coverage",
  installation_failed: "Installation Failed",
  other: "Other",
};

const BLOCKED_FOLLOW_UP_STATUSES = new Set([
  "installed",
  "pending_install",
  "approved",
  "denied",
  "cancelled",
  "lost",
  "expired",
  "duplicate",
  "rejected",
]);

/** Installer actions that must not run on a team-direct Unsuccessful lead. */
export const TEAM_UNSUCCESSFUL_BLOCKED_ACTIONS = new Set([
  "defer",
  "release",
  "declined",
  "unreachable",
  "kyc_failed",
  "kyc_started",
  "call_started",
  "kyc_completed",
  "installed",
  "follow_up",
]);

export const ATTRIBUTION_FIELDS = [
  "attributed_agent_id",
  "submitted_by_agent_id",
  "responsible_installer_id",
] as const;

export type OperationalLeadSnapshot = {
  assignedAgentId: string | null;
  attributedAgentId: string | null;
  submittedByAgentId: string | null;
  responsibleInstallerId: string | null;
  status: string;
  callbackAt: string | null;
  source?: string | null;
  metadata: Record<string, unknown>;
};

export type OperationalPatch = {
  status: string;
  callbackAt: string | null;
  metadata: Record<string, unknown>;
  idempotent: boolean;
  notify: boolean;
  outcomeKey: string | null;
};

export type GuardResult =
  | { ok: true }
  | { ok: false; error: string; status: number; dispatch: false };

function asRecord(value: unknown): Record<string, unknown> | null {
  return value && typeof value === "object"
    ? (value as Record<string, unknown>)
    : null;
}

export function isLeadOperationalOutcomesEnabled(
  rawFlag: string | null | undefined,
): boolean {
  return String(rawFlag ?? "").trim().toLowerCase() === "true";
}

const INSTALLER_UUID_RE =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/**
 * Fail-closed allowlist. Invalid tokens (`*`, `all`, `true`, junk) are ignored.
 * An empty result never enables every installer.
 */
export function parseOperationalOutcomePilotInstallerIds(
  raw: string | null | undefined,
): string[] {
  const tokens = String(raw ?? "")
    .split(/[\s,;]+/)
    .map((token) => token.trim().toLowerCase())
    .filter(Boolean);
  const ids: string[] = [];
  for (const token of tokens) {
    if (INSTALLER_UUID_RE.test(token) && !ids.includes(token)) ids.push(token);
  }
  return ids;
}

export type OperationalOutcomeAccess =
  | { allowed: true }
  | { allowed: false; status: 403 | 503; error: string };

/**
 * Global true → every current assignee (assignment still checked separately).
 * Global false + empty/malformed allowlist → 503 (feature unavailable).
 * Global false + valid allowlist → 403 unless the actor UUID is listed.
 */
export function operationalOutcomesAccess(input: {
  actorId: string;
  globalEnabled: boolean;
  pilotInstallerIdsRaw?: string | null;
}): OperationalOutcomeAccess {
  if (input.globalEnabled) return { allowed: true };
  const allow = parseOperationalOutcomePilotInstallerIds(
    input.pilotInstallerIdsRaw,
  );
  if (!allow.length) {
    return {
      allowed: false,
      status: 503,
      error: "Follow Up and Unsuccessful are not enabled yet",
    };
  }
  const actor = input.actorId.trim().toLowerCase();
  if (!INSTALLER_UUID_RE.test(actor) || !allow.includes(actor)) {
    return {
      allowed: false,
      status: 403,
      error: "Follow Up and Unsuccessful are not enabled for this installer",
    };
  }
  return { allowed: true };
}

export function operationalOutcomesAllowedForActor(input: {
  actorId: string;
  globalEnabled: boolean;
  pilotInstallerIdsRaw?: string | null;
}): boolean {
  return operationalOutcomesAccess(input).allowed;
}

export function isTeamDirectLead(
  lead: Pick<
    OperationalLeadSnapshot,
    | "metadata"
    | "attributedAgentId"
    | "submittedByAgentId"
    | "responsibleInstallerId"
    | "source"
  >,
): boolean {
  const routing = asRecord(lead.metadata.teamRouting);
  if (routing && String(routing.mode ?? "").trim() === "direct_assign") {
    return true;
  }
  const attributed =
    (lead.attributedAgentId || lead.submittedByAgentId || "").trim() || null;
  const responsible = (lead.responsibleInstallerId || "").trim() || null;
  if (!attributed || !responsible || attributed === responsible) return false;
  return String(lead.source ?? "") === "agent_own";
}

export function hasActiveFollowUp(
  metadata: Record<string, unknown>,
): boolean {
  const row = asRecord(metadata.operationalFollowUp);
  if (!row) return false;
  if (typeof row.clearedAt === "string" && row.clearedAt.trim()) return false;
  return typeof row.at === "string" && !!row.at.trim();
}

export function hasUnsuccessfulOutcome(
  metadata: Record<string, unknown>,
): boolean {
  const row = asRecord(metadata.operationalUnsuccessful);
  return !!(row && typeof row.at === "string" && row.at.trim());
}

export function mutationCommitted(updated: unknown): boolean {
  return Array.isArray(updated) && updated.length > 0;
}

export function patchWritesAttribution(
  patch: Record<string, unknown>,
): boolean {
  return ATTRIBUTION_FIELDS.some((field) =>
    Object.prototype.hasOwnProperty.call(patch, field),
  );
}

export function operationalNotificationKey(
  action: "follow_up" | "unsuccessful" | "kyc_completed" | "installed",
  stableAt: string,
): string {
  return `${action}:${stableAt}`;
}

export type OriginatorNotifyKind =
  | "contacted"
  | "follow_up"
  | "unsuccessful"
  | "installed";

/**
 * Immutable originator: attributed_agent_id, else submitted_by_agent_id.
 * Never the acting installer when those IDs are the same person.
 */
export function originatingAgentRecipient(input: {
  attributedAgentId?: string | null;
  submittedByAgentId?: string | null;
  actorId: string;
}): string | null {
  const attributed = String(input.attributedAgentId ?? "").trim();
  const submitted = String(input.submittedByAgentId ?? "").trim();
  const origin = attributed || submitted;
  const actor = String(input.actorId ?? "").trim();
  if (!origin || !actor || origin === actor) return null;
  return origin;
}

export function operationalOriginatorNotificationCopy(
  kind: OriginatorNotifyKind,
  opts?: { reasonId?: string | null; reasonLabel?: string | null },
): { title: string; message: string } {
  const reasonId = String(opts?.reasonId ?? "").trim();
  const catalog =
    reasonId && reasonId !== "other"
      ? String(opts?.reasonLabel ?? "").trim() || null
      : null;
  if (kind === "contacted") {
    return {
      title: "Customer contacted",
      message: "Your customer has been contacted.",
    };
  }
  if (kind === "follow_up") {
    return {
      title: "Follow-up needed",
      message: catalog
        ? `Your customer needs follow-up (${catalog}).`
        : "Your customer needs follow-up.",
    };
  }
  if (kind === "unsuccessful") {
    return {
      title: "Could not install",
      message: catalog
        ? `Installation could not proceed (${catalog}).`
        : "Installation could not proceed.",
    };
  }
  return {
    title: "Installation complete",
    message:
      "Installation marked complete. Payment is confirmed separately.",
  };
}

export type OperationalStatusNotificationRow = {
  agent_id: string;
  related_id: string;
  title: string;
  message: string;
  type: "LEAD_SUBMITTED_STATUS";
  is_read: false;
  metadata: {
    leadId: string;
    kind: "operational_status";
    outcomeKey: string;
    statusKind: OriginatorNotifyKind;
    reasonId?: string;
    reasonLabel?: string;
    hasCustomNote?: boolean;
  };
};

export function isAirtelInstallerNotifyProduct(
  product?: string | null,
): boolean {
  return String(product ?? "").trim().toLowerCase() === "airtel";
}

export function buildOperationalStatusNotification(input: {
  actorId: string;
  attributedAgentId?: string | null;
  submittedByAgentId?: string | null;
  leadId: string;
  product?: string | null;
  kind: OriginatorNotifyKind;
  outcomeKey: string | null;
  shouldNotify: boolean;
  reasonId?: string | null;
  reasonLabel?: string | null;
  hasCustomNote?: boolean;
}): OperationalStatusNotificationRow | null {
  if (!isAirtelInstallerNotifyProduct(input.product)) return null;
  if (!input.shouldNotify || !input.outcomeKey?.trim()) return null;
  const agentId = originatingAgentRecipient({
    attributedAgentId: input.attributedAgentId,
    submittedByAgentId: input.submittedByAgentId,
    actorId: input.actorId,
  });
  if (!agentId) return null;
  const reasonId = String(input.reasonId ?? "").trim();
  const reasonLabel = String(input.reasonLabel ?? "").trim();
  const catalogLabel =
    reasonId && reasonId !== "other" ? reasonLabel || null : null;
  const copy = operationalOriginatorNotificationCopy(input.kind, {
    reasonId,
    reasonLabel: catalogLabel,
  });
  return {
    agent_id: agentId,
    related_id: input.leadId,
    title: copy.title,
    message: copy.message,
    type: "LEAD_SUBMITTED_STATUS",
    is_read: false,
    metadata: {
      leadId: input.leadId,
      kind: "operational_status",
      outcomeKey: input.outcomeKey.trim(),
      statusKind: input.kind,
      ...(reasonId ? { reasonId } : {}),
      ...(catalogLabel ? { reasonLabel: catalogLabel } : {}),
      ...(input.hasCustomNote ? { hasCustomNote: true } : {}),
    },
  };
}

export function guardInstallerLeadAction(input: {
  action: string;
  actorId: string;
  lead: OperationalLeadSnapshot;
  operationalOutcomesEnabled?: boolean;
  pilotInstallerIdsRaw?: string | null;
}): GuardResult {
  if (input.lead.assignedAgentId !== input.actorId) {
    return { ok: false, error: "Not your lead", status: 403, dispatch: false };
  }

  if (input.action === "follow_up" || input.action === "unsuccessful") {
    const access = operationalOutcomesAccess({
      actorId: input.actorId,
      globalEnabled: input.operationalOutcomesEnabled === true,
      pilotInstallerIdsRaw: input.pilotInstallerIdsRaw,
    });
    if (!access.allowed) {
      return {
        ok: false,
        error: access.error,
        status: access.status,
        dispatch: false,
      };
    }
  }

  const unsuccessful = hasUnsuccessfulOutcome(input.lead.metadata);
  if (!unsuccessful) return { ok: true };

  if (input.action === "unsuccessful") return { ok: true };

  if (
    input.action === "kyc_completed" ||
    input.action === "installed" ||
    input.action === "follow_up"
  ) {
    return {
      ok: false,
      error:
        "Unsuccessful leads cannot be reopened by the installer. Ask WAM Admin.",
      status: 409,
      dispatch: false,
    };
  }

  if (
    isTeamDirectLead(input.lead) &&
    TEAM_UNSUCCESSFUL_BLOCKED_ACTIONS.has(input.action)
  ) {
    return {
      ok: false,
      error:
        "Unsuccessful team leads cannot be released or reopened by the installer. Ask WAM Admin.",
      status: 409,
      dispatch: false,
    };
  }

  return { ok: true };
}

function clearFollowUp(
  metadata: Record<string, unknown>,
  at: string,
  byAgentId: string,
  reason: string,
): Record<string, unknown> {
  const prev = asRecord(metadata.operationalFollowUp);
  if (!prev || (typeof prev.clearedAt === "string" && prev.clearedAt.trim())) {
    return metadata;
  }
  return {
    ...metadata,
    operationalFollowUp: {
      ...prev,
      clearedAt: at,
      clearedBy: byAgentId,
      clearedReason: reason,
    },
  };
}

export function applyFollowUpOutcome(input: {
  lead: OperationalLeadSnapshot;
  actorId: string;
  reasonId: string;
  notes: string;
  callbackAt: string | null;
  now: string;
  operationalOutcomesEnabled?: boolean;
  pilotInstallerIdsRaw?: string | null;
}): { ok: true; patch: OperationalPatch } | { ok: false; error: string; status: number; dispatch: false } {
  const guard = guardInstallerLeadAction({
    action: "follow_up",
    actorId: input.actorId,
    lead: input.lead,
    operationalOutcomesEnabled: input.operationalOutcomesEnabled ?? true,
    pilotInstallerIdsRaw: input.pilotInstallerIdsRaw,
  });
  if (!guard.ok) return guard;
  if (BLOCKED_FOLLOW_UP_STATUSES.has(input.lead.status)) {
    return {
      ok: false,
      error: "This lead can no longer be set to Follow Up",
      status: 409,
      dispatch: false,
    };
  }
  if (!(FOLLOW_UP_REASON_IDS as readonly string[]).includes(input.reasonId)) {
    return { ok: false, error: "Choose a valid follow-up reason", status: 400, dispatch: false };
  }
  if (input.reasonId === "other" && input.notes.trim().length < 3) {
    return { ok: false, error: "Add a note for Other", status: 400, dispatch: false };
  }

  const reasonLabel =
    FOLLOW_UP_REASON_LABELS[input.reasonId as keyof typeof FOLLOW_UP_REASON_LABELS];
  const prev = asRecord(input.lead.metadata.operationalFollowUp);
  const same =
    prev &&
    !prev.clearedAt &&
    prev.reasonId === input.reasonId &&
    (prev.callbackAt ?? null) === input.callbackAt &&
    (typeof prev.notes === "string" ? prev.notes : "") === input.notes.trim();
  const at = same && typeof prev?.at === "string" ? prev.at : input.now;

  const metadata = { ...input.lead.metadata };
  metadata.operationalFollowUp = {
    reasonId: input.reasonId,
    reasonLabel,
    callbackAt: input.callbackAt,
    notes: input.notes.trim() || null,
    at,
    byAgentId: input.actorId,
  };

  return {
    ok: true,
    patch: {
      status: input.lead.status,
      callbackAt: input.callbackAt,
      metadata,
      idempotent: !!same,
      notify: !same,
      outcomeKey: operationalNotificationKey("follow_up", at),
    },
  };
}

export function applyUnsuccessfulOutcome(input: {
  lead: OperationalLeadSnapshot;
  actorId: string;
  reasonId: string;
  notes: string;
  now: string;
  operationalOutcomesEnabled?: boolean;
  pilotInstallerIdsRaw?: string | null;
}): { ok: true; patch: OperationalPatch } | { ok: false; error: string; status: number; dispatch: false } {
  const guard = guardInstallerLeadAction({
    action: "unsuccessful",
    actorId: input.actorId,
    lead: input.lead,
    operationalOutcomesEnabled: input.operationalOutcomesEnabled ?? true,
    pilotInstallerIdsRaw: input.pilotInstallerIdsRaw,
  });
  if (!guard.ok) return guard;
  if (
    input.lead.status === "installed" ||
    input.lead.status === "pending_install" ||
    input.lead.status === "approved"
  ) {
    return {
      ok: false,
      error: "An installed lead cannot be marked unsuccessful here",
      status: 409,
      dispatch: false,
    };
  }
  if (!(UNSUCCESSFUL_REASON_IDS as readonly string[]).includes(input.reasonId)) {
    return { ok: false, error: "Choose a valid unsuccessful reason", status: 400, dispatch: false };
  }
  if (input.reasonId === "other" && input.notes.trim().length < 3) {
    return { ok: false, error: "Add a note for Other", status: 400, dispatch: false };
  }

  const reasonLabel =
    UNSUCCESSFUL_REASON_LABELS[
      input.reasonId as keyof typeof UNSUCCESSFUL_REASON_LABELS
    ];
  const prev = asRecord(input.lead.metadata.operationalUnsuccessful);
  const same =
    prev &&
    prev.reasonId === input.reasonId &&
    (typeof prev.notes === "string" ? prev.notes : "") === input.notes.trim();
  const at = same && typeof prev?.at === "string" ? prev.at : input.now;

  const metadata = clearFollowUp(
    {
      ...input.lead.metadata,
      operationalUnsuccessful: {
        reasonId: input.reasonId,
        reasonLabel,
        notes: input.notes.trim() || null,
        at,
        byAgentId: input.actorId,
      },
    },
    input.now,
    input.actorId,
    "unsuccessful",
  );

  return {
    ok: true,
    patch: {
      status: input.lead.status,
      callbackAt: input.lead.callbackAt,
      metadata,
      idempotent: !!same,
      notify: !same,
      outcomeKey: operationalNotificationKey("unsuccessful", at),
    },
  };
}

export function applyContactedClearsFollowUp(input: {
  lead: OperationalLeadSnapshot;
  actorId: string;
  now: string;
}): { ok: true; metadata: Record<string, unknown>; notify: boolean; outcomeKey: string | null } | { ok: false; error: string; status: number; dispatch: false } {
  const guard = guardInstallerLeadAction({
    action: "kyc_completed",
    actorId: input.actorId,
    lead: input.lead,
  });
  if (!guard.ok) return guard;
  const followActive = hasActiveFollowUp(input.lead.metadata);
  const alreadyContacted = String(input.lead.status) === "kyc_completed";
  const metadata = {
    ...clearFollowUp(input.lead.metadata, input.now, input.actorId, "contacted"),
    contactedAt: alreadyContacted
      ? input.lead.metadata.contactedAt ?? input.now
      : input.now,
    contactedBy: input.actorId,
  };
  const stableAt =
    typeof input.lead.metadata.contactedAt === "string" &&
    input.lead.metadata.contactedAt.trim()
      ? String(input.lead.metadata.contactedAt)
      : input.now;
  return {
    ok: true,
    metadata,
    notify: !alreadyContacted || followActive,
    outcomeKey: operationalNotificationKey("kyc_completed", stableAt),
  };
}

/**
 * Single-writer apply used by tests to model SELECT FOR UPDATE.
 * Competing actions see the committed row, never a stale snapshot.
 */
export function applySerializedOutcome(
  row: OperationalLeadSnapshot,
  input:
    | {
        kind: "follow_up";
        actorId: string;
        reasonId: string;
        notes: string;
        callbackAt: string | null;
        now: string;
        enabled?: boolean;
      }
    | {
        kind: "unsuccessful";
        actorId: string;
        reasonId: string;
        notes: string;
        now: string;
        enabled?: boolean;
      }
    | { kind: "reassign"; assignedAgentId: string },
): {
  row: OperationalLeadSnapshot;
  committed: boolean;
  notify: boolean;
  outcomeKey: string | null;
  error?: string;
  status?: number;
  dispatch: boolean;
} {
  if (input.kind === "reassign") {
    return {
      row: { ...row, assignedAgentId: input.assignedAgentId },
      committed: true,
      notify: false,
      outcomeKey: null,
      dispatch: false,
    };
  }
  const applied =
    input.kind === "follow_up"
      ? applyFollowUpOutcome({
          lead: row,
          actorId: input.actorId,
          reasonId: input.reasonId,
          notes: input.notes,
          callbackAt: input.callbackAt,
          now: input.now,
          operationalOutcomesEnabled: input.enabled,
        })
      : applyUnsuccessfulOutcome({
          lead: row,
          actorId: input.actorId,
          reasonId: input.reasonId,
          notes: input.notes,
          now: input.now,
          operationalOutcomesEnabled: input.enabled,
        });
  if (!applied.ok) {
    return {
      row,
      committed: false,
      notify: false,
      outcomeKey: null,
      error: applied.error,
      status: applied.status,
      dispatch: false,
    };
  }
  return {
    row: {
      ...row,
      callbackAt: applied.patch.callbackAt,
      metadata: applied.patch.metadata,
    },
    committed: true,
    notify: applied.patch.notify,
    outcomeKey: applied.patch.outcomeKey,
    dispatch: false,
  };
}
