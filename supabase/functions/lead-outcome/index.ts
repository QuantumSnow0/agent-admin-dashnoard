import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";
import { handleCorsPreflight, jsonResponse } from "../_shared/dispatch/cors.ts";
import { dispatchLead } from "../_shared/dispatch/dispatch-service.ts";
import {
  applyContactedClearsFollowUp,
  buildOperationalStatusNotification,
  FOLLOW_UP_REASON_LABELS,
  guardInstallerLeadAction,
  isLeadOperationalOutcomesEnabled,
  mutationCommitted,
  operationalNotificationKey,
  UNSUCCESSFUL_REASON_LABELS,
} from "../_shared/dispatch/lead-operational-outcome.ts";

/**
 * lead-outcome (v1)
 *
 * Agent reports KYC progress, install proof, or release.
 * Release redispatches when another agent is available; otherwise stays assigned.
 * Auth: agent JWT.
 *
 * On action=installed:
 *   Airtel → save Order ID and set status installed (payment still needs approval).
 *   Safaricom → save IMEI and set status pending_install.
 */

type Body = {
  leadId?: string;
  action?: string;
  airtelSrNumber?: string;
  safaricomImei?: string;
  notes?: string;
  /** ISO date or datetime for callback reminder (action=defer). */
  callbackAt?: string;
  followUpReason?: string;
  unsuccessfulReason?: string;
};

const RELEASE_ACTIONS = new Set([
  "unreachable",
  "declined",
  "kyc_failed",
  "release",
]);

Deno.serve(async (req) => {
  const preflight = handleCorsPreflight(req);
  if (preflight) return preflight;

  if (req.method !== "POST") {
    return jsonResponse({ error: "Method not allowed" }, 405);
  }

  const authHeader = req.headers.get("Authorization");
  if (!authHeader) {
    return jsonResponse({ error: "Missing authorization" }, 401);
  }

  try {
    const body = (await req.json()) as Body;
    const leadId = String(body.leadId ?? "").trim();
    const action = String(body.action ?? "").trim();

    const validActions = new Set([
      "call_started",
      "kyc_started",
      "kyc_completed",
      "unreachable",
      "declined",
      "kyc_failed",
      "installed",
      "release",
      "defer",
      "follow_up",
      "unsuccessful",
    ]);

    if (!leadId || !validActions.has(action)) {
      return jsonResponse({ error: "leadId and valid action are required" }, 400);
    }

    const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
    const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    const anonKey = Deno.env.get("SUPABASE_ANON_KEY")!;

    const userClient = createClient(supabaseUrl, anonKey, {
      global: { headers: { Authorization: authHeader } },
    });
    const {
      data: { user },
      error: userError,
    } = await userClient.auth.getUser();

    if (userError || !user) {
      return jsonResponse({ error: "Not authenticated" }, 401);
    }

    const service = createClient(supabaseUrl, serviceKey);

    const { data: lead, error: leadError } = await service
      .from("inbound_leads")
      .select("*")
      .eq("id", leadId)
      .single();

    if (leadError || !lead) {
      return jsonResponse({ error: "Lead not found" }, 404);
    }

    if (lead.assigned_agent_id !== user.id) {
      return jsonResponse({ error: "Not your lead" }, 403);
    }

    const now = new Date().toISOString();
    const prevMetadata =
      lead.metadata && typeof lead.metadata === "object"
        ? (lead.metadata as Record<string, unknown>)
        : {};
    const operationalOutcomesEnabled = isLeadOperationalOutcomesEnabled(
      Deno.env.get("LEAD_OPERATIONAL_OUTCOMES_ENABLED"),
    );
    const pilotInstallerIdsRaw = Deno.env.get(
      "LEAD_OPERATIONAL_OUTCOMES_PILOT_INSTALLER_IDS",
    );

    const snapshot = {
      assignedAgentId: lead.assigned_agent_id ?? null,
      attributedAgentId: lead.attributed_agent_id ?? null,
      submittedByAgentId: lead.submitted_by_agent_id ?? null,
      responsibleInstallerId: lead.responsible_installer_id ?? null,
      status: String(lead.status ?? ""),
      callbackAt: lead.callback_at ?? null,
      source: lead.source ?? null,
      metadata: prevMetadata,
    };

    const guarded = guardInstallerLeadAction({
      action,
      actorId: user.id,
      lead: snapshot,
      operationalOutcomesEnabled,
      pilotInstallerIdsRaw,
    });
    if (!guarded.ok) {
      return jsonResponse({ error: guarded.error, dispatch: false }, guarded.status);
    }

    const rpcMissing = (error: { message?: string; code?: string } | null) => {
      const message = String(error?.message ?? "").toLowerCase();
      const code = String(error?.code ?? "");
      return (
        code === "PGRST202" ||
        message.includes("could not find the function") ||
        (message.includes("apply_lead_operational_outcome") &&
          (message.includes("does not exist") || message.includes("not find")))
      );
    };

    const notifyOriginatingAgent = async (input: {
      kind: "contacted" | "follow_up" | "unsuccessful" | "installed";
      outcomeKey: string | null;
      shouldNotify: boolean;
      reasonId?: string | null;
      notes?: string | null;
    }) => {
      const reasonId = String(input.reasonId ?? "").trim();
      const reasonLabel =
        input.kind === "follow_up"
          ? FOLLOW_UP_REASON_LABELS[
              reasonId as keyof typeof FOLLOW_UP_REASON_LABELS
            ]
          : input.kind === "unsuccessful"
            ? UNSUCCESSFUL_REASON_LABELS[
                reasonId as keyof typeof UNSUCCESSFUL_REASON_LABELS
              ]
            : undefined;
      const row = buildOperationalStatusNotification({
        actorId: user.id,
        attributedAgentId: lead.attributed_agent_id,
        submittedByAgentId: lead.submitted_by_agent_id,
        leadId,
        product: lead.product,
        kind: input.kind,
        outcomeKey: input.outcomeKey,
        shouldNotify: input.shouldNotify,
        reasonId: reasonId || null,
        reasonLabel: reasonLabel ?? null,
        hasCustomNote: Boolean(String(input.notes ?? "").trim()),
      });
      if (!row) return;
      try {
        const { error: notifyError } = await service.from("notifications").insert(row);
        if (notifyError) {
          const duplicate =
            String(notifyError.code ?? "") === "23505" ||
            String(notifyError.message ?? "").toLowerCase().includes("duplicate");
          if (!duplicate) {
            console.error("lead-outcome originator notify:", notifyError);
          }
        }
      } catch (notifyError) {
        console.error("lead-outcome originator notify:", notifyError);
      }
    };

    const applyOperationalRpc = async (input: {
      action: "follow_up" | "unsuccessful";
      reasonId: string;
      notes: string;
      callbackAt: string | null;
    }) => {
      const { data, error } = await service.rpc("apply_lead_operational_outcome", {
        p_lead_id: leadId,
        p_actor_id: user.id,
        p_action: input.action,
        p_reason_id: input.reasonId,
        p_notes: input.notes,
        p_callback_at: input.callbackAt,
      });
      if (error) {
        if (rpcMissing(error)) {
          return jsonResponse(
            {
              error:
                "Follow Up / Unsuccessful backend is not deployed yet. The lead was not changed.",
              dispatch: false,
            },
            503,
          );
        }
        console.error("lead-outcome operational rpc:", error);
        return jsonResponse({ error: "Failed to save outcome", dispatch: false }, 500);
      }
      const result = data && typeof data === "object" ? data as Record<string, unknown> : null;
      if (!result || result.ok !== true) {
        return jsonResponse(
          {
            error: String(result?.error ?? "Could not save outcome"),
            dispatch: false,
          },
          Number(result?.status) || 409,
        );
      }
      if (result.notify === true) {
        await notifyOriginatingAgent({
          kind: input.action,
          outcomeKey: typeof result.outcomeKey === "string" ? result.outcomeKey : null,
          shouldNotify: true,
          reasonId: input.reasonId,
          notes: input.notes,
        });
      }
      return jsonResponse({
        success: true,
        status: result.leadStatus ?? snapshot.status,
        callbackAt: result.callbackAt ?? input.callbackAt,
        idempotent: result.idempotent === true,
        dispatch: false,
      });
    };

    if (action === "call_started") {
      const { error: updateError } = await service
        .from("inbound_leads")
        .update({
          call_initiated_at: now,
          metadata: prevMetadata,
        })
        .eq("id", leadId);

      if (updateError) {
        return jsonResponse({ error: "Failed to record call" }, 500);
      }

      return jsonResponse({ success: true, status: lead.status });
    }

    // Airtel: Order ID → installed. Safaricom: IMEI → pending_install.
    if (action === "installed") {
      if (lead.status === "approved" || lead.status === "denied") {
        return jsonResponse(
          { error: "Payment for this lead is already decided" },
          409,
        );
      }

      if (lead.product === "safaricom" && lead.status === "pending_install") {
        return jsonResponse({
          success: true,
          status: "pending_install",
          idempotent: true,
        });
      }

      if (lead.product === "safaricom" && lead.status === "installed") {
        return jsonResponse({
          success: true,
          status: "installed",
          commissionKes: Number(lead.commission_earned_ksh) || undefined,
          idempotent: true,
        });
      }

      if (!lead.call_initiated_at) {
        return jsonResponse(
          { error: "Call the customer before submitting install proof" },
          409,
        );
      }

      if (lead.status === "assigned" && !lead.kyc_completed_at) {
        return jsonResponse(
          {
            error:
              "Mark the customer as contacted after the call, then submit install proof",
          },
          409,
        );
      }

      if (lead.product === "airtel") {
        const orderId = String(body.airtelSrNumber ?? "").trim();
        if (orderId.length < 3) {
          return jsonResponse(
            { error: "Enter a valid Airtel Connect Order ID" },
            400,
          );
        }

        const existing = String(lead.airtel_sr_number ?? "").trim();
        if (existing && existing.toLowerCase() !== orderId.toLowerCase()) {
          return jsonResponse({ error: "Order ID is already saved" }, 409);
        }
        if (
          existing &&
          existing.toLowerCase() === orderId.toLowerCase() &&
          lead.status === "installed"
        ) {
          return jsonResponse({
            success: true,
            status: "installed",
            idempotent: true,
          });
        }

        const { data: used, error: usedError } = await service.rpc(
          "airtel_order_id_is_used",
          { p_order_id: orderId, p_exclude_id: leadId },
        );
        if (usedError) {
          console.error("lead-outcome order id check:", usedError);
          return jsonResponse({ error: "Could not check this Order ID" }, 503);
        }
        if (used === true) {
          return jsonResponse({ error: "This Order ID is already used" }, 409);
        }

        const installedAt = lead.installed_at ?? now;
        const { data: updated, error: updateError } = await service
          .from("inbound_leads")
          .update({
            status: "installed",
            airtel_sr_number: orderId,
            installed_at: installedAt,
            commission_earned_ksh: null,
            metadata: {
              ...prevMetadata,
              installProof: {
                submittedAt: now,
                agentId: user.id,
                orderId,
              },
            },
          })
          .eq("id", leadId)
          .select("id");

        if (updateError) {
          console.error("lead-outcome order id:", updateError);
          const message = String(updateError.message ?? "");
          return jsonResponse(
            {
              error: message.toLowerCase().includes("already used") ||
                  message.toLowerCase().includes("order_id")
                ? "This Order ID is already used"
                : "Failed to save Order ID",
            },
            message.toLowerCase().includes("already used") ||
              message.toLowerCase().includes("unique")
              ? 409
              : 500,
          );
        }
        if (!mutationCommitted(updated)) {
          return jsonResponse({ error: "Lead changed, retry" }, 409);
        }

        await notifyOriginatingAgent({
          kind: "installed",
          outcomeKey: operationalNotificationKey("installed", installedAt),
          shouldNotify: true,
        });

        return jsonResponse({ success: true, status: "installed" });
      }

      if (lead.product !== "safaricom") {
        return jsonResponse(
          { error: "Unknown product — cannot mark installed" },
          400,
        );
      }

      const imei = String(body.safaricomImei ?? "").trim();
      if (!imei) {
        return jsonResponse(
          { error: "safaricomImei is required for Safaricom install" },
          400,
        );
      }

      const { error: updateError } = await service
        .from("inbound_leads")
        .update({
          status: "pending_install",
          safaricom_imei: imei,
          commission_earned_ksh: null,
          metadata: {
            ...prevMetadata,
            installProof: {
              submittedAt: now,
              agentId: user.id,
            },
          },
        })
        .eq("id", leadId);

      if (updateError) {
        console.error("lead-outcome install proof:", updateError);
        return jsonResponse({ error: "Failed to save IMEI" }, 500);
      }

      return jsonResponse({
        success: true,
        status: "pending_install",
      });
    }

    if (action === "kyc_started") {
      const { error: updateError } = await service
        .from("inbound_leads")
        .update({
          status: "kyc_in_progress",
          kyc_started_at: lead.kyc_started_at ?? now,
          metadata: prevMetadata,
        })
        .eq("id", leadId);

      if (updateError) {
        return jsonResponse({ error: "Failed to update lead" }, 500);
      }

      return jsonResponse({ success: true, status: "kyc_in_progress" });
    }

    if (action === "kyc_completed") {
      // "Spoke to customer" — website already submitted to Airtel MS Forms.
      // Clears Follow Up. Does not reopen Unsuccessful.
      const contacted = applyContactedClearsFollowUp({
        lead: snapshot,
        actorId: user.id,
        now,
      });
      if (!contacted.ok) {
        return jsonResponse({ error: contacted.error, dispatch: false }, contacted.status);
      }
      const { data: updated, error: updateError } = await service
        .from("inbound_leads")
        .update({
          status: "kyc_completed",
          call_initiated_at: lead.call_initiated_at ?? now,
          kyc_completed_at: lead.kyc_completed_at ?? now,
          kyc_outcome: "completed",
          metadata: contacted.metadata,
        })
        .eq("id", leadId)
        .eq("assigned_agent_id", user.id)
        .select("id");

      if (updateError) {
        return jsonResponse({ error: "Failed to update lead", dispatch: false }, 500);
      }
      if (!mutationCommitted(updated)) {
        return jsonResponse(
          { error: "Lead changed, retry", dispatch: false },
          409,
        );
      }

      await notifyOriginatingAgent({
        kind: "contacted",
        outcomeKey: contacted.outcomeKey,
        shouldNotify: contacted.notify,
      });
      return jsonResponse({ success: true, status: "kyc_completed" });
    }

    if (action === "follow_up") {
      const parsedCallback = String(body.callbackAt ?? "").trim();
      let callbackAt: string | null = null;
      if (parsedCallback) {
        const dateOnly = parsedCallback.match(/^(\d{4}-\d{2}-\d{2})/);
        const callbackDate = dateOnly
          ? new Date(`${dateOnly[1]}T08:00:00+03:00`)
          : new Date(parsedCallback);
        if (Number.isNaN(callbackDate.getTime())) {
          return jsonResponse({ error: "Invalid callback date" }, 400);
        }
        callbackAt = callbackDate.toISOString();
      }
      return await applyOperationalRpc({
        action: "follow_up",
        reasonId: String(body.followUpReason ?? "").trim(),
        notes: String(body.notes ?? ""),
        callbackAt,
      });
    }

    if (action === "unsuccessful") {
      return await applyOperationalRpc({
        action: "unsuccessful",
        reasonId: String(body.unsuccessfulReason ?? "").trim(),
        notes: String(body.notes ?? ""),
        callbackAt: null,
      });
    }

    if (action === "defer") {
      const rawCallback = String(body.callbackAt ?? "").trim();
      if (!rawCallback) {
        return jsonResponse(
          { error: "Pick a callback date for the reminder" },
          400,
        );
      }

      // Accept YYYY-MM-DD or ISO datetime; wake at 08:00 Africa/Nairobi that day.
      const dateOnly = rawCallback.match(/^(\d{4}-\d{2}-\d{2})/);
      let callbackAt: Date;
      if (dateOnly) {
        callbackAt = new Date(`${dateOnly[1]}T08:00:00+03:00`);
      } else {
        callbackAt = new Date(rawCallback);
      }

      if (Number.isNaN(callbackAt.getTime())) {
        return jsonResponse({ error: "Invalid callback date" }, 400);
      }

      const startOfTodayEat = new Date();
      // Compare calendar days in EAT roughly via ISO date strings.
      const eatToday = new Date(
        startOfTodayEat.toLocaleString("en-US", { timeZone: "Africa/Nairobi" }),
      );
      eatToday.setHours(0, 0, 0, 0);
      if (callbackAt.getTime() < eatToday.getTime()) {
        return jsonResponse(
          { error: "Callback date must be today or later" },
          400,
        );
      }

      const maxDays = 62;
      const maxAt = new Date(eatToday.getTime() + maxDays * 24 * 60 * 60 * 1000);
      if (callbackAt.getTime() > maxAt.getTime()) {
        return jsonResponse(
          { error: "Callback date must be within the next two months" },
          400,
        );
      }

      const notes = String(body.notes ?? "").trim();
      const { data: agentRow } = await service
        .from("agents")
        .select("name")
        .eq("id", user.id)
        .maybeSingle();

      const { data: deferredRows, error: updateError } = await service
        .from("inbound_leads")
        .update({
          status: "deferred",
          assigned_agent_id: null,
          accepted_at: null,
          preferred_agent_id: user.id,
          callback_at: callbackAt.toISOString(),
          reassignment_count: (lead.reassignment_count ?? 0) + 1,
          metadata: {
            ...prevMetadata,
            lastDefer: {
              callbackAt: callbackAt.toISOString(),
              notes: notes || null,
              agentId: user.id,
              agentName: agentRow?.name ?? null,
              at: now,
              preservedCallInitiatedAt: lead.call_initiated_at ?? null,
              preservedKycCompletedAt: lead.kyc_completed_at ?? null,
            },
          },
        })
        .eq("id", leadId)
        .eq("assigned_agent_id", user.id)
        .select("id");

      if (updateError) {
        console.error("lead-outcome defer:", updateError);
        const locked = String(updateError.message ?? "").includes("Unsuccessful team");
        return jsonResponse(
          { error: locked ? "Unsuccessful team leads cannot be released or reopened by the installer. Ask WAM Admin." : "Failed to schedule reminder", dispatch: false },
          locked ? 409 : 500,
        );
      }
      if (!mutationCommitted(deferredRows)) {
        return jsonResponse({ error: "Lead changed, retry", dispatch: false }, 409);
      }

      return jsonResponse({
        success: true,
        status: "deferred",
        callbackAt: callbackAt.toISOString(),
      });
    }

    if (RELEASE_ACTIONS.has(action)) {
      const outcome = action === "release" ? "kyc_failed" : action;
      const notes = String(body.notes ?? "").trim();
      const previousStatus = lead.status;
      const previousAcceptedAt = lead.accepted_at ?? null;

      const { data: agentRow } = await service
        .from("agents")
        .select("name")
        .eq("id", user.id)
        .maybeSingle();

      const metadata = {
        ...prevMetadata,
        lastRelease: {
          reason: outcome,
          action,
          notes: notes || null,
          agentId: user.id,
          agentName: agentRow?.name ?? null,
          at: now,
        },
      };

      const { data: releasedRows, error: updateError } = await service
        .from("inbound_leads")
        .update({
          status: "needs_reassignment",
          assigned_agent_id: null,
          accepted_at: null,
          kyc_outcome: outcome,
          reassignment_count: (lead.reassignment_count ?? 0) + 1,
          metadata,
        })
        .eq("id", leadId)
        .eq("assigned_agent_id", user.id)
        .select("id");

      if (updateError) {
        console.error("lead-outcome release:", updateError);
        const locked = String(updateError.message ?? "").includes("Unsuccessful team");
        return jsonResponse(
          { error: locked ? "Unsuccessful team leads cannot be released or reopened by the installer. Ask WAM Admin." : "Failed to release lead", dispatch: false },
          locked ? 409 : 500,
        );
      }
      if (!mutationCommitted(releasedRows)) {
        return jsonResponse({ error: "Lead changed, retry", dispatch: false }, 409);
      }

      const dispatchResult = await dispatchLead(service, leadId, {
        excludeAgentIds: [user.id],
      });

      if (dispatchResult.outcome === "offered") {
        return jsonResponse({
          success: true,
          status: "offered",
          releaseReason: outcome,
          reassigned: true,
          dispatch: dispatchResult,
        });
      }

      const { error: restoreError } = await service
        .from("inbound_leads")
        .update({
          status: previousStatus,
          assigned_agent_id: user.id,
          accepted_at: previousAcceptedAt,
          kyc_outcome: outcome,
          metadata,
        })
        .eq("id", leadId);

      if (restoreError) {
        console.error("lead-outcome release restore:", restoreError);
        return jsonResponse({ error: "Failed to keep lead active" }, 500);
      }

      return jsonResponse({
        success: true,
        status: previousStatus,
        releaseReason: outcome,
        reassigned: false,
        dispatch: dispatchResult,
      });
    }

    return jsonResponse({ error: "Unhandled action" }, 400);
  } catch (err) {
    console.error("lead-outcome:", err);
    return jsonResponse({ error: "Internal server error" }, 500);
  }
});
