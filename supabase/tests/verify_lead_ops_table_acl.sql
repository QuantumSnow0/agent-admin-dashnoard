SELECT c.relname, c.relacl::text AS acl
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public'
  AND c.relname IN (
    'lead_reassignment_requests',
    'lead_issue_reports',
    'lead_ops_audit'
  )
ORDER BY c.relname;