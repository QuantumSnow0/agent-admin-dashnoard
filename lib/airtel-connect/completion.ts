import type { SupabaseClient } from "@supabase/supabase-js";
import { isAirtelConnectEligible } from "@/lib/airtel-connect/extension-client";
import { toAirtelConnectMsisdn } from "@/lib/airtel-connect/msisdn";
import { notifyAgentAirtelConnectOpened } from "@/lib/notifications/notify-airtel-connect-opened";

/*
 * Records an Airtel Connect registration that the extension confirmed
 * (Airtel's save request + "User saved successfully", or a confirmed Assign
 * role for the existing user with the same MSISDN).
 *
 * agents.airtel_connect_opened is the existing source of truth. It is set by a
 * conditional update (only while still false), so retries, a second dashboard
 * tab or a repeated event can never mark it twice or notify twice.
 */

export const AIRTEL_CONNECT_COMPLETION_OUTCOMES = ["completed", "completed_existing_user"] as const;
export type AirtelConnectCompletionOutcome = (typeof AIRTEL_CONNECT_COMPLETION_OUTCOMES)[number];

export type AirtelConnectCompletionInput = {
  completionId: string;
  requestId: string;
  agentId: string;
  msisdn: string;
  outcome: AirtelConnectCompletionOutcome;
  airtelHttpStatus: number | null;
};

export type AirtelConnectCompletionResult = {
  status: "recorded" | "already_completed";
  agentId: string;
  agentName: string | null;
  outcome: AirtelConnectCompletionOutcome;
  notified: boolean;
  notifyError?: string;
  openedAt: string | null;
};

export class CompletionError extends Error {
  constructor(
    message: string,
    readonly status: number,
    readonly code: string,
  ) {
    super(message);
  }
}

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const REQUEST_ID = /^[A-Za-z0-9-]{8,64}$/;
const COMPLETION_ID = /^save-[a-z0-9-]{1,40}$/;
const MSISDN = /^[17]\d{8}$/;

export function parseCompletionInput(body: unknown): AirtelConnectCompletionInput {
  const b = (body && typeof body === "object" ? body : {}) as Record<string, unknown>;
  const evidence = (b.evidence && typeof b.evidence === "object" ? b.evidence : {}) as Record<string, unknown>;
  const bad = (field: string) => new CompletionError(`Invalid ${field}`, 400, "INVALID_INPUT");

  if (typeof b.completionId !== "string" || !COMPLETION_ID.test(b.completionId)) throw bad("completionId");
  if (typeof b.requestId !== "string" || !REQUEST_ID.test(b.requestId)) throw bad("requestId");
  if (typeof b.agentId !== "string" || !UUID.test(b.agentId)) throw bad("agentId");
  if (typeof b.msisdn !== "string" || !MSISDN.test(b.msisdn)) throw bad("msisdn");
  if (!AIRTEL_CONNECT_COMPLETION_OUTCOMES.includes(b.outcome as AirtelConnectCompletionOutcome)) throw bad("outcome");

  const status = b.outcome === "completed" ? evidence.createStatus : evidence.assignRoleStatus;
  return {
    completionId: b.completionId,
    requestId: b.requestId,
    agentId: b.agentId,
    msisdn: b.msisdn,
    outcome: b.outcome as AirtelConnectCompletionOutcome,
    airtelHttpStatus: typeof status === "number" ? status : null,
  };
}

type Deps = {
  notify?: typeof notifyAgentAirtelConnectOpened;
  now?: () => Date;
};

export async function recordAirtelConnectCompletion(
  service: SupabaseClient,
  input: AirtelConnectCompletionInput,
  deps: Deps = {},
): Promise<AirtelConnectCompletionResult> {
  const notify = deps.notify ?? notifyAgentAirtelConnectOpened;
  const now = deps.now ?? (() => new Date());

  const { data: agent, error: loadError } = await service
    .from("agents")
    .select("id, name, status, is_admin, is_super_admin, airtel_phone, airtel_connect_opened, airtel_connect_opened_at")
    .eq("id", input.agentId)
    .maybeSingle();
  if (loadError) throw new CompletionError("Could not load the agent.", 500, "LOAD_FAILED");
  if (!agent) throw new CompletionError("Agent not found.", 404, "AGENT_NOT_FOUND");

  if (!isAirtelConnectEligible(agent)) {
    throw new CompletionError("This account is not eligible for Airtel Connect registration.", 409, "NOT_ELIGIBLE");
  }
  const expected = toAirtelConnectMsisdn(agent.airtel_phone);
  if (!expected.ok || expected.msisdn !== input.msisdn) {
    throw new CompletionError(
      "The registered MSISDN does not match this agent's Airtel number. WAM was not updated.",
      409,
      "MSISDN_MISMATCH",
    );
  }

  const base = { agentId: agent.id as string, agentName: (agent.name as string | null) ?? null, outcome: input.outcome };
  if (agent.airtel_connect_opened === true) {
    return { ...base, status: "already_completed", notified: false, openedAt: agent.airtel_connect_opened_at ?? null };
  }

  const { data: updated, error: updateError } = await service
    .from("agents")
    .update({ airtel_connect_opened: true, airtel_connect_opened_at: now().toISOString() })
    .eq("id", agent.id)
    .eq("airtel_connect_opened", false)
    .select("id, airtel_connect_opened_at")
    .maybeSingle();
  if (updateError) throw new CompletionError("Could not update the agent.", 500, "UPDATE_FAILED");
  if (!updated) {
    // Another request flipped the flag first; it owns the notification.
    return { ...base, status: "already_completed", notified: false, openedAt: null };
  }

  const sent = await notify(service, agent.id, agent.name, {
    completionSource: "airtel_connect_assistant",
    registrationOutcome: input.outcome,
    requestId: input.requestId,
    completionId: input.completionId,
    airtelHttpStatus: input.airtelHttpStatus,
  });
  return {
    ...base,
    status: "recorded",
    notified: sent.notified,
    ...(sent.error ? { notifyError: sent.error } : {}),
    openedAt: updated.airtel_connect_opened_at ?? null,
  };
}
