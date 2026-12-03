$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
# this file lives in supabase/tests
$tests = $PSScriptRoot
$pending = Join-Path $root "pending\20261123140000_lead_operational_outcome_rpc.sql"
$name = "wam-outcome-pg-$PID"
$db = "wam_outcome_test"

function Invoke-Sql([string]$sql) {
  docker exec -i $name psql -U postgres -d $db -v ON_ERROR_STOP=1 -c $sql
  if ($LASTEXITCODE -ne 0) { throw "psql failed: $sql" }
}

function Invoke-SqlFile([string]$path) {
  Get-Content -Raw $path | docker exec -i $name psql -U postgres -d $db -v ON_ERROR_STOP=1
  if ($LASTEXITCODE -ne 0) { throw "psql file failed: $path" }
}

docker run -d --name $name -e POSTGRES_PASSWORD=test -e POSTGRES_DB=$db postgres:16 | Out-Null

$ready = $false
for ($i = 0; $i -lt 60; $i++) {
  cmd /c "docker exec $name pg_isready -U postgres -d $db >nul 2>&1"
  if ($LASTEXITCODE -eq 0) {
    cmd /c "docker exec $name psql -U postgres -d $db -c ""SELECT 1"" >nul 2>&1"
    if ($LASTEXITCODE -eq 0) { $ready = $true; break }
  }
  Start-Sleep -Seconds 1
}
if (-not $ready) {
  docker logs $name
  throw "postgres did not become ready"
}

try {
Write-Host "=== harness ==="
Invoke-SqlFile (Join-Path $tests "phase2_lead_operational_outcome_harness.sql")
Write-Host "=== pending RPC SQL ==="
Invoke-SqlFile $pending
Write-Host "=== disposable assertions ==="
Invoke-SqlFile (Join-Path $tests "phase2_lead_operational_outcome_disposable.sql")

Write-Host "=== grants / security ==="
Invoke-Sql @"
SELECT proname, prosecdef AS security_definer,
       prosecdef, proconfig
FROM pg_proc
WHERE proname = 'apply_lead_operational_outcome';
SELECT grantee, privilege_type
FROM information_schema.role_routine_grants
WHERE routine_name = 'apply_lead_operational_outcome';
SELECT tgname FROM pg_trigger
WHERE tgrelid = 'public.inbound_leads'::regclass
  AND NOT tgisinternal
ORDER BY tgname;
"@

Write-Host "=== seed race lead ==="
Invoke-Sql @"
DELETE FROM public.inbound_leads WHERE id = 'cccccccc-cccc-cccc-cccc-cccccccccccc';
INSERT INTO public.inbound_leads (
  id, status, source, product, assigned_agent_id, attributed_agent_id,
  submitted_by_agent_id, responsible_installer_id, metadata
) VALUES (
  'cccccccc-cccc-cccc-cccc-cccccccccccc', 'assigned', 'agent_own', 'airtel',
  '22222222-2222-2222-2222-222222222222',
  '33333333-3333-3333-3333-333333333333',
  '33333333-3333-3333-3333-333333333333',
  '22222222-2222-2222-2222-222222222222',
  jsonb_build_object('teamRouting', jsonb_build_object('mode', 'direct_assign'))
);
"@

Write-Host "=== concurrent sessions ==="
$jobA = Start-Job -ScriptBlock {
  param($name, $db)
  docker exec -i $name psql -U postgres -d $db -v ON_ERROR_STOP=1 -c @"
BEGIN;
SELECT public.apply_lead_operational_outcome(
  'cccccccc-cccc-cccc-cccc-cccccccccccc'::uuid,
  '22222222-2222-2222-2222-222222222222'::uuid,
  'follow_up', 'no_answer', '', '2026-11-24T08:00:00Z'
);
SELECT pg_sleep(4);
COMMIT;
"@
} -ArgumentList $name, $db

Start-Sleep -Seconds 1

$jobB = Start-Job -ScriptBlock {
  param($name, $db)
  docker exec -i $name psql -U postgres -d $db -v ON_ERROR_STOP=1 -c @"
SELECT public.apply_lead_operational_outcome(
  'cccccccc-cccc-cccc-cccc-cccccccccccc'::uuid,
  '22222222-2222-2222-2222-222222222222'::uuid,
  'unsuccessful', 'not_interested', '', NULL
);
"@
} -ArgumentList $name, $db

Wait-Job $jobA, $jobB | Out-Null
Write-Host "--- session A ---"
Receive-Job $jobA
Write-Host "--- session B ---"
Receive-Job $jobB
if ($jobA.State -eq "Failed" -or $jobB.State -eq "Failed") {
  throw "concurrency jobs failed"
}
Remove-Job $jobA, $jobB

Write-Host "=== concurrent result ==="
Invoke-Sql @'
DO $$
DECLARE
  rec public.inbound_leads%ROWTYPE;
  offers int;
BEGIN
  SELECT * INTO rec FROM public.inbound_leads
  WHERE id = 'cccccccc-cccc-cccc-cccc-cccccccccccc';
  IF rec.metadata #>> '{teamRouting,mode}' IS DISTINCT FROM 'direct_assign' THEN
    RAISE EXCEPTION 'concurrent run lost teamRouting';
  END IF;
  IF rec.metadata #>> '{operationalFollowUp,reasonId}' IS DISTINCT FROM 'no_answer' THEN
    RAISE EXCEPTION 'follow_up did not commit before unsuccessful: %', rec.metadata;
  END IF;
  IF rec.metadata #>> '{operationalUnsuccessful,reasonId}' IS DISTINCT FROM 'not_interested' THEN
    RAISE EXCEPTION 'unsuccessful did not apply after lock: %', rec.metadata;
  END IF;
  IF rec.metadata #>> '{operationalFollowUp,clearedReason}' IS DISTINCT FROM 'unsuccessful' THEN
    RAISE EXCEPTION 'follow-up was not cleared by serialized unsuccessful';
  END IF;
  IF rec.assigned_agent_id IS DISTINCT FROM '22222222-2222-2222-2222-222222222222'::uuid
     OR rec.responsible_installer_id IS DISTINCT FROM '22222222-2222-2222-2222-222222222222'::uuid THEN
    RAISE EXCEPTION 'assignment/attribution changed during concurrency';
  END IF;
  SELECT count(*) INTO offers FROM public.lead_offers;
  IF offers <> 0 THEN
    RAISE EXCEPTION 'offers created during concurrency';
  END IF;
  RAISE NOTICE 'concurrency ok';
END;
$$;
SELECT metadata FROM public.inbound_leads
WHERE id = 'cccccccc-cccc-cccc-cccc-cccccccccccc';
'@

} finally {
  cmd /c "docker rm -f $name >nul 2>&1"
  Write-Host "=== disposable cluster removed ==="
}
