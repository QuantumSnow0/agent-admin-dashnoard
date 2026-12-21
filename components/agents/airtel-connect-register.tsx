"use client";

import { useEffect, useState } from "react";
import { Label } from "@/components/ui/label";
import { Button } from "@/components/ui/button";
import type {
  AirtelConnectRegistrationPayload,
  PayloadIssue,
} from "@/lib/airtel-connect/registration-payload";

const PAGE_SOURCE = "wam-dashboard";
const EXTENSION_SOURCE = "wam-airtel-connect-extension";

type ExtensionMessage = {
  source?: string;
  type?: string;
  requestId?: string;
  ok?: boolean;
  error?: string;
  version?: string;
};

type Props = {
  agentId: string;
  status: string;
};

export function AirtelConnectRegister({ agentId, status }: Props) {
  const [extensionVersion, setExtensionVersion] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState<string | null>(null);
  const [issues, setIssues] = useState<PayloadIssue[]>([]);

  useEffect(() => {
    const onMessage = (event: MessageEvent<ExtensionMessage>) => {
      if (event.source !== window || event.origin !== window.location.origin) return;
      const data = event.data;
      if (!data || data.source !== EXTENSION_SOURCE) return;
      if (data.type === "WAM_AC_READY") setExtensionVersion(data.version ?? "unknown");
    };
    window.addEventListener("message", onMessage);
    window.postMessage({ source: PAGE_SOURCE, type: "WAM_AC_PING" }, window.location.origin);
    return () => window.removeEventListener("message", onMessage);
  }, []);

  const waitForAck = (requestId: string) =>
    new Promise<ExtensionMessage>((resolve, reject) => {
      const timer = window.setTimeout(() => {
        window.removeEventListener("message", onMessage);
        reject(new Error("The extension did not respond. Is it installed and enabled?"));
      }, 8000);
      function onMessage(event: MessageEvent<ExtensionMessage>) {
        if (event.source !== window || event.origin !== window.location.origin) return;
        const data = event.data;
        if (data?.source !== EXTENSION_SOURCE || data.requestId !== requestId) return;
        if (data.type !== "WAM_AC_REGISTER_ACK") return;
        window.clearTimeout(timer);
        window.removeEventListener("message", onMessage);
        resolve(data);
      }
      window.addEventListener("message", onMessage);
    });

  const sendToExtension = async () => {
    setBusy(true);
    setMessage(null);
    setIssues([]);
    try {
      const res = await fetch(`/api/admin/airtel-connect/payload/${agentId}`, {
        cache: "no-store",
      });
      const data = (await res.json()) as {
        payload?: AirtelConnectRegistrationPayload;
        error?: string;
      };
      if (!res.ok || !data.payload) {
        throw new Error(data.error ?? "Could not prepare registration details");
      }
      setIssues(data.payload.issues);

      const requestId = crypto.randomUUID();
      const ack = waitForAck(requestId);
      window.postMessage(
        {
          source: PAGE_SOURCE,
          type: "WAM_AC_REGISTER",
          requestId,
          payload: data.payload,
        },
        window.location.origin,
      );
      const result = await ack;
      if (!result.ok) throw new Error(result.error ?? "Extension rejected the request");
      setMessage(
        "Sent to Airtel Connect. Review every field in the Airtel tab and click Save there yourself.",
      );
    } catch (err) {
      setMessage(err instanceof Error ? err.message : "Could not send to the extension");
    } finally {
      setBusy(false);
    }
  };

  const approved = status === "approved";

  return (
    <div className="rounded-xl border border-gray-200 bg-white p-4 shadow-sm">
      <Label className="text-xs font-semibold uppercase tracking-wider text-gray-500">
        Airtel Connect registration
      </Label>
      <p className="mt-1 text-sm text-gray-600">
        Opens the Airtel Connect add-user page and pre-fills this agent&apos;s details
        through the WAM Airtel Connect Assistant extension. Nothing is saved on Airtel
        or marked in WAM automatically.
      </p>
      <p className="mt-2 text-xs text-gray-500">
        {extensionVersion
          ? `Extension detected (v${extensionVersion}).`
          : "Extension not detected on this page."}
      </p>

      <Button
        type="button"
        size="sm"
        className="mt-3"
        disabled={busy || !approved}
        onClick={() => void sendToExtension()}
      >
        {busy ? "Preparing…" : "Register on Airtel Connect"}
      </Button>
      {!approved ? (
        <p className="mt-2 text-xs text-amber-700">Approve the agent first.</p>
      ) : null}

      {issues.length ? (
        <ul className="mt-3 space-y-1 text-xs">
          {issues.map((issue, index) => (
            <li
              key={`${issue.field}-${index}`}
              className={issue.severity === "error" ? "text-red-700" : "text-amber-700"}
            >
              <span className="font-semibold capitalize">{issue.field}:</span> {issue.message}
            </li>
          ))}
        </ul>
      ) : null}

      {message ? <p className="mt-2 text-sm text-gray-700">{message}</p> : null}
    </div>
  );
}
