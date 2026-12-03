import { NextResponse } from "next/server";
import { createServiceClient } from "@/lib/supabase/service";
import { requireAdminApi } from "@/lib/admin-api";
import {
  buildAgentReviewPatch,
  isAgentReviewAction,
  isMissingColumnError,
  withoutWorkRoleColumns,
} from "@/lib/agent-review";
import { notifyWorkRoleApproved } from "@/lib/notifications/notify-work-role-approved";
import {
  shouldSendWorkRoleApprovalNotification,
  workRoleApprovedCopyReason,
} from "@/lib/notifications/work-role-approved";

type Body = {
  action?: string;
  is_installer?: boolean;
};

export async function PATCH(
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

  const action = body.action;
  if (!isAgentReviewAction(action)) {
    return NextResponse.json({ error: "Invalid action" }, { status: 400 });
  }

  try {
    const service = createServiceClient();
    let { data: current, error: loadError } = await service
      .from("agents")
      .select(
        "id, status, is_installer, requested_is_installer, pending_role_change_is_installer, work_role_onboarding_at, work_role_confirmed_at",
      )
      .eq("id", agentId)
      .maybeSingle();
    if (loadError && isMissingColumnError(loadError.message)) {
      ({ data: current, error: loadError } = await service
        .from("agents")
        .select("id, status, is_installer")
        .eq("id", agentId)
        .maybeSingle());
    }
    if (loadError) {
      return NextResponse.json({ error: loadError.message }, { status: 500 });
    }
    if (!current) {
      return NextResponse.json({ error: "Agent not found" }, { status: 404 });
    }

    const built = buildAgentReviewPatch(
      {
        status: current.status,
        is_installer: current.is_installer,
        requested_is_installer: current.requested_is_installer ?? null,
        pending_role_change_is_installer:
          current.pending_role_change_is_installer ?? null,
        work_role_onboarding_at: current.work_role_onboarding_at ?? null,
        work_role_confirmed_at: current.work_role_confirmed_at ?? null,
      },
      action,
      typeof body.is_installer === "boolean" ? body.is_installer : undefined,
      { confirmedBy: "user" in auth ? auth.user.id : undefined },
    );
    if ("error" in built) {
      return NextResponse.json({ error: built.error }, { status: 400 });
    }
    const patch = built.patch;

    let { data: agent, error } = await service
      .from("agents")
      .update(patch)
      .eq("id", agentId)
      .select("id, status, is_installer")
      .maybeSingle();
    if (error && isMissingColumnError(error.message)) {
      ({ data: agent, error } = await service
        .from("agents")
        .update(withoutWorkRoleColumns(patch))
        .eq("id", agentId)
        .select("id, status, is_installer")
        .maybeSingle());
    }
    if (error) {
      return NextResponse.json({ error: error.message }, { status: 500 });
    }

    if (agent) {
      const nextIsInstaller = agent.is_installer === true;
      const alreadyConfirmed = Boolean(current.work_role_confirmed_at);
      if (
        shouldSendWorkRoleApprovalNotification({
          action,
          alreadyConfirmed,
          previousIsInstaller: current.is_installer,
          nextIsInstaller,
        })
      ) {
        try {
          await notifyWorkRoleApproved(service, agentId, {
            isInstaller: nextIsInstaller,
            reason: workRoleApprovedCopyReason({
              action,
              alreadyConfirmed,
              previousIsInstaller: current.is_installer,
              nextIsInstaller,
            }),
          });
        } catch (notifyErr) {
          console.error(
            "[admin/agents/review] work-role approval notify failed:",
            notifyErr,
          );
        }
      }
    }

    return NextResponse.json({ success: true, agent });
  } catch (err) {
    console.error("[admin/agents/review]", err);
    return NextResponse.json({ error: "Internal server error" }, { status: 500 });
  }
}
