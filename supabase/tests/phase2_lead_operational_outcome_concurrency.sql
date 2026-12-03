-- Concurrent Follow Up vs Unsuccessful on one team lead (run from two sessions).
-- Session A holds FOR UPDATE via the RPC transaction; session B must wait, then
-- apply against the committed row (no torn metadata).
SELECT public.apply_lead_operational_outcome(
  'cccccccc-cccc-cccc-cccc-cccccccccccc'::uuid,
  '22222222-2222-2222-2222-222222222222'::uuid,
  :'action',
  :'reason',
  '',
  NULL
);
