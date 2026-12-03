/**
 * Expo push payload for team-agent → installer direct assigns.
 * Reuses the inbound LEAD_OFFER Android channel + custom lead sound.
 * Distinct title/body; opens lead details (not offer accept/decline).
 */

export const LEAD_TEAM_ASSIGNED_TYPE = "LEAD_TEAM_ASSIGNED";

export function buildTeamLeadExpoPushPayload(input: {
  token: string;
  deviceType: string;
  notificationId: string;
  leadId: string;
  title: string;
  message: string;
  leadOfferChannelId: string;
  leadSound: string;
  submitterAgentId?: string;
}): Record<string, unknown> {
  const {
    token,
    deviceType,
    notificationId,
    leadId,
    title,
    message,
    leadOfferChannelId,
    leadSound,
    submitterAgentId,
  } = input;

  const tag = `wam_team_lead_${leadId}`;
  const data: Record<string, string> = {
    type: LEAD_TEAM_ASSIGNED_TYPE,
    notificationId,
    relatedId: leadId,
    leadId,
    title,
    message,
    body: message,
    channelId: leadOfferChannelId,
    sound: leadSound,
    // Same category as inbound leads so OS associates with lead-alert UX,
    // but kind distinguishes from pool offers (no accept/decline actions).
    categoryId: "LEAD_OFFER",
    kind: "team_direct_assign",
    metadata: JSON.stringify({
      kind: "team_direct_assign",
      leadId,
      submitted_by_agent_id: submitterAgentId ?? null,
    }),
  };

  if (deviceType !== "ios") {
    return {
      to: token,
      priority: "high",
      tag,
      title,
      body: message,
      sound: leadSound,
      channelId: leadOfferChannelId,
      categoryId: "LEAD_OFFER",
      data: {
        ...data,
        tag,
      },
    };
  }

  return {
    to: token,
    sound: leadSound,
    title,
    body: message,
    data,
    badge: 1,
    priority: "high",
    categoryId: "LEAD_OFFER",
    tag,
  };
}
