"use client";

import { useCallback, useEffect, useMemo, useState } from "react";
import Link from "next/link";
import { useRouter, useSearchParams } from "next/navigation";
import { ArrowLeft, MoreVertical, RefreshCw } from "lucide-react";
import {
  formatTeamDate,
  locationOf,
  phoneOf,
  sourceLabel,
  type TeamAgentSummary,
  type TeamChatMessageRow,
  type TeamConversationSummary,
  type TeamInvitationRow,
  type TeamMembershipRow,
} from "@/lib/admin-teams";
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuTrigger,
} from "@/components/ui/dropdown-menu";

type AssignableAgentOption = {
  id: string;
  name: string | null;
  phone: string | null;
  town: string | null;
  county: string | null;
  isInstaller: boolean;
  currentInstallerId: string | null;
  currentInstallerName: string | null;
};

type TabKey = "members" | "invites" | "messages";

type TeamDetailProps = {
  installer: TeamAgentSummary;
  members: TeamMembershipRow[];
  invitations: TeamInvitationRow[];
  loadError: string | null;
};

const TABS: { key: TabKey; label: string }[] = [
  { key: "members", label: "Members" },
  { key: "invites", label: "Invites" },
  { key: "messages", label: "Messages" },
];

const INVITE_FILTERS = ["all", "pending", "accepted", "revoked", "expired", "declined"] as const;

function StatusPill({
  label,
  tone,
}: {
  label: string;
  tone: "green" | "amber" | "red" | "gray" | "orange";
}) {
  const tones = {
    green: "bg-emerald-50 text-emerald-700",
    amber: "bg-amber-50 text-amber-700",
    red: "bg-red-50 text-red-700",
    gray: "bg-gray-100 text-gray-700",
    orange: "bg-orange-50 text-orange-700",
  };
  return (
    <span
      className={`inline-flex rounded px-1.5 py-0.5 text-[10px] font-semibold capitalize ${tones[tone]}`}
    >
      {label}
    </span>
  );
}

function inviteTone(status: string, expiresAt: string): "green" | "amber" | "red" | "gray" | "orange" {
  const expired =
    status === "pending" && expiresAt && new Date(expiresAt).getTime() < Date.now();
  if (expired) return "orange";
  if (status === "pending") return "amber";
  if (status === "accepted") return "green";
  if (status === "declined") return "red";
  return "gray";
}

export function TeamDetail({
  installer,
  members,
  invitations,
  loadError,
}: TeamDetailProps) {
  const router = useRouter();
  const searchParams = useSearchParams();
  const tabParam = searchParams.get("tab");
  const tab: TabKey =
    tabParam === "invites" || tabParam === "messages" || tabParam === "members"
      ? tabParam
      : "members";
  const inviteFilter = (searchParams.get("invite") || "all").toLowerCase();
  const msgView =
    searchParams.get("msg") === "threads" ? "threads" : "all";
  const openAssign = searchParams.get("assign") === "1";

  const [busy, setBusy] = useState<string | null>(null);
  const [assignOpen, setAssignOpen] = useState(openAssign);
  const [agentQuery, setAgentQuery] = useState("");
  const [assignCandidates, setAssignCandidates] = useState<
    AssignableAgentOption[]
  >([]);
  const [candidatesLoading, setCandidatesLoading] = useState(false);
  const [candidatesError, setCandidatesError] = useState<string | null>(null);
  const [conversations, setConversations] = useState<TeamConversationSummary[]>(
    [],
  );
  const [selectedConversationId, setSelectedConversationId] = useState<string>(
    searchParams.get("conversation") || "",
  );
  const [messages, setMessages] = useState<TeamChatMessageRow[]>([]);
  const [allMessages, setAllMessages] = useState<TeamChatMessageRow[]>([]);
  const [messagesError, setMessagesError] = useState<string | null>(null);
  const [messagesLoading, setMessagesLoading] = useState(false);

  const setTab = (next: TabKey) => {
    const params = new URLSearchParams(searchParams.toString());
    params.set("tab", next);
    if (next !== "invites") params.delete("invite");
    if (next !== "messages") {
      params.delete("conversation");
      params.delete("msg");
    } else if (!params.get("msg")) {
      params.set("msg", "all");
    }
    params.delete("assign");
    router.replace(`/dashboard/teams/${installer.id}?${params.toString()}`, {
      scroll: false,
    });
  };

  const setMsgView = (next: "all" | "threads") => {
    const params = new URLSearchParams(searchParams.toString());
    params.set("tab", "messages");
    params.set("msg", next);
    if (next === "all") params.delete("conversation");
    router.replace(`/dashboard/teams/${installer.id}?${params.toString()}`, {
      scroll: false,
    });
  };

  const setInviteFilter = (next: string) => {
    const params = new URLSearchParams(searchParams.toString());
    params.set("tab", "invites");
    if (next === "all") params.delete("invite");
    else params.set("invite", next);
    router.replace(`/dashboard/teams/${installer.id}?${params.toString()}`, {
      scroll: false,
    });
  };

  const filteredInvites = useMemo(() => {
    return invitations.filter((invite) => {
      if (inviteFilter === "all") return true;
      const expired =
        invite.status === "pending" &&
        invite.expiresAt &&
        new Date(invite.expiresAt).getTime() < Date.now();
      if (inviteFilter === "expired") {
        return expired || invite.status === "expired";
      }
      if (inviteFilter === "pending") {
        return invite.status === "pending" && !expired;
      }
      return invite.status === inviteFilter;
    });
  }, [invitations, inviteFilter]);

  const pendingCount = invitations.filter((i) => {
    const expired =
      i.status === "pending" &&
      i.expiresAt &&
      new Date(i.expiresAt).getTime() < Date.now();
    return i.status === "pending" && !expired;
  }).length;

  const loadConversations = useCallback(async () => {
    setMessagesLoading(true);
    setMessagesError(null);
    try {
      const res = await fetch(
        `/api/admin/teams/${installer.id}/messages`,
      );
      const data = (await res.json()) as {
        conversations?: TeamConversationSummary[];
        error?: string;
      };
      if (!res.ok) throw new Error(data.error || "Failed to load conversations");
      setConversations(data.conversations ?? []);
    } catch (err) {
      setMessagesError(err instanceof Error ? err.message : "Failed to load");
      setConversations([]);
    } finally {
      setMessagesLoading(false);
    }
  }, [installer.id]);

  const loadAllLatestMessages = useCallback(async () => {
    setMessagesLoading(true);
    setMessagesError(null);
    try {
      const res = await fetch(
        `/api/admin/teams/${installer.id}/messages?view=all`,
      );
      const data = (await res.json()) as {
        messages?: TeamChatMessageRow[];
        error?: string;
      };
      if (!res.ok) throw new Error(data.error || "Failed to load messages");
      setAllMessages(data.messages ?? []);
    } catch (err) {
      setMessagesError(err instanceof Error ? err.message : "Failed to load");
      setAllMessages([]);
    } finally {
      setMessagesLoading(false);
    }
  }, [installer.id]);

  const loadMessages = useCallback(
    async (conversationId: string) => {
      if (!conversationId) {
        setMessages([]);
        return;
      }
      setMessagesLoading(true);
      setMessagesError(null);
      try {
        const res = await fetch(
          `/api/admin/teams/${installer.id}/messages?conversationId=${encodeURIComponent(conversationId)}`,
        );
        const data = (await res.json()) as {
          messages?: TeamChatMessageRow[];
          error?: string;
        };
        if (!res.ok) throw new Error(data.error || "Failed to load messages");
        setMessages(data.messages ?? []);
      } catch (err) {
        setMessagesError(err instanceof Error ? err.message : "Failed to load");
        setMessages([]);
      } finally {
        setMessagesLoading(false);
      }
    },
    [installer.id],
  );

  useEffect(() => {
    if (tab !== "messages") return;
    if (msgView === "all") {
      void loadAllLatestMessages();
      return;
    }
    void loadConversations();
  }, [tab, msgView, loadAllLatestMessages, loadConversations]);

  useEffect(() => {
    if (tab !== "messages" || msgView !== "threads" || !selectedConversationId) {
      return;
    }
    void loadMessages(selectedConversationId);
  }, [tab, msgView, selectedConversationId, loadMessages]);

  useEffect(() => {
    if (openAssign) setAssignOpen(true);
  }, [openAssign]);

  useEffect(() => {
    if (!assignOpen) return;
    let cancelled = false;
    const timer = setTimeout(() => {
      void (async () => {
        setCandidatesLoading(true);
        setCandidatesError(null);
        try {
          const params = new URLSearchParams({
            installerId: installer.id,
          });
          if (agentQuery.trim()) params.set("q", agentQuery.trim());
          if (installer.town) params.set("town", installer.town);
          const res = await fetch(
            `/api/admin/teams/available-agents?${params.toString()}`,
          );
          const data = (await res.json()) as {
            agents?: AssignableAgentOption[];
            error?: string;
          };
          if (!res.ok) throw new Error(data.error || "Failed to load agents");
          if (!cancelled) setAssignCandidates(data.agents ?? []);
        } catch (err) {
          if (!cancelled) {
            setCandidatesError(
              err instanceof Error ? err.message : "Failed to load agents",
            );
            setAssignCandidates([]);
          }
        } finally {
          if (!cancelled) setCandidatesLoading(false);
        }
      })();
    }, 200);
    return () => {
      cancelled = true;
      clearTimeout(timer);
    };
  }, [assignOpen, agentQuery, installer.id, installer.town]);

  const selectConversation = (id: string) => {
    setSelectedConversationId(id);
    const params = new URLSearchParams(searchParams.toString());
    params.set("tab", "messages");
    params.set("msg", "threads");
    params.set("conversation", id);
    router.replace(`/dashboard/teams/${installer.id}?${params.toString()}`, {
      scroll: false,
    });
  };

  const removeMember = async (agentId: string, name: string) => {
    const ok = window.confirm(
      `Remove ${name || "this agent"} from ${installer.name || "this team"}?\n\nThey will no longer be on the team. Chat history stays.`,
    );
    if (!ok) return;
    setBusy(`remove:${agentId}`);
    try {
      const res = await fetch(
        `/api/admin/teams/${installer.id}/members/${agentId}/remove`,
        { method: "POST" },
      );
      const data = (await res.json()) as { error?: string };
      if (!res.ok) throw new Error(data.error || "Remove failed");
      router.refresh();
    } catch (err) {
      alert(err instanceof Error ? err.message : "Could not remove member");
    } finally {
      setBusy(null);
    }
  };

  const revokeInvite = async (invitationId: string) => {
    const ok = window.confirm("Revoke this pending invitation?");
    if (!ok) return;
    setBusy(`revoke:${invitationId}`);
    try {
      const res = await fetch(
        `/api/admin/teams/invitations/${invitationId}/revoke`,
        { method: "POST" },
      );
      const data = (await res.json()) as { error?: string };
      if (!res.ok) throw new Error(data.error || "Revoke failed");
      router.refresh();
    } catch (err) {
      alert(err instanceof Error ? err.message : "Could not revoke invite");
    } finally {
      setBusy(null);
    }
  };

  const assignAgent = async (agentId: string, forceTransfer = false) => {
    const cleanId = agentId.trim();
    if (!cleanId) {
      alert("Select an agent to assign.");
      return;
    }
    setBusy(`assign:${cleanId}`);
    try {
      const res = await fetch(`/api/admin/teams/${installer.id}/assign`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ agentId: cleanId, forceTransfer }),
      });
      const data = (await res.json()) as { error?: string; notified?: boolean };
      if (res.status === 409 && data.error?.includes("AGENT_ALREADY_ON_TEAM")) {
        const ok = window.confirm(
          "This agent is already on another team. Force transfer here?\n\nHistorical lead attribution stays with the previous installer.",
        );
        if (!ok) return;
        setBusy(null);
        await assignAgent(cleanId, true);
        return;
      }
      if (!res.ok) throw new Error(data.error || "Assign failed");
      setAssignOpen(false);
      setAgentQuery("");
      alert(
        data.notified
          ? "Assigned. Agent was notified."
          : "Assigned. Notification could not be sent — assignment still succeeded.",
      );
      router.refresh();
    } catch (err) {
      alert(err instanceof Error ? err.message : "Could not assign agent");
    } finally {
      setBusy(null);
    }
  };

  return (
    <div className="space-y-3">
      <div>
        <Link
          href="/dashboard/teams"
          className="inline-flex items-center gap-1 text-xs text-gray-600 hover:text-gray-900"
        >
          <ArrowLeft className="h-3.5 w-3.5" />
          Teams
        </Link>
        <div className="mt-1.5 flex flex-wrap items-start justify-between gap-2">
          <div className="min-w-0">
            <h1 className="truncate text-xl font-bold text-gray-900">
              {installer.name || "Installer team"}
            </h1>
            <p className="truncate text-xs text-gray-500">
              {locationOf(installer)} · {phoneOf(installer)}
              {installer.email ? ` · ${installer.email}` : ""}
            </p>
          </div>
          <div className="flex flex-wrap items-center gap-1.5">
            <button
              type="button"
              onClick={() => setAssignOpen((v) => !v)}
              className="h-8 rounded border border-blue-600 bg-blue-600 px-2.5 text-xs font-semibold text-white hover:bg-blue-700"
            >
              Assign agent
            </button>
            <Link
              href={`/dashboard/agents/${installer.id}`}
              className="inline-flex h-8 items-center rounded border border-gray-200 bg-white px-2.5 text-xs font-medium text-gray-700 hover:bg-gray-50"
            >
              Profile
            </Link>
          </div>
        </div>
      </div>

      <div className="grid grid-cols-3 gap-2">
        <div className="rounded-md border border-gray-200 bg-white px-3 py-2">
          <div className="text-[10px] font-semibold uppercase tracking-wider text-gray-500">
            Members
          </div>
          <div className="text-lg font-bold text-gray-900">{members.length}</div>
        </div>
        <div className="rounded-md border border-gray-200 bg-white px-3 py-2">
          <div className="text-[10px] font-semibold uppercase tracking-wider text-gray-500">
            Pending
          </div>
          <div className="text-lg font-bold text-gray-900">{pendingCount}</div>
        </div>
        <div className="rounded-md border border-gray-200 bg-white px-3 py-2">
          <div className="text-[10px] font-semibold uppercase tracking-wider text-gray-500">
            Invites
          </div>
          <div className="text-lg font-bold text-gray-900">
            {invitations.length}
          </div>
        </div>
      </div>

      {assignOpen ? (
        <div className="rounded-md border border-blue-200 bg-blue-50/60 px-3 py-2.5">
          <div className="flex items-center justify-between gap-2">
            <div className="text-xs font-semibold text-blue-900">
              Assign agent to {installer.name || "this team"}
            </div>
            <button
              type="button"
              onClick={() => setAssignOpen(false)}
              className="h-7 rounded border border-gray-200 bg-white px-2.5 text-xs text-gray-700 hover:bg-gray-50"
            >
              Close
            </button>
          </div>
          <div className="mt-1.5 flex flex-wrap gap-2">
            <input
              value={agentQuery}
              onChange={(e) => setAgentQuery(e.target.value)}
              placeholder="Search by name, phone, town, or paste UUID…"
              className="h-8 min-w-[16rem] flex-1 rounded border border-blue-200 bg-white px-2.5 text-sm outline-none focus:border-blue-500"
            />
          </div>
          <p className="mt-1 text-[11px] text-blue-800/80">
            Unassigned agents in {installer.town || "the same area"} appear first.
            If an agent is already on another team, you will be asked to confirm transfer.
          </p>
          {candidatesError ? (
            <div className="mt-2 rounded border border-red-200 bg-red-50 px-2.5 py-1.5 text-xs text-red-700">
              {candidatesError}
            </div>
          ) : null}
          <div className="mt-2 max-h-60 overflow-y-auto rounded border border-blue-100 bg-white">
            {candidatesLoading ? (
              <div className="px-3 py-4 text-center text-xs text-gray-500">
                Searching agents…
              </div>
            ) : !assignCandidates.length ? (
              <div className="px-3 py-4 text-center text-xs text-gray-500">
                No matching approved agents found.
              </div>
            ) : (
              assignCandidates.map((cand) => {
                const isBusy = busy === `assign:${cand.id}`;
                const loc =
                  [cand.town, cand.county].filter(Boolean).join(", ") || "—";
                return (
                  <div
                    key={cand.id}
                    className="flex flex-wrap items-center gap-2 border-b border-gray-100 px-2.5 py-2 text-xs last:border-b-0"
                  >
                    <div className="min-w-0 flex-1">
                      <div className="flex flex-wrap items-center gap-1.5">
                        <span className="font-semibold text-gray-900">
                          {cand.name || "Unnamed agent"}
                        </span>
                        {cand.currentInstallerName ? (
                          <span className="rounded bg-amber-50 px-1.5 py-0.5 text-[10px] font-medium text-amber-800">
                            On {cand.currentInstallerName}
                          </span>
                        ) : (
                          <span className="rounded bg-emerald-50 px-1.5 py-0.5 text-[10px] font-medium text-emerald-700">
                            Unassigned
                          </span>
                        )}
                      </div>
                      <div className="truncate text-[11px] text-gray-500">
                        {cand.phone || "No phone"} · {loc}
                      </div>
                    </div>
                    <button
                      type="button"
                      disabled={busy !== null}
                      onClick={() => void assignAgent(cand.id, false)}
                      className="h-7 rounded bg-blue-600 px-2.5 text-[11px] font-semibold text-white hover:bg-blue-700 disabled:opacity-60"
                    >
                      {isBusy
                        ? "Assigning…"
                        : cand.currentInstallerName
                          ? "Transfer"
                          : "Assign"}
                    </button>
                  </div>
                );
              })
            )}
          </div>
        </div>
      ) : null}

      {loadError ? (
        <div className="rounded-md border border-amber-200 bg-amber-50 px-3 py-2 text-xs text-amber-800">
          Some data may be incomplete: {loadError}
        </div>
      ) : null}

      <div className="flex flex-wrap items-center gap-1 border-b border-gray-200 pb-0">
        {TABS.map(({ key, label }) => {
          const active = tab === key;
          const count =
            key === "members"
              ? members.length
              : key === "invites"
                ? invitations.length
                : conversations.length || undefined;
          return (
            <button
              key={key}
              type="button"
              onClick={() => setTab(key)}
              className={`-mb-px inline-flex h-8 items-center gap-1.5 border-b-2 px-3 text-xs font-semibold ${
                active
                  ? "border-blue-600 text-blue-700"
                  : "border-transparent text-gray-600 hover:text-gray-900"
              }`}
            >
              {label}
              {typeof count === "number" ? (
                <span className="rounded bg-gray-100 px-1.5 py-0.5 text-[10px] text-gray-600">
                  {count}
                </span>
              ) : null}
            </button>
          );
        })}
      </div>

      {tab === "members" ? (
        <div className="overflow-hidden rounded-md border border-gray-200 bg-white">
          {!members.length ? (
            <div className="py-8 text-center text-sm text-gray-500">
              No active members.
            </div>
          ) : (
            members.map((member) => {
              const agent = member.agent;
              return (
                <div
                  key={member.id}
                  className="flex flex-wrap items-center gap-2 border-b border-gray-100 px-3 py-2 text-sm last:border-b-0"
                >
                  <div className="min-w-0 flex-1">
                    {agent ? (
                      <Link
                        href={`/dashboard/agents/${agent.id}`}
                        className="font-medium text-blue-700 hover:underline"
                      >
                        {agent.name || "—"}
                      </Link>
                    ) : (
                      <span className="font-medium">Unknown agent</span>
                    )}
                    <div className="truncate text-[11px] text-gray-500">
                      {phoneOf(agent)} · {locationOf(agent)} ·{" "}
                      {sourceLabel(member.source)} · joined{" "}
                      {formatTeamDate(member.startedAt)}
                    </div>
                  </div>
                  <DropdownMenu>
                    <DropdownMenuTrigger className="inline-flex h-7 w-7 items-center justify-center rounded border border-gray-200 text-gray-600 hover:bg-gray-50">
                      <MoreVertical className="h-3.5 w-3.5" />
                    </DropdownMenuTrigger>
                    <DropdownMenuContent align="end">
                      {agent ? (
                        <DropdownMenuItem asChild>
                          <Link href={`/dashboard/agents/${agent.id}`}>
                            Open profile
                          </Link>
                        </DropdownMenuItem>
                      ) : null}
                      <DropdownMenuItem asChild>
                        <Link
                          href={`/dashboard/teams/${installer.id}?tab=messages`}
                        >
                          Messages
                        </Link>
                      </DropdownMenuItem>
                      <DropdownMenuItem
                        disabled={busy === `remove:${member.agentId}`}
                        onClick={() =>
                          void removeMember(
                            member.agentId,
                            agent?.name || "agent",
                          )
                        }
                        className="text-red-700 focus:text-red-700"
                      >
                        {busy === `remove:${member.agentId}`
                          ? "Removing…"
                          : "Remove from team"}
                      </DropdownMenuItem>
                    </DropdownMenuContent>
                  </DropdownMenu>
                </div>
              );
            })
          )}
        </div>
      ) : null}

      {tab === "invites" ? (
        <div className="space-y-2">
          <div className="flex flex-wrap gap-1">
            {INVITE_FILTERS.map((key) => {
              const active = inviteFilter === key;
              return (
                <button
                  key={key}
                  type="button"
                  onClick={() => setInviteFilter(key)}
                  className={`h-7 rounded-full border px-2.5 text-[11px] font-semibold capitalize ${
                    active
                      ? "border-blue-600 bg-blue-600 text-white"
                      : "border-gray-200 bg-white text-gray-700 hover:bg-gray-50"
                  }`}
                >
                  {key.replace("_", " ")}
                </button>
              );
            })}
          </div>
          <div className="overflow-hidden rounded-md border border-gray-200 bg-white">
            {!filteredInvites.length ? (
              <div className="py-8 text-center text-sm text-gray-500">
                No invitations in this filter.
              </div>
            ) : (
              filteredInvites.map((invite) => {
                const expired =
                  invite.status === "pending" &&
                  invite.expiresAt &&
                  new Date(invite.expiresAt).getTime() < Date.now();
                const label = expired ? "expired" : invite.status;
                return (
                  <div
                    key={invite.id}
                    className="flex flex-wrap items-center gap-2 border-b border-gray-100 px-3 py-2 text-sm last:border-b-0"
                  >
                    <div className="min-w-0 flex-1">
                      {invite.invitee ? (
                        <Link
                          href={`/dashboard/agents/${invite.invitee.id}`}
                          className="font-medium text-blue-700 hover:underline"
                        >
                          {invite.invitee.name || "—"}
                        </Link>
                      ) : (
                        <span className="font-medium">Open invite</span>
                      )}
                      <div className="truncate text-[11px] text-gray-500">
                        {invite.shortCode ? (
                          <span className="font-mono">{invite.shortCode}</span>
                        ) : (
                          "No code"
                        )}{" "}
                        · created {formatTeamDate(invite.createdAt)} · expires{" "}
                        {formatTeamDate(invite.expiresAt)}
                      </div>
                    </div>
                    <StatusPill
                      label={label}
                      tone={inviteTone(invite.status, invite.expiresAt)}
                    />
                    {invite.status === "pending" && !expired ? (
                      <button
                        type="button"
                        disabled={busy === `revoke:${invite.id}`}
                        onClick={() => void revokeInvite(invite.id)}
                        className="h-7 rounded border border-red-200 px-2 text-[11px] font-semibold text-red-700 hover:bg-red-50 disabled:opacity-60"
                      >
                        {busy === `revoke:${invite.id}` ? "…" : "Revoke"}
                      </button>
                    ) : null}
                  </div>
                );
              })
            )}
          </div>
        </div>
      ) : null}

      {tab === "messages" ? (
        <div className="space-y-2">
          <div className="flex flex-wrap items-center gap-1">
            <button
              type="button"
              onClick={() => setMsgView("all")}
              className={`h-7 rounded-full border px-2.5 text-[11px] font-semibold ${
                msgView === "all"
                  ? "border-blue-600 bg-blue-600 text-white"
                  : "border-gray-200 bg-white text-gray-700 hover:bg-gray-50"
              }`}
            >
              All (latest first)
            </button>
            <button
              type="button"
              onClick={() => setMsgView("threads")}
              className={`h-7 rounded-full border px-2.5 text-[11px] font-semibold ${
                msgView === "threads"
                  ? "border-blue-600 bg-blue-600 text-white"
                  : "border-gray-200 bg-white text-gray-700 hover:bg-gray-50"
              }`}
            >
              By thread
            </button>
            <button
              type="button"
              onClick={() =>
                void (msgView === "all"
                  ? loadAllLatestMessages()
                  : loadConversations())
              }
              className="ml-auto inline-flex h-7 items-center gap-1 rounded border border-gray-200 px-2 text-[11px] text-gray-600 hover:bg-gray-50"
            >
              <RefreshCw className="h-3 w-3" />
              Refresh
            </button>
          </div>

          {msgView === "all" ? (
            <div className="flex min-h-[20rem] flex-col overflow-hidden rounded-md border border-gray-200 bg-white">
              <div className="border-b border-gray-100 px-3 py-1.5 text-[10px] font-semibold uppercase tracking-wider text-gray-500">
                All messages · newest first
                {allMessages.length ? ` · ${allMessages.length}` : ""}
              </div>
              {messagesError ? (
                <div className="px-3 py-2 text-xs text-red-700">
                  {messagesError}
                </div>
              ) : null}
              {messagesLoading && !allMessages.length ? (
                <div className="flex flex-1 items-center justify-center px-3 text-sm text-gray-500">
                  Loading messages…
                </div>
              ) : !allMessages.length ? (
                <div className="flex flex-1 items-center justify-center px-3 text-sm text-gray-500">
                  No messages yet.
                </div>
              ) : (
                <div className="flex-1 space-y-2 overflow-y-auto px-3 py-3">
                  {allMessages.map((msg) => {
                    const fromInstaller = msg.senderId === installer.id;
                    return (
                      <div
                        key={msg.id}
                        className={`max-w-[90%] rounded-md px-2.5 py-1.5 text-sm ${
                          fromInstaller
                            ? "ml-auto bg-blue-600 text-white"
                            : "bg-gray-100 text-gray-900"
                        }`}
                      >
                        <div className="whitespace-pre-wrap break-words">
                          {msg.body}
                        </div>
                        <div
                          className={`mt-0.5 text-[10px] ${
                            fromInstaller ? "text-blue-100" : "text-gray-500"
                          }`}
                        >
                          {fromInstaller
                            ? "Installer"
                            : msg.agentName || "Agent"}{" "}
                          · {formatTeamDate(msg.createdAt)}
                          {msg.conversationId ? (
                            <>
                              {" · "}
                              <button
                                type="button"
                                className={`underline ${
                                  fromInstaller
                                    ? "text-blue-100"
                                    : "text-blue-700"
                                }`}
                                onClick={() =>
                                  selectConversation(msg.conversationId)
                                }
                              >
                                open thread
                              </button>
                            </>
                          ) : null}
                        </div>
                      </div>
                    );
                  })}
                </div>
              )}
            </div>
          ) : (
            <div className="grid gap-2 lg:grid-cols-[14rem_minmax(0,1fr)]">
              <div className="overflow-hidden rounded-md border border-gray-200 bg-white">
                <div className="border-b border-gray-100 px-2.5 py-1.5 text-[10px] font-semibold uppercase tracking-wider text-gray-500">
                  Threads
                </div>
                {messagesLoading && !conversations.length ? (
                  <div className="px-3 py-6 text-center text-xs text-gray-500">
                    Loading…
                  </div>
                ) : !conversations.length ? (
                  <div className="px-3 py-6 text-center text-xs text-gray-500">
                    No chat threads yet.
                  </div>
                ) : (
                  conversations.map((convo) => {
                    const active = selectedConversationId === convo.id;
                    return (
                      <button
                        key={convo.id}
                        type="button"
                        onClick={() => selectConversation(convo.id)}
                        className={`block w-full border-b border-gray-100 px-2.5 py-2 text-left last:border-b-0 ${
                          active ? "bg-blue-50" : "hover:bg-gray-50"
                        }`}
                      >
                        <div className="truncate text-xs font-semibold text-gray-900">
                          {convo.agent?.name || "Agent"}
                        </div>
                        <div className="truncate text-[10px] text-gray-500">
                          {convo.messageCount} msgs
                          {convo.lastMessageAt
                            ? ` · ${formatTeamDate(convo.lastMessageAt)}`
                            : ""}
                        </div>
                        {convo.lastBody ? (
                          <div className="mt-0.5 truncate text-[11px] text-gray-600">
                            {convo.lastBody}
                          </div>
                        ) : null}
                      </button>
                    );
                  })
                )}
              </div>

              <div className="flex min-h-[20rem] flex-col overflow-hidden rounded-md border border-gray-200 bg-white">
                <div className="border-b border-gray-100 px-3 py-1.5 text-[10px] font-semibold uppercase tracking-wider text-gray-500">
                  Conversation
                </div>
                {messagesError ? (
                  <div className="px-3 py-2 text-xs text-red-700">
                    {messagesError}
                  </div>
                ) : null}
                {!selectedConversationId ? (
                  <div className="flex flex-1 items-center justify-center px-3 text-sm text-gray-500">
                    Select a thread to read messages.
                  </div>
                ) : messagesLoading && !messages.length ? (
                  <div className="flex flex-1 items-center justify-center px-3 text-sm text-gray-500">
                    Loading messages…
                  </div>
                ) : !messages.length ? (
                  <div className="flex flex-1 items-center justify-center px-3 text-sm text-gray-500">
                    No messages in this thread.
                  </div>
                ) : (
                  <div className="flex-1 space-y-2 overflow-y-auto px-3 py-3">
                    {messages.map((msg) => {
                      const fromInstaller = msg.senderId === installer.id;
                      return (
                        <div
                          key={msg.id}
                          className={`max-w-[85%] rounded-md px-2.5 py-1.5 text-sm ${
                            fromInstaller
                              ? "ml-auto bg-blue-600 text-white"
                              : "bg-gray-100 text-gray-900"
                          }`}
                        >
                          <div className="whitespace-pre-wrap break-words">
                            {msg.body}
                          </div>
                          <div
                            className={`mt-0.5 text-[10px] ${
                              fromInstaller ? "text-blue-100" : "text-gray-500"
                            }`}
                          >
                            {fromInstaller ? "Installer" : "Agent"} ·{" "}
                            {formatTeamDate(msg.createdAt)}
                          </div>
                        </div>
                      );
                    })}
                  </div>
                )}
              </div>
            </div>
          )}
        </div>
      ) : null}
    </div>
  );
}
