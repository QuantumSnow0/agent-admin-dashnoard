SELECT
  id,
  status,
  callback_at,
  assigned_agent_id,
  attributed_agent_id,
  submitted_by_agent_id,
  product,
  metadata #>> '{operationalFollowUp,reasonId}' AS follow_reason_id,
  metadata #>> '{operationalFollowUp,reasonLabel}' AS follow_reason_label,
  length(COALESCE(metadata #>> '{operationalFollowUp,notes}', '')) AS follow_notes_len,
  left(COALESCE(metadata #>> '{operationalFollowUp,notes}', ''), 120) AS follow_notes_preview,
  metadata #>> '{operationalFollowUp,callbackAt}' AS follow_callback_at,
  metadata #>> '{operationalFollowUp,at}' AS follow_at,
  metadata #>> '{operationalFollowUp,byAgentId}' AS follow_by,
  metadata #>> '{operationalFollowUp,clearedAt}' AS follow_cleared_at
FROM public.inbound_leads
WHERE id = '401c4ea5-d76d-4884-a3bc-86cb1233489a';
