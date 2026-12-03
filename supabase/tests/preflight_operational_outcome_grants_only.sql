SELECT p.grantee, p.privilege_type
FROM information_schema.routine_privileges p
WHERE p.routine_schema = 'public'
  AND p.routine_name = 'apply_lead_operational_outcome'
  AND p.privilege_type = 'EXECUTE'
ORDER BY p.grantee;
