import type { SupabaseClient } from "@supabase/supabase-js";

export type TeamAgentSummary = {
  id: string;
  name: string | null;
  email: string | null;
  airtel_phone: string | null;
  safaricom_phone: string | null;
  town: string | null;
  area: string | null;
  status: string | null;
};

export type TeamListFilter = "all" | "with_members" | "empty" | "pending_invites";

export type TeamListRow = {
  installer: TeamAgentSummary;
  activeMemberCount: number;
  pendingInviteCount: number;
};

export type TeamMembershipRow = {
  id: string;
  agentId: string;
  status: string;
  source: string;
  startedAt: string;
  endedAt: string | null;
  agent: TeamAgentSummary | null;
};

export type TeamInvitationRow = {
  id: string;
  status: string;
  expiresAt: string;
  createdAt: string;
  shortCode: string | null;
  inviteeAgentId: string | null;
  invitee: TeamAgentSummary | null;
};

export type TeamConversationSummary = {
  id: string;
  agentId: string;
  agent: TeamAgentSummary | null;
  messageCount: number;
  lastMessageAt: string | null;
  lastBody: string | null;
};

export type TeamChatMessageRow = {
  id: string;
  conversationId: string;
  senderId: string;
  body: string;
  createdAt: string;
  agentId?: string | null;
  agentName?: string | null;
};

export type GlobalTeamMessageRow = {
  id: string;
  conversationId: string;
  senderId: string;
  body: string;
  createdAt: string;
  installerId: string;
  installerName: string | null;
  agentId: string;
  agentName: string | null;
  fromName: string;
  toName: string;
  fromRole: "installer" | "agent";
  toRole: "installer" | "agent";
};

function asAgent(row: unknown): TeamAgentSummary | null {
  if (!row || typeof row !== "object") return null;
  const a = row as Record<string, unknown>;
  if (typeof a.id !== "string") return null;
  return {
    id: a.id,
    name: typeof a.name === "string" ? a.name : null,
    email: typeof a.email === "string" ? a.email : null,
    airtel_phone: typeof a.airtel_phone === "string" ? a.airtel_phone : null,
    safaricom_phone:
      typeof a.safaricom_phone === "string" ? a.safaricom_phone : null,
    town: typeof a.town === "string" ? a.town : null,
    area: typeof a.area === "string" ? a.area : null,
    status: typeof a.status === "string" ? a.status : null,
  };
}

export function phoneOf(agent: TeamAgentSummary | null | undefined): string {
  return agent?.airtel_phone || agent?.safaricom_phone || "—";
}

export function locationOf(agent: TeamAgentSummary | null | undefined): string {
  return [agent?.town, agent?.area].filter(Boolean).join(" · ") || "—";
}

export function formatTeamDate(value: string | null | undefined): string {
  if (!value) return "—";
  const d = new Date(value);
  if (Number.isNaN(d.getTime())) return "—";
  return d.toLocaleString("en-KE", {
    year: "numeric",
    month: "short",
    day: "numeric",
    hour: "2-digit",
    minute: "2-digit",
  });
}

export function sourceLabel(source: string): string {
  if (source === "admin_assign") return "Admin";
  if (source === "invite_accept") return "Invite";
  if (source === "transfer") return "Transfer";
  return source || "—";
}

export async function fetchAdminTeamsList(
  supabase: SupabaseClient,
  options: { searchQuery?: string; filter?: TeamListFilter } = {},
): Promise<{
  teams: TeamListRow[];
  totals: {
    installers: number;
    withMembers: number;
    empty: number;
    pendingInvites: number;
    activeMembers: number;
  };
  error: string | null;
}> {
  const q = (options.searchQuery ?? "").trim();
  const filter = options.filter ?? "all";

  let installersQuery = supabase
    .from("agents")
    .select(
      "id, name, email, airtel_phone, safaricom_phone, town, area, status",
    )
    .eq("is_installer", true)
    .not("is_admin", "eq", true)
    .not("is_super_admin", "eq", true)
    .order("name", { ascending: true });

  if (q) {
    const escaped = q.replace(/'/g, "''");
    installersQuery = installersQuery.or(
      `name.ilike.%${escaped}%,email.ilike.%${escaped}%,airtel_phone.ilike.%${escaped}%,safaricom_phone.ilike.%${escaped}%,town.ilike.%${escaped}%,area.ilike.%${escaped}%`,
    );
  }

  const [
    { data: installers, error: installersError },
    { data: memberships, error: membershipsError },
    { data: invitations, error: invitationsError },
  ] = await Promise.all([
    installersQuery,
    supabase
      .from("installer_team_memberships")
      .select("installer_id")
      .eq("status", "active"),
    supabase
      .from("installer_team_invitations")
      .select("installer_id")
      .eq("status", "pending"),
  ]);

  if (installersError || membershipsError || invitationsError) {
    return {
      teams: [],
      totals: {
        installers: 0,
        withMembers: 0,
        empty: 0,
        pendingInvites: 0,
        activeMembers: 0,
      },
      error:
        installersError?.message ||
        membershipsError?.message ||
        invitationsError?.message ||
        "Failed to load teams",
    };
  }

  const memberCounts = new Map<string, number>();
  for (const row of memberships ?? []) {
    const id = String((row as { installer_id: string }).installer_id);
    memberCounts.set(id, (memberCounts.get(id) ?? 0) + 1);
  }

  const inviteCounts = new Map<string, number>();
  for (const row of invitations ?? []) {
    const id = String((row as { installer_id: string }).installer_id);
    inviteCounts.set(id, (inviteCounts.get(id) ?? 0) + 1);
  }

  const allTeams: TeamListRow[] = (installers ?? []).map((installer) => {
    const summary = asAgent(installer)!;
    return {
      installer: summary,
      activeMemberCount: memberCounts.get(summary.id) ?? 0,
      pendingInviteCount: inviteCounts.get(summary.id) ?? 0,
    };
  });

  const totals = {
    installers: allTeams.length,
    withMembers: allTeams.filter((t) => t.activeMemberCount > 0).length,
    empty: allTeams.filter((t) => t.activeMemberCount === 0).length,
    pendingInvites: allTeams.reduce((sum, t) => sum + t.pendingInviteCount, 0),
    activeMembers: allTeams.reduce((sum, t) => sum + t.activeMemberCount, 0),
  };

  const teams = allTeams.filter((team) => {
    if (filter === "with_members") return team.activeMemberCount > 0;
    if (filter === "empty") return team.activeMemberCount === 0;
    if (filter === "pending_invites") return team.pendingInviteCount > 0;
    return true;
  });

  return { teams, totals, error: null };
}

export async function fetchAdminTeamDetail(
  supabase: SupabaseClient,
  installerId: string,
): Promise<{
  installer: TeamAgentSummary | null;
  members: TeamMembershipRow[];
  invitations: TeamInvitationRow[];
  error: string | null;
}> {
  const { data: installerRow, error: installerError } = await supabase
    .from("agents")
    .select(
      "id, name, email, airtel_phone, safaricom_phone, town, area, status, is_installer",
    )
    .eq("id", installerId)
    .maybeSingle();

  if (installerError) {
    return {
      installer: null,
      members: [],
      invitations: [],
      error: installerError.message,
    };
  }
  if (!installerRow || installerRow.is_installer !== true) {
    return { installer: null, members: [], invitations: [], error: null };
  }

  const installer = asAgent(installerRow)!;

  const { data: plainMemberships, error: membershipError } = await supabase
    .from("installer_team_memberships")
    .select("id, agent_id, status, source, started_at, ended_at")
    .eq("installer_id", installerId)
    .eq("status", "active")
    .order("started_at", { ascending: false });

  const invitations = await fetchInvitations(supabase, installerId);

  if (membershipError) {
    return {
      installer,
      members: [],
      invitations: invitations.rows,
      error: membershipError.message,
    };
  }

  const agentIds = [
    ...new Set((plainMemberships ?? []).map((m) => String(m.agent_id))),
  ];
  const agentMap = await loadAgentsById(supabase, agentIds);

  const members: TeamMembershipRow[] = (plainMemberships ?? []).map((m) => ({
    id: m.id,
    agentId: m.agent_id,
    status: m.status,
    source: m.source,
    startedAt: m.started_at,
    endedAt: m.ended_at,
    agent: agentMap.get(m.agent_id) ?? null,
  }));

  return {
    installer,
    members,
    invitations: invitations.rows,
    error: invitations.error,
  };
}

async function loadAgentsById(
  supabase: SupabaseClient,
  ids: string[],
): Promise<Map<string, TeamAgentSummary>> {
  const agentMap = new Map<string, TeamAgentSummary>();
  if (!ids.length) return agentMap;
  const { data: agents } = await supabase
    .from("agents")
    .select(
      "id, name, email, airtel_phone, safaricom_phone, town, area, status",
    )
    .in("id", ids);
  for (const a of agents ?? []) {
    const summary = asAgent(a);
    if (summary) agentMap.set(summary.id, summary);
  }
  return agentMap;
}

async function fetchInvitations(
  supabase: SupabaseClient,
  installerId: string,
): Promise<{ rows: TeamInvitationRow[]; error: string | null }> {
  type InvitePlain = {
    id: string;
    status: string;
    expires_at: string;
    created_at: string;
    invitee_agent_id: string | null;
    short_code?: string | null;
  };

  let rows: InvitePlain[] | null = null;
  let errorMessage: string | null = null;

  const withCode = await supabase
    .from("installer_team_invitations")
    .select("id, status, expires_at, created_at, invitee_agent_id, short_code")
    .eq("installer_id", installerId)
    .order("created_at", { ascending: false })
    .limit(150);

  if (!withCode.error) {
    rows = (withCode.data ?? []) as InvitePlain[];
  } else {
    const plain = await supabase
      .from("installer_team_invitations")
      .select("id, status, expires_at, created_at, invitee_agent_id")
      .eq("installer_id", installerId)
      .order("created_at", { ascending: false })
      .limit(150);

    if (plain.error) {
      return { rows: [], error: plain.error.message };
    }
    rows = (plain.data ?? []) as InvitePlain[];
    if (!/short_code/i.test(withCode.error.message)) {
      errorMessage = withCode.error.message;
    }
  }

  const inviteeIds = [
    ...new Set(
      (rows ?? [])
        .map((r) => r.invitee_agent_id)
        .filter((id): id is string => Boolean(id)),
    ),
  ];
  const agentMap = await loadAgentsById(supabase, inviteeIds);

  return {
    rows: (rows ?? []).map((row) => ({
      id: row.id,
      status: row.status,
      expiresAt: row.expires_at,
      createdAt: row.created_at,
      shortCode: typeof row.short_code === "string" ? row.short_code : null,
      inviteeAgentId: row.invitee_agent_id,
      invitee: row.invitee_agent_id
        ? agentMap.get(row.invitee_agent_id) ?? null
        : null,
    })),
    error: errorMessage,
  };
}

/** Service-role read of team chat for an installer (admin dashboard only). */
export async function fetchInstallerTeamConversations(
  service: SupabaseClient,
  installerId: string,
): Promise<{ conversations: TeamConversationSummary[]; error: string | null }> {
  const { data: convos, error } = await service
    .from("team_chat_conversations")
    .select("id, agent_id, created_at")
    .eq("installer_id", installerId)
    .order("created_at", { ascending: false });

  if (error) {
    return { conversations: [], error: error.message };
  }
  if (!convos?.length) {
    return { conversations: [], error: null };
  }

  const agentIds = [...new Set(convos.map((c) => String(c.agent_id)))];
  const agentMap = await loadAgentsById(service, agentIds);
  const conversationIds = convos.map((c) => c.id);

  const { data: messages, error: messagesError } = await service
    .from("team_chat_messages")
    .select("id, conversation_id, body, created_at")
    .in("conversation_id", conversationIds)
    .order("created_at", { ascending: false })
    .limit(500);

  if (messagesError) {
    return { conversations: [], error: messagesError.message };
  }

  const latestByConvo = new Map<
    string,
    { body: string; createdAt: string; count: number }
  >();
  for (const msg of messages ?? []) {
    const cid = String(msg.conversation_id);
    const existing = latestByConvo.get(cid);
    if (!existing) {
      latestByConvo.set(cid, {
        body: String(msg.body ?? ""),
        createdAt: String(msg.created_at),
        count: 1,
      });
    } else {
      existing.count += 1;
    }
  }

  // Counts above only cover the last 500 messages; fetch exact counts per convo.
  const countMap = new Map<string, number>();
  await Promise.all(
    conversationIds.map(async (cid) => {
      const { count } = await service
        .from("team_chat_messages")
        .select("id", { count: "exact", head: true })
        .eq("conversation_id", cid);
      countMap.set(cid, count ?? 0);
    }),
  );

  const conversations: TeamConversationSummary[] = convos
    .map((c) => {
      const latest = latestByConvo.get(c.id);
      return {
        id: c.id,
        agentId: c.agent_id,
        agent: agentMap.get(c.agent_id) ?? null,
        messageCount: countMap.get(c.id) ?? 0,
        lastMessageAt: latest?.createdAt ?? null,
        lastBody: latest?.body ?? null,
      };
    })
    .sort((a, b) => {
      const at = a.lastMessageAt ? new Date(a.lastMessageAt).getTime() : 0;
      const bt = b.lastMessageAt ? new Date(b.lastMessageAt).getTime() : 0;
      return bt - at;
    });

  return { conversations, error: null };
}

export async function fetchTeamConversationMessages(
  service: SupabaseClient,
  conversationId: string,
  limit = 100,
): Promise<{ messages: TeamChatMessageRow[]; error: string | null }> {
  const { data, error } = await service
    .from("team_chat_messages")
    .select("id, conversation_id, sender_id, body, created_at")
    .eq("conversation_id", conversationId)
    .order("created_at", { ascending: true })
    .limit(limit);

  if (error) {
    return { messages: [], error: error.message };
  }

  return {
    messages: (data ?? []).map((m) => ({
      id: m.id,
      conversationId: m.conversation_id,
      senderId: m.sender_id,
      body: m.body,
      createdAt: m.created_at,
    })),
    error: null,
  };
}

/**
 * Global feed of team chat messages across all installers, newest first.
 * Shows who sent to whom without opening each team.
 */
export async function fetchAllTeamMessagesLatest(
  service: SupabaseClient,
  options: { limit?: number; searchQuery?: string } = {},
): Promise<{ messages: GlobalTeamMessageRow[]; error: string | null }> {
  const limit = Math.min(Math.max(options.limit ?? 250, 1), 500);
  const q = (options.searchQuery ?? "").trim().toLowerCase();

  const { data: rows, error } = await service
    .from("team_chat_messages")
    .select("id, conversation_id, sender_id, body, created_at")
    .order("created_at", { ascending: false })
    .limit(limit);

  if (error) {
    return { messages: [], error: error.message };
  }
  if (!rows?.length) {
    return { messages: [], error: null };
  }

  const conversationIds = [
    ...new Set(rows.map((r) => String(r.conversation_id))),
  ];
  const { data: convos, error: convoError } = await service
    .from("team_chat_conversations")
    .select("id, installer_id, agent_id")
    .in("id", conversationIds);

  if (convoError) {
    return { messages: [], error: convoError.message };
  }

  const convoMap = new Map(
    (convos ?? []).map((c) => [
      String(c.id),
      {
        installerId: String(c.installer_id),
        agentId: String(c.agent_id),
      },
    ]),
  );

  const personIds = [
    ...new Set(
      (convos ?? []).flatMap((c) => [
        String(c.installer_id),
        String(c.agent_id),
      ]),
    ),
  ];
  const agentMap = await loadAgentsById(service, personIds);

  let messages: GlobalTeamMessageRow[] = rows
    .map((m) => {
      const convo = convoMap.get(String(m.conversation_id));
      if (!convo) return null;
      const installer = agentMap.get(convo.installerId) ?? null;
      const agent = agentMap.get(convo.agentId) ?? null;
      const installerName = installer?.name ?? "Installer";
      const agentName = agent?.name ?? "Agent";
      const fromInstaller = String(m.sender_id) === convo.installerId;
      return {
        id: m.id,
        conversationId: m.conversation_id,
        senderId: m.sender_id,
        body: m.body,
        createdAt: m.created_at,
        installerId: convo.installerId,
        installerName: installer?.name ?? null,
        agentId: convo.agentId,
        agentName: agent?.name ?? null,
        fromName: fromInstaller ? installerName : agentName,
        toName: fromInstaller ? agentName : installerName,
        fromRole: fromInstaller ? ("installer" as const) : ("agent" as const),
        toRole: fromInstaller ? ("agent" as const) : ("installer" as const),
      };
    })
    .filter((m): m is GlobalTeamMessageRow => Boolean(m));

  if (q) {
    messages = messages.filter((m) => {
      const hay = [
        m.body,
        m.fromName,
        m.toName,
        m.installerName,
        m.agentName,
      ]
        .filter(Boolean)
        .join(" ")
        .toLowerCase();
      return hay.includes(q);
    });
  }

  return { messages, error: null };
}

/** All messages for an installer's team chats, newest first. */
export async function fetchInstallerTeamMessagesLatest(
  service: SupabaseClient,
  installerId: string,
  limit = 200,
): Promise<{ messages: TeamChatMessageRow[]; error: string | null }> {
  const { data: convos, error: convoError } = await service
    .from("team_chat_conversations")
    .select("id, agent_id")
    .eq("installer_id", installerId);

  if (convoError) {
    return { messages: [], error: convoError.message };
  }
  if (!convos?.length) {
    return { messages: [], error: null };
  }

  const conversationIds = convos.map((c) => c.id);
  const agentByConvo = new Map(
    convos.map((c) => [String(c.id), String(c.agent_id)]),
  );
  const agentIds = [...new Set(convos.map((c) => String(c.agent_id)))];
  const agentMap = await loadAgentsById(service, agentIds);

  const { data, error } = await service
    .from("team_chat_messages")
    .select("id, conversation_id, sender_id, body, created_at")
    .in("conversation_id", conversationIds)
    .order("created_at", { ascending: false })
    .limit(limit);

  if (error) {
    return { messages: [], error: error.message };
  }

  return {
    messages: (data ?? []).map((m) => {
      const agentId = agentByConvo.get(String(m.conversation_id)) ?? null;
      const agent = agentId ? agentMap.get(agentId) ?? null : null;
      return {
        id: m.id,
        conversationId: m.conversation_id,
        senderId: m.sender_id,
        body: m.body,
        createdAt: m.created_at,
        agentId,
        agentName: agent?.name ?? null,
      };
    }),
    error: null,
  };
}
