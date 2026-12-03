-- PostgreSQL verification of apply_lead_operational_outcome + team Unsuccessful lock.
-- Run on a disposable cluster AFTER the pending RPC SQL. Never against production.
BEGIN;

CREATE EXTENSION IF NOT EXISTS pgcrypto;

DO $$
DECLARE
  installer uuid := '22222222-2222-2222-2222-222222222222';
  other_installer uuid := '44444444-4444-4444-4444-444444444444';
  agent uuid := '33333333-3333-3333-3333-333333333333';
  team_lead uuid := 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';
  inbound_lead uuid := 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';
  race_lead uuid := 'cccccccc-cccc-cccc-cccc-cccccccccccc';
  reassign_lead uuid := 'dddddddd-dddd-dddd-dddd-dddddddddddd';
  installed_lead uuid := 'eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee';
  follow jsonb;
  uns jsonb;
  row_lead public.inbound_leads%ROWTYPE;
  offers int;
BEGIN
  DELETE FROM public.lead_offers;
  DELETE FROM public.notifications;
  DELETE FROM public.inbound_leads
  WHERE id IN (team_lead, inbound_lead, race_lead, reassign_lead, installed_lead);

  INSERT INTO public.inbound_leads (
    id, status, source, product, assigned_agent_id, attributed_agent_id,
    submitted_by_agent_id, responsible_installer_id, metadata
  ) VALUES
  (
    team_lead, 'assigned', 'agent_own', 'airtel', installer, agent, agent, installer,
    '{"teamRouting":{"mode":"direct_assign","keep":true},"googlePlace":{"name":"Meru"}}'::jsonb
  ),
  (
    inbound_lead, 'assigned', 'airtel5grouter', 'airtel', installer, NULL, NULL, NULL,
    '{}'::jsonb
  ),
  (
    race_lead, 'assigned', 'agent_own', 'airtel', installer, agent, agent, installer,
    '{"teamRouting":{"mode":"direct_assign"}}'::jsonb
  ),
  (
    reassign_lead, 'assigned', 'agent_own', 'airtel', installer, agent, agent, installer,
    '{"teamRouting":{"mode":"direct_assign"}}'::jsonb
  ),
  (
    installed_lead, 'installed', 'agent_own', 'airtel', installer, agent, agent, installer,
    '{"teamRouting":{"mode":"direct_assign"}}'::jsonb
  );

  -- Follow Up writes metadata + callback atomically and keeps attribution/routing.
  follow := public.apply_lead_operational_outcome(
    team_lead, installer, 'follow_up', 'no_answer', '', '2026-11-24T05:00:00Z'
  );
  IF COALESCE(follow->>'ok', '') <> 'true' THEN
    RAISE EXCEPTION 'follow_up failed: %', follow;
  END IF;
  IF COALESCE((follow->>'dispatch')::boolean, true) THEN
    RAISE EXCEPTION 'follow_up must not dispatch';
  END IF;
  SELECT * INTO row_lead FROM public.inbound_leads WHERE id = team_lead;
  IF row_lead.callback_at IS NULL THEN
    RAISE EXCEPTION 'callback_at not set';
  END IF;
  IF row_lead.assigned_agent_id IS DISTINCT FROM installer
     OR row_lead.attributed_agent_id IS DISTINCT FROM agent
     OR row_lead.submitted_by_agent_id IS DISTINCT FROM agent
     OR row_lead.responsible_installer_id IS DISTINCT FROM installer THEN
    RAISE EXCEPTION 'attribution changed on follow_up';
  END IF;
  IF row_lead.status <> 'assigned' THEN
    RAISE EXCEPTION 'status changed on follow_up';
  END IF;
  IF row_lead.metadata #>> '{teamRouting,mode}' <> 'direct_assign'
     OR row_lead.metadata #>> '{teamRouting,keep}' <> 'true'
     OR row_lead.metadata #>> '{googlePlace,name}' <> 'Meru' THEN
    RAISE EXCEPTION 'unrelated metadata lost: %', row_lead.metadata;
  END IF;
  IF row_lead.metadata #>> '{operationalFollowUp,reasonId}' <> 'no_answer' THEN
    RAISE EXCEPTION 'follow-up reason missing';
  END IF;

  -- Duplicate Follow Up is idempotent (same reason + callback).
  follow := public.apply_lead_operational_outcome(
    team_lead, installer, 'follow_up', 'no_answer', '', row_lead.callback_at
  );
  IF COALESCE((follow->>'idempotent')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'expected idempotent follow_up, got %', follow;
  END IF;
  IF COALESCE((follow->>'notify')::boolean, true) THEN
    RAISE EXCEPTION 'idempotent follow_up must not notify';
  END IF;

  -- Unauthorized installer.
  follow := public.apply_lead_operational_outcome(
    team_lead, other_installer, 'unsuccessful', 'not_interested', '', NULL
  );
  IF COALESCE(follow->>'status', '') <> '403' THEN
    RAISE EXCEPTION 'expected 403 for other installer, got %', follow;
  END IF;

  -- Unsuccessful writes reason atomically and clears follow-up without unassigning.
  uns := public.apply_lead_operational_outcome(
    team_lead, installer, 'unsuccessful', 'not_interested', '', NULL
  );
  IF COALESCE(uns->>'ok', '') <> 'true' THEN
    RAISE EXCEPTION 'unsuccessful failed: %', uns;
  END IF;
  SELECT * INTO row_lead FROM public.inbound_leads WHERE id = team_lead;
  IF row_lead.metadata #>> '{operationalUnsuccessful,reasonId}' <> 'not_interested' THEN
    RAISE EXCEPTION 'unsuccessful reason missing';
  END IF;
  IF COALESCE(row_lead.metadata #>> '{operationalFollowUp,clearedReason}', '') <> 'unsuccessful' THEN
    RAISE EXCEPTION 'follow-up not cleared by unsuccessful';
  END IF;
  IF row_lead.assigned_agent_id IS DISTINCT FROM installer
     OR row_lead.responsible_installer_id IS DISTINCT FROM installer
     OR row_lead.attributed_agent_id IS DISTINCT FROM agent THEN
    RAISE EXCEPTION 'unsuccessful mutated attribution/assignment';
  END IF;

  -- Idempotent unsuccessful retry.
  uns := public.apply_lead_operational_outcome(
    team_lead, installer, 'unsuccessful', 'not_interested', '', NULL
  );
  IF COALESCE((uns->>'idempotent')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'expected idempotent unsuccessful: %', uns;
  END IF;

  -- Trigger: installer cannot release / reassign / defer an unsuccessful team lead.
  BEGIN
    UPDATE public.inbound_leads
    SET status = 'needs_reassignment', assigned_agent_id = NULL
    WHERE id = team_lead;
    RAISE EXCEPTION 'team unsuccessful release should have been blocked';
  EXCEPTION
    WHEN others THEN
      IF SQLERRM NOT LIKE 'Unsuccessful team leads%' THEN
        RAISE EXCEPTION 'unexpected release error: %', SQLERRM;
      END IF;
  END;

  BEGIN
    UPDATE public.inbound_leads
    SET assigned_agent_id = other_installer
    WHERE id = team_lead;
    RAISE EXCEPTION 'team unsuccessful reassign should have been blocked';
  EXCEPTION
    WHEN others THEN
      IF SQLERRM NOT LIKE 'Unsuccessful team leads%' THEN
        RAISE EXCEPTION 'unexpected reassign error: %', SQLERRM;
      END IF;
  END;

  -- Unrelated metadata-only update still allowed (and approved/installed records).
  UPDATE public.inbound_leads
  SET metadata = metadata || '{"note":"ok"}'::jsonb
  WHERE id = team_lead;
  UPDATE public.inbound_leads
  SET metadata = metadata || '{"review":"ok"}'::jsonb
  WHERE id = installed_lead;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'installed lead metadata update failed';
  END IF;

  -- Admin correction: clear unsuccessful, then reassign. Attribution trigger keeps original installer.
  UPDATE public.inbound_leads
  SET metadata = metadata - 'operationalUnsuccessful'
  WHERE id = team_lead;
  UPDATE public.inbound_leads
  SET assigned_agent_id = other_installer
  WHERE id = team_lead;
  SELECT * INTO row_lead FROM public.inbound_leads WHERE id = team_lead;
  IF row_lead.assigned_agent_id IS DISTINCT FROM other_installer THEN
    RAISE EXCEPTION 'admin reassign failed';
  END IF;
  IF row_lead.responsible_installer_id IS DISTINCT FROM installer
     OR row_lead.attributed_agent_id IS DISTINCT FROM agent THEN
    RAISE EXCEPTION 'immutable attribution not respected after admin reassign';
  END IF;

  -- Ordinary inbound unsuccessful does not use the team trigger; defer/release remain possible.
  PERFORM public.apply_lead_operational_outcome(
    inbound_lead, installer, 'unsuccessful', 'wrong_number', '', NULL
  );
  UPDATE public.inbound_leads
  SET status = 'deferred', assigned_agent_id = NULL, preferred_agent_id = installer
  WHERE id = inbound_lead;
  SELECT * INTO row_lead FROM public.inbound_leads WHERE id = inbound_lead;
  IF row_lead.status <> 'deferred' OR row_lead.assigned_agent_id IS NOT NULL THEN
    RAISE EXCEPTION 'ordinary inbound defer blocked unexpectedly';
  END IF;

  -- Reassignment before outcome: RPC sees new assignee and returns 403.
  UPDATE public.inbound_leads
  SET assigned_agent_id = other_installer
  WHERE id = reassign_lead;
  uns := public.apply_lead_operational_outcome(
    reassign_lead, installer, 'follow_up', 'no_answer', '', NULL
  );
  IF COALESCE(uns->>'status', '') <> '403' THEN
    RAISE EXCEPTION 'expected 403 after reassignment, got %', uns;
  END IF;

  -- Installed lead cannot be marked unsuccessful.
  uns := public.apply_lead_operational_outcome(
    installed_lead, installer, 'unsuccessful', 'not_interested', '', NULL
  );
  IF COALESCE(uns->>'status', '') <> '409' THEN
    RAISE EXCEPTION 'expected 409 on installed unsuccessful, got %', uns;
  END IF;

  SELECT count(*) INTO offers FROM public.lead_offers;
  IF offers <> 0 THEN
    RAISE EXCEPTION 'RPC created lead_offers: %', offers;
  END IF;

  RAISE NOTICE 'phase2_lead_operational_outcome_disposable: ok';
END;
$$;

ROLLBACK;
