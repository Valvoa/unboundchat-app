-- SPDX-License-Identifier: MIT
-- Server-issued free-tier installation capabilities. Only token hashes are
-- retained; the raw 256-bit capability exists on the client.

CREATE TABLE IF NOT EXISTS public.free_tier_install_admissions (
  admission_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  device_id TEXT NOT NULL UNIQUE,
  client_hash TEXT NOT NULL,
  token_hash TEXT NOT NULL UNIQUE CHECK (token_hash ~ '^[0-9a-f]{64}$'),
  issued_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  last_seen_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  revoked_at TIMESTAMPTZ
);

CREATE INDEX IF NOT EXISTS free_tier_install_admissions_client_idx
  ON public.free_tier_install_admissions(client_hash)
  WHERE revoked_at IS NULL;

ALTER TABLE public.free_tier_install_admissions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.free_tier_install_admissions FROM PUBLIC;
REVOKE ALL ON TABLE public.free_tier_install_admissions FROM anon;
REVOKE ALL ON TABLE public.free_tier_install_admissions FROM authenticated;
GRANT ALL ON TABLE public.free_tier_install_admissions TO service_role;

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
  maximum_active_admissions CONSTANT INTEGER := 3;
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
    -- A public caller that merely guesses a device UUID must not be able to
    -- rotate and steal its already-issued capability.
    RETURN '{"issued":false,"code":"already_issued"}'::JSONB;
  END IF;

  SELECT pg_catalog.count(*)::INTEGER INTO active_count
  FROM public.free_tier_install_admissions
  WHERE client_hash = p_client_hash AND revoked_at IS NULL;
  IF active_count >= maximum_active_admissions THEN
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

CREATE OR REPLACE FUNCTION public.resolve_free_tier_install_admission(
  p_token_hash TEXT
)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  resolved_device_id TEXT;
BEGIN
  IF p_token_hash IS NULL OR p_token_hash !~ '^[0-9a-f]{64}$' THEN
    RETURN NULL;
  END IF;
  UPDATE public.free_tier_install_admissions SET
    last_seen_at = pg_catalog.statement_timestamp()
  WHERE token_hash = p_token_hash AND revoked_at IS NULL
  RETURNING device_id INTO resolved_device_id;
  RETURN resolved_device_id;
END;
$$;

REVOKE ALL ON FUNCTION public.issue_free_tier_install_admission(TEXT, TEXT, TEXT)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.resolve_free_tier_install_admission(TEXT)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.issue_free_tier_install_admission(TEXT, TEXT, TEXT)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.resolve_free_tier_install_admission(TEXT)
  TO service_role;
