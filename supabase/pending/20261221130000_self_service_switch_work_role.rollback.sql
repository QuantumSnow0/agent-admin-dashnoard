-- Rollback for 20261221130000_self_service_switch_work_role.sql
DROP FUNCTION IF EXISTS public.switch_agent_work_role(boolean);
