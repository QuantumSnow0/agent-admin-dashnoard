"use client";

import { useCallback } from "react";
import Link from "next/link";
import { useRouter, useSearchParams } from "next/navigation";
import { Search } from "lucide-react";
import { useDebouncedSearchParam } from "@/lib/hooks/use-debounced-search-param";
import {
  formatTeamDate,
  type GlobalTeamMessageRow,
} from "@/lib/admin-teams";

const baseHref = "/dashboard/teams";

type TeamsMessagesFeedProps = {
  messages: GlobalTeamMessageRow[];
  searchQuery: string;
  error: string | null;
};

export function TeamsMessagesFeed({
  messages,
  searchQuery,
  error,
}: TeamsMessagesFeedProps) {
  const router = useRouter();
  const searchParams = useSearchParams();

  const commitSearchQuery = useCallback(
    (q: string) => {
      const params = new URLSearchParams(searchParams.toString());
      params.set("view", "messages");
      if (q.trim()) params.set("q", q.trim());
      else params.delete("q");
      params.delete("filter");
      const query = params.toString();
      router.replace(`${baseHref}?${query}`, { scroll: false });
    },
    [router, searchParams],
  );

  const { searchField, resetSearchInput } = useDebouncedSearchParam(
    searchQuery,
    commitSearchQuery,
  );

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

  return (
    <div className="space-y-3">
      <div className="flex flex-wrap items-end justify-between gap-2">
        <div>
          <h1 className="text-xl font-bold text-gray-900">Teams</h1>
          <p className="text-xs text-gray-500">
            All team chats · newest first · from → to
          </p>
        </div>
      </div>

      <div className="flex flex-wrap items-center gap-1.5">
        <button
          type="button"
          onClick={() => setView("teams")}
          className="inline-flex h-8 items-center rounded-full border border-gray-200 bg-white px-3 text-xs font-semibold text-gray-700 hover:bg-gray-50"
        >
          Teams
        </button>
        <button
          type="button"
          onClick={() => setView("messages")}
          className="inline-flex h-8 items-center rounded-full border border-blue-600 bg-blue-600 px-3 text-xs font-semibold text-white"
        >
          All messages
        </button>
      </div>

      <div className="flex flex-wrap items-center gap-2 rounded-md border border-gray-200 bg-white px-2.5 py-1.5">
        <Search className="h-3.5 w-3.5 shrink-0 text-gray-400" />
        <input
          type="search"
          {...searchField}
          placeholder="Search names or message text…"
          className="h-7 min-w-[12rem] flex-1 border-0 bg-transparent text-sm outline-none placeholder:text-gray-400"
          aria-label="Search messages"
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
          Could not load messages: {error}
        </div>
      ) : null}

      {!messages.length ? (
        <div className="rounded-md border border-dashed border-gray-200 py-10 text-center text-sm text-gray-500">
          {searchQuery
            ? "No messages match that search."
            : "No team messages yet."}
        </div>
      ) : (
        <div className="overflow-hidden rounded-md border border-gray-200 bg-white">
          <div className="border-b border-gray-100 bg-gray-50 px-3 py-2 text-[10px] font-semibold uppercase tracking-wider text-gray-500">
            Showing {messages.length} message{messages.length === 1 ? "" : "s"} ·
            latest first
          </div>
          {messages.map((msg) => (
            <div
              key={msg.id}
              className="border-b border-gray-100 px-3 py-2.5 last:border-b-0 hover:bg-gray-50"
            >
              <div className="flex flex-wrap items-baseline gap-x-2 gap-y-0.5 text-xs">
                <span className="font-semibold text-gray-900">{msg.fromName}</span>
                <span className="text-gray-400">→</span>
                <span className="font-semibold text-gray-900">{msg.toName}</span>
                <span className="text-[10px] text-gray-400">
                  ({msg.fromRole} → {msg.toRole})
                </span>
                <span className="ml-auto text-[11px] text-gray-500">
                  {formatTeamDate(msg.createdAt)}
                </span>
              </div>
              <p className="mt-1 whitespace-pre-wrap break-words text-sm text-gray-800">
                {msg.body}
              </p>
              <div className="mt-1 flex flex-wrap gap-2 text-[11px]">
                <Link
                  href={`/dashboard/teams/${msg.installerId}?tab=messages&msg=all`}
                  className="text-blue-700 hover:underline"
                >
                  Team: {msg.installerName || "installer"}
                </Link>
                <Link
                  href={`/dashboard/teams/${msg.installerId}?tab=messages&msg=threads&conversation=${msg.conversationId}`}
                  className="text-blue-700 hover:underline"
                >
                  Open thread
                </Link>
                <Link
                  href={`/dashboard/agents/${msg.agentId}`}
                  className="text-gray-500 hover:underline"
                >
                  Agent profile
                </Link>
              </div>
            </div>
          ))}
        </div>
      )}
    </div>
  );
}
