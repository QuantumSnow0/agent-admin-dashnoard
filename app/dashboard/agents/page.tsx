import Image from "next/image";
import { AgentsView } from "@/components/agents/agents-view";
import { requireDashboardAdmin } from "@/lib/utils/admin";

const PAGE_SIZE = 25;

type StatusFilter = "all" | "approved" | "pending" | "rejected" | "banned";

interface AgentsPageProps {
  searchParams: Promise<{
    [key: string]: string | string[] | undefined;
  }>;
}

function escapeSearch(q: string): string {
  return q.trim().replace(/'/g, "''");
}

function firstParam(value: string | string[] | undefined): string {
  return Array.isArray(value) ? value[0] ?? "" : value ?? "";
}

function allParams(value: string | string[] | undefined): string[] {
  return (Array.isArray(value) ? value : value ? [value] : [])
    .map((item) => item.trim())
    .filter(Boolean);
}

function applyMoneyRange<
  T extends {
    eq: (column: string, value: number) => T;
    gt: (column: string, value: number) => T;
    gte: (column: string, value: number) => T;
    lt: (column: string, value: number) => T;
  },
>(query: T, column: string, range: string): T {
  if (range === "zero") return query.eq(column, 0);
  if (range === "under_1k") return query.gt(column, 0).lt(column, 1000);
  if (range === "1k_5k") return query.gte(column, 1000).lt(column, 5000);
  if (range === "5k_plus") return query.gte(column, 5000);
  return query;
}

export default async function AgentsPage({ searchParams }: AgentsPageProps) {
  const { supabase } = await requireDashboardAdmin();
  const params = await searchParams;
  const page = Math.max(1, parseInt(firstParam(params.page) || "1", 10) || 1);
  const statuses = allParams(params.status).filter((value) =>
    ["approved", "pending", "rejected", "banned"].includes(value)
  );
  const statusFilter: StatusFilter =
    statuses.length === 1 ? (statuses[0] as StatusFilter) : "all";
  const searchQuery = firstParam(params.q).trim();
  const dateFrom = firstParam(params.from);
  const dateTo = firstParam(params.to);
  const towns = allParams(params.town);
  const areas = allParams(params.area);
  const connectFilter = firstParam(params.connect).toLowerCase();
  const roleFilter = firstParam(params.role).toLowerCase();
  const requestedRoleFilter = firstParam(params.requested_role).toLowerCase();
  const regTypeFilter = firstParam(params.reg_type).toLowerCase();
  const joinedFilter = firstParam(params.joined);
  const ratingFilter = firstParam(params.rating);
  const locationFilter = firstParam(params.location);
  const dispatchScopes = allParams(params.scope).filter((value) =>
    ["both", "airtel", "safaricom", "none"].includes(value)
  );
  const fallbackFilter = firstParam(params.fallback);
  const earningsFilter = firstParam(params.earnings);
  const balanceFilter = firstParam(params.balance);

  const [
    { count: registered },
    { count: approved },
    { count: pending },
    { count: rejected },
    { count: banned },
    { count: approvedInstallers },
    { count: approvedAgents },
    { count: awaitingSelection },
    { count: awaitingApprovalPending },
    { count: awaitingApprovalUnconfirmed },
    { data: townRows },
    { data: areaRows },
    { data: ratingFilterRows },
  ] = await Promise.all([
    supabase.from("agents").select("id", { count: "exact", head: true }),
    supabase.from("agents").select("id", { count: "exact", head: true }).eq("status", "approved"),
    supabase.from("agents").select("id", { count: "exact", head: true }).eq("status", "pending"),
    supabase.from("agents").select("id", { count: "exact", head: true }).eq("status", "rejected"),
    supabase.from("agents").select("id", { count: "exact", head: true }).eq("status", "banned"),
    supabase
      .from("agents")
      .select("id", { count: "exact", head: true })
      .not("work_role_confirmed_at", "is", null)
      .eq("is_installer", true)
      .not("is_admin", "eq", true)
      .not("is_super_admin", "eq", true),
    supabase
      .from("agents")
      .select("id", { count: "exact", head: true })
      .not("work_role_confirmed_at", "is", null)
      .eq("is_installer", false)
      .not("is_admin", "eq", true)
      .not("is_super_admin", "eq", true),
    supabase
      .from("agents")
      .select("id", { count: "exact", head: true })
      .is("work_role_confirmed_at", null)
      .is("requested_is_installer", null)
      .is("pending_role_change_is_installer", null)
      .not("is_admin", "eq", true)
      .not("is_super_admin", "eq", true),
    supabase
      .from("agents")
      .select("id", { count: "exact", head: true })
      .not("pending_role_change_is_installer", "is", null)
      .not("is_admin", "eq", true)
      .not("is_super_admin", "eq", true),
    supabase
      .from("agents")
      .select("id", { count: "exact", head: true })
      .is("work_role_confirmed_at", null)
      .not("requested_is_installer", "is", null)
      .is("pending_role_change_is_installer", null)
      .not("is_admin", "eq", true)
      .not("is_super_admin", "eq", true),
    supabase.from("agents").select("town").not("town", "is", null),
    supabase.from("agents").select("area").not("area", "is", null),
    ratingFilter
      ? supabase
          .from("app_ratings")
          .select("agent_id, score, created_at, opened_play_store")
      : Promise.resolve({ data: [] as { agent_id: string; score: number; created_at: string; opened_play_store: boolean }[] }),
  ]);

  const townOptions = Array.from(
    new Set(
      (townRows ?? [])
        .map((row) => (typeof row.town === "string" ? row.town.trim() : ""))
        .filter(Boolean),
    ),
  ).sort((a, b) => a.localeCompare(b, undefined, { sensitivity: "base" }));

  const areaOptions = Array.from(
    new Set(
      (areaRows ?? [])
        .map((row) => (typeof row.area === "string" ? row.area.trim() : ""))
        .filter(Boolean),
    ),
  ).sort((a, b) => a.localeCompare(b, undefined, { sensitivity: "base" }));

  const rangeFrom = (page - 1) * PAGE_SIZE;
  const rangeTo = rangeFrom + PAGE_SIZE - 1;

  let agentsQuery = supabase
    .from("agents")
    .select(
      "id, name, email, airtel_phone, safaricom_phone, town, area, status, created_at, airtel_connect_opened, airtel_connect_opened_at, lead_dispatch_scope, is_installer, is_admin, is_super_admin, requested_is_installer, pending_role_change_is_installer, pending_role_change_at, work_role_onboarding_at, work_role_confirmed_at, work_role_confirmation_source",
      { count: "exact" },
    )
    .order("created_at", { ascending: false });

  if (statuses.length > 0) {
    agentsQuery = agentsQuery.in("status", statuses);
  }
  if (searchQuery) {
    const escaped = escapeSearch(searchQuery);
    agentsQuery = agentsQuery.or(
      `name.ilike.%${escaped}%,email.ilike.%${escaped}%,town.ilike.%${escaped}%,area.ilike.%${escaped}%,airtel_phone.ilike.%${escaped}%,safaricom_phone.ilike.%${escaped}%`
    );
  }
  if (towns.length > 0) {
    agentsQuery = agentsQuery.in("town", towns);
  }
  if (areas.length > 0) {
    agentsQuery = agentsQuery.in("area", areas);
  }
  if (connectFilter === "opened") {
    agentsQuery = agentsQuery.eq("airtel_connect_opened", true);
  } else if (connectFilter === "not_opened") {
    agentsQuery = agentsQuery.eq("airtel_connect_opened", false);
  }
  if (roleFilter === "installer") {
    agentsQuery = agentsQuery
      .not("work_role_confirmed_at", "is", null)
      .eq("is_installer", true);
  } else if (roleFilter === "agent" || roleFilter === "non_installer") {
    agentsQuery = agentsQuery
      .not("work_role_confirmed_at", "is", null)
      .eq("is_installer", false);
  } else if (roleFilter === "awaiting_selection") {
    agentsQuery = agentsQuery
      .is("work_role_confirmed_at", null)
      .is("requested_is_installer", null)
      .is("pending_role_change_is_installer", null)
      .not("is_admin", "eq", true)
      .not("is_super_admin", "eq", true);
  } else if (roleFilter === "awaiting_approval") {
    agentsQuery = agentsQuery
      .or(
        "pending_role_change_is_installer.not.is.null,and(work_role_confirmed_at.is.null,requested_is_installer.not.is.null)",
      )
      .not("is_admin", "eq", true)
      .not("is_super_admin", "eq", true);
  }
  if (requestedRoleFilter === "installer") {
    agentsQuery = agentsQuery.eq("requested_is_installer", true);
  } else if (requestedRoleFilter === "agent") {
    agentsQuery = agentsQuery.eq("requested_is_installer", false);
  }
  if (regTypeFilter === "new") {
    agentsQuery = agentsQuery.eq("status", "pending");
  } else if (regTypeFilter === "existing") {
    agentsQuery = agentsQuery.eq("status", "approved");
  }
  if (dateFrom) {
    agentsQuery = agentsQuery.gte("created_at", `${dateFrom}T00:00:00.000Z`);
  }
  if (dateTo) {
    agentsQuery = agentsQuery.lte("created_at", `${dateTo}T23:59:59.999Z`);
  }

  const now = new Date();
  if (joinedFilter === "today") {
    const start = new Date(now);
    start.setUTCHours(0, 0, 0, 0);
    agentsQuery = agentsQuery.gte("created_at", start.toISOString());
  } else if (["7d", "30d", "90d"].includes(joinedFilter)) {
    const days = Number.parseInt(joinedFilter, 10);
    const start = new Date(now.getTime() - days * 24 * 60 * 60 * 1000);
    agentsQuery = agentsQuery.gte("created_at", start.toISOString());
  } else if (joinedFilter === "year") {
    agentsQuery = agentsQuery.gte(
      "created_at",
      new Date(Date.UTC(now.getUTCFullYear(), 0, 1)).toISOString()
    );
  }

  if (ratingFilter) {
    const ratedIds = (ratingFilterRows ?? []).map((rating) => rating.agent_id);
    if (ratingFilter === "unrated") {
      if (ratedIds.length > 0) {
        agentsQuery = agentsQuery.not("id", "in", `(${ratedIds.join(",")})`);
      }
    } else {
      const score = Number.parseInt(ratingFilter, 10);
      const matchingIds = (ratingFilterRows ?? [])
        .filter((rating) => rating.score === score)
        .map((rating) => rating.agent_id);
      agentsQuery =
        matchingIds.length > 0
          ? agentsQuery.in("id", matchingIds)
          : agentsQuery.eq("id", "00000000-0000-0000-0000-000000000000");
    }
  }

  if (locationFilter === "set") {
    agentsQuery = agentsQuery.not("working_place", "is", null);
  } else if (locationFilter === "missing") {
    agentsQuery = agentsQuery.is("working_place", null);
  }
  if (dispatchScopes.length > 0) {
    agentsQuery = agentsQuery.in("lead_dispatch_scope", dispatchScopes);
  }
  if (fallbackFilter === "yes") {
    agentsQuery = agentsQuery.eq("is_fallback_agent", true);
  } else if (fallbackFilter === "no") {
    agentsQuery = agentsQuery.eq("is_fallback_agent", false);
  }
  agentsQuery = applyMoneyRange(agentsQuery, "total_earnings", earningsFilter);
  agentsQuery = applyMoneyRange(agentsQuery, "available_balance", balanceFilter);

  let { data: agentsList, count: filteredCount, error: listError } =
    await agentsQuery.range(rangeFrom, rangeTo);
  if (listError) {
    let fallbackQuery = supabase
      .from("agents")
      .select(
        "id, name, email, airtel_phone, safaricom_phone, town, area, status, created_at, airtel_connect_opened, airtel_connect_opened_at, lead_dispatch_scope, is_installer",
        { count: "exact" },
      )
      .order("created_at", { ascending: false });
    if (statuses.length > 0) fallbackQuery = fallbackQuery.in("status", statuses);
    if (searchQuery) {
      const escaped = escapeSearch(searchQuery);
      fallbackQuery = fallbackQuery.or(
        `name.ilike.%${escaped}%,email.ilike.%${escaped}%,town.ilike.%${escaped}%,area.ilike.%${escaped}%,airtel_phone.ilike.%${escaped}%,safaricom_phone.ilike.%${escaped}%`,
      );
    }
    if (towns.length > 0) fallbackQuery = fallbackQuery.in("town", towns);
    if (areas.length > 0) fallbackQuery = fallbackQuery.in("area", areas);
    if (roleFilter === "installer") fallbackQuery = fallbackQuery.eq("is_installer", true);
    if (roleFilter === "agent" || roleFilter === "non_installer") {
      fallbackQuery = fallbackQuery.eq("is_installer", false);
    }
    if (regTypeFilter === "new") fallbackQuery = fallbackQuery.eq("status", "pending");
    if (regTypeFilter === "existing") fallbackQuery = fallbackQuery.eq("status", "approved");
    if (dateFrom) fallbackQuery = fallbackQuery.gte("created_at", `${dateFrom}T00:00:00.000Z`);
    if (dateTo) fallbackQuery = fallbackQuery.lte("created_at", `${dateTo}T23:59:59.999Z`);
    const fallback = await fallbackQuery.range(rangeFrom, rangeTo);
    agentsList = (fallback.data ?? []).map((row) => ({
      ...row,
      is_admin: null,
      is_super_admin: null,
      requested_is_installer: null,
      pending_role_change_is_installer: null,
      pending_role_change_at: null,
      work_role_onboarding_at: null,
      work_role_confirmed_at: null,
      work_role_confirmation_source: null,
    }));
    filteredCount = fallback.count;
  }

  const pageAgentIds = (agentsList ?? []).map((row) => row.id);
  const { data: pageRatings } =
    ratingFilter || pageAgentIds.length === 0
      ? { data: ratingFilterRows ?? [] }
      : await supabase
          .from("app_ratings")
          .select("agent_id, score, created_at, opened_play_store")
          .in("agent_id", pageAgentIds);

  const ratingsByAgentId = new Map(
    (pageRatings ?? []).map((rating) => [rating.agent_id, rating])
  );

  const agentsWithRatings = (agentsList ?? []).map((agentRow) => {
    const rating = ratingsByAgentId.get(agentRow.id);
    return {
      ...agentRow,
      app_rating: rating
        ? {
            score: rating.score,
            created_at: rating.created_at,
            opened_play_store: rating.opened_play_store,
          }
        : null,
    };
  });

  const totalFiltered = filteredCount ?? 0;
  const totalPages = Math.max(1, Math.ceil(totalFiltered / PAGE_SIZE));

  return (
    <div className="space-y-6 -ml-2 -mt-6">
      <div className="flex flex-row items-center gap-2">
        <Image src={"/customer-service.png"} alt="agents icon" height={22} width={22}/>
        <h1 className="text-xl font-bold tracking-tight text-gray-900">
          Users
        </h1>
      </div>

      <AgentsView
        agentsList={agentsWithRatings}
        counts={{
          registered: registered ?? 0,
          approved: approved ?? 0,
          pending: pending ?? 0,
          rejected: rejected ?? 0,
          banned: banned ?? 0,
          installers: approvedInstallers ?? 0,
          agents: approvedAgents ?? 0,
          awaitingSelection: awaitingSelection ?? 0,
          awaitingApproval:
            (awaitingApprovalPending ?? 0) + (awaitingApprovalUnconfirmed ?? 0),
        }}
        currentFilter={statusFilter}
        currentPage={page}
        totalPages={totalPages}
        totalFiltered={totalFiltered}
        pageSize={PAGE_SIZE}
        searchQuery={searchQuery}
        townOptions={townOptions}
        areaOptions={areaOptions}
      />
    </div>
  );
}
