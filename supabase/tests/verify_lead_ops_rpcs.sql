SELECT p.proname
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.proname IN (
    'request_lead_reassignment',
    'withdraw_lead_reassignment',
    'submit_lead_issue_report',
    'list_lead_reassignment_requests',
    'list_lead_issue_reports'
  )
ORDER BY p.proname;