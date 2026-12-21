import { NextResponse } from "next/server";
import { requireAdminApi } from "@/lib/admin-api";
import { createServiceClient } from "@/lib/supabase/service";
import {
  CompletionError,
  parseCompletionInput,
  recordAirtelConnectCompletion,
} from "@/lib/airtel-connect/completion";

export const dynamic = "force-dynamic";

/** Called by the dashboard when the extension reports a confirmed Airtel Connect registration. */
export async function POST(request: Request) {
  const auth = await requireAdminApi();
  if (auth.error) return auth.error;

  let body: unknown;
  try {
    body = await request.json();
  } catch {
    return NextResponse.json({ error: "Invalid JSON", code: "INVALID_INPUT" }, { status: 400 });
  }

  try {
    const input = parseCompletionInput(body);
    const result = await recordAirtelConnectCompletion(createServiceClient(), input);
    return NextResponse.json({ result }, { headers: { "Cache-Control": "no-store" } });
  } catch (err) {
    if (err instanceof CompletionError) {
      return NextResponse.json({ error: err.message, code: err.code }, { status: err.status });
    }
    console.error("[admin/airtel-connect/completion]", err);
    return NextResponse.json({ error: "Internal server error", code: "INTERNAL" }, { status: 500 });
  }
}
