/**
 * Notify an agent they were assigned to an installer team.
 * Notification failure must never fail the assignment itself.
 */

import type { SupabaseClient } from "@supabase/supabase-js";
import { deliverPushNotification } from "@/lib/dispatch/push-delivery";

export async function notifyAgentTeamAssignment(
  service: SupabaseClient,
  params: {
    agentId: string;
    installerId: string;
    installerName: string;
    transferred: boolean;
  },
): Promise<{ notified: boolean }> {
  const title = params.transferred
    ? "Your team installer was updated"
    : "You've been added to an installer team";
  const message = params.transferred
    ? `Admin moved you to ${params.installerName}'s team. Open the app for your next steps.`
    : `Admin assigned you to ${params.installerName}'s team. Open the app for your next steps.`;

  try {
    const { data: notification, error } = await service
      .from("notifications")
      .insert({
        agent_id: params.agentId,
        type: "SYSTEM_ANNOUNCEMENT",
        title,
        message,
        is_read: false,
        metadata: {
          source: "admin_dashboard",
          kind: "team_assignment",
          installer_id: params.installerId,
          transferred: params.transferred,
          deepLink: "dashboard",
        },
      })
      .select("id, agent_id, type, title, message, related_id, metadata")
      .single();

    if (error || !notification) {
      console.error("[notifyAgentTeamAssignment] insert failed:", error);
      return { notified: false };
    }

    const push = await deliverPushNotification(notification);
    if (!push.ok) {
      console.error("[notifyAgentTeamAssignment] push failed:", push.error);
      return { notified: false };
    }
    return { notified: true };
  } catch (err) {
    console.error("[notifyAgentTeamAssignment] unexpected:", err);
    return { notified: false };
  }
}
