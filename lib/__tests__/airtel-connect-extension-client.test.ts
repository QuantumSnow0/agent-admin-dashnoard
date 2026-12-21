import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  AIRTEL_CONNECT_EXTENSION_SOURCE,
  AIRTEL_CONNECT_PAGE_SOURCE,
  EXTENSION_NOT_DETECTED_MESSAGE,
  type BridgeWindow,
  detectExtension,
  isAirtelConnectEligible,
  startAirtelConnectRegistration,
} from "../airtel-connect/extension-client";

const ORIGIN = "https://wam-agents.vercel.app";
const AGENT_ID = "5b1c7e0a-1111-4222-8333-944455556666";
const REQUEST_ID = "9f0c2d4e-aaaa-4bbb-8ccc-dddddddddddd";

type Posted = { source?: string; type?: string; requestId?: string; payload?: unknown };
type Ack = { ok: boolean; error?: string; requestId?: string } | "none";

/** A window with an optional fake extension bridge that answers like bridge-core.js. */
function fakeWindow(options: { extension?: boolean; ack?: Ack; replyOrigin?: string } = {}) {
  const listeners = new Set<(event: MessageEvent) => void>();
  const posted: Posted[] = [];
  const win: BridgeWindow = {
    location: { origin: ORIGIN },
    addEventListener: (_type, listener) => void listeners.add(listener),
    removeEventListener: (_type, listener) => void listeners.delete(listener),
    setTimeout: (handler, ms) => setTimeout(handler, ms) as unknown as number,
    clearTimeout: (id) => clearTimeout(id as unknown as NodeJS.Timeout),
    postMessage(message) {
      const msg = message as Posted;
      posted.push(msg);
      if (!options.extension || msg.source !== AIRTEL_CONNECT_PAGE_SOURCE) return;
      const reply = (data: object) =>
        setTimeout(() => {
          const event = {
            source: win,
            origin: options.replyOrigin ?? ORIGIN,
            data: { source: AIRTEL_CONNECT_EXTENSION_SOURCE, ...data },
          } as unknown as MessageEvent;
          for (const listener of [...listeners]) listener(event);
        }, 0);
      if (msg.type === "WAM_AC_PING") reply({ type: "WAM_AC_READY", version: "0.2.3" });
      if (msg.type === "WAM_AC_REGISTER") {
        const ack = options.ack ?? { ok: true };
        if (ack === "none") return;
        reply({ type: "WAM_AC_REGISTER_ACK", requestId: ack.requestId ?? msg.requestId, ok: ack.ok, error: ack.error });
      }
    },
  };
  return { win, posted, listenerCount: () => listeners.size };
}

function fakeFetch(status: number, body: object) {
  const calls: string[] = [];
  const impl = (async (url: string) => {
    calls.push(url);
    return { ok: status >= 200 && status < 300, status, json: async () => body } as Response;
  }) as unknown as typeof fetch;
  return { impl, calls };
}

const PAYLOAD = { issues: [{ field: "msisdn", severity: "error", message: "bad phone" }] };
const deps = (win: BridgeWindow, fetchImpl: typeof fetch) => ({
  win,
  fetchImpl,
  newRequestId: () => REQUEST_ID,
  detectTimeoutMs: 50,
  ackTimeoutMs: 80,
});

describe("Register on Airtel Connect eligibility (profile button and Actions menu)", () => {
  it("shows the action for approved, non-admin agents", () => {
    assert.equal(isAirtelConnectEligible({ status: "approved" }), true);
    assert.equal(isAirtelConnectEligible({ status: "approved", is_admin: false, is_super_admin: null }), true);
  });

  it("hides the action for agents that are not approved", () => {
    for (const status of ["pending", "rejected", "banned", "", null, undefined]) {
      assert.equal(isAirtelConnectEligible({ status }), false, String(status));
    }
  });

  it("hides the action for admin and super-admin accounts even when approved", () => {
    assert.equal(isAirtelConnectEligible({ status: "approved", is_admin: true }), false);
    assert.equal(isAirtelConnectEligible({ status: "approved", is_super_admin: true }), false);
  });
});

describe("Extension detection", () => {
  it("returns the version the extension announces", async () => {
    const { win, listenerCount } = fakeWindow({ extension: true });
    assert.equal(await detectExtension(win, 200), "0.2.3");
    assert.equal(listenerCount(), 0);
  });

  it("returns null when no extension answers", async () => {
    const { win, listenerCount } = fakeWindow();
    assert.equal(await detectExtension(win, 30), null);
    assert.equal(listenerCount(), 0);
  });

  it("ignores announcements from another origin", async () => {
    const { win } = fakeWindow({ extension: true, replyOrigin: "https://evil.example" });
    assert.equal(await detectExtension(win, 50), null);
  });
});

describe("startAirtelConnectRegistration", () => {
  it("fetches the payload and hands it to the extension", async () => {
    const { win, posted } = fakeWindow({ extension: true });
    const fetch = fakeFetch(200, { payload: PAYLOAD });
    const result = await startAirtelConnectRegistration(AGENT_ID, deps(win, fetch.impl));
    assert.deepEqual(result, { ok: true, issues: PAYLOAD.issues });
    assert.deepEqual(fetch.calls, [`/api/admin/airtel-connect/payload/${AGENT_ID}`]);
    const register = posted.find((m) => m.type === "WAM_AC_REGISTER");
    assert.ok(register);
    assert.equal(register.requestId, REQUEST_ID);
    assert.deepEqual(register.payload, PAYLOAD);
  });

  it("explains how to fix a missing extension and does not fetch a payload", async () => {
    const { win, posted } = fakeWindow();
    const fetch = fakeFetch(200, { payload: PAYLOAD });
    const result = await startAirtelConnectRegistration(AGENT_ID, deps(win, fetch.impl));
    assert.deepEqual(result, { ok: false, code: "NOT_DETECTED", error: EXTENSION_NOT_DETECTED_MESSAGE });
    assert.match(EXTENSION_NOT_DETECTED_MESSAGE, /install/i);
    assert.match(EXTENSION_NOT_DETECTED_MESSAGE, /reload/i);
    assert.equal(fetch.calls.length, 0);
    assert.equal(posted.some((m) => m.type === "WAM_AC_REGISTER"), false);
  });

  it("surfaces the server's eligibility error and sends nothing to the extension", async () => {
    const { win, posted } = fakeWindow({ extension: true });
    const fetch = fakeFetch(409, { error: "Only approved agents can be registered on Airtel Connect." });
    const result = await startAirtelConnectRegistration(AGENT_ID, deps(win, fetch.impl));
    assert.deepEqual(result, {
      ok: false,
      code: "PAYLOAD",
      error: "Only approved agents can be registered on Airtel Connect.",
    });
    assert.equal(posted.some((m) => m.type === "WAM_AC_REGISTER"), false);
  });

  it("reports a network failure while preparing the payload", async () => {
    const { win } = fakeWindow({ extension: true });
    const failing = (async () => {
      throw new TypeError("Failed to fetch");
    }) as unknown as typeof fetch;
    const result = await startAirtelConnectRegistration(AGENT_ID, deps(win, failing));
    assert.equal(result.ok, false);
    assert.equal(!result.ok && result.code, "PAYLOAD");
  });

  it("passes on the extension's rejection message", async () => {
    const { win } = fakeWindow({ extension: true, ack: { ok: false, error: "Payload is invalid." } });
    const result = await startAirtelConnectRegistration(AGENT_ID, deps(win, fakeFetch(200, { payload: PAYLOAD }).impl));
    assert.deepEqual(result, { ok: false, code: "REJECTED", error: "Payload is invalid." });
  });

  it("times out when the extension never acknowledges, ignoring acks for other requests", async () => {
    for (const ack of ["none", { ok: true, requestId: "11111111-2222-4333-8444-555555555555" }] as Ack[]) {
      const { win, listenerCount } = fakeWindow({ extension: true, ack });
      const result = await startAirtelConnectRegistration(AGENT_ID, deps(win, fakeFetch(200, { payload: PAYLOAD }).impl));
      assert.equal(result.ok, false);
      assert.equal(!result.ok && result.code, "NO_RESPONSE");
      assert.equal(listenerCount(), 0);
    }
  });
});
