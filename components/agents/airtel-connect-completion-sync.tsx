"use client";

import { useEffect, useState } from "react";
import { useRouter } from "next/navigation";
import { CheckCircle2, AlertTriangle, X } from "lucide-react";
import {
  startCompletionSync,
  type BridgeWindow,
  type CompletionSyncResult,
} from "@/lib/airtel-connect/extension-client";

const PULL_INTERVAL_MS = 10_000;

type Banner = { id: string; tone: "ok" | "error" | "info"; text: string };

function bannerFor(result: CompletionSyncResult): Banner | null {
  const name = result.completion.agentName || "Agent";
  const what =
    result.completion.outcome === "completed_existing_user" ? "role assigned to existing Airtel user" : "registered on Airtel Connect";
  const id = result.completion.id;
  if (result.status === "recorded") {
    return {
      id,
      tone: "ok",
      text: `${name} ${what}. WAM marked Connect opened${result.notified ? " and notified the agent." : ` (notification not sent: ${result.detail || "unknown error"}).`}`,
    };
  }
  if (result.status === "already_completed") {
    return { id, tone: "ok", text: `${name} ${what}. WAM already showed Connect opened; no new notification.` };
  }
  if (result.status === "rejected") return { id, tone: "error", text: `${name}: WAM did not record the Airtel registration. ${result.detail}` };
  if (result.signedOut) return { id: "signed-out", tone: "info", text: result.detail };
  return null;
}

/** Records Airtel Connect registrations confirmed by the extension; mounted once in the dashboard layout. */
export function AirtelConnectCompletionSync() {
  const router = useRouter();
  const [banners, setBanners] = useState<Banner[]>([]);

  useEffect(() => {
    const sync = startCompletionSync(window as unknown as BridgeWindow, {
      onResult: (result) => {
        const banner = bannerFor(result);
        if (banner) setBanners((list) => [...list.filter((b) => b.id !== banner.id), banner]);
        if (result.status === "recorded" || result.status === "already_completed") router.refresh();
      },
    });
    const pullIfVisible = () => {
      if (document.visibilityState === "visible") sync.pull();
    };
    pullIfVisible();
    const timer = window.setInterval(pullIfVisible, PULL_INTERVAL_MS);
    window.addEventListener("focus", pullIfVisible);
    document.addEventListener("visibilitychange", pullIfVisible);
    return () => {
      window.clearInterval(timer);
      window.removeEventListener("focus", pullIfVisible);
      document.removeEventListener("visibilitychange", pullIfVisible);
      sync.stop();
    };
  }, [router]);

  if (!banners.length) return null;
  return (
    <div className="fixed bottom-4 right-4 z-50 flex w-96 flex-col gap-2">
      {banners.map((b) => (
        <div
          key={b.id}
          role="status"
          className={`flex items-start gap-2 rounded-lg border px-3 py-2 text-sm shadow-md ${
            b.tone === "ok"
              ? "border-emerald-200 bg-emerald-50 text-emerald-800"
              : b.tone === "error"
                ? "border-red-200 bg-red-50 text-red-800"
                : "border-blue-200 bg-blue-50 text-blue-800"
          }`}
        >
          {b.tone === "ok" ? (
            <CheckCircle2 className="mt-0.5 h-4 w-4 flex-none" />
          ) : (
            <AlertTriangle className="mt-0.5 h-4 w-4 flex-none" />
          )}
          <span className="flex-1">{b.text}</span>
          <button
            type="button"
            aria-label="Dismiss"
            className="opacity-60 hover:opacity-100"
            onClick={() => setBanners((list) => list.filter((x) => x.id !== b.id))}
          >
            <X className="h-4 w-4" />
          </button>
        </div>
      ))}
    </div>
  );
}
