-- Read-only post-deploy verification. Do not INSERT/UPDATE customer rows.

SELECT 'tables' AS check_name, jsonb_build_object(
  'lead_reassignment_requests', to_regclass('public.lead_reassignment_requests') IS NOT NULL,
  'lead_issue_reports', to_regclass('public.lead_issue_reports') IS NOT NULL,
  'lead_ops_audit', to_regclass('public.lead_ops_audit') IS NOT NULL,
  'inbound_leads_count', (SELECT count(*) FROM public.inbound_leads)
) AS result;
