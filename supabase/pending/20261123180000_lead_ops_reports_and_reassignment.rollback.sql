-- Rollback for 20261123180000_lead_ops_reports_and_reassignment.
-- Does not restore the previous notifications_type_check list; re-apply the
-- latest authorized notifications constraint after this if needed.
BEGIN;

DROP FUNCTION IF EXISTS public.list_lead_issue_reports(uuid);
DROP FUNCTION IF EXISTS public.list_lead_reassignment_requests(uuid);
DROP FUNCTION IF EXISTS public.submit_lead_issue_report(uuid, text, text);
DROP FUNCTION IF EXISTS public.withdraw_lead_reassignment(uuid);
DROP FUNCTION IF EXISTS public.request_lead_reassignment(uuid, text, text);
DROP FUNCTION IF EXISTS public.lead_ops_notify_admins(uuid, text, text, uuid, jsonb);
DROP FUNCTION IF EXISTS public.lead_ops_try_notify(uuid, text, text, text, uuid, jsonb);
DROP FUNCTION IF EXISTS public.lead_ops_write_audit(text, uuid, uuid, uuid, text, jsonb);
DROP FUNCTION IF EXISTS public.lead_ops_is_terminal(public.inbound_leads);
DROP FUNCTION IF EXISTS public.lead_ops_is_safaricom(public.inbound_leads);
DROP FUNCTION IF EXISTS public.lead_ops_originator_id(public.inbound_leads);

DROP TABLE IF EXISTS public.lead_ops_audit;
DROP TABLE IF EXISTS public.lead_issue_reports;
DROP TABLE IF EXISTS public.lead_reassignment_requests;

COMMIT;
