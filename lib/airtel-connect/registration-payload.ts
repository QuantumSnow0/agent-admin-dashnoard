import type { SupabaseClient } from "@supabase/supabase-js";
import {
  toAirtelConnectMsisdn,
  type AirtelConnectMsisdn,
} from "@/lib/airtel-connect/msisdn";

export const AIRTEL_CONNECT_PAYLOAD_VERSION = 1;

/** Towns whose clusters are chosen individually instead of all being used. */
const MULTI_SELECT_TOWN_KEYS = new Set(["NAIROBI"]);

export type PayloadIssue = {
  field: string;
  severity: "error" | "warning";
  message: string;
};

export type TownClusterOption = {
  town: string;
  townKey: string;
  clusters: string[];
  selectionMode: "all" | "select";
};

export type AirtelConnectRegistrationPayload = {
  version: typeof AIRTEL_CONNECT_PAYLOAD_VERSION;
  generatedAt: string;
  agent: {
    id: string;
    name: string;
    email: string;
    town: string;
    area: string;
    airtelConnectOpened: boolean;
  };
  fields: {
    name: string;
    email: string;
    msisdn: AirtelConnectMsisdn;
    address: {
      value: string;
      source: string;
      needsReview: boolean;
      reason: string | null;
    };
    genderDefault: "Male";
  };
  location: {
    mappingAvailable: boolean;
    sourceVersion: string | null;
    sourceTown: string;
    matchedTownKey: string | null;
  };
  townOptions: TownClusterOption[];
  issues: PayloadIssue[];
};

type AgentRow = {
  id: string;
  name: string | null;
  email: string | null;
  airtel_phone: string | null;
  town: string | null;
  area: string | null;
  status: string | null;
  is_admin: boolean | null;
  airtel_connect_opened: boolean | null;
};

export type ClusterRow = {
  town: string;
  town_key: string;
  cluster_hbb: string;
  source_version: string;
};

export class RegistrationPayloadError extends Error {
  constructor(
    message: string,
    readonly status: number,
  ) {
    super(message);
  }
}

function townKey(value: string): string {
  return value.trim().toUpperCase();
}

function isMissingTableError(error: { code?: string; message?: string }) {
  return (
    error.code === "42P01" ||
    error.code === "PGRST205" ||
    /airtel_hbb_clusters/.test(error.message ?? "")
  );
}

async function loadTownOptions(service: SupabaseClient): Promise<{
  available: boolean;
  sourceVersion: string | null;
  options: TownClusterOption[];
  error: string | null;
}> {
  const { data, error } = await service
    .from("airtel_hbb_clusters")
    .select("town, town_key, cluster_hbb, source_version")
    .order("source_row", { ascending: true })
    .limit(5000);

  if (error) {
    return {
      available: false,
      sourceVersion: null,
      options: [],
      error: isMissingTableError(error)
        ? "The HBB cluster mapping has not been imported yet."
        : error.message,
    };
  }

  const rows = (data ?? []) as ClusterRow[];
  const versions = new Set(rows.map((r) => r.source_version));
  if (versions.size > 1) {
    return {
      available: false,
      sourceVersion: null,
      options: [],
      error: "More than one cluster mapping version is loaded. Remove the old version before registering.",
    };
  }

  return {
    available: rows.length > 0,
    sourceVersion: [...versions][0] ?? null,
    options: groupTownClusters(rows),
    error: rows.length > 0 ? null : "The HBB cluster mapping table is empty.",
  };
}

/**
 * Groups mapping rows (already in spreadsheet order) by town. Each town keeps its
 * CLUSTER_HBB values once, in order of first appearance.
 */
export function groupTownClusters(rows: ClusterRow[]): TownClusterOption[] {
  const byTown = new Map<string, { town: string; clusters: string[] }>();
  for (const row of rows) {
    const entry = byTown.get(row.town_key) ?? { town: row.town.trim(), clusters: [] };
    const cluster = row.cluster_hbb.trim();
    if (cluster && !entry.clusters.includes(cluster)) entry.clusters.push(cluster);
    byTown.set(row.town_key, entry);
  }

  return [...byTown.entries()]
    .map(([key, entry]) => ({
      town: entry.town,
      townKey: key,
      clusters: entry.clusters,
      selectionMode: MULTI_SELECT_TOWN_KEYS.has(key) ? ("select" as const) : ("all" as const),
    }))
    .sort((a, b) => a.town.localeCompare(b.town));
}

/** Airtel's Address field is left blank; the key stays for extension compatibility. */
const BLANK_ADDRESS = {
  value: "",
  source: "",
  needsReview: false,
  reason: null,
} as const;

export async function buildAirtelConnectRegistrationPayload(
  service: SupabaseClient,
  agentId: string,
): Promise<AirtelConnectRegistrationPayload> {
  const { data: agent, error } = await service
    .from("agents")
    .select("id, name, email, airtel_phone, town, area, status, is_admin, airtel_connect_opened")
    .eq("id", agentId)
    .maybeSingle<AgentRow>();

  if (error) throw new RegistrationPayloadError(error.message, 500);
  if (!agent) throw new RegistrationPayloadError("Agent not found", 404);
  if (agent.status !== "approved") {
    throw new RegistrationPayloadError(
      "Only approved agents can be registered on Airtel Connect.",
      409,
    );
  }
  if (agent.is_admin) {
    throw new RegistrationPayloadError("Admin accounts are not registered as agents.", 409);
  }

  const issues: PayloadIssue[] = [];
  const name = (agent.name ?? "").trim();
  const email = (agent.email ?? "").trim();
  const sourceTown = (agent.town ?? "").trim();

  if (!name) issues.push({ field: "name", severity: "error", message: "Agent has no name." });
  if (!email) {
    issues.push({ field: "email", severity: "error", message: "Agent has no email." });
  } else if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) {
    issues.push({ field: "email", severity: "error", message: "Agent email looks invalid." });
  }

  const msisdn = toAirtelConnectMsisdn(agent.airtel_phone);
  if (!msisdn.ok) issues.push({ field: "msisdn", severity: "error", message: msisdn.reason });

  if (agent.airtel_connect_opened) {
    issues.push({
      field: "tracking",
      severity: "warning",
      message: "This agent is already marked as Airtel Connect opened in WAM.",
    });
  }

  const mapping = await loadTownOptions(service);
  let matchedTownKey: string | null = null;
  if (!mapping.available) {
    issues.push({
      field: "location",
      severity: "error",
      message: mapping.error ?? "HBB cluster mapping unavailable.",
    });
  } else if (!sourceTown) {
    issues.push({
      field: "location",
      severity: "error",
      message: "Agent has no town. Choose a town from the cluster list.",
    });
  } else {
    const key = townKey(sourceTown);
    if (mapping.options.some((o) => o.townKey === key)) {
      matchedTownKey = key;
    } else {
      issues.push({
        field: "location",
        severity: "error",
        message: `Town "${sourceTown}" is not in the HBB cluster list. Choose an alternative town.`,
      });
    }
  }

  return {
    version: AIRTEL_CONNECT_PAYLOAD_VERSION,
    generatedAt: new Date().toISOString(),
    agent: {
      id: agent.id,
      name,
      email,
      town: sourceTown,
      area: (agent.area ?? "").trim(),
      airtelConnectOpened: agent.airtel_connect_opened === true,
    },
    fields: {
      name,
      email,
      msisdn,
      address: { ...BLANK_ADDRESS },
      genderDefault: "Male",
    },
    location: {
      mappingAvailable: mapping.available,
      sourceVersion: mapping.sourceVersion,
      sourceTown,
      matchedTownKey,
    },
    townOptions: mapping.options,
    issues,
  };
}
