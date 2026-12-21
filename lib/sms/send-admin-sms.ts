/**
 * Admin SMS via Onfon edge function (reuses existing ONFON_* secrets on Supabase).
 * Auth: pass the signed-in admin's access token (preferred), or service role if it matches.
 *
 * Automatically splits large recipient lists into batches so each Onfon API call
 * stays within the 299-SMS-per-request limit (299 agents for single line,
 * 149 agents = up to 298 SMS for both lines).
 */

const MAX_SMS_PER_BATCH = 299;

export type AdminSmsResult = {
  ok: boolean;
  sent: number;
  skipped: number;
  failed: number;
  batches?: number;
  error?: string;
  skippedDetails?: { agentId: string; reason: string }[];
  failedDetails?: { agentId: string; phone: string; error: string }[];
};

type EdgeSmsResponse = {
  success?: boolean;
  sent?: number;
  skipped?: number;
  failed?: number;
  error?: string;
  skippedDetails?: { agentId: string; reason: string }[];
  failedDetails?: { agentId: string; phone: string; error: string }[];
};

export async function sendAdminSms(input: {
  agentIds: string[];
  message: string;
  title?: string;
  recordInApp?: boolean;
  phoneTarget?: "airtel" | "safaricom" | "both";
  /** Signed-in admin JWT from Supabase session */
  accessToken: string;
}): Promise<AdminSmsResult> {
  const baseUrl = process.env.NEXT_PUBLIC_SUPABASE_URL?.trim().replace(/\/$/, "");
  const accessToken = input.accessToken?.trim();

  if (!baseUrl) {
    return {
      ok: false,
      sent: 0,
      skipped: 0,
      failed: 0,
      error: "Missing NEXT_PUBLIC_SUPABASE_URL",
    };
  }

  if (!accessToken) {
    return {
      ok: false,
      sent: 0,
      skipped: 0,
      failed: 0,
      error: "Missing admin session token",
    };
  }

  const phoneTarget = input.phoneTarget ?? "airtel";
  const uniqueAgentIds = Array.from(
    new Set(input.agentIds.map((id) => id.trim()).filter(Boolean)),
  );

  if (uniqueAgentIds.length === 0) {
    return {
      ok: false,
      sent: 0,
      skipped: 0,
      failed: 0,
      error: "No valid agent IDs provided",
    };
  }

  const linesPerAgent = phoneTarget === "both" ? 2 : 1;
  const maxAgentsPerBatch = Math.max(
    1,
    Math.floor(MAX_SMS_PER_BATCH / linesPerAgent),
  );

  const batches: string[][] = [];
  for (let i = 0; i < uniqueAgentIds.length; i += maxAgentsPerBatch) {
    batches.push(uniqueAgentIds.slice(i, i + maxAgentsPerBatch));
  }

  let totalSent = 0;
  let totalSkipped = 0;
  let totalFailed = 0;
  const allSkippedDetails: { agentId: string; reason: string }[] = [];
  const allFailedDetails: { agentId: string; phone: string; error: string }[] = [];
  const batchErrors: string[] = [];
  let anyBatchOk = false;

  for (let idx = 0; idx < batches.length; idx++) {
    const batchIds = batches[idx];
    try {
      const res = await fetch(`${baseUrl}/functions/v1/admin-send-sms`, {
        method: "POST",
        headers: {
          Authorization: `Bearer ${accessToken}`,
          apikey: process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY?.trim() || accessToken,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          agentIds: batchIds,
          message: input.message,
          title: input.title,
          recordInApp: input.recordInApp !== false,
          phoneTarget,
        }),
      });

      const data = (await res.json().catch(() => ({}))) as EdgeSmsResponse;

      totalSent += data.sent ?? 0;
      totalSkipped += data.skipped ?? 0;
      totalFailed += data.failed ?? 0;
      if (Array.isArray(data.skippedDetails)) {
        allSkippedDetails.push(...data.skippedDetails);
      }
      if (Array.isArray(data.failedDetails)) {
        allFailedDetails.push(...data.failedDetails);
      }

      if (!res.ok) {
        const msg = data.error || `SMS API failed (${res.status})`;
        batchErrors.push(
          batches.length > 1 ? `Batch ${idx + 1}/${batches.length}: ${msg}` : msg,
        );
      } else {
        if (data.success === true || (data.sent ?? 0) > 0) {
          anyBatchOk = true;
        }
        if ((data.failed ?? 0) > 0 && data.error) {
          batchErrors.push(
            batches.length > 1
              ? `Batch ${idx + 1}/${batches.length}: ${data.error}`
              : data.error,
          );
        }
      }
    } catch (err) {
      const msg = err instanceof Error ? err.message : "SMS request failed";
      batchErrors.push(
        batches.length > 1 ? `Batch ${idx + 1}/${batches.length}: ${msg}` : msg,
      );
    }
  }

  const ok = anyBatchOk || totalSent > 0;
  const error =
    batchErrors.length > 0
      ? batchErrors.join("; ")
      : totalFailed > 0 || totalSent === 0
        ? allFailedDetails[0]?.error ??
          allSkippedDetails[0]?.reason ??
          (totalSent === 0 ? "No SMS delivered" : undefined)
        : undefined;

  return {
    ok,
    sent: totalSent,
    skipped: totalSkipped,
    failed: totalFailed,
    batches: batches.length,
    error,
    skippedDetails: allSkippedDetails.length ? allSkippedDetails : undefined,
    failedDetails: allFailedDetails.length ? allFailedDetails : undefined,
  };
}
