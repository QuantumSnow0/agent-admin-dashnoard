import { NextResponse } from "next/server";
import { requireAdminApi } from "@/lib/admin-api";
import { createServiceClient } from "@/lib/supabase/service";
import { fetchAllTeamMessagesLatest } from "@/lib/admin-teams";

export async function GET(request: Request) {
  const auth = await requireAdminApi();
  if (auth.error) return auth.error;

  const url = new URL(request.url);
  const q = url.searchParams.get("q")?.trim() || "";
  const limitRaw = Number(url.searchParams.get("limit") || "250");
  const limit = Number.isFinite(limitRaw) ? limitRaw : 250;

  try {
    const service = createServiceClient();
    const { messages, error } = await fetchAllTeamMessagesLatest(service, {
      limit,
      searchQuery: q,
    });
    if (error) {
      return NextResponse.json({ error }, { status: 500 });
    }
    return NextResponse.json({ messages });
  } catch (err) {
    console.error("[admin/teams/messages]", err);
    const message =
      err instanceof Error ? err.message : "Internal server error";
    const status = /SUPABASE_SERVICE_ROLE_KEY/i.test(message) ? 503 : 500;
    return NextResponse.json({ error: message }, { status });
  }
}
