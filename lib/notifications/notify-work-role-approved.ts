import type { SupabaseClient } from "@supabase/supabase-js";
import { deliverPushNotification } from "@/lib/dispatch/push-delivery";
import {
  workRoleApprovedCopy,
  type WorkRoleApprovedCopyReason,
} from "@/lib/notifications/work-role-approved";

export async function notifyWorkRoleApproved(
  service: SupabaseClient,
  agentId: string,
  input: {
    isInstaller: boolean;
    reason: WorkRoleApprovedCopyReason;
  },
): Promise<{ notified: boolean; error?: string; deduped?: boolean }> {
  const copy = workRoleApprovedCopy(input);
  const approvedRole = input.isInstaller ? "installer" : "agent";

  const { data: notification, error } = await service
    .from("notifications")
    .insert({
      agent_id: agentId,
      type: "SYSTEM_ANNOUNCEMENT",
      title: copy.title,
      message: copy.message,
      is_read: false,
      metadata: {
        source: "admin_dashboard",
        kind: "work_role_approved",
        event: "WORK_ROLE_APPROVED",
        approvedRole,
        is_installer: input.isInstaller,
        reason: input.reason,
        deepLink: "dashboard",
      },
    })
    .select("id, agent_id, type, title, message, related_id, metadata")
    .single();

  if (error || !notification) {
    console.error("[notifyWorkRoleApproved] insert failed:", error);
    return { notified: false, error: error?.message ?? "insert_failed" };
  }

  const push = await deliverPushNotification(notification);
  if (!push.ok) {
    console.error("[notifyWorkRoleApproved] push failed:", push.error);
    return { notified: true, error: push.error, deduped: push.deduped };
  }

  return { notified: true, deduped: push.deduped };
}
