import type {
  AirtelConnectRegistrationPayload,
  PayloadIssue,
} from "@/lib/airtel-connect/registration-payload";
import { isPrivilegedWorkRoleAccount } from "@/lib/user-directory";

/*
 * Dashboard side of the WAM Airtel Connect Assistant bridge (see the extension's
 * src/dashboard/bridge-core.js). Shared by the agent profile button and the
 * Users list Actions menu so both start registration the same way.
 */

export const AIRTEL_CONNECT_PAGE_SOURCE = "wam-dashboard";
export const AIRTEL_CONNECT_EXTENSION_SOURCE = "wam-airtel-connect-extension";

export const EXTENSION_NOT_DETECTED_MESSAGE =
  "The WAM Airtel Connect Assistant extension was not detected. Install it, or reload it in chrome://extensions, then refresh this page.";
export const EXTENSION_NO_RESPONSE_MESSAGE =
  "The extension did not respond. Reload it in chrome://extensions, refresh this page and try again.";

const DETECT_TIMEOUT_MS = 1500;
const ACK_TIMEOUT_MS = 8000;

export type ExtensionMessage = {
  source?: string;
  type?: string;
  requestId?: string;
  ok?: boolean;
  error?: string;
  code?: string;
  version?: string;
  completions?: unknown[];
};

/** The parts of `window` the bridge uses; a fake can be passed in tests. */
export type BridgeWindow = {
  location: { origin: string };
  postMessage(message: unknown, targetOrigin: string): void;
  addEventListener(type: "message", listener: (event: MessageEvent) => void): void;
  removeEventListener(type: "message", listener: (event: MessageEvent) => void): void;
  setTimeout(handler: () => void, timeout: number): number;
  clearTimeout(id: number): void;
};

export type AirtelConnectEligibilityRow = {
  status?: string | null;
  is_admin?: boolean | null;
  is_super_admin?: boolean | null;
};

/** Mirrors the payload route's checks: approved, and not an admin account. */
export function isAirtelConnectEligible(row: AirtelConnectEligibilityRow): boolean {
  return row.status === "approved" && !isPrivilegedWorkRoleAccount(row);
}

function onExtensionMessage(win: BridgeWindow, handler: (data: ExtensionMessage) => void) {
  const listener = (event: MessageEvent) => {
    if (event.source !== (win as unknown) || event.origin !== win.location.origin) return;
    const data = event.data as ExtensionMessage | null;
    if (!data || data.source !== AIRTEL_CONNECT_EXTENSION_SOURCE) return;
    handler(data);
  };
  win.addEventListener("message", listener);
  return () => win.removeEventListener("message", listener);
}

/** Pings the extension and reports its version whenever it announces itself. Returns a cleanup. */
export function watchExtension(win: BridgeWindow, onReady: (version: string) => void): () => void {
  const stop = onExtensionMessage(win, (data) => {
    if (data.type === "WAM_AC_READY") onReady(data.version ?? "unknown");
  });
  win.postMessage({ source: AIRTEL_CONNECT_PAGE_SOURCE, type: "WAM_AC_PING" }, win.location.origin);
  return stop;
}

/** Resolves with the extension version, or null if it does not answer in time. */
export function detectExtension(win: BridgeWindow, timeoutMs = DETECT_TIMEOUT_MS): Promise<string | null> {
  return new Promise((resolve) => {
    let stop: () => void = () => {};
    const timer = win.setTimeout(() => {
      stop();
      resolve(null);
    }, timeoutMs);
    stop = watchExtension(win, (version) => {
      win.clearTimeout(timer);
      stop();
      resolve(version);
    });
  });
}

function waitForAck(win: BridgeWindow, requestId: string, timeoutMs: number): Promise<ExtensionMessage | null> {
  return new Promise((resolve) => {
    let stop: () => void = () => {};
    const timer = win.setTimeout(() => {
      stop();
      resolve(null);
    }, timeoutMs);
    stop = onExtensionMessage(win, (data) => {
      if (data.type !== "WAM_AC_REGISTER_ACK" || data.requestId !== requestId) return;
      win.clearTimeout(timer);
      stop();
      resolve(data);
    });
  });
}

export type RegistrationStartResult =
  | { ok: true; issues: PayloadIssue[] }
  | { ok: false; code: "NOT_DETECTED" | "PAYLOAD" | "NO_RESPONSE" | "REJECTED"; error: string };

type StartDeps = {
  win?: BridgeWindow;
  fetchImpl?: typeof fetch;
  newRequestId?: () => string;
  detectTimeoutMs?: number;
  ackTimeoutMs?: number;
};

/**
 * Builds the agent's payload on the server and hands it to the extension, which
 * opens Airtel Connect. Nothing is saved on Airtel or in WAM here.
 */
export async function startAirtelConnectRegistration(
  agentId: string,
  deps: StartDeps = {},
): Promise<RegistrationStartResult> {
  const win = deps.win ?? (window as unknown as BridgeWindow);
  const fetchImpl = deps.fetchImpl ?? fetch;
  const newRequestId = deps.newRequestId ?? (() => crypto.randomUUID());

  const version = await detectExtension(win, deps.detectTimeoutMs ?? DETECT_TIMEOUT_MS);
  if (!version) return { ok: false, code: "NOT_DETECTED", error: EXTENSION_NOT_DETECTED_MESSAGE };

  let payload: AirtelConnectRegistrationPayload;
  try {
    const res = await fetchImpl(`/api/admin/airtel-connect/payload/${agentId}`, { cache: "no-store" });
    const data = (await res.json().catch(() => ({}))) as {
      payload?: AirtelConnectRegistrationPayload;
      error?: string;
    };
    if (!res.ok || !data.payload) {
      return { ok: false, code: "PAYLOAD", error: data.error ?? "Could not prepare registration details." };
    }
    payload = data.payload;
  } catch {
    return { ok: false, code: "PAYLOAD", error: "Could not reach the WAM server. Check your connection and try again." };
  }

  const requestId = newRequestId();
  const ack = waitForAck(win, requestId, deps.ackTimeoutMs ?? ACK_TIMEOUT_MS);
  win.postMessage(
    { source: AIRTEL_CONNECT_PAGE_SOURCE, type: "WAM_AC_REGISTER", requestId, payload },
    win.location.origin,
  );
  const result = await ack;
  if (!result) return { ok: false, code: "NO_RESPONSE", error: EXTENSION_NO_RESPONSE_MESSAGE };
  if (!result.ok) return { ok: false, code: "REJECTED", error: result.error ?? "The extension rejected the request." };
  return { ok: true, issues: payload.issues };
}

/* ------------------------------------------------------------------------------
 * Completions: Airtel registrations the extension confirmed. The dashboard pulls
 * them from the extension, records each with the administrator's WAM session
 * (POST /api/admin/airtel-connect/completion) and reports the result back so
 * the extension stops offering it. The server is idempotent, so a completion
 * seen twice (two tabs, a retry) is recorded and notified once.
 * --------------------------------------------------------------------------- */

export type AirtelConnectCompletion = {
  id: string;
  requestId: string;
  agentId: string;
  agentName?: string;
  msisdn: string;
  outcome: "completed" | "completed_existing_user";
  evidence?: Record<string, unknown> | null;
};

export type CompletionSyncResult = {
  completion: AirtelConnectCompletion;
  status: "recorded" | "already_completed" | "rejected" | "error";
  detail: string;
  notified: boolean;
  /** WAM rejected the request because the administrator's session ended. */
  signedOut?: boolean;
};

function isCompletion(value: unknown): value is AirtelConnectCompletion {
  const c = value as AirtelConnectCompletion | null;
  return Boolean(
    c &&
      typeof c.id === "string" &&
      typeof c.requestId === "string" &&
      typeof c.agentId === "string" &&
      typeof c.msisdn === "string" &&
      (c.outcome === "completed" || c.outcome === "completed_existing_user"),
  );
}

async function recordCompletion(fetchImpl: typeof fetch, c: AirtelConnectCompletion): Promise<Omit<CompletionSyncResult, "completion">> {
  let res: Response;
  try {
    res = await fetchImpl("/api/admin/airtel-connect/completion", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        completionId: c.id,
        requestId: c.requestId,
        agentId: c.agentId,
        msisdn: c.msisdn,
        outcome: c.outcome,
        evidence: c.evidence ?? {},
      }),
    });
  } catch {
    return { status: "error", detail: "Could not reach the WAM server; will retry.", notified: false };
  }
  const data = (await res.json().catch(() => ({}))) as {
    result?: { status?: string; notified?: boolean; notifyError?: string };
    error?: string;
    code?: string;
  };
  if (res.ok && (data.result?.status === "recorded" || data.result?.status === "already_completed")) {
    return { status: data.result.status, detail: data.result.notifyError ?? "", notified: data.result.notified === true };
  }
  if (res.status === 401) {
    return { status: "error", detail: "Sign in to WAM to record this registration.", notified: false, signedOut: true };
  }
  // Only the completion route's own refusals (which carry a code) are final; a bare 404 means the route is not deployed yet.
  if ((res.status === 400 || res.status === 404 || res.status === 409) && typeof data.code === "string") {
    return { status: "rejected", detail: data.error ?? `Rejected (HTTP ${res.status}).`, notified: false };
  }
  return { status: "error", detail: data.error ?? `WAM error (HTTP ${res.status}); will retry.`, notified: false };
}

/**
 * Listens for completions from the extension. Call pull() to ask for queued
 * ones; stop() removes the listener.
 */
export function startCompletionSync(
  win: BridgeWindow,
  deps: { fetchImpl?: typeof fetch; onResult?: (result: CompletionSyncResult) => void } = {},
): { pull: () => void; stop: () => void } {
  const fetchImpl = deps.fetchImpl ?? ((...args: Parameters<typeof fetch>) => fetch(...args));
  const inFlight = new Set<string>();
  const settled = new Set<string>();

  const handle = async (completion: AirtelConnectCompletion) => {
    if (inFlight.has(completion.id) || settled.has(completion.id)) return;
    inFlight.add(completion.id);
    try {
      const outcome = await recordCompletion(fetchImpl, completion);
      if (outcome.status !== "error") settled.add(completion.id);
      win.postMessage(
        {
          source: AIRTEL_CONNECT_PAGE_SOURCE,
          type: "WAM_AC_COMPLETION_RESULT",
          id: completion.id,
          status: outcome.status,
          detail: outcome.detail,
          notified: outcome.notified,
        },
        win.location.origin,
      );
      deps.onResult?.({ completion, ...outcome });
    } finally {
      inFlight.delete(completion.id);
    }
  };

  const stop = onExtensionMessage(win, (data) => {
    if (data.type !== "WAM_AC_COMPLETIONS" || !Array.isArray(data.completions)) return;
    for (const c of data.completions) if (isCompletion(c)) void handle(c);
  });

  return {
    pull: () => win.postMessage({ source: AIRTEL_CONNECT_PAGE_SOURCE, type: "WAM_AC_PULL_COMPLETIONS" }, win.location.origin),
    stop,
  };
}
