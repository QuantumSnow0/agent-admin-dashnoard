import { requireDashboardAdmin } from "@/lib/utils/admin";
import {
  fetchAdminTeamsList,
  fetchAllTeamMessagesLatest,
  type TeamListFilter,
} from "@/lib/admin-teams";
import { TeamsList } from "@/components/teams/teams-list";
import { TeamsMessagesFeed } from "@/components/teams/teams-messages-feed";
import { createServiceClient } from "@/lib/supabase/service";

export const dynamic = "force-dynamic";
export const revalidate = 0;

type PageProps = {
  searchParams: Promise<{
    q?: string | string[];
    filter?: string | string[];
    view?: string | string[];
  }>;
};

function firstParam(value: string | string[] | undefined): string {
  return Array.isArray(value) ? value[0] ?? "" : value ?? "";
}

function parseFilter(raw: string): TeamListFilter {
  if (
    raw === "with_members" ||
    raw === "empty" ||
    raw === "pending_invites"
  ) {
    return raw;
  }
  return "all";
}

export default async function TeamsPage({ searchParams }: PageProps) {
  const { supabase } = await requireDashboardAdmin();
  const params = await searchParams;
  const searchQuery = firstParam(params.q).trim();
  const view = firstParam(params.view).toLowerCase() === "messages"
    ? "messages"
    : "teams";
  const filter = parseFilter(firstParam(params.filter));

  if (view === "messages") {
    let messages: Awaited<
      ReturnType<typeof fetchAllTeamMessagesLatest>
    >["messages"] = [];
    let error: string | null = null;

    try {
      const service = createServiceClient();
      const result = await fetchAllTeamMessagesLatest(service, {
        limit: 250,
        searchQuery,
      });
      messages = result.messages;
      error = result.error;
    } catch (err) {
      error = err instanceof Error ? err.message : "Failed to load messages";
    }

    return (
      <div className="space-y-6 -ml-2 -mt-6">
        <TeamsMessagesFeed
          messages={messages}
          searchQuery={searchQuery}
          error={error}
        />
      </div>
    );
  }

  const { teams, totals, error } = await fetchAdminTeamsList(supabase, {
    searchQuery,
    filter,
  });

  return (
    <div className="space-y-6 -ml-2 -mt-6">
      <TeamsList
        teams={teams}
        searchQuery={searchQuery}
        filter={filter}
        totals={totals}
        error={error}
      />
    </div>
  );
}
