"use client";

import { useCallback } from "react";
import Link from "next/link";
import { useRouter, useSearchParams } from "next/navigation";
import { MoreVertical, Search, Users } from "lucide-react";
import { useDebouncedSearchParam } from "@/lib/hooks/use-debounced-search-param";
import type { TeamListFilter, TeamListRow } from "@/lib/admin-teams";
import { locationOf, phoneOf } from "@/lib/admin-teams";
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuTrigger,
} from "@/components/ui/dropdown-menu";

const baseHref = "/dashboard/teams";

type TeamsListProps = {
  teams: TeamListRow[];
  searchQuery: string;
  filter: TeamListFilter;
  totals: {
    installers: number;
    withMembers: number;
    empty: number;
    pendingInvites: number;
    activeMembers: number;
  };
  error: string | null;
};

const FILTERS: { key: TeamListFilter; label: string; countKey: keyof TeamsListProps["totals"] }[] = [
  { key: "all", label: "All", countKey: "installers" },
  { key: "with_members", label: "With members", countKey: "withMembers" },
  { key: "empty", label: "Empty", countKey: "empty" },
  { key: "pending_invites", label: "Pending invites", countKey: "pendingInvites" },
];

export function TeamsList({
  teams,
  searchQuery,
  filter,
  totals,
  error,
}: TeamsListProps) {
  const router = useRouter();
  const searchParams = useSearchParams();

  const commitSearchQuery = useCallback(
    (q: string) => {
      const params = new URLSearchParams(searchParams.toString());
      if (q.trim()) params.set("q", q.trim());
      else params.delete("q");
      const query = params.toString();
      router.replace(query ? `${baseHref}?${query}` : baseHref, {
        scroll: false,
      });
    },
    [router, searchParams],
  );

  const setFilter = (next: TeamListFilter) => {
    const params = new URLSearchParams(searchParams.toString());
    params.delete("view");
    if (next === "all") params.delete("filter");
    else params.set("filter", next);
    const query = params.toString();
    router.replace(query ? `${baseHref}?${query}` : baseHref, { scroll: false });
  };

  const setView = (view: "teams" | "messages") => {
    const params = new URLSearchParams(searchParams.toString());
    if (view === "teams") {
      params.delete("view");
    } else {
      params.set("view", "messages");
      params.delete("filter");
    }
    const query = params.toString();
    router.replace(query ? `${baseHref}?${query}` : baseHref, {
      scroll: false,
    });
  };

  const { searchField, resetSearchInput } = useDebouncedSearchParam(
    searchQuery,
    commitSearchQuery,
  );

  return (
    <div className="space-y-3">
      <div className="flex flex-wrap items-end justify-between gap-2">
        <div>
          <h1 className="text-xl font-bold text-gray-900">Teams</h1>
          <p className="text-xs text-gray-500">
            {totals.activeMembers} members across {totals.withMembers} teams ·{" "}
            {totals.pendingInvites} pending invites
          </p>
        </div>
      </div>

      <div className="flex flex-wrap items-center gap-1.5">
        <button
          type="button"
          onClick={() => setView("teams")}
          className="inline-flex h-8 items-center rounded-full border border-blue-600 bg-blue-600 px-3 text-xs font-semibold text-white"
        >
          Teams
        </button>
        <button
          type="button"
          onClick={() => setView("messages")}
          className="inline-flex h-8 items-center rounded-full border border-gray-200 bg-white px-3 text-xs font-semibold text-gray-700 hover:bg-gray-50"
        >
          All messages
        </button>
      </div>

      <div className="flex flex-wrap items-center gap-1.5">
        {FILTERS.map(({ key, label, countKey }) => {
          const active = filter === key;
          return (
            <button
              key={key}
              type="button"
              onClick={() => setFilter(key)}
              className={`inline-flex h-8 items-center gap-1.5 rounded-full border px-3 text-xs font-semibold transition-colors ${
                active
                  ? "border-blue-600 bg-blue-600 text-white"
                  : "border-gray-200 bg-white text-gray-700 hover:bg-gray-50"
              }`}
            >
              {label}
              <span
                className={`rounded-full px-1.5 py-0.5 text-[10px] ${
                  active ? "bg-white/20 text-white" : "bg-gray-100 text-gray-600"
                }`}
              >
                {totals[countKey]}
              </span>
            </button>
          );
        })}
      </div>

      <div className="flex flex-wrap items-center gap-2 rounded-md border border-gray-200 bg-white px-2.5 py-1.5">
        <Search className="h-3.5 w-3.5 shrink-0 text-gray-400" />
        <input
          type="search"
          {...searchField}
          placeholder="Search installer…"
          className="h-7 min-w-[12rem] flex-1 border-0 bg-transparent text-sm outline-none placeholder:text-gray-400"
          aria-label="Search teams"
        />
        {!!searchQuery && (
          <button
            type="button"
            onClick={() => {
              resetSearchInput("");
              commitSearchQuery("");
            }}
            className="text-xs text-gray-500 hover:text-gray-800"
          >
            Clear
          </button>
        )}
      </div>

      {error ? (
        <div className="rounded-md border border-red-200 bg-red-50 px-3 py-2 text-sm text-red-700">
          Could not load teams: {error}
        </div>
      ) : null}

      {!teams.length ? (
        <div className="rounded-md border border-dashed border-gray-200 py-10 text-center text-sm text-gray-500">
          {searchQuery || filter !== "all"
            ? "No teams match these filters."
            : "No installers yet."}
        </div>
      ) : (
        <div className="overflow-hidden rounded-md border border-gray-200 bg-white">
          <div className="hidden grid-cols-12 gap-2 border-b border-gray-100 bg-gray-50 px-3 py-2 text-[10px] font-semibold uppercase tracking-wider text-gray-500 md:grid">
            <div className="col-span-4">Installer</div>
            <div className="col-span-3">Contact</div>
            <div className="col-span-2">Location</div>
            <div className="col-span-1">Members</div>
            <div className="col-span-1">Invites</div>
            <div className="col-span-1 text-right">Actions</div>
          </div>
          {teams.map((team) => {
            const { installer } = team;
            return (
              <div
                key={installer.id}
                className="grid grid-cols-1 gap-1 border-b border-gray-100 px-3 py-2 text-sm last:border-b-0 hover:bg-gray-50 md:grid-cols-12 md:items-center md:gap-2"
              >
                <div className="min-w-0 md:col-span-4">
                  <Link
                    href={`${baseHref}/${installer.id}`}
                    className="truncate font-medium text-blue-700 hover:underline"
                  >
                    {installer.name || "—"}
                  </Link>
                  <div className="truncate text-[11px] text-gray-500">
                    {installer.status || "—"}
                  </div>
                </div>
                <div className="min-w-0 text-gray-700 md:col-span-3">
                  <div className="truncate text-xs">{phoneOf(installer)}</div>
                  <div className="truncate text-[11px] text-gray-500">
                    {installer.email || "—"}
                  </div>
                </div>
                <div className="truncate text-xs text-gray-700 md:col-span-2">
                  {locationOf(installer)}
                </div>
                <div className="md:col-span-1">
                  <span className="inline-flex min-w-[1.5rem] justify-center rounded bg-emerald-50 px-1.5 py-0.5 text-xs font-semibold text-emerald-700">
                    {team.activeMemberCount}
                  </span>
                </div>
                <div className="md:col-span-1">
                  <span className="inline-flex min-w-[1.5rem] justify-center rounded bg-amber-50 px-1.5 py-0.5 text-xs font-semibold text-amber-700">
                    {team.pendingInviteCount}
                  </span>
                </div>
                <div className="flex justify-end md:col-span-1">
                  <DropdownMenu>
                    <DropdownMenuTrigger className="inline-flex h-7 w-7 items-center justify-center rounded border border-gray-200 bg-white text-gray-600 hover:bg-gray-50">
                      <MoreVertical className="h-3.5 w-3.5" />
                      <span className="sr-only">Actions</span>
                    </DropdownMenuTrigger>
                    <DropdownMenuContent align="end" className="w-44">
                      <DropdownMenuItem asChild>
                        <Link href={`${baseHref}/${installer.id}`}>
                          <Users className="mr-2 h-3.5 w-3.5" />
                          Manage team
                        </Link>
                      </DropdownMenuItem>
                      <DropdownMenuItem asChild>
                        <Link href={`/dashboard/agents/${installer.id}`}>
                          Installer profile
                        </Link>
                      </DropdownMenuItem>
                      <DropdownMenuItem asChild>
                        <Link href={`${baseHref}/${installer.id}?tab=messages&msg=all`}>
                          View messages
                        </Link>
                      </DropdownMenuItem>
                      <DropdownMenuItem asChild>
                        <Link href={`${baseHref}/${installer.id}?tab=members&assign=1`}>
                          Assign agent…
                        </Link>
                      </DropdownMenuItem>
                    </DropdownMenuContent>
                  </DropdownMenu>
                </div>
              </div>
            );
          })}
        </div>
      )}
    </div>
  );
}
