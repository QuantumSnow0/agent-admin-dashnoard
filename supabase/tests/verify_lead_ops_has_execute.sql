SELECT
  p.proname,
  has_function_privilege('authenticated', p.oid, 'EXECUTE') AS authenticated_execute,
  has_function_privilege('anon', p.oid, 'EXECUTE') AS anon_execute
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