"use client";

import { useState } from "react";
import { useRouter } from "next/navigation";
import Link from "next/link";
import { Button } from "@/components/ui/button";
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuLabel,
  DropdownMenuSeparator,
  DropdownMenuSub,
  DropdownMenuSubContent,
  DropdownMenuSubTrigger,
  DropdownMenuTrigger,
} from "@/components/ui/dropdown-menu";
import {
  MoreVertical,
  CheckCircle2,
  XCircle,
  Ban,
  User,
  Smartphone,
  Undo2,
  Inbox,
  Wrench,
  Send,
} from "lucide-react";
import { createClient } from "@/lib/supabase/client";
import { LEAD_DISPATCH_SCOPES } from "@/lib/dispatch/constants";
import {
  isAirtelConnectEligible,
  startAirtelConnectRegistration,
} from "@/lib/airtel-connect/extension-client";

const SCOPE_LABELS: Record<string, string> = {
  both: "Airtel + Safaricom",
  airtel: "Airtel only",
  safaricom: "Safaricom only",
  none: "No inbound leads",
};

interface AgentActionsProps {
  agent: {
    id: string;
    name?: string;
    email: string;
    status: string;
    is_admin?: boolean | null;
    is_super_admin?: boolean | null;
    airtel_connect_opened?: boolean;
    lead_dispatch_scope?: string;
    is_installer?: boolean;
    requested_is_installer?: boolean | null;
    pending_role_change_is_installer?: boolean | null;
    work_role_confirmed_at?: string | null;
  };
}

export function AgentActions({ agent }: AgentActionsProps) {
  const router = useRouter();
  const [loading, setLoading] = useState(false);
  const [actionLoading, setActionLoading] = useState<string | null>(null);
  const [scope, setScope] = useState(agent.lead_dispatch_scope ?? "none");
  const [installer, setInstaller] = useState(agent.is_installer !== false);
  const roleOfficial = Boolean(agent.work_role_confirmed_at);

  const handleStatusChange = async (newStatus: string) => {
    setActionLoading(newStatus);
    setLoading(true);

    try {
      const supabase = createClient();

      // Approving the account does NOT enable website leads.
      // lead_dispatch_scope stays / resets to none until admin sets it.
      const updatePayload: { status: string; lead_dispatch_scope?: string } = {
        status: newStatus,
      };
      if (newStatus === "approved") {
        updatePayload.lead_dispatch_scope = "none";
      }

      const { error } = await supabase
        .from("agents")
        .update(updatePayload)
        .eq("id", agent.id);

      if (error) {
        console.error("Error updating agent status:", error);
        alert(`Failed to update status: ${error.message}`);
      } else {
        if (newStatus === "approved") {
          alert(
            "Agent approved. Enable inbound leads separately under Lead dispatch (Airtel / Safaricom / both).",
          );
        }
        router.refresh();
      }
    } catch (error) {
      console.error("Error updating agent status:", error);
      alert("An error occurred while updating the agent status");
    } finally {
      setLoading(false);
      setActionLoading(null);
    }
  };

  const handleDispatchScope = async (next: string) => {
    if (next === scope || loading) return;
    setActionLoading(`scope_${next}`);
    setLoading(true);
    try {
      const res = await fetch(`/api/admin/agents/${agent.id}/dispatch-scope`, {
        method: "PATCH",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ scope: next }),
      });
      const data = (await res.json()) as { error?: string };
      if (!res.ok) throw new Error(data.error ?? "Failed to update scope");
      setScope(next);
      router.refresh();
    } catch (err) {
      alert(err instanceof Error ? err.message : "Could not update inbound leads");
    } finally {
      setLoading(false);
      setActionLoading(null);
    }
  };

  const handleReview = async (
    action: string,
    nextInstaller?: boolean,
    loadingKey = action,
  ) => {
    if (loading) return;
    setActionLoading(loadingKey);
    setLoading(true);
    try {
      const res = await fetch(`/api/admin/agents/${agent.id}/review`, {
        method: "PATCH",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          action,
          ...(typeof nextInstaller === "boolean"
            ? { is_installer: nextInstaller }
            : {}),
        }),
      });
      const data = (await res.json()) as { error?: string };
      if (!res.ok) throw new Error(data.error ?? "Update failed");
      if (typeof nextInstaller === "boolean") setInstaller(nextInstaller);
      router.refresh();
    } catch (err) {
      alert(err instanceof Error ? err.message : "Could not update user");
    } finally {
      setLoading(false);
      setActionLoading(null);
    }
  };

  const handleInstaller = async (next: boolean) => {
    if (loading) return;
    if (roleOfficial && next === installer) return;
    await handleReview(
      "change_role",
      next,
      next ? "mark_installer" : "mark_non_installer",
    );
  };

  const handleAssignInstaller = async () => {
    if (loading) return;
    const installerId = window
      .prompt(
        "Assign this agent to an installer.\nPaste the installer agent UUID:",
      )
      ?.trim();
    if (!installerId) return;

    setActionLoading("assign_installer");
    setLoading(true);
    try {
      const post = async (forceTransfer: boolean) => {
        const res = await fetch(
          `/api/admin/agents/${agent.id}/assign-installer`,
          {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ installerId, forceTransfer }),
          },
        );
        const data = (await res.json()) as {
          error?: string;
          notified?: boolean;
          transferred?: boolean;
        };
        return { res, data };
      };

      let { res, data } = await post(false);
      if (res.status === 409 && data.error?.includes("AGENT_ALREADY_ON_TEAM")) {
        const ok = window.confirm(
          "This agent already has an active installer. Force transfer to the new installer?\n\nHistorical lead attribution will stay with the previous responsible installer.",
        );
        if (!ok) return;
        ({ res, data } = await post(true));
      }
      if (!res.ok) {
        throw new Error(data.error ?? "Assignment failed");
      }
      alert(
        data.notified
          ? "Assigned. Agent was notified."
          : "Assigned. Notification could not be sent — assignment still succeeded.",
      );
      router.refresh();
    } catch (err) {
      alert(err instanceof Error ? err.message : "Could not assign installer");
    } finally {
      setLoading(false);
      setActionLoading(null);
    }
  };

  const handleAirtelConnect = async (opened: boolean) => {
    setActionLoading(opened ? "connect_open" : "connect_clear");
    setLoading(true);
    try {
      const res = await fetch(`/api/admin/agents/${agent.id}/airtel-connect`, {
        method: "PATCH",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ opened, notify: opened }),
      });
      const data = (await res.json()) as {
        error?: string;
        notified?: boolean;
      };
      if (!res.ok) {
        throw new Error(data.error ?? "Update failed");
      }
      if (opened) {
        alert(
          data.notified
            ? "Marked as Connect opened. Agent was notified with setup steps."
            : "Marked as Connect opened. Notification could not be sent — check later.",
        );
      }
      router.refresh();
    } catch (err) {
      alert(err instanceof Error ? err.message : "Could not update Airtel Connect status");
    } finally {
      setLoading(false);
      setActionLoading(null);
    }
  };

  const handleRegisterAirtelConnect = async () => {
    if (loading) return;
    setActionLoading("connect_register");
    setLoading(true);
    try {
      const result = await startAirtelConnectRegistration(agent.id);
      if (!result.ok) alert(result.error);
    } finally {
      setLoading(false);
      setActionLoading(null);
    }
  };

  const getStatusActions = () => {
    switch (agent.status) {
      case "pending":
        return (
          <>
            <DropdownMenuItem
              onClick={() => handleStatusChange("approved")}
              disabled={loading}
              className="text-green-700 focus:text-green-700"
            >
              <CheckCircle2 className="mr-2 h-4 w-4" />
              Approve Agent
              <span className="ml-1 text-xs text-gray-500">(leads stay off)</span>
            </DropdownMenuItem>
            <DropdownMenuItem
              onClick={() => handleStatusChange("rejected")}
              disabled={loading}
              className="text-gray-700 focus:text-gray-700"
            >
              <XCircle className="mr-2 h-4 w-4" />
              Reject Application
            </DropdownMenuItem>
          </>
        );
      case "approved":
        return (
          <>
            <DropdownMenuItem
              onClick={() => handleStatusChange("banned")}
              disabled={loading}
              className="text-red-700 focus:text-red-700"
            >
              <Ban className="mr-2 h-4 w-4" />
              Ban User
            </DropdownMenuItem>
            <DropdownMenuItem
              onClick={() => handleStatusChange("pending")}
              disabled={loading}
              className="text-orange-700 focus:text-orange-700"
            >
              <XCircle className="mr-2 h-4 w-4" />
              Set to Pending
            </DropdownMenuItem>
          </>
        );
      case "banned":
        return (
          <DropdownMenuItem
            onClick={() => handleStatusChange("approved")}
            disabled={loading}
            className="text-green-700 focus:text-green-700"
          >
            <CheckCircle2 className="mr-2 h-4 w-4" />
            Unban Agent
            <span className="ml-1 text-xs text-gray-500">(re-enable leads after)</span>
          </DropdownMenuItem>
        );
      case "rejected":
        return (
          <DropdownMenuItem
            onClick={() => handleStatusChange("approved")}
            disabled={loading}
            className="text-green-700 focus:text-green-700"
          >
            <CheckCircle2 className="mr-2 h-4 w-4" />
            Approve Agent
            <span className="ml-1 text-xs text-gray-500">(leads stay off)</span>
          </DropdownMenuItem>
        );
      default:
        return null;
    }
  };

  const connectOpened = agent.airtel_connect_opened === true;
  const pendingRoleChange =
    typeof agent.pending_role_change_is_installer === "boolean"
      ? agent.pending_role_change_is_installer
      : !roleOfficial && typeof agent.requested_is_installer === "boolean"
        ? agent.requested_is_installer
        : null;
  const requestedRoleLabel =
    pendingRoleChange == null
      ? null
      : pendingRoleChange
        ? "Installer"
        : "Agent";

  return (
    <DropdownMenu>
      <DropdownMenuTrigger asChild>
        <Button
          variant="ghost"
          size="sm"
          disabled={loading}
          className="h-8 w-8 p-0"
        >
          <span className="sr-only">Open menu</span>
          <MoreVertical className="h-4 w-4" />
        </Button>
      </DropdownMenuTrigger>
      <DropdownMenuContent align="end" className="w-64">
        <DropdownMenuLabel>Actions</DropdownMenuLabel>
        <DropdownMenuSeparator />
        {getStatusActions()}
        <DropdownMenuSeparator />
        <DropdownMenuSub>
          <DropdownMenuSubTrigger disabled={loading} className="text-gray-800">
            <Inbox className="mr-2 h-4 w-4" />
            Inbound leads
            <span className="ml-auto pr-1 text-xs text-gray-500">
              {SCOPE_LABELS[scope] ?? scope}
            </span>
          </DropdownMenuSubTrigger>
          <DropdownMenuSubContent className="w-52">
            {LEAD_DISPATCH_SCOPES.map((value) => (
              <DropdownMenuItem
                key={value}
                disabled={loading || scope === value}
                onClick={() => void handleDispatchScope(value)}
              >
                {scope === value ? (
                  <CheckCircle2 className="mr-2 h-4 w-4 text-emerald-600" />
                ) : (
                  <span className="mr-2 inline-block h-4 w-4" />
                )}
                {actionLoading === `scope_${value}`
                  ? "Saving…"
                  : SCOPE_LABELS[value] ?? value}
              </DropdownMenuItem>
            ))}
          </DropdownMenuSubContent>
        </DropdownMenuSub>
        <DropdownMenuSeparator />
        <DropdownMenuLabel className="text-xs font-normal text-gray-500">
          Role
        </DropdownMenuLabel>
        {pendingRoleChange != null && agent.status === "approved" ? (
          <>
            <DropdownMenuItem asChild>
              <Link
                href={`/dashboard/agents/${agent.id}#work-role`}
                className="flex cursor-pointer items-center text-gray-800"
              >
                <Wrench className="mr-2 h-4 w-4" />
                Review role change request
              </Link>
            </DropdownMenuItem>
            <div className="px-2 py-1 text-xs text-gray-500">
              Requested role: {requestedRoleLabel}
            </div>
            <DropdownMenuItem
              onClick={() =>
                void handleReview(
                  "approve_role_change",
                  pendingRoleChange,
                  "approve_role_change",
                )
              }
              disabled={loading}
              className="text-green-700 focus:text-green-700"
            >
              <CheckCircle2 className="mr-2 h-4 w-4" />
              {actionLoading === "approve_role_change"
                ? "Saving…"
                : `Approve change to ${requestedRoleLabel}`}
            </DropdownMenuItem>
            <DropdownMenuItem
              onClick={() => void handleReview("reject_role_change")}
              disabled={loading}
              className="text-gray-700 focus:text-gray-700"
            >
              <XCircle className="mr-2 h-4 w-4" />
              {actionLoading === "reject_role_change"
                ? "Saving…"
                : "Reject role change"}
            </DropdownMenuItem>
          </>
        ) : pendingRoleChange != null ? (
          <>
            <DropdownMenuItem asChild>
              <Link
                href={`/dashboard/agents/${agent.id}#work-role`}
                className="flex cursor-pointer items-center text-gray-800"
              >
                <Wrench className="mr-2 h-4 w-4" />
                Review role change request
              </Link>
            </DropdownMenuItem>
            <div className="px-2 py-1 text-xs text-gray-500">
              Requested role: {requestedRoleLabel}
            </div>
          </>
        ) : (
          <>
            {(!roleOfficial || installer) ? (
              <DropdownMenuItem
                onClick={() => void handleInstaller(false)}
                disabled={loading}
                className="text-gray-800 focus:text-gray-800"
              >
                <Wrench className="mr-2 h-4 w-4" />
                {actionLoading === "mark_non_installer"
                  ? "Saving…"
                  : "Change role to Agent"}
              </DropdownMenuItem>
            ) : null}
            {(!roleOfficial || !installer) ? (
              <DropdownMenuItem
                onClick={() => void handleInstaller(true)}
                disabled={loading}
                className="text-gray-800 focus:text-gray-800"
              >
                <Wrench className="mr-2 h-4 w-4" />
                {actionLoading === "mark_installer"
                  ? "Saving…"
                  : "Change role to Installer"}
              </DropdownMenuItem>
            ) : null}
            {!installer ? (
              <DropdownMenuItem
                onClick={() => void handleAssignInstaller()}
                disabled={loading}
                className="text-gray-800 focus:text-gray-800"
              >
                <User className="mr-2 h-4 w-4" />
                {actionLoading === "assign_installer"
                  ? "Assigning…"
                  : "Assign to installer…"}
              </DropdownMenuItem>
            ) : null}
          </>
        )}
        <DropdownMenuSeparator />
        <DropdownMenuLabel className="text-xs font-normal text-gray-500">
          Airtel Connect app
        </DropdownMenuLabel>
        {isAirtelConnectEligible(agent) ? (
          <DropdownMenuItem
            onClick={() => void handleRegisterAirtelConnect()}
            disabled={loading}
            className="text-red-700 focus:text-red-700"
          >
            <Send className="mr-2 h-4 w-4" />
            {actionLoading === "connect_register"
              ? "Sending…"
              : "Register on Airtel Connect"}
          </DropdownMenuItem>
        ) : null}
        {connectOpened ? (
          <DropdownMenuItem
            onClick={() => void handleAirtelConnect(false)}
            disabled={loading}
            className="text-gray-700 focus:text-gray-700"
          >
            <Undo2 className="mr-2 h-4 w-4" />
            {actionLoading === "connect_clear"
              ? "Clearing…"
              : "Clear Connect opened"}
          </DropdownMenuItem>
        ) : (
          <DropdownMenuItem
            onClick={() => void handleAirtelConnect(true)}
            disabled={loading}
            className="text-red-700 focus:text-red-700"
          >
            <Smartphone className="mr-2 h-4 w-4" />
            {actionLoading === "connect_open"
              ? "Saving…"
              : "Mark Connect opened + notify"}
          </DropdownMenuItem>
        )}
        <DropdownMenuSeparator />
        <DropdownMenuItem asChild>
          <Link href={`/dashboard/agents/${agent.id}`} className="flex cursor-pointer items-center text-blue-700 focus:text-blue-700">
            <User className="mr-2 h-4 w-4" />
            View Profile
          </Link>
        </DropdownMenuItem>
      </DropdownMenuContent>
    </DropdownMenu>
  );
}
