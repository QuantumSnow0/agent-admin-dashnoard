"use client";

import { useEffect, useState } from "react";
import { Button } from "@/components/ui/button";
import {
  isAirtelConnectEligible,
  startAirtelConnectRegistration,
  watchExtension,
  type BridgeWindow,
} from "@/lib/airtel-connect/extension-client";

type Props = {
  agentId: string;
  status: string;
  isAdmin?: boolean | null;
  isSuperAdmin?: boolean | null;
};

export function AirtelConnectRegister({ agentId, status, isAdmin, isSuperAdmin }: Props) {
  const [extensionVersion, setExtensionVersion] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [sent, setSent] = useState(false);

  useEffect(() => watchExtension(window as unknown as BridgeWindow, setExtensionVersion), []);

  if (!isAirtelConnectEligible({ status, is_admin: isAdmin, is_super_admin: isSuperAdmin })) return null;

  const register = async () => {
    setBusy(true);
    setError(null);
    setSent(false);
    const result = await startAirtelConnectRegistration(agentId);
    if (result.ok) setSent(true);
    else setError(result.error);
    setBusy(false);
  };

  return (
    <div className="mt-2">
      <div className="flex flex-wrap items-center gap-2">
        <Button
          type="button"
          size="sm"
          className="h-7 bg-red-600 px-2.5 text-xs hover:bg-red-700"
          disabled={busy}
          onClick={() => void register()}
        >
          {busy ? "Sending…" : "Register on Airtel Connect"}
        </Button>
        <span className={`text-xs ${sent ? "text-emerald-700" : "text-gray-500"}`}>
          {sent
            ? "Sent to Airtel Connect"
            : extensionVersion
              ? `Extension detected (v${extensionVersion})`
              : "Extension not detected"}
        </span>
      </div>
      {error ? <p className="mt-1 text-xs text-red-700">{error}</p> : null}
    </div>
  );
}
