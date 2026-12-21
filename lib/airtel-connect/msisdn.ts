/**
 * Airtel Connect MSISDN: the stored local number with exactly one leading zero
 * removed (0794478396 -> 794478396). Anything else is returned as an error for
 * administrator review rather than being converted.
 */

export type AirtelConnectMsisdn =
  | { ok: true; source: string; msisdn: string }
  | { ok: false; source: string; reason: string };

const MSISDN_PATTERN = /^[17]\d{8}$/;

export function isValidAirtelConnectMsisdn(value: string): boolean {
  return MSISDN_PATTERN.test(value);
}

export function toAirtelConnectMsisdn(
  raw: string | null | undefined,
): AirtelConnectMsisdn {
  const source = (raw ?? "").trim();
  if (!source) {
    return { ok: false, source, reason: "Agent has no Airtel phone number." };
  }

  const compact = source.replace(/\s+/g, "");
  if (!/^\d+$/.test(compact)) {
    return {
      ok: false,
      source,
      reason:
        "Phone contains characters other than digits (for example a +254 prefix). Review manually.",
    };
  }
  if (!compact.startsWith("0")) {
    return {
      ok: false,
      source,
      reason: "Phone does not start with 0, so the leading zero cannot be removed. Review manually.",
    };
  }

  const msisdn = compact.slice(1);
  if (!isValidAirtelConnectMsisdn(msisdn)) {
    return {
      ok: false,
      source,
      reason:
        "After removing the leading 0 the number must be 9 digits starting with 7 or 1. Review manually.",
    };
  }

  return { ok: true, source, msisdn };
}
