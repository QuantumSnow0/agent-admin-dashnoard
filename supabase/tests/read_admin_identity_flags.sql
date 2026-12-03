SELECT
  count(*) FILTER (WHERE coalesce(is_admin, false)) AS admin_count,
  count(*) FILTER (WHERE coalesce(is_super_admin, false)) AS super_admin_count,
  count(*) FILTER (WHERE coalesce(is_super_admin, false) AND NOT coalesce(is_admin, false)) AS super_only_count,
  count(*) FILTER (WHERE coalesce(is_admin, false) AND NOT coalesce(is_super_admin, false)) AS admin_not_super_count
FROM public.agents;
