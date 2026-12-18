import { NextResponse } from "next/server";
import { requireAdminApi } from "@/lib/admin-api";
import { createServiceClient } from "@/lib/supabase/service";
import {
  fetchInstallerTeamConversations,
  fetchInstallerTeamMessagesLatest,
  fetchTeamConversationMessages,
} from "@/lib/admin-teams";

export async function GET(
  request: Request,
  context: { params: Promise<{ installerId: string }> },
) {
  const auth = await requireAdminApi();
  if (auth.error) return auth.error;

  const { installerId } = await context.params;
  const url = new URL(request.url);
  const conversationId = url.searchParams.get("conversationId")?.trim() || "";
  const view = (url.searchParams.get("view") || "").trim().toLowerCase();

  try {
    const service = createServiceClient();

    if (view === "all" || view === "latest") {
      const { messages, error } = await fetchInstallerTeamMessagesLatest(
        service,
        installerId,
        200,
      );
      if (error) {
        return NextResponse.json({ error }, { status: 500 });
      }
      return NextResponse.json({ messages, view: "all" });
    }

    if (conversationId) {
      const { data: convo, error: convoError } = await service
        .from("team_chat_conversations")
        .select("id, installer_id, agent_id")
        .eq("id", conversationId)
        .maybeSingle();

      if (convoError) {
        return NextResponse.json({ error: convoError.message }, { status: 500 });
      }
      if (!convo || convo.installer_id !== installerId) {
        return NextResponse.json(
          { error: "Conversation not found for this team" },
          { status: 404 },
        );
      }

      const { messages, error } = await fetchTeamConversationMessages(
        service,
        conversationId,
        150,
      );
      if (error) {
        return NextResponse.json({ error }, { status: 500 });
      }
      return NextResponse.json({
        conversation: convo,
        messages,
      });
    }

    const { conversations, error } = await fetchInstallerTeamConversations(
      service,
      installerId,
    );
    if (error) {
      return NextResponse.json({ error }, { status: 500 });
    }
    return NextResponse.json({ conversations });
  } catch (err) {
    console.error("[admin/teams/messages]", err);
    const message =
      err instanceof Error ? err.message : "Internal server error";
    const status = /SUPABASE_SERVICE_ROLE_KEY/i.test(message) ? 503 : 500;
    return NextResponse.json({ error: message }, { status });
  }
}
