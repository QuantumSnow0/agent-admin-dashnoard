"use client";

import { useCallback, useEffect } from "react";
import Link from "next/link";
import { useRouter, useSearchParams } from "next/navigation";
import { saveAgentsListReturn } from "@/lib/agents-list-return";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { Users, CheckCircle2, Clock, XCircle, Ban, ChevronLeft, ChevronRight, Search, Wrench } from "lucide-react";
import { directoryRoleDisplay } from "@/lib/user-directory";
import { AgentActions } from "@/components/agents/agent-actions";
import { AgentRatingStars } from "@/components/agents/agent-rating-stars";
import { useDebouncedSearchParam } from "@/lib/hooks/use-debounced-search-param";
import { AGENT_FILTER_KEYS } from "@/lib/agent-filters";
import { AgentFilterBuilder } from "@/app/dashboard/agents/agent-filter-builder";

const baseHref = "/dashboard/agents";

type AgentStatus = "all" | "approved" | "pending" | "rejected" | "banned";

type AgentRow = {
  id: string;
  name: string | null;
  email: string | null;
  airtel_phone: string | null;
  safaricom_phone: string | null;
  town: string | null;
  area: string | null;
  status: string;
  created_at: string | null;
  airtel_connect_opened?: boolean | null;
  airtel_connect_opened_at?: string | null;
  lead_dispatch_scope?: string | null;
  is_installer?: boolean | null;
  is_admin?: boolean | null;
  is_super_admin?: boolean | null;
  requested_is_installer?: boolean | null;
  pending_role_change_is_installer?: boolean | null;
  pending_role_change_at?: string | null;
  work_role_onboarding_at?: string | null;
  work_role_confirmed_at?: string | null;
  work_role_confirmation_source?: string | null;
  app_rating?: {
    score: number;
    created_at: string;
    opened_play_store: boolean;
  } | null;
};

const agentCards: { title: string; icon: typeof Users; cardBg: string; filter: AgentStatus }[] = [
  { title: "Registered", icon: Users, cardBg: "bg-indigo-600", filter: "all" },
  { title: "Approved", icon: CheckCircle2, cardBg: "bg-green-600", filter: "approved" },
  { title: "Pending", icon: Clock, cardBg: "bg-amber-600", filter: "pending" },
  { title: "Rejected", icon: XCircle, cardBg: "bg-orange-600", filter: "rejected" },
  { title: "Banned", icon: Ban, cardBg: "bg-red-600", filter: "banned" },
];

interface AgentsViewProps {
  agentsList: AgentRow[];
  counts: {
    registered: number;
    approved: number;
    pending: number;
    rejected: number;
    banned: number;
    installers: number;
    agents: number;
    awaitingSelection: number;
    awaitingApproval: number;
  };
  currentFilter: AgentStatus;
  currentPage: number;
  totalPages: number;
  totalFiltered: number;
  pageSize: number;
  searchQuery: string;
  townOptions: string[];
  areaOptions: string[];
}

export function AgentsView({
  agentsList,
  counts,
  currentFilter,
  currentPage,
  totalPages,
  totalFiltered,
  pageSize,
  searchQuery,
  townOptions,
  areaOptions,
}: AgentsViewProps) {
  const router = useRouter();
  const searchParams = useSearchParams();

  useEffect(() => {
    saveAgentsListReturn(searchParams.toString());
  }, [searchParams]);
  const getValue = (f: AgentStatus) =>
    f === "all" ? counts.registered : counts[f];

  const commitSearchQuery = useCallback(
    (q: string) => {
      const params = new URLSearchParams(searchParams.toString());
      if (q.trim()) {
        params.set("q", q.trim());
      } else {
        params.delete("q");
      }
      params.delete("page");
      const query = params.toString();
      router.replace(query ? `${baseHref}?${query}` : baseHref, { scroll: false });
    },
    [router, searchParams]
  );

  const { searchField } = useDebouncedSearchParam(
    searchQuery,
    commitSearchQuery
  );

  const from = totalFiltered === 0 ? 0 : (currentPage - 1) * pageSize + 1;
  const to = Math.min(currentPage * pageSize, totalFiltered);

  const params = new URLSearchParams(searchParams.toString());
  params.delete("page");
  const queryString = params.toString();
  const pageQuery = (p: number) => (queryString ? `${queryString}&page=${p}` : `page=${p}`);
  const statusValues = searchParams.getAll("status");
  const hasFilters =
    !!searchQuery ||
    !!searchParams.get("from") ||
    !!searchParams.get("to") ||
    AGENT_FILTER_KEYS.some((key) => searchParams.has(key));

  return (
    <>
      <div className="grid gap-4 grid-cols-2 lg:grid-cols-5">
        {agentCards.map(({ title, icon: Icon, cardBg, filter: cardFilter }) => {
          const isActive =
            cardFilter === "all"
              ? statusValues.length === 0
              : statusValues.length === 1 && statusValues[0] === cardFilter;
          const cardParams = new URLSearchParams(searchParams.toString());
          cardParams.delete("status");
          cardParams.delete("page");
          if (cardFilter !== "all") cardParams.set("status", cardFilter);
          const href = cardParams.toString() ? `${baseHref}?${cardParams.toString()}` : baseHref;
          return (
            <Link key={title} href={href}>
              <Card
                className={`relative gap-0 overflow-hidden rounded-none border-2 py-4 shadow-sm transition-all hover:shadow-md ${cardBg} ${isActive ? "border-white ring-2 ring-white/50" : "border-transparent"}`}
              >
                <div className="pointer-events-none absolute inset-0 bg-gradient-to-b from-white/30 via-white/5 to-transparent" aria-hidden />
                <div className="relative z-10">
                  <CardHeader className="flex flex-row items-center justify-between space-y-0 px-4 pb-2 pt-0">
                    <CardTitle className="text-xs font-medium uppercase tracking-wider text-white/90">{title}</CardTitle>
                    <div className="rounded-none bg-white/20 p-1.5">
                      <Icon className="h-4 w-4 text-white" />
                    </div>
                  </CardHeader>
                  <CardContent className="px-4 pb-0 pt-0">
                    <div className="text-xl font-bold text-white">{getValue(cardFilter)}</div>
                  </CardContent>
                </div>
              </Card>
            </Link>
          );
        })}
      </div>

      <div className="grid gap-4 grid-cols-2 lg:grid-cols-4">
        {[
          {
            title: "Approved Installers",
            value: counts.installers,
            hrefKey: "installer",
            icon: Wrench,
            cardBg: "bg-slate-700",
          },
          {
            title: "Approved Agents",
            value: counts.agents,
            hrefKey: "agent",
            icon: Users,
            cardBg: "bg-sky-700",
          },
          {
            title: "Awaiting Role Selection",
            value: counts.awaitingSelection,
            hrefKey: "awaiting_selection",
            icon: Clock,
            cardBg: "bg-zinc-600",
          },
          {
            title: "Awaiting Role Approval",
            value: counts.awaitingApproval,
            hrefKey: "awaiting_approval",
            icon: Clock,
            cardBg: "bg-amber-700",
          },
        ].map(({ title, value, hrefKey, icon: Icon, cardBg }) => {
          const isActive = searchParams.get("role") === hrefKey;
          const cardParams = new URLSearchParams(searchParams.toString());
          cardParams.delete("page");
          if (isActive) cardParams.delete("role");
          else cardParams.set("role", hrefKey);
          const href = cardParams.toString()
            ? `${baseHref}?${cardParams.toString()}`
            : baseHref;
          return (
            <Link key={title} href={href}>
              <Card
                className={`relative gap-0 overflow-hidden rounded-none border-2 py-4 shadow-sm transition-all hover:shadow-md ${cardBg} ${isActive ? "border-white ring-2 ring-white/50" : "border-transparent"}`}
              >
                <div className="pointer-events-none absolute inset-0 bg-gradient-to-b from-white/30 via-white/5 to-transparent" aria-hidden />
                <div className="relative z-10">
                  <CardHeader className="flex flex-row items-center justify-between space-y-0 px-4 pb-2 pt-0">
                    <CardTitle className="text-xs font-medium uppercase tracking-wider text-white/90">
                      {title}
                    </CardTitle>
                    <div className="rounded-none bg-white/20 p-1.5">
                      <Icon className="h-4 w-4 text-white" />
                    </div>
                  </CardHeader>
                  <CardContent className="px-4 pb-0 pt-0">
                    <div className="text-xl font-bold text-white">{value}</div>
                  </CardContent>
                </div>
              </Card>
            </Link>
          );
        })}
      </div>

      <AgentFilterBuilder towns={townOptions} areas={areaOptions} />

      <div className="flex flex-wrap items-center gap-2 rounded-lg border border-gray-200 bg-gray-50/50 px-3 py-2">
        <Search className="h-4 w-4 shrink-0 text-gray-400" />
        <input
          type="search"
          {...searchField}
          placeholder="Search name, email, phone, town, area..."
          className="h-8 w-40 shrink-0 rounded border border-gray-200 bg-white px-2.5 text-sm placeholder:text-gray-400 focus:border-indigo-500 focus:outline-none focus:ring-1 focus:ring-indigo-500 sm:w-52"
          aria-label="Search users"
        />
        {!!searchQuery && (
          <button
            type="button"
            onClick={() => commitSearchQuery("")}
            className="inline-flex h-8 items-center rounded border border-gray-200 bg-white px-3 text-sm text-gray-600 hover:bg-gray-50"
          >
            Clear search
          </button>
        )}
      </div>

      <div className="space-y-1">
        <div className="flex items-center justify-between">
          <h2 className="text-sm font-semibold uppercase tracking-wider text-gray-500">
            {statusValues.length > 1
              ? "Filtered users"
              : currentFilter === "all"
                ? "All users"
                : `${currentFilter} users`}
          </h2>
          {totalFiltered > 0 && (
            <span className="text-xs text-gray-500">
              Showing {from}–{to} of {totalFiltered}
            </span>
          )}
        </div>
        {!agentsList.length ? (
          <div className="rounded-xl border border-gray-200 bg-gray-50/50 py-12 text-center text-gray-500">
            {hasFilters
              ? "No users match the selected filters."
              : currentFilter === "all"
                ? "No users yet."
                : `No ${currentFilter} users.`}
          </div>
        ) : (
          <>
            <div className="overflow-hidden rounded-xl border border-gray-200 bg-white shadow-sm">
            <div className="grid grid-cols-12 gap-4 border-b border-gray-200 bg-gray-50/80 px-6 py-4 text-left text-xs font-semibold uppercase tracking-wider text-gray-500">
              <div className="col-span-2">Name</div>
              <div className="col-span-2">Email</div>
              <div className="col-span-2">Phone</div>
              <div className="col-span-2">Location</div>
              <div className="col-span-1">Role</div>
              <div className="col-span-1">Rating</div>
              <div className="col-span-1">Joined</div>
              <div className="col-span-1 text-right">Actions</div>
            </div>
              {agentsList.map((a) => {
                const rowBg =
                  a.status === "approved"
                    ? "bg-emerald-600"
                    : a.status === "pending"
                      ? "bg-amber-600"
                      : a.status === "rejected"
                        ? "bg-orange-600"
                        : a.status === "banned"
                          ? "bg-red-600"
                          : "bg-gray-600";
                return (
                  <div
                    key={a.id}
                    className={`grid grid-cols-12 gap-4 px-6 py-4 text-sm align-middle border-b border-white/10 last:border-b-0 text-white ${rowBg}`}
                  >
                    <div className="col-span-2 min-w-0">
                      <div className="truncate font-medium">{a.name || "—"}</div>
                      {a.airtel_connect_opened ? (
                        <div className="mt-0.5 flex flex-wrap gap-1">
                          <span className="inline-flex rounded bg-white/20 px-1.5 py-0.5 text-[10px] font-semibold uppercase tracking-wide text-white">
                            Connect opened
                          </span>
                        </div>
                      ) : null}
                    </div>
                    <div className="col-span-2 truncate text-white/90">{a.email || "—"}</div>
                    <div className="col-span-2 truncate text-white/90">
                      {[a.airtel_phone, a.safaricom_phone].filter(Boolean).join(" · ") || "—"}
                    </div>
                    <div className="col-span-2 truncate text-white/90">
                      {[a.town, a.area].filter(Boolean).join(", ") || "—"}
                    </div>
                    <div className="col-span-1 text-white/90 text-xs font-medium">
                      {(() => {
                        const role = directoryRoleDisplay(a);
                        return (
                          <>
                            <div>{role.primary}</div>
                            {role.secondary ? (
                              <div className="mt-0.5 text-[10px] font-normal text-white/80">
                                {role.secondary}
                              </div>
                            ) : null}
                          </>
                        );
                      })()}
                    </div>
                    <div className="col-span-1">
                      <AgentRatingStars score={a.app_rating?.score} />
                    </div>
                    <div className="col-span-1 text-white/90 text-xs">
                      {a.created_at
                        ? new Date(a.created_at).toLocaleDateString("en-GB", {
                            day: "numeric",
                            month: "short",
                            year: "numeric",
                          })
                        : "—"}
                    </div>
                    <div className="col-span-1 flex items-center justify-end [&_button]:text-white [&_button:hover]:bg-white/20">
                      <AgentActions
                        agent={{
                          id: a.id,
                          name: a.name ?? undefined,
                          email: a.email ?? "",
                          status: a.status,
                          is_admin: a.is_admin ?? null,
                          is_super_admin: a.is_super_admin ?? null,
                          airtel_connect_opened: a.airtel_connect_opened === true,
                          lead_dispatch_scope: a.lead_dispatch_scope ?? "none",
                          is_installer: a.is_installer !== false,
                          requested_is_installer: a.requested_is_installer ?? null,
                          pending_role_change_is_installer:
                            a.pending_role_change_is_installer ?? null,
                          work_role_confirmed_at: a.work_role_confirmed_at ?? null,
                        }}
                      />
                    </div>
                  </div>
                );
              })}
            </div>

            {totalPages > 1 && (
              <div className="flex items-center justify-between rounded-xl border border-gray-200 bg-white px-4 py-3">
                <span className="text-sm text-gray-600">
                  Page {currentPage} of {totalPages}
                </span>
                <div className="flex items-center gap-2">
                  <Link
                    href={currentPage <= 1 ? "#" : `${baseHref}?${pageQuery(currentPage - 1)}`}
                    className={`inline-flex items-center gap-1 rounded border px-3 py-1.5 text-sm font-medium transition-colors ${currentPage <= 1 ? "pointer-events-none border-gray-200 text-gray-400" : "border-gray-300 text-gray-700 hover:bg-gray-50"}`}
                    aria-disabled={currentPage <= 1}
                  >
                    <ChevronLeft className="h-4 w-4" />
                    Previous
                  </Link>
                  <Link
                    href={currentPage >= totalPages ? "#" : `${baseHref}?${pageQuery(currentPage + 1)}`}
                    className={`inline-flex items-center gap-1 rounded border px-3 py-1.5 text-sm font-medium transition-colors ${currentPage >= totalPages ? "pointer-events-none border-gray-200 text-gray-400" : "border-gray-300 text-gray-700 hover:bg-gray-50"}`}
                    aria-disabled={currentPage >= totalPages}
                  >
                    Next
                    <ChevronRight className="h-4 w-4" />
                  </Link>
                </div>
              </div>
            )}
          </>
        )}
      </div>
    </>
  );
}
