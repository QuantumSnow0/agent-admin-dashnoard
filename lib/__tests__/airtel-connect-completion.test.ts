import assert from "node:assert/strict";
import { describe, it } from "node:test";
import type { SupabaseClient } from "@supabase/supabase-js";
import {
  CompletionError,
  parseCompletionInput,
  recordAirtelConnectCompletion,
  type AirtelConnectCompletionInput,
} from "../airtel-connect/completion";
import {
  AIRTEL_CONNECT_EXTENSION_SOURCE,
  AIRTEL_CONNECT_PAGE_SOURCE,
  startCompletionSync,
  type BridgeWindow,
  type CompletionSyncResult,
} from "../airtel-connect/extension-client";

const AGENT_ID = "5b1c7e0a-1111-4222-8333-944455556666";
const REQUEST_ID = "9f0c2d4e-aaaa-4bbb-8ccc-dddddddddddd";
const ORIGIN = "https://wam-agents.vercel.app";

type AgentRow = {
  id: string;
  name: string | null;
  status: string;
  is_admin: boolean;
  is_super_admin: boolean;
  airtel_phone: string | null;
  airtel_connect_opened: boolean;
  airtel_connect_opened_at: string | null;
};

const agent = (over: Partial<AgentRow> = {}): AgentRow => ({
  id: AGENT_ID,
  name: "Jane Doe",
  status: "approved",
  is_admin: false,
  is_super_admin: false,
  airtel_phone: "0794478396",
  airtel_connect_opened: false,
  airtel_connect_opened_at: null,
  ...over,
});

/**
 * Minimal agents table: select(...).eq("id").maybeSingle() and the conditional
 * update(...).eq("id").eq("airtel_connect_opened", false).select().maybeSingle().
 */
function fakeService(row: AgentRow | null, options: { flipBeforeUpdate?: boolean; updateError?: boolean } = {}) {
  const updates: Record<string, unknown>[] = [];
  const service = {
    from(table: string) {
      assert.equal(table, "agents");
      const filters: [string, unknown][] = [];
      let patch: Record<string, unknown> | null = null;
      const query = {
        select: () => query,
        update: (p: Record<string, unknown>) => {
          patch = p;
          return query;
        },
        eq: (col: string, val: unknown) => {
          filters.push([col, val]);
          return query;
        },
        maybeSingle: async () => {
          const matches = row !== null && filters.every(([c, v]) => (row as Record<string, unknown>)[c] === v);
          if (!patch) return { data: matches ? { ...row } : null, error: null };
          if (options.updateError) return { data: null, error: { message: "boom" } };
          if (options.flipBeforeUpdate && row) row.airtel_connect_opened = true;
          const stillMatches = row !== null && filters.every(([c, v]) => (row as Record<string, unknown>)[c] === v);
          if (!stillMatches) return { data: null, error: null };
          updates.push(patch);
          Object.assign(row!, patch);
          return { data: { id: row!.id, airtel_connect_opened_at: row!.airtel_connect_opened_at }, error: null };
        },
      };
      return query;
    },
  };
  return { service: service as unknown as SupabaseClient, updates };
}

function fakeNotify(result: { notified: boolean; error?: string } = { notified: true }) {
  const calls: { agentId: string; name: string | null | undefined; meta?: Record<string, unknown> }[] = [];
  const notify = async (_s: SupabaseClient, agentId: string, name?: string | null, meta?: Record<string, unknown>) => {
    calls.push({ agentId, name, meta });
    return result;
  };
  return { notify, calls };
}

const input = (over: Partial<AirtelConnectCompletionInput> = {}): AirtelConnectCompletionInput => ({
  completionId: "save-abc123-xyz",
  requestId: REQUEST_ID,
  agentId: AGENT_ID,
  msisdn: "794478396",
  outcome: "completed",
  airtelHttpStatus: 200,
  ...over,
});

const now = () => new Date("2026-12-21T10:00:00.000Z");

describe("recordAirtelConnectCompletion", () => {
  it("marks Connect opened once and sends the notification once with audit metadata", async () => {
    const row = agent();
    const { service, updates } = fakeService(row);
    const { notify, calls } = fakeNotify();
    const result = await recordAirtelConnectCompletion(service, input(), { notify, now });
    assert.equal(result.status, "recorded");
    assert.equal(result.notified, true);
    assert.equal(result.openedAt, "2026-12-21T10:00:00.000Z");
    assert.deepEqual(updates, [{ airtel_connect_opened: true, airtel_connect_opened_at: "2026-12-21T10:00:00.000Z" }]);
    assert.equal(calls.length, 1);
    assert.equal(calls[0].agentId, AGENT_ID);
    assert.deepEqual(calls[0].meta, {
      completionSource: "airtel_connect_assistant",
      registrationOutcome: "completed",
      requestId: REQUEST_ID,
      completionId: "save-abc123-xyz",
      airtelHttpStatus: 200,
    });
  });

  it("a retry or second tab for the same agent is already_completed and never notifies again", async () => {
    const row = agent();
    const { service, updates } = fakeService(row);
    const { notify, calls } = fakeNotify();
    await recordAirtelConnectCompletion(service, input(), { notify, now });
    const again = await recordAirtelConnectCompletion(service, input(), { notify, now });
    const otherAttempt = await recordAirtelConnectCompletion(service, input({ completionId: "save-other-1" }), { notify, now });
    assert.equal(again.status, "already_completed");
    assert.equal(otherAttempt.status, "already_completed");
    assert.equal(again.notified, false);
    assert.equal(updates.length, 1);
    assert.equal(calls.length, 1);
  });

  it("losing the race to a concurrent request does not notify", async () => {
    const { service, updates } = fakeService(agent(), { flipBeforeUpdate: true });
    const { notify, calls } = fakeNotify();
    const result = await recordAirtelConnectCompletion(service, input(), { notify, now });
    assert.equal(result.status, "already_completed");
    assert.equal(updates.length, 0);
    assert.equal(calls.length, 0);
  });

  it("an agent already opened manually is reported without a second notification", async () => {
    const { service, updates } = fakeService(agent({ airtel_connect_opened: true, airtel_connect_opened_at: "2026-12-01T00:00:00Z" }));
    const { notify, calls } = fakeNotify();
    const result = await recordAirtelConnectCompletion(service, input({ outcome: "completed_existing_user" }), { notify, now });
    assert.equal(result.status, "already_completed");
    assert.equal(result.openedAt, "2026-12-01T00:00:00Z");
    assert.equal(updates.length, 0);
    assert.equal(calls.length, 0);
  });

  it("refuses a different MSISDN, an unknown agent or an ineligible account, without writing", async () => {
    const cases: [AgentRow | null, Partial<AirtelConnectCompletionInput>, string][] = [
      [agent(), { msisdn: "794478397" }, "MSISDN_MISMATCH"],
      [agent({ airtel_phone: null }), {}, "MSISDN_MISMATCH"],
      [null, {}, "AGENT_NOT_FOUND"],
      [agent({ status: "pending" }), {}, "NOT_ELIGIBLE"],
      [agent({ is_admin: true }), {}, "NOT_ELIGIBLE"],
    ];
    for (const [row, over, code] of cases) {
      const { service, updates } = fakeService(row);
      const { notify, calls } = fakeNotify();
      await assert.rejects(
        recordAirtelConnectCompletion(service, input(over), { notify, now }),
        (err: unknown) => err instanceof CompletionError && err.code === code,
      );
      assert.equal(updates.length, 0, code);
      assert.equal(calls.length, 0, code);
    }
  });

  it("a database error is reported and nothing is notified", async () => {
    const { service } = fakeService(agent(), { updateError: true });
    const { notify, calls } = fakeNotify();
    await assert.rejects(
      recordAirtelConnectCompletion(service, input(), { notify, now }),
      (err: unknown) => err instanceof CompletionError && err.status === 500,
    );
    assert.equal(calls.length, 0);
  });

  it("a failed push still records the completion and reports why", async () => {
    const { service } = fakeService(agent());
    const { notify } = fakeNotify({ notified: true, error: "no push token" });
    const result = await recordAirtelConnectCompletion(service, input(), { notify, now });
    assert.equal(result.status, "recorded");
    assert.equal(result.notifyError, "no push token");
  });
});

describe("parseCompletionInput", () => {
  const body = {
    completionId: "save-abc123-xyz",
    requestId: REQUEST_ID,
    agentId: AGENT_ID,
    msisdn: "794478396",
    outcome: "completed_existing_user",
    evidence: { createStatus: 409, assignRoleStatus: 200 },
  };

  it("accepts a well-formed completion and takes the HTTP status that matches the outcome", () => {
    const parsed = parseCompletionInput(body);
    assert.equal(parsed.outcome, "completed_existing_user");
    assert.equal(parsed.airtelHttpStatus, 200);
    assert.equal(parseCompletionInput({ ...body, outcome: "completed", evidence: { createStatus: 200 } }).airtelHttpStatus, 200);
  });

  it("rejects anything malformed", () => {
    for (const bad of [
      null,
      { ...body, completionId: "x" },
      { ...body, requestId: "short" },
      { ...body, agentId: "not-a-uuid" },
      { ...body, msisdn: "0794478396" },
      { ...body, outcome: "duplicate" },
      { ...body, outcome: "succeeded" },
    ]) {
      assert.throws(() => parseCompletionInput(bad), (err: unknown) => err instanceof CompletionError && err.status === 400);
    }
  });
});

/* ---------------- dashboard <-> extension completion sync ---------------- */

function syncWindow() {
  const listeners = new Set<(event: MessageEvent) => void>();
  const posted: Record<string, unknown>[] = [];
  const win: BridgeWindow = {
    location: { origin: ORIGIN },
    addEventListener: (_t, l) => void listeners.add(l),
    removeEventListener: (_t, l) => void listeners.delete(l),
    setTimeout: (h, ms) => setTimeout(h, ms) as unknown as number,
    clearTimeout: (id) => clearTimeout(id as unknown as NodeJS.Timeout),
    postMessage: (m) => void posted.push(m as Record<string, unknown>),
  };
  const deliver = (completions: unknown[], origin = ORIGIN) => {
    const event = {
      source: win,
      origin,
      data: { source: AIRTEL_CONNECT_EXTENSION_SOURCE, type: "WAM_AC_COMPLETIONS", completions },
    } as unknown as MessageEvent;
    for (const l of [...listeners]) l(event);
  };
  return { win, posted, deliver, listenerCount: () => listeners.size };
}

const completion = (over: Record<string, unknown> = {}) => ({
  id: "save-abc123-xyz",
  requestId: REQUEST_ID,
  agentId: AGENT_ID,
  agentName: "Jane Doe",
  msisdn: "794478396",
  outcome: "completed",
  evidence: { createStatus: 200 },
  ...over,
});

function serverFetch(status: number, body: object, gate?: Promise<void>) {
  const calls: { url: string; body: Record<string, unknown> }[] = [];
  const impl = (async (url: string, init?: RequestInit) => {
    calls.push({ url, body: JSON.parse(String(init?.body)) });
    if (gate) await gate;
    return { ok: status >= 200 && status < 300, status, json: async () => body } as Response;
  }) as unknown as typeof fetch;
  return { impl, calls };
}

const settle = () => new Promise((r) => setTimeout(r, 0));

describe("startCompletionSync", () => {
  it("pull asks the extension, then each completion is POSTed once and its result reported back", async () => {
    const w = syncWindow();
    const server = serverFetch(200, { result: { status: "recorded", notified: true } });
    const results: CompletionSyncResult[] = [];
    const sync = startCompletionSync(w.win, { fetchImpl: server.impl, onResult: (r) => results.push(r) });
    sync.pull();
    assert.deepEqual(w.posted[0], { source: AIRTEL_CONNECT_PAGE_SOURCE, type: "WAM_AC_PULL_COMPLETIONS" });

    w.deliver([completion()]);
    await settle();
    assert.equal(server.calls.length, 1);
    assert.equal(server.calls[0].url, "/api/admin/airtel-connect/completion");
    assert.equal(server.calls[0].body.completionId, "save-abc123-xyz");
    assert.equal(server.calls[0].body.msisdn, "794478396");
    const reply = w.posted.find((m) => m.type === "WAM_AC_COMPLETION_RESULT");
    assert.deepEqual(reply, {
      source: AIRTEL_CONNECT_PAGE_SOURCE,
      type: "WAM_AC_COMPLETION_RESULT",
      id: "save-abc123-xyz",
      status: "recorded",
      detail: "",
      notified: true,
    });
    assert.equal(results[0].status, "recorded");

    w.deliver([completion()]);
    await settle();
    assert.equal(server.calls.length, 1);
    sync.stop();
    assert.equal(w.listenerCount(), 0);
  });

  it("the same completion delivered twice while in flight is POSTed once", async () => {
    const w = syncWindow();
    let release!: () => void;
    const gate = new Promise<void>((r) => (release = r));
    const server = serverFetch(200, { result: { status: "recorded", notified: true } }, gate);
    startCompletionSync(w.win, { fetchImpl: server.impl });
    w.deliver([completion(), completion()]);
    w.deliver([completion()]);
    release();
    await settle();
    await settle();
    assert.equal(server.calls.length, 1);
  });

  it("only the route's own refusals are 'rejected'; a missing route, sign-out and server errors are retried", async () => {
    const cases: [number, object, string, boolean][] = [
      [409, { error: "MSISDN does not match", code: "MSISDN_MISMATCH" }, "rejected", false],
      [404, { error: "Agent not found", code: "AGENT_NOT_FOUND" }, "rejected", false],
      [404, {}, "error", false],
      [403, { error: "Forbidden" }, "error", false],
      [401, { error: "Unauthorized" }, "error", true],
      [500, { error: "Internal" }, "error", false],
    ];
    for (const [status, body, expected, signedOut] of cases) {
      const w = syncWindow();
      const server = serverFetch(status, body);
      const results: CompletionSyncResult[] = [];
      startCompletionSync(w.win, { fetchImpl: server.impl, onResult: (r) => results.push(r) });
      w.deliver([completion()]);
      await settle();
      assert.equal(results[0].status, expected, String(status));
      assert.equal(Boolean(results[0].signedOut), signedOut, String(status));
      if (expected === "error") {
        w.deliver([completion()]);
        await settle();
        assert.equal(server.calls.length, 2, `HTTP ${status} is retried`);
      }
    }
  });

  it("malformed completions and messages from other origins are ignored", async () => {
    const w = syncWindow();
    const server = serverFetch(200, { result: { status: "recorded", notified: true } });
    startCompletionSync(w.win, { fetchImpl: server.impl });
    w.deliver([completion({ outcome: "duplicate" }), completion({ agentId: 5 }), null, "x"]);
    w.deliver([completion()], "https://evil.example");
    await settle();
    assert.equal(server.calls.length, 0);
  });
});
