SELECT
  c.relname,
  has_table_privilege('authenticated', c.oid, 'SELECT') AS sel,
  has_table_privilege('authenticated', c.oid, 'INSERT') AS ins,
  has_table_privilege('authenticated', c.oid, 'UPDATE') AS upd,
  has_table_privilege('authenticated', c.oid, 'DELETE') AS del,
  c.relrowsecurity AS rls
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public'
  AND c.relname IN (
    'lead_reassignment_requests',
    'lead_issue_reports',
    'lead_ops_audit'
  )
ORDER BY c.relname;