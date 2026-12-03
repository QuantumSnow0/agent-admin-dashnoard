import {
  LEAD_TEAM_ASSIGNED_TYPE,
  buildTeamLeadExpoPushPayload,
} from "./team-lead-push-payload.ts";

function assert(condition: unknown, message: string) {
  if (!condition) throw new Error(message);
}

const android = buildTeamLeadExpoPushPayload({
  token: "ExponentPushToken[x]",
  deviceType: "android",
  notificationId: "n1",
  leadId: "lead-1",
  title: "New Team Lead",
  message: "Grace has submitted a new customer lead assigned to you.",
  leadOfferChannelId: "wam_lead_offers_v9",
  leadSound: "lead_push_alert",
  submitterAgentId: "agent-1",
});

assert(android.channelId === "wam_lead_offers_v9", "reuses LEAD_OFFER channel");
assert(android.sound === "lead_push_alert", "reuses inbound lead sound");
assert(android.title === "New Team Lead", "title");
assert(
  (android.data as Record<string, string>).type === LEAD_TEAM_ASSIGNED_TYPE,
  "data type LEAD_TEAM_ASSIGNED",
);
assert(
  (android.data as Record<string, string>).relatedId === "lead-1",
  "relatedId is lead",
);
assert(
  !(JSON.stringify(android).toLowerCase().includes("2547")),
  "no phone leakage",
);

const ios = buildTeamLeadExpoPushPayload({
  token: "ExponentPushToken[y]",
  deviceType: "ios",
  notificationId: "n2",
  leadId: "lead-2",
  title: "New Team Lead",
  message: "A team agent submitted a lead.",
  leadOfferChannelId: "wam_lead_offers_v9",
  leadSound: "lead_push_alert.wav",
});
assert(ios.sound === "lead_push_alert.wav", "ios sound filename");

console.log("team-lead-push-payload.test.ts: ok");
