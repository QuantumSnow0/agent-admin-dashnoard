SELECT
  n.nspname AS schema,
  p.proname AS name,
  pg_catalog.array_to_string(p.proacl, ',') AS acl
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.proname IN (
    'request_lead_reassignment',
    'withdraw_lead_reassignment',
    'submit_lead_issue_report',
    'list_lead_reassignment_requests',
    'list_lead_issue_reports',
    'lead_ops_write_audit',
    'lead_ops_try_notify',
    'lead_ops_notify_admins'
  )
ORDER BY p.proname;