-- Isolated probe: does realtime.send work? Does not write business data.
DO $$
BEGIN
  PERFORM realtime.send(
    jsonb_build_object('kind', 'watermark', 'probe', true),
    'status',
    'team-chat:00000000-0000-0000-0000-000000000001',
    true
  );
EXCEPTION
  WHEN OTHERS THEN
    RAISE EXCEPTION 'realtime.send failed: %', SQLERRM;
END $$;

SELECT 'realtime.send_ok'::text AS result;
