import { NextResponse } from "next/server";
import { requireAdminApi } from "@/lib/admin-api";
import { notifyAgentTeamAssignment } from "@/lib/notifications/notify-team-assignment";
import { createServiceClient } from "@/lib/supabase/service";

type Body = {
  installerId?: string;
  forceTransfer?: boolean;
};

export async function POST(
  request: Request,
  context: { params: Promise<{ id: string }> },
) {
  const auth = await requireAdminApi();
  if (auth.error) return auth.error;

  const { id: agentId } = await context.params;

  let body: Body;
  try {
    body = await request.json();
  } catch {
    return NextResponse.json({ error: "Invalid JSON" }, { status: 400 });
  }

  const installerId =
    typeof body.installerId === "string" ? body.installerId.trim() : "";
  if (!installerId) {
    return NextResponse.json(
      { error: "installerId (uuid) is required" },
      { status: 400 },
    );
  }

  const forceTransfer = body.forceTransfer === true;

  try {
    // Use the admin's user-scoped client so auth.uid() inside the RPC is the admin.
    const { data: membershipId, error: rpcError } = await auth.supabase.rpc(
      "admin_assign_agent_to_installer",
      {
        p_agent_id: agentId,
        p_installer_id: installerId,
        p_force_transfer: forceTransfer,
      },
    );

    if (rpcError) {
      const msg = rpcError.message || "Assignment failed";
      const status = msg.includes("Admin only")
        ? 403
        : msg.includes("AGENT_ALREADY_ON_TEAM")
          ? 409
          : msg.includes("not an approved") || msg.includes("must differ")
            ? 400
            : 500;
      return NextResponse.json({ error: msg }, { status });
    }

    // Assignment already committed via RPC. Notifications must not fail the response.
    let notified = false;
    try {
      const service = createServiceClient();
      const { data: installer } = await service
        .from("agents")
        .select("id, name")
        .eq("id", installerId)
        .maybeSingle();

      const notifyResult = await notifyAgentTeamAssignment(service, {
        agentId,
        installerId,
        installerName: installer?.name?.trim() || "your installer",
        transferred: forceTransfer,
      });
      notified = notifyResult.notified;
    } catch (notifyErr) {
      console.error("[admin/agents/assign-installer] notify skipped:", notifyErr);
    }

    return NextResponse.json({
      success: true,
      membershipId,
      transferred: forceTransfer,
      notified,
    });
  } catch (err) {
    console.error("[admin/agents/assign-installer]", err);
    return NextResponse.json({ error: "Internal server error" }, { status: 500 });
  }
}
