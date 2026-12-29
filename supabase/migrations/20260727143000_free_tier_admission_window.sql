-- SPDX-License-Identifier: MIT
-- Migration: Free-tier admission cap becomes a rolling window
--
-- One network can hold many devices, so a lifetime cap on admissions per
-- client_hash would in time refuse every new install behind it. The cap
-- therefore counts only admissions of the last 24 hours. Admission rows stay,
-- because they identify devices and tokens; only the rate limit counts them
-- differently.
--
-- CREATE OR REPLACE with the same signature: no PostgREST cache concern.













CREATE INDEX IF NOT EXISTS free_tier_install_admissions_client_issued_idx
  ON public.free_tier_install_admissions(client_hash, issued_at)
  WHERE revoked_at IS NULL;

CREATE OR REPLACE FUNCTION public.issue_free_tier_install_admission(
  p_device_id TEXT,
  p_client_hash TEXT,
  p_token_hash TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  admission_window CONSTANT INTERVAL := INTERVAL '24 hours';
  maximum_window_admissions CONSTANT INTEGER := 5;
  existing public.free_tier_install_admissions%ROWTYPE;
  active_count INTEGER;
BEGIN
  IF p_device_id IS NULL
      OR p_device_id !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      OR p_client_hash IS NULL
      OR p_client_hash !~ '^[0-9a-f]{64}$'
      OR p_token_hash IS NULL
      OR p_token_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Invalid admission identity' USING ERRCODE = '22023';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_client_hash, 1)
  );

  SELECT * INTO existing
  FROM public.free_tier_install_admissions
  WHERE device_id = p_device_id
  FOR UPDATE;
  IF FOUND THEN
    IF existing.revoked_at IS NOT NULL THEN
      RETURN '{"issued":false,"code":"revoked"}'::JSONB;
    END IF;
    IF existing.token_hash = p_token_hash THEN
      RETURN '{"issued":true,"code":"retry"}'::JSONB;
    END IF;
    -- An issued capability stays with the token that it was issued for.
    -- Another token for the same device is refused.
    RETURN '{"issued":false,"code":"already_issued"}'::JSONB;
  END IF;

  -- Rolling window: only recent issuances count against the cap, so installs
  -- that are spread over days do not exhaust it, while many at once stay
  -- bounded.
  SELECT pg_catalog.count(*)::INTEGER INTO active_count
  FROM public.free_tier_install_admissions
  WHERE client_hash = p_client_hash
    AND revoked_at IS NULL
    AND issued_at >= pg_catalog.statement_timestamp() - admission_window;
  IF active_count >= maximum_window_admissions THEN
    RETURN '{"issued":false,"code":"admission_limit"}'::JSONB;
  END IF;

  INSERT INTO public.free_tier_install_admissions(
    device_id, client_hash, token_hash
  ) VALUES (p_device_id, p_client_hash, p_token_hash)
  RETURNING * INTO existing;
  RETURN pg_catalog.jsonb_build_object(
    'issued', TRUE,
    'code', 'issued',
    'admission_id', existing.admission_id
  );
END;
$$;

REVOKE ALL ON FUNCTION public.issue_free_tier_install_admission(TEXT, TEXT, TEXT)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.issue_free_tier_install_admission(TEXT, TEXT, TEXT)
  TO service_role;
