import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { toAirtelConnectMsisdn } from "../airtel-connect/msisdn";

describe("Airtel Connect MSISDN", () => {
  it("removes exactly one leading zero", () => {
    assert.deepEqual(toAirtelConnectMsisdn("0794478396"), {
      ok: true,
      source: "0794478396",
      msisdn: "794478396",
    });
    const result = toAirtelConnectMsisdn(" 0101 393 047 ");
    assert.equal(result.ok, true);
    assert.equal(result.ok && result.msisdn, "101393047");
  });

  it("does not convert international or malformed numbers", () => {
    for (const raw of ["+254794478396", "254794478396", "794478396", "00794478396", "07944783", "", null]) {
      assert.equal(toAirtelConnectMsisdn(raw).ok, false, String(raw));
    }
  });
});
