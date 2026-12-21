import { NextResponse } from "next/server";
import { requireAdminApi } from "@/lib/admin-api";
import { createServiceClient } from "@/lib/supabase/service";
import {
  buildAirtelConnectRegistrationPayload,
  RegistrationPayloadError,
} from "@/lib/airtel-connect/registration-payload";

export const dynamic = "force-dynamic";

export async function GET(
  _request: Request,
  context: { params: Promise<{ agentId: string }> },
) {
  const auth = await requireAdminApi();
  if (auth.error) return auth.error;

  const { agentId } = await context.params;

  try {
    const payload = await buildAirtelConnectRegistrationPayload(
      createServiceClient(),
      agentId,
    );
    return NextResponse.json(
      { payload },
      { headers: { "Cache-Control": "no-store" } },
    );
  } catch (err) {
    if (err instanceof RegistrationPayloadError) {
      return NextResponse.json({ error: err.message }, { status: err.status });
    }
    console.error("[admin/airtel-connect/payload]", err);
    return NextResponse.json({ error: "Internal server error" }, { status: 500 });
  }
}
