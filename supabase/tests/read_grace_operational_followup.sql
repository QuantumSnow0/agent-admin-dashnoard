-- Read-only inspection of the Grace Wanjiku test lead operational follow-up.
-- Does not print customer phone, email, or address.
SELECT
  l.id,
  l.status,
  l.callback_at,
  l.assigned_agent_id,
  l.attributed_agent_id,
  l.submitted_by_agent_id,
  l.product,
  l.metadata -> 'operationalFollowUp' AS operational_follow_up,
  l.metadata #>> '{operationalFollowUp,reasonId}' AS follow_reason_id,
  l.metadata #>> '{operationalFollowUp,reasonLabel}' AS follow_reason_label,
  length(COALESCE(l.metadata #>> '{operationalFollowUp,notes}', '')) AS follow_notes_len,
  left(COALESCE(l.metadata #>> '{operationalFollowUp,notes}', ''), 80) AS follow_notes_preview,
  l.metadata #>> '{operationalFollowUp,callbackAt}' AS follow_callback_at,
  l.metadata #>> '{operationalFollowUp,at}' AS follow_at,
  l.metadata #>> '{operationalFollowUp,byAgentId}' AS follow_by,
  l.metadata #>> '{operationalFollowUp,clearedAt}' AS follow_cleared_at
FROM public.inbound_leads l
WHERE l.customer_name ILIKE 'Grace Wanjiku%'
ORDER BY l.updated_at DESC NULLS LAST
LIMIT 5;

SELECT
  n.id,
  n.agent_id,
  n.type,
  n.title,
  n.message,
  n.related_id,
  n.metadata,
  n.created_at
FROM public.notifications n
WHERE n.type = 'LEAD_SUBMITTED_STATUS'
  AND n.related_id IN (
    SELECT id FROM public.inbound_leads WHERE customer_name ILIKE 'Grace Wanjiku%'
  )
ORDER BY n.created_at DESC
LIMIT 10;
