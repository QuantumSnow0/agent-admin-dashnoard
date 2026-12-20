import { NextResponse } from "next/server";
import { requireAdminApi } from "@/lib/admin-api";
import { createServiceClient } from "@/lib/supabase/service";

export type AssignableAgentOption = {
  id: string;
  name: string | null;
  phone: string | null;
  town: string | null;
  county: string | null;
  isInstaller: boolean;
  currentInstallerId: string | null;
  currentInstallerName: string | null;
};

export async function GET(request: Request) {
  const auth = await requireAdminApi();
  if (auth.error) return auth.error;

  const url = new URL(request.url);
  const q = (url.searchParams.get("q") || "").trim().toLowerCase();
  const installerId = (url.searchParams.get("installerId") || "").trim();
  const installerTown = (url.searchParams.get("town") || "").trim().toLowerCase();

  try {
    const service = createServiceClient();

    const [{ data: agents, error: agentsErr }, { data: memberships, error: memErr }] =
      await Promise.all([
        service
          .from("agents")
          .select(
            "id, name, airtel_phone, safaricom_phone, town, area, is_installer, status",
          )
          .eq("status", "approved")
          .order("name", { ascending: true })
          .limit(500),
        service
          .from("installer_team_memberships")
          .select("agent_id, installer_id")
          .eq("status", "active"),
      ]);

    if (agentsErr) {
      return NextResponse.json({ error: agentsErr.message }, { status: 500 });
    }
    if (memErr) {
      return NextResponse.json({ error: memErr.message }, { status: 500 });
    }

    const nameById = new Map<string, string>();
    for (const a of agents ?? []) {
      nameById.set(a.id, a.name || "Installer");
    }

    const activeTeamByAgent = new Map<string, string>();
    for (const m of memberships ?? []) {
      activeTeamByAgent.set(m.agent_id, m.installer_id);
    }

    const results: AssignableAgentOption[] = [];
    for (const row of agents ?? []) {
      if (installerId && row.id === installerId) continue;
      const currentInstallerId = activeTeamByAgent.get(row.id) ?? null;
      if (installerId && currentInstallerId === installerId) continue;

      const phone = row.safaricom_phone || row.airtel_phone || null;
      if (q) {
        const hay = [
          row.id,
          row.name,
          row.safaricom_phone,
          row.airtel_phone,
          row.town,
          row.area,
        ]
          .filter(Boolean)
          .join(" ")
          .toLowerCase();
        if (!hay.includes(q)) continue;
      }

      results.push({
        id: row.id,
        name: row.name,
        phone,
        town: row.town,
        county: row.area,
        isInstaller: row.is_installer === true,
        currentInstallerId,
        currentInstallerName: currentInstallerId
          ? (nameById.get(currentInstallerId) ?? "Another team")
          : null,
      });
    }

    results.sort((a, b) => {
      // Unassigned agents first
      const aAssigned = a.currentInstallerId ? 1 : 0;
      const bAssigned = b.currentInstallerId ? 1 : 0;
      if (aAssigned !== bAssigned) return aAssigned - bAssigned;

      // Same town as installer first
      if (installerTown) {
        const aSame = (a.town || "").toLowerCase() === installerTown ? 0 : 1;
        const bSame = (b.town || "").toLowerCase() === installerTown ? 0 : 1;
        if (aSame !== bSame) return aSame - bSame;
      }

      return (a.name || "").localeCompare(b.name || "");
    });

    return NextResponse.json({ agents: results.slice(0, 30) });
  } catch (err) {
    console.error("[admin/teams/available-agents]", err);
    return NextResponse.json(
      { error: "Internal server error" },
      { status: 500 },
    );
  }
}
