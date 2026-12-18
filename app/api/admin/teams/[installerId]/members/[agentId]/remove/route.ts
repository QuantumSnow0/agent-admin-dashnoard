import { NextResponse } from "next/server";
import { requireAdminApi } from "@/lib/admin-api";
import { createServiceClient } from "@/lib/supabase/service";

/**
 * Admin remove: ends an active membership via service role.
 * (installer_remove_team_member RPC is installer-only; no admin remove RPC yet.)
 */
export async function POST(
  _request: Request,
  context: { params: Promise<{ installerId: string; agentId: string }> },
) {
  const auth = await requireAdminApi();
  if (auth.error) return auth.error;

  const { installerId, agentId } = await context.params;
  if (!installerId || !agentId) {
    return NextResponse.json({ error: "Missing ids" }, { status: 400 });
  }

  try {
    const service = createServiceClient();
    const { data: membership, error: findError } = await service
      .from("installer_team_memberships")
      .select("id, status")
      .eq("installer_id", installerId)
      .eq("agent_id", agentId)
      .eq("status", "active")
      .maybeSingle();

    if (findError) {
      return NextResponse.json({ error: findError.message }, { status: 500 });
    }
    if (!membership) {
      return NextResponse.json(
        { error: "Active membership not found" },
        { status: 404 },
      );
    }

    const { error: updateError } = await service
      .from("installer_team_memberships")
      .update({
        status: "ended",
        ended_at: new Date().toISOString(),
        ended_reason: "admin_removed",
        updated_at: new Date().toISOString(),
      })
      .eq("id", membership.id)
      .eq("status", "active");

    if (updateError) {
      return NextResponse.json({ error: updateError.message }, { status: 500 });
    }

    return NextResponse.json({ success: true, membershipId: membership.id });
  } catch (err) {
    console.error("[admin/teams/remove-member]", err);
    return NextResponse.json({ error: "Internal server error" }, { status: 500 });
  }
}
