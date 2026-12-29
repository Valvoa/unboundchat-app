-- SPDX-License-Identifier: MIT
BEGIN;

-- Apply before deploying sync-subscription. This budget permits a short
-- startup/purchase/restore burst; it is not a measured provider quota.
CREATE TABLE public.sync_subscription_refresh_allowances (
  user_id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  window_started_at TIMESTAMPTZ NOT NULL,
  attempt_count INTEGER NOT NULL CHECK (attempt_count BETWEEN 0 AND 6)
);

ALTER TABLE public.sync_subscription_refresh_allowances ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.sync_subscription_refresh_allowances
  FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.sync_subscription_refresh_allowances TO service_role;

CREATE FUNCTION public.admit_sync_subscription_refresh(p_user_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  allowance public.sync_subscription_refresh_allowances%ROWTYPE;
  server_now TIMESTAMPTZ;
  retry_seconds INTEGER;
BEGIN
  IF p_user_id IS NULL THEN
    RAISE EXCEPTION 'Invalid refresh identity' USING ERRCODE = '22023';
  END IF;

  -- The unique insert serializes even competing first uses. The sentinel
  -- carries no allowance: the window starts only after the row is locked.
  INSERT INTO public.sync_subscription_refresh_allowances(
    user_id, window_started_at, attempt_count
  ) VALUES (p_user_id, '-infinity'::TIMESTAMPTZ, 0)
  ON CONFLICT (user_id) DO NOTHING;

  SELECT * INTO STRICT allowance
  FROM public.sync_subscription_refresh_allowances
  WHERE user_id = p_user_id
  FOR UPDATE;

  server_now := pg_catalog.clock_timestamp();
  IF allowance.window_started_at + INTERVAL '60 seconds' <= server_now THEN
    UPDATE public.sync_subscription_refresh_allowances
    SET window_started_at = server_now, attempt_count = 1
    WHERE user_id = p_user_id;
    RETURN pg_catalog.jsonb_build_object(
      'admitted', TRUE, 'retryAfterSeconds', 0
    );
  END IF;

  IF allowance.attempt_count >= 6 THEN
    retry_seconds := LEAST(60, GREATEST(1, pg_catalog.ceil(
      EXTRACT(EPOCH FROM (
        allowance.window_started_at + INTERVAL '60 seconds' - server_now
      ))
    )::INTEGER));
    RETURN pg_catalog.jsonb_build_object(
      'admitted', FALSE, 'retryAfterSeconds', retry_seconds
    );
  END IF;

  -- Dispatch failures still spend this attempt; there is no refund operation.
  UPDATE public.sync_subscription_refresh_allowances
  SET attempt_count = attempt_count + 1
  WHERE user_id = p_user_id;
  RETURN pg_catalog.jsonb_build_object(
    'admitted', TRUE, 'retryAfterSeconds', 0
  );
END;
$$;

REVOKE ALL ON FUNCTION public.admit_sync_subscription_refresh(UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admit_sync_subscription_refresh(UUID)
  TO service_role;

COMMIT;
