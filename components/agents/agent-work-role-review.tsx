"use client";

import { useState } from "react";
import { useRouter } from "next/navigation";
import { Button } from "@/components/ui/button";

const INSTALLER_COPY =
  "I manage customer installations, follow up on leads and may have agents working under me.";
const AGENT_COPY =
  "I find customers who need internet, register their details and submit their connection requests through WAM Apps.";

export function AgentWorkRoleReview(props: {
  agentId: string;
  status: string;
  isInstaller: boolean;
  requestedIsInstaller: boolean | null;
  pendingRoleChangeIsInstaller: boolean | null;
  workRoleConfirmedAt?: string | null;
  workRoleConfirmationSource?: string | null;
}) {
  const router = useRouter();
  const requested =
    props.pendingRoleChangeIsInstaller ?? props.requestedIsInstaller;
  const [assignInstaller, setAssignInstaller] = useState(
    typeof requested === "boolean" ? requested : props.isInstaller,
  );
  const [loading, setLoading] = useState<string | null>(null);

  const run = async (action: string) => {
    setLoading(action);
    try {
      const res = await fetch(`/api/admin/agents/${props.agentId}/review`, {
        method: "PATCH",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          action,
          is_installer: assignInstaller,
        }),
      });
      const data = (await res.json()) as { error?: string };
      if (!res.ok) throw new Error(data.error ?? "Update failed");
      router.refresh();
    } catch (err) {
      alert(err instanceof Error ? err.message : "Could not update");
    } finally {
      setLoading(null);
    }
  };

  const requestedLabel =
    requested == null ? "Not provided" : requested ? "Installer" : "Agent";
  const official = Boolean(props.workRoleConfirmedAt);
  const approvedLabel = official
    ? props.isInstaller
      ? "Installer — Approved"
      : "Agent — Approved"
    : "Not yet approved";
  const sourceLabel =
    props.workRoleConfirmationSource === "admin_assigned"
      ? "Assigned by Admin"
      : props.workRoleConfirmationSource === "admin_approved"
        ? "Approved by Admin"
        : null;

  return (
    <section
      id="work-role"
      className="rounded-xl border border-gray-200 bg-white p-4 shadow-sm"
    >
      <h2 className="text-sm font-semibold text-gray-900">Work role</h2>
      <p className="mt-1 text-xs text-gray-500">
        Approved role is assigned only by WAM Admin. The user request is not a
        permission.
      </p>
      <dl className="mt-3 grid gap-2 text-sm">
        <div className="flex justify-between gap-4">
          <dt className="text-gray-500">Account status</dt>
          <dd className="capitalize font-medium text-gray-900">{props.status}</dd>
        </div>
        <div className="flex justify-between gap-4">
          <dt className="text-gray-500">Approved role</dt>
          <dd className="font-medium text-gray-900">{approvedLabel}</dd>
        </div>
        {sourceLabel ? (
          <div className="flex justify-between gap-4">
            <dt className="text-gray-500">How it was set</dt>
            <dd className="font-medium text-gray-900">{sourceLabel}</dd>
          </div>
        ) : null}
        <div className="flex justify-between gap-4">
          <dt className="text-gray-500">Requested role</dt>
          <dd className="font-medium text-gray-900">{requestedLabel}</dd>
        </div>
      </dl>
      <p className="mt-2 text-xs text-gray-600">
        {assignInstaller ? INSTALLER_COPY : AGENT_COPY}
      </p>
      <div className="mt-3 flex gap-2">
        <button
          type="button"
          onClick={() => setAssignInstaller(true)}
          className={`rounded-md border px-3 py-1.5 text-xs font-medium ${
            assignInstaller
              ? "border-red-600 bg-red-50 text-red-700"
              : "border-gray-200 text-gray-700"
          }`}
        >
          Installer
        </button>
        <button
          type="button"
          onClick={() => setAssignInstaller(false)}
          className={`rounded-md border px-3 py-1.5 text-xs font-medium ${
            !assignInstaller
              ? "border-red-600 bg-red-50 text-red-700"
              : "border-gray-200 text-gray-700"
          }`}
        >
          Agent
        </button>
      </div>
      <div className="mt-3 flex flex-wrap gap-2">
        {props.status === "pending" ? (
          <>
            <Button
              size="sm"
              variant="outline"
              disabled={!!loading}
              onClick={() => void run("correct_requested_role")}
            >
              Correct requested role
            </Button>
            <Button
              size="sm"
              disabled={!!loading}
              onClick={() => void run("approve")}
            >
              {assignInstaller ? "Approve as Installer" : "Approve as Agent"}
            </Button>
            <Button
              size="sm"
              variant="outline"
              disabled={!!loading}
              onClick={() => void run("reject")}
            >
              Reject registration
            </Button>
          </>
        ) : null}
        {props.pendingRoleChangeIsInstaller != null ? (
          <>
            <Button
              size="sm"
              disabled={!!loading}
              onClick={() => void run("approve_role_change")}
            >
              Approve role change
            </Button>
            <Button
              size="sm"
              variant="outline"
              disabled={!!loading}
              onClick={() => void run("reject_role_change")}
            >
              Keep current role
            </Button>
          </>
        ) : null}
      </div>
    </section>
  );
}
