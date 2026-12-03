import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";
import { handleCorsPreflight, jsonResponse } from "../_shared/dispatch/cors.ts";
import { dispatchLead } from "../_shared/dispatch/dispatch-service.ts";
import { normalizePhoneKey } from "../_shared/dispatch/geo.ts";
import { parsePreviewGooglePlace } from "../_shared/dispatch/matching.ts";
import {
  buildTeamLeadInstallerNotifyCopy,
  isTeamAgentDirectRouteActiveForSubmitter,
  planTeamAgentLeadRouting,
} from "../_shared/dispatch/team-agent-routing.ts";
import { LEAD_TEAM_ASSIGNED_TYPE } from "../_shared/dispatch/team-lead-push-payload.ts";
import { deliverPushNotification } from "../_shared/dispatch/push-delivery.ts";

/**
 * submit-agent-inbound-lead
 *
 * Authenticated agent submits an Airtel interest lead (no install / no Connect).
 * Same customer fields as Airtel registration + visit date/time; no Order ID.
 * Requires Google Places landmark (same pin shape as website leads) for dispatch.
 *
 * Team routing (opt-in):
 *   TEAM_AGENT_DIRECT_ROUTE=true → all team agents (unassigned blocked)
 *   TEAM_AGENT_DIRECT_ROUTE_PILOT_AGENT_IDS=<uuid,...> → only those agents
 *     (others keep legacy pool). Server env only; never client-supplied.
 *   Assigned allowlisted team agent → atomic direct assign (no pool)
 *   Unassigned / ineligible allowlisted agent → 403 block (no insert)
 *   Installer personal → legacy pool
 * Default / empty allowlist → legacy pool for all.
 */

type Body = {
  customerName?: string;
  primaryPhone?: string;
  alternatePhone?: string | null;
  email?: string | null;
  installationTown?: string;
  installationArea?: string | null;
  deliveryLandmark?: string | null;
  county?: string | null;
  preferredPackage?: string | null;
  unitsRequired?: number | null;
  visitDate?: string | null;
  visitTime?: string | null;
  googlePlace?: unknown;
};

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

    const { data: agent, error: agentError } = await service
      .from("agents")
      .select("id, status, is_installer, name")
      .eq("id", user.id)
      .maybeSingle();

    if (agentError || !agent) {
      return jsonResponse({ error: "Agent profile not found" }, 403);
    }
    if (agent.status !== "approved") {
      return jsonResponse({ error: "Account must be approved to submit leads" }, 403);
    }

    const teamRouteEnabled = isTeamAgentDirectRouteActiveForSubmitter({
      globalFlag: Deno.env.get("TEAM_AGENT_DIRECT_ROUTE"),
      pilotAgentIds: Deno.env.get("TEAM_AGENT_DIRECT_ROUTE_PILOT_AGENT_IDS"),
      submitterId: user.id,
    });

    async function resolveTeamInstaller(): Promise<{
      assignedInstallerId: string | null;
      assignedInstallerStatus: string | null;
    }> {
      if (!teamRouteEnabled || agent.is_installer) {
        return { assignedInstallerId: null, assignedInstallerStatus: null };
      }
      const { data: membership } = await service
        .from("installer_team_memberships")
        .select("installer_id")
        .eq("agent_id", user.id)
        .eq("status", "active")
        .is("ended_at", null)
        .order("started_at", { ascending: false })
        .limit(1)
        .maybeSingle();
      if (!membership?.installer_id) {
        return { assignedInstallerId: null, assignedInstallerStatus: null };
      }
      const installerId = String(membership.installer_id);
      const { data: installerRow } = await service
        .from("agents")
        .select("id, status, is_installer")
        .eq("id", installerId)
        .maybeSingle();
      if (!installerRow?.is_installer) {
        return { assignedInstallerId: null, assignedInstallerStatus: null };
      }
      return {
        assignedInstallerId: installerId,
        assignedInstallerStatus: String(installerRow.status ?? ""),
      };
    }

    const membershipSnap = await resolveTeamInstaller();
    let routingPlan = planTeamAgentLeadRouting({
      submitterId: user.id,
      submitterIsInstaller: !!agent.is_installer,
      submitterStatus: String(agent.status),
      assignedInstallerId: membershipSnap.assignedInstallerId,
      assignedInstallerStatus: membershipSnap.assignedInstallerStatus,
      featureEnabled: teamRouteEnabled,
    });

    // Block early when flag ON and agent is ineligible — no lead row created.
    if (routingPlan.mode === "blocked") {
      return jsonResponse(
        {
          success: false,
          error: routingPlan.errorMessage,
          code: routingPlan.code,
          reason: routingPlan.reason,
        },
        403,
      );
    }

    const body = (await req.json().catch(() => ({}))) as Body;
    const customerName = String(body.customerName ?? "").trim();
    const primaryPhone = String(body.primaryPhone ?? "").trim();
    const email = String(body.email ?? "").trim();
    const installationTown = String(body.installationTown ?? "").trim();
    const preferredPackage = String(body.preferredPackage ?? "").trim().toLowerCase();
    const visitDate = String(body.visitDate ?? "").trim();
    const visitTime = String(body.visitTime ?? "").trim();
    const unitsRequired = Number(body.unitsRequired);

    const googlePlaceRaw =
      body.googlePlace && typeof body.googlePlace === "object"
        ? (body.googlePlace as Record<string, unknown>)
        : null;
    const googlePlace = parsePreviewGooglePlace(googlePlaceRaw);
    const deliveryLandmark =
      String(body.deliveryLandmark ?? "").trim() ||
      googlePlace?.name?.trim() ||
      "";
    const county =
      String(body.county ?? "").trim() ||
      (googlePlace?.county ? String(googlePlace.county).trim() : "") ||
      null;
    const installationArea =
      String(body.installationArea ?? "").trim() ||
      (googlePlaceRaw?.neighborhood
        ? String(googlePlaceRaw.neighborhood).trim()
        : "") ||
      (googlePlaceRaw?.sublocalityLevel1
        ? String(googlePlaceRaw.sublocalityLevel1).trim()
        : "") ||
      (googlePlaceRaw?.sublocality
        ? String(googlePlaceRaw.sublocality).trim()
        : "") ||
      null;

    const missing: string[] = [];
    if (!customerName) missing.push("customerName");
    if (!primaryPhone) missing.push("primaryPhone");
    if (!email) missing.push("email");
    if (!installationTown) missing.push("installationTown");
    if (!googlePlace) missing.push("googlePlace");
    if (!deliveryLandmark) missing.push("deliveryLandmark");
    if (!["standard", "premium"].includes(preferredPackage)) {
      missing.push("preferredPackage");
    }
    if (!Number.isInteger(unitsRequired) || unitsRequired < 1 || unitsRequired > 2) {
      missing.push("unitsRequired");
    }
    if (!visitDate) missing.push("visitDate");
    if (!visitTime) missing.push("visitTime");
    if (missing.length > 0) {
      return jsonResponse(
        { error: "Validation failed", fields: missing },
        400,
      );
    }

    const dedupeKey = normalizePhoneKey(primaryPhone);
    if (!dedupeKey) {
      return jsonResponse({ error: "Invalid phone number" }, 400);
    }

    const blockingStatuses = [
      "pending_dispatch",
      "offered",
      "assigned",
      "kyc_in_progress",
      "kyc_completed",
      "needs_reassignment",
      "admin_queue",
      "deferred",
      "pending_install",
    ];
    const { data: existing } = await service
      .from("inbound_leads")
      .select("id, status")
      .eq("dedupe_phone_key", dedupeKey)
      .in("status", blockingStatuses)
      .limit(1)
      .maybeSingle();

    if (existing) {
      return jsonResponse(
        {
          success: false,
          duplicate: true,
          existingLeadId: existing.id,
          message: "An active lead already exists for this phone number",
        },
        409,
      );
    }

    // Store full place payload (incl. locality fields) like website leads.
    const googlePlaceMeta = {
      placeId: googlePlace!.placeId,
      name: googlePlace!.name,
      formattedAddress: googlePlace!.formattedAddress,
      lat: googlePlace!.lat,
      lng: googlePlace!.lng,
      county: googlePlace!.county ?? null,
      locality: googlePlaceRaw?.locality
        ? String(googlePlaceRaw.locality)
        : null,
      neighborhood: googlePlaceRaw?.neighborhood
        ? String(googlePlaceRaw.neighborhood)
        : null,
      sublocality: googlePlaceRaw?.sublocality
        ? String(googlePlaceRaw.sublocality)
        : null,
      sublocalityLevel1: googlePlaceRaw?.sublocalityLevel1
        ? String(googlePlaceRaw.sublocalityLevel1)
        : null,
      sublocalityLevel2: googlePlaceRaw?.sublocalityLevel2
        ? String(googlePlaceRaw.sublocalityLevel2)
        : null,
      adminAreaLevel2: googlePlaceRaw?.adminAreaLevel2
        ? String(googlePlaceRaw.adminAreaLevel2)
        : null,
    };

    const baseMeta: Record<string, unknown> = {
      submitted_by_agent_id: user.id,
      unitsRequired,
      googlePlace: googlePlaceMeta,
    };
    // Diagnostic only when flag is on — no secrets / customer extras.
    if (teamRouteEnabled) {
      baseMeta.teamRouting = {
        mode: routingPlan.mode,
        reason: routingPlan.reason,
      };
    }

    const baseRow = {
      source: "agent_own",
      product: "airtel",
      county,
      installation_town: installationTown,
      installation_area: installationArea || null,
      delivery_landmark: deliveryLandmark,
      customer_name: customerName,
      primary_phone: primaryPhone,
      alternate_phone: String(body.alternatePhone ?? "").trim() || null,
      email,
      preferred_package: preferredPackage,
      visit_date: visitDate,
      visit_time: visitTime,
      dedupe_phone_key: dedupeKey,
      submitted_by_agent_id: user.id,
    };

    // --- Direct assign to active team installer (flag on) ---
    // Atomic RPC is mandatory. No non-atomic insert, no pool fallback.
    if (routingPlan.mode === "direct_assign") {
      let leadId: string | null = null;
      let installerId: string | null = null;

      const { data: rpcRows, error: rpcError } = await service.rpc(
        "submit_team_agent_direct_lead",
        {
          p_submitter_id: user.id,
          p_customer_name: customerName,
          p_primary_phone: primaryPhone,
          p_email: email,
          p_installation_town: installationTown,
          p_installation_area: installationArea || null,
          p_delivery_landmark: deliveryLandmark,
          p_county: county,
          p_preferred_package: preferredPackage,
          p_visit_date: visitDate,
          p_visit_time: visitTime,
          p_dedupe_phone_key: dedupeKey,
          p_alternate_phone: String(body.alternatePhone ?? "").trim() || null,
          p_metadata: baseMeta,
        },
      );

      if (rpcError) {
        const msg = rpcError.message ?? "";
        if (msg.includes("TEAM_INSTALLER_INELIGIBLE")) {
          return jsonResponse(
            {
              success: false,
              error: msg.replace(/^[A-Z_]+:\s*/, ""),
              code: "TEAM_INSTALLER_INELIGIBLE",
              reason: "installer_not_approved",
            },
            403,
          );
        }
        if (msg.includes("TEAM_INSTALLER_MISSING")) {
          return jsonResponse(
            {
              success: false,
              error: msg.replace(/^[A-Z_]+:\s*/, ""),
              code: "TEAM_INSTALLER_MISSING",
              reason: "installer_missing",
            },
            403,
          );
        }
        if (msg.includes("TEAM_INSTALLER_REQUIRED")) {
          return jsonResponse(
            {
              success: false,
              error: msg.replace(/^[A-Z_]+:\s*/, ""),
              code: "TEAM_INSTALLER_REQUIRED",
              reason: "unassigned_agent_no_installer",
            },
            403,
          );
        }
        console.error("submit-agent-inbound-lead atomic rpc:", rpcError);
        return jsonResponse(
          {
            success: false,
            error:
              "Could not assign this lead to your installer. Your details were not submitted. Please retry.",
            code: "TEAM_DIRECT_ASSIGN_UNAVAILABLE",
            reason: "atomic_rpc_unavailable",
          },
          503,
        );
      }

      if (!Array.isArray(rpcRows) || !rpcRows[0]?.lead_id) {
        console.error("submit-agent-inbound-lead atomic rpc empty:", rpcRows);
        return jsonResponse(
          {
            success: false,
            error:
              "Could not assign this lead to your installer. Your details were not submitted. Please retry.",
            code: "TEAM_DIRECT_ASSIGN_UNAVAILABLE",
            reason: "atomic_rpc_empty",
          },
          503,
        );
      }

      leadId = String(rpcRows[0].lead_id);
      installerId = String(rpcRows[0].installer_id);

      // Same inbound lead sound/channel via LEAD_TEAM_ASSIGNED → send-push.
      // Failure must not roll back the lead. Deduped by notification_push_receipts.
      try {
        const copy = buildTeamLeadInstallerNotifyCopy({
          submitterName:
            typeof agent.name === "string" ? agent.name : null,
        });
        const { data: notification, error: notifyError } = await service
          .from("notifications")
          .insert({
            agent_id: installerId!,
            type: LEAD_TEAM_ASSIGNED_TYPE,
            title: copy.title,
            message: copy.message,
            related_id: leadId!,
            metadata: {
              kind: "team_direct_assign",
              leadId: leadId!,
              product: "airtel",
              source: "agent_own",
              submitted_by_agent_id: user.id,
              atomic: true,
            },
          })
          .select("id, agent_id, type, title, message, related_id, metadata")
          .single();
        if (!notifyError && notification) {
          await deliverPushNotification(notification);
        } else if (notifyError) {
          console.error(
            "submit-agent-inbound-lead team notify insert:",
            notifyError,
          );
        }
      } catch (notifyErr) {
        console.error("submit-agent-inbound-lead installer notify:", notifyErr);
      }

      return jsonResponse({
        success: true,
        leadId: leadId!,
        dispatch: {
          outcome: "direct_assign",
          reason: "active_team_membership",
          agentId: installerId!,
          atomic: true,
        },
      });
    }

    // --- Legacy pool (default / installer personal / flag off) ---
    const { data: lead, error: insertError } = await service
      .from("inbound_leads")
      .insert({
        ...baseRow,
        status: "pending_dispatch",
        metadata: baseMeta,
      })
      .select("id")
      .single();

    if (insertError || !lead) {
      console.error("submit-agent-inbound-lead insert:", insertError);
      return jsonResponse({ error: "Failed to create lead" }, 500);
    }

    const dispatchResult = await dispatchLead(service, lead.id, {
      excludeAgentIds: [user.id],
    });

    return jsonResponse({
      success: true,
      leadId: lead.id,
      dispatch: dispatchResult,
    });
  } catch (err) {
    console.error("submit-agent-inbound-lead:", err);
    return jsonResponse({ error: "Internal server error" }, 500);
  }
});
