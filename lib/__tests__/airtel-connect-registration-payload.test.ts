import assert from "node:assert/strict";
import { describe, it } from "node:test";
import type { SupabaseClient } from "@supabase/supabase-js";
import {
  buildAirtelConnectRegistrationPayload,
  groupTownClusters,
  type ClusterRow,
} from "../airtel-connect/registration-payload";

const AGENT_ID = "3f2b8c1e-1d2a-4c3b-9e8f-0a1b2c3d4e5f";
const VERSION = "FWA CLUSTERS.xlsx#sha256:test";

function clusterRow(town: string, cluster: string): ClusterRow {
  return { town, town_key: town.trim().toUpperCase(), cluster_hbb: cluster, source_version: VERSION };
}

/** Minimal stand-in for the two queries the payload builder makes. */
function fakeService(agent: Record<string, unknown> | null, clusters: ClusterRow[]) {
  const result = (table: string) =>
    table === "agents" ? { data: agent, error: null } : { data: clusters, error: null };
  return {
    from(table: string) {
      const chain = {
        select: () => chain,
        eq: () => chain,
        order: () => chain,
        limit: () => Promise.resolve(result(table)),
        maybeSingle: () => Promise.resolve(result(table)),
      };
      return chain;
    },
  } as unknown as SupabaseClient;
}

const approvedAgent = {
  id: AGENT_ID,
  name: "Test Agent",
  email: "agent@example.com",
  airtel_phone: "0794478396",
  town: "Kisumu",
  area: "Milimani Estate",
  status: "approved",
  is_admin: false,
  airtel_connect_opened: false,
};

describe("groupTownClusters", () => {
  it("removes duplicate clusters and keeps the order of first appearance", () => {
    const options = groupTownClusters([
      clusterRow("KISUMU", "AHERO"),
      clusterRow("KISUMU", "KONDELE"),
      clusterRow("KISUMU", "AHERO"),
      clusterRow("KISUMU", " KONDELE "),
      clusterRow("KISUMU", "CENTRAL KISUMU"),
      clusterRow("KISUMU", "AHERO"),
    ]);
    assert.equal(options.length, 1);
    assert.deepEqual(options[0].clusters, ["AHERO", "KONDELE", "CENTRAL KISUMU"]);
  });

  it("keeps each town's clusters separate and marks Nairobi for selection", () => {
    const options = groupTownClusters([
      clusterRow("NAIROBI", "WESTLANDS"),
      clusterRow("ELDORET", "AINABKOI"),
      clusterRow("NAIROBI", "KASARANI"),
      clusterRow("NAIROBI", "WESTLANDS"),
    ]);
    const nairobi = options.find((o) => o.townKey === "NAIROBI");
    const eldoret = options.find((o) => o.townKey === "ELDORET");
    assert.deepEqual(nairobi?.clusters, ["WESTLANDS", "KASARANI"]);
    assert.equal(nairobi?.selectionMode, "select");
    assert.deepEqual(eldoret?.clusters, ["AINABKOI"]);
    assert.equal(eldoret?.selectionMode, "all");
  });
});

describe("buildAirtelConnectRegistrationPayload", () => {
  const clusters = [clusterRow("KISUMU", "AHERO"), clusterRow("KISUMU", "KONDELE"), clusterRow("KISUMU", "AHERO")];

  it("leaves the address blank and reports no address issue, even when the agent has an area", async () => {
    const payload = await buildAirtelConnectRegistrationPayload(fakeService(approvedAgent, clusters), AGENT_ID);
    assert.deepEqual(payload.fields.address, { value: "", source: "", needsReview: false, reason: null });
    assert.equal(payload.issues.some((i) => i.field === "address"), false);
    assert.deepEqual(payload.issues, []);
  });

  it("matches the agent's town and returns its unique clusters in order", async () => {
    const payload = await buildAirtelConnectRegistrationPayload(fakeService(approvedAgent, clusters), AGENT_ID);
    assert.equal(payload.location.matchedTownKey, "KISUMU");
    assert.deepEqual(payload.townOptions.find((t) => t.townKey === "KISUMU")?.clusters, ["AHERO", "KONDELE"]);
  });

  it("does not substitute a town when the agent's town is not mapped", async () => {
    const payload = await buildAirtelConnectRegistrationPayload(
      fakeService({ ...approvedAgent, town: "Kiambu" }, clusters),
      AGENT_ID,
    );
    assert.equal(payload.location.matchedTownKey, null);
    assert.ok(payload.issues.some((i) => i.field === "location" && i.severity === "error"));
    assert.equal(payload.fields.address.value, "");
  });
});
