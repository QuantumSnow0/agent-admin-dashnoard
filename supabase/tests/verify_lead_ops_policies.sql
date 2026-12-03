SELECT c.relname AS table_name, c.relrowsecurity AS rls, pol.polname, pol.polcmd
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
LEFT JOIN pg_policy pol ON pol.polrelid = c.oid
WHERE n.nspname = 'public'
  AND c.relname IN (
    'lead_reassignment_requests',
    'lead_issue_reports',
    'lead_ops_audit'
  )
ORDER BY c.relname, pol.polname;