import { NextResponse } from "next/server";
import { requireAdminApi } from "@/lib/admin-api";

export async function POST(
  _request: Request,
  context: { params: Promise<{ invitationId: string }> },
) {
  const auth = await requireAdminApi();
  if (auth.error) return auth.error;

  const { invitationId } = await context.params;
  if (!invitationId) {
    return NextResponse.json({ error: "Missing invitation id" }, { status: 400 });
  }

  try {
    const { error } = await auth.supabase.rpc("revoke_installer_team_invitation", {
      p_invitation_id: invitationId,
    });

    if (error) {
      const msg = error.message || "Revoke failed";
      const status = msg.includes("Only pending")
        ? 400
        : msg.includes("Not allowed") || msg.includes("Admin")
          ? 403
          : msg.includes("not found")
            ? 404
            : 500;
      return NextResponse.json({ error: msg }, { status });
    }

    return NextResponse.json({ success: true });
  } catch (err) {
    console.error("[admin/teams/revoke-invite]", err);
    return NextResponse.json({ error: "Internal server error" }, { status: 500 });
  }
}
