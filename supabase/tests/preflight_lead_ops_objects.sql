SELECT
  to_regclass('public.lead_reassignment_requests') AS reassignment_table,
  to_regclass('public.lead_issue_reports') AS issue_table,
  to_regclass('public.lead_ops_audit') AS audit_table,
  (SELECT count(*) FROM public.inbound_leads) AS inbound_leads_count,
  (SELECT pg_get_constraintdef(oid)
     FROM pg_constraint
     WHERE conrelid = 'public.notifications'::regclass
       AND conname = 'notifications_type_check') AS notification_check;