"use client";

import { useState } from "react";
import Link from "next/link";
import { useRouter } from "next/navigation";
import { Button } from "@/components/ui/button";
import {
  approvedRoleLabel,
  requestedRoleLabel,
} from "@/lib/user-directory";

export type OnboardingUserRow = {
  id: string;
  name: string | null;
  email: string | null;
  airtel_phone: string | null;
  safaricom_phone: string | null;
  town: string | null;
  area: string | null;
  status: string;
  created_at: string | null;
  is_installer: boolean | null;
  requested_is_installer: boolean | null;
  pending_role_change_is_installer: boolean | null;
  pending_role_change_at: string | null;
};

function phone(row: OnboardingUserRow) {
  return [row.airtel_phone, row.safaricom_phone].filter(Boolean).join(" · ") || "—";
}

function location(row: OnboardingUserRow) {
  return [row.town, row.area].filter(Boolean).join(", ") || "—";
}

function formatDate(value: string | null) {
  if (!value) return "—";
  return new Date(value).toLocaleDateString("en-GB", {
    day: "numeric",
    month: "short",
    year: "numeric",
  });
}

async function reviewUser(
  id: string,
  action: string,
  isInstaller?: boolean,
) {
  const res = await fetch(`/api/admin/agents/${id}/review`, {
    method: "PATCH",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      action,
      ...(typeof isInstaller === "boolean" ? { is_installer: isInstaller } : {}),
    }),
  });
  const data = (await res.json()) as { error?: string };
  if (!res.ok) throw new Error(data.error ?? "Update failed");
}

export function UserOnboardingQueues(props: {
  newRegistrations: OnboardingUserRow[];
  roleChangeRequests: OnboardingUserRow[];
  columnsAvailable: boolean;
}) {
  const router = useRouter();
  const [loadingKey, setLoadingKey] = useState<string | null>(null);
  const [requestedById, setRequestedById] = useState<Record<string, boolean>>(
    {},
  );

  const run = async (
    id: string,
    action: string,
    isInstaller?: boolean,
  ) => {
    const key = `${id}:${action}:${String(isInstaller)}`;
    setLoadingKey(key);
    try {
      await reviewUser(id, action, isInstaller);
      router.refresh();
    } catch (err) {
      alert(err instanceof Error ? err.message : "Could not update");
    } finally {
      setLoadingKey(null);
    }
  };

  const requested = (row: OnboardingUserRow) =>
    typeof requestedById[row.id] === "boolean"
      ? requestedById[row.id]
      : typeof row.requested_is_installer === "boolean"
        ? row.requested_is_installer
        : row.is_installer !== false;

  return (
    <div className="space-y-6">
      {!props.columnsAvailable ? (
        <section className="rounded-xl border border-amber-200 bg-amber-50 p-4 text-sm text-amber-900">
          Requested-role and role-change columns are not on this database yet.
          Pending accounts still appear below. Role-change requests will show
          after the pending local migration is applied. Nothing was deployed.
        </section>
      ) : null}
      <section className="space-y-2">
        <h2 className="text-sm font-semibold uppercase tracking-wider text-gray-500">
          New Registrations
        </h2>
        <p className="text-xs text-gray-500">
          New Installer and Agent accounts stay pending until WAM Admin
          approves a role. Requested role is not a permission.
        </p>
        {!props.newRegistrations.length ? (
          <div className="rounded-xl border border-gray-200 bg-gray-50/50 py-8 text-center text-sm text-gray-500">
            No pending account registrations.
          </div>
        ) : (
          <div className="overflow-hidden rounded-xl border border-gray-200 bg-white shadow-sm">
            <div className="grid grid-cols-12 gap-3 border-b border-gray-200 bg-gray-50/80 px-4 py-3 text-left text-[11px] font-semibold uppercase tracking-wider text-gray-500">
              <div className="col-span-2">User</div>
              <div className="col-span-2">Email</div>
              <div className="col-span-2">Phone</div>
              <div className="col-span-1">Location</div>
              <div className="col-span-1">Requested</div>
              <div className="col-span-1">Registered</div>
              <div className="col-span-1">Status</div>
              <div className="col-span-2 text-right">Actions</div>
            </div>
            {props.newRegistrations.map((row) => {
              const next = requested(row);
              return (
                <div
                  key={row.id}
                  className="grid grid-cols-12 gap-3 border-b border-gray-100 px-4 py-3 text-sm last:border-b-0"
                >
                  <div className="col-span-2 min-w-0">
                    <Link
                      href={`/dashboard/agents/${row.id}#work-role`}
                      className="truncate font-medium text-indigo-700 hover:underline"
                    >
                      {row.name || "—"}
                    </Link>
                  </div>
                  <div className="col-span-2 truncate text-gray-700">
                    {row.email || "—"}
                  </div>
                  <div className="col-span-2 truncate text-gray-700">
                    {phone(row)}
                  </div>
                  <div className="col-span-1 truncate text-gray-700">
                    {location(row)}
                  </div>
                  <div className="col-span-1 text-gray-700">
                    {requestedRoleLabel(row.requested_is_installer)}
                  </div>
                  <div className="col-span-1 text-xs text-gray-600">
                    {formatDate(row.created_at)}
                  </div>
                  <div className="col-span-1 capitalize text-gray-700">
                    {row.status}
                  </div>
                  <div className="col-span-2 flex flex-wrap justify-end gap-1">
                    <select
                      className="h-7 rounded border border-gray-200 bg-white px-1 text-xs"
                      value={next ? "installer" : "agent"}
                      onChange={(event) =>
                        setRequestedById((prev) => ({
                          ...prev,
                          [row.id]: event.target.value === "installer",
                        }))
                      }
                      aria-label="Correct requested role"
                    >
                      <option value="installer">Installer</option>
                      <option value="agent">Agent</option>
                    </select>
                    <Button
                      size="sm"
                      variant="outline"
                      className="h-7 px-2 text-xs"
                      disabled={!!loadingKey}
                      onClick={() =>
                        void run(row.id, "correct_requested_role", next)
                      }
                    >
                      Save role
                    </Button>
                    <Button
                      size="sm"
                      className="h-7 px-2 text-xs"
                      disabled={!!loadingKey}
                      onClick={() => void run(row.id, "approve", true)}
                    >
                      Approve as Installer
                    </Button>
                    <Button
                      size="sm"
                      className="h-7 px-2 text-xs"
                      disabled={!!loadingKey}
                      onClick={() => void run(row.id, "approve", false)}
                    >
                      Approve as Agent
                    </Button>
                    <Button
                      size="sm"
                      variant="outline"
                      className="h-7 px-2 text-xs"
                      disabled={!!loadingKey}
                      onClick={() => void run(row.id, "reject")}
                    >
                      Reject
                    </Button>
                  </div>
                </div>
              );
            })}
          </div>
        )}
      </section>

      <section className="space-y-2">
        <h2 className="text-sm font-semibold uppercase tracking-wider text-gray-500">
          Role Change Requests
        </h2>
        <p className="text-xs text-gray-500">
          Existing users keep their approved role, team assignments, and lead
          ownership until a change is approved.
        </p>
        {!props.roleChangeRequests.length ? (
          <div className="rounded-xl border border-gray-200 bg-gray-50/50 py-8 text-center text-sm text-gray-500">
            No pending role change requests.
          </div>
        ) : (
          <div className="overflow-hidden rounded-xl border border-gray-200 bg-white shadow-sm">
            <div className="grid grid-cols-12 gap-3 border-b border-gray-200 bg-gray-50/80 px-4 py-3 text-left text-[11px] font-semibold uppercase tracking-wider text-gray-500">
              <div className="col-span-3">User</div>
              <div className="col-span-2">Current role</div>
              <div className="col-span-2">Requested role</div>
              <div className="col-span-2">Requested</div>
              <div className="col-span-3 text-right">Actions</div>
            </div>
            {props.roleChangeRequests.map((row) => (
              <div
                key={row.id}
                className="grid grid-cols-12 gap-3 border-b border-gray-100 px-4 py-3 text-sm last:border-b-0"
              >
                <div className="col-span-3 min-w-0">
                  <Link
                    href={`/dashboard/agents/${row.id}#work-role`}
                    className="truncate font-medium text-indigo-700 hover:underline"
                  >
                    {row.name || "—"}
                  </Link>
                  <div className="truncate text-xs text-gray-500">
                    {row.email || phone(row)}
                  </div>
                </div>
                <div className="col-span-2 text-gray-700">
                  {approvedRoleLabel(row.is_installer)}
                </div>
                <div className="col-span-2 text-gray-700">
                  {requestedRoleLabel(row.pending_role_change_is_installer)}
                </div>
                <div className="col-span-2 text-xs text-gray-600">
                  {formatDate(row.pending_role_change_at ?? row.created_at)}
                </div>
                <div className="col-span-3 flex flex-wrap justify-end gap-1">
                  <Button
                    size="sm"
                    className="h-7 px-2 text-xs"
                    disabled={!!loadingKey}
                    onClick={() =>
                      void run(
                        row.id,
                        "approve_role_change",
                        typeof row.pending_role_change_is_installer === "boolean"
                          ? row.pending_role_change_is_installer
                          : undefined,
                      )
                    }
                  >
                    Approve role change
                  </Button>
                  <Button
                    size="sm"
                    variant="outline"
                    className="h-7 px-2 text-xs"
                    disabled={!!loadingKey}
                    onClick={() => void run(row.id, "reject_role_change")}
                  >
                    Reject role change
                  </Button>
                </div>
              </div>
            ))}
          </div>
        )}
      </section>
    </div>
  );
}
