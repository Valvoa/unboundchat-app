-- SPDX-License-Identifier: MIT
-- Durable, atomic free-tier reservation and settlement.
-- All ceilings are owned here and cannot be widened by Edge Function inputs.

ALTER TABLE public.free_tier_usage
  ADD COLUMN IF NOT EXISTS reserved_cost_usd NUMERIC NOT NULL DEFAULT 0
    CHECK (reserved_cost_usd >= 0);
ALTER TABLE public.free_tier_client_usage
  ADD COLUMN IF NOT EXISTS reserved_cost_usd NUMERIC NOT NULL DEFAULT 0
    CHECK (reserved_cost_usd >= 0);
ALTER TABLE public.free_tier_global_usage
  ADD COLUMN IF NOT EXISTS reserved_cost_usd NUMERIC NOT NULL DEFAULT 0
    CHECK (reserved_cost_usd >= 0);

CREATE TABLE IF NOT EXISTS public.free_tier_request_reservations (
  request_id UUID PRIMARY KEY,
  device_id TEXT NOT NULL,
  client_hash TEXT NOT NULL,
  usage_day DATE NOT NULL,
  reserved_cost_usd NUMERIC NOT NULL CHECK (reserved_cost_usd > 0),
  actual_cost_usd NUMERIC CHECK (actual_cost_usd >= 0),
  state TEXT NOT NULL DEFAULT 'reserved'
    CHECK (state IN ('reserved', 'settled', 'refunded', 'fail_safe_charged')),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  settled_at TIMESTAMPTZ
);

CREATE INDEX IF NOT EXISTS free_tier_request_reservations_pending_idx
  ON public.free_tier_request_reservations(created_at)
  WHERE state = 'reserved';

ALTER TABLE public.free_tier_request_reservations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.free_tier_request_reservations FROM PUBLIC;
REVOKE ALL ON TABLE public.free_tier_request_reservations FROM anon;
REVOKE ALL ON TABLE public.free_tier_request_reservations FROM authenticated;
GRANT ALL ON TABLE public.free_tier_request_reservations TO service_role;

CREATE OR REPLACE FUNCTION public.reserve_free_tier_request(
  p_request_id UUID,
  p_device_id TEXT,
  p_client_hash TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  device_message_limit CONSTANT INTEGER := 10;
  device_cost_limit CONSTANT NUMERIC := 0.50;
  client_message_limit CONSTANT INTEGER := 20;
  client_cost_limit CONSTANT NUMERIC := 1.00;
  global_request_limit CONSTANT INTEGER := 2000;
  global_cost_limit CONSTANT NUMERIC := 10.00;
  server_usage_day CONSTANT DATE :=
    (pg_catalog.statement_timestamp() AT TIME ZONE 'UTC')::DATE;
  device_row public.free_tier_usage%ROWTYPE;
  client_row public.free_tier_client_usage%ROWTYPE;
  global_row public.free_tier_global_usage%ROWTYPE;
  existing_row public.free_tier_request_reservations%ROWTYPE;
  reservation_cost NUMERIC;
BEGIN
  IF p_request_id IS NULL
      OR p_device_id IS NULL
      OR p_device_id !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      OR p_client_hash IS NULL
      OR p_client_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Invalid reservation identity' USING ERRCODE = '22023';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_request_id::TEXT, 0)
  );

  SELECT * INTO existing_row
  FROM public.free_tier_request_reservations
  WHERE request_id = p_request_id;
  IF FOUND THEN
    RETURN pg_catalog.jsonb_build_object(
      'granted', existing_row.state = 'reserved',
      'code', 'idempotent_' || existing_row.state,
      'request_id', existing_row.request_id,
      'reserved_cost_usd', existing_row.reserved_cost_usd
    );
  END IF;

  INSERT INTO public.free_tier_global_usage(usage_day)
    VALUES (server_usage_day) ON CONFLICT (usage_day) DO NOTHING;
  INSERT INTO public.free_tier_client_usage(client_hash)
    VALUES (p_client_hash) ON CONFLICT (client_hash) DO NOTHING;
  INSERT INTO public.free_tier_usage(device_id)
    VALUES (p_device_id) ON CONFLICT (device_id) DO NOTHING;

  -- Lock in a fixed order for a single all-or-nothing admission decision.
  SELECT * INTO global_row FROM public.free_tier_global_usage
    WHERE usage_day = server_usage_day FOR UPDATE;
  SELECT * INTO client_row FROM public.free_tier_client_usage
    WHERE client_hash = p_client_hash FOR UPDATE;
  SELECT * INTO device_row FROM public.free_tier_usage
    WHERE device_id = p_device_id FOR UPDATE;

  IF global_row.request_count >= global_request_limit
      OR global_row.estimated_cost_usd + global_row.reserved_cost_usd >=
        global_cost_limit THEN
    RETURN '{"granted":false,"code":"global_limit"}'::JSONB;
  END IF;
  IF client_row.is_exhausted
      OR client_row.messages_used >= client_message_limit
      OR client_row.total_cost_usd + client_row.reserved_cost_usd >=
        client_cost_limit THEN
    RETURN '{"granted":false,"code":"client_limit"}'::JSONB;
  END IF;
  IF device_row.is_exhausted
      OR device_row.messages_used >= device_message_limit
      OR device_row.total_cost_usd + device_row.reserved_cost_usd >=
        device_cost_limit THEN
    RETURN '{"granted":false,"code":"device_limit"}'::JSONB;
  END IF;

  -- Reserve the smallest remaining lifetime budget. This serializes requests
  -- per installation and guarantees missing upstream usage cannot become free.
  reservation_cost := LEAST(
    device_cost_limit - device_row.total_cost_usd - device_row.reserved_cost_usd,
    client_cost_limit - client_row.total_cost_usd - client_row.reserved_cost_usd,
    global_cost_limit - global_row.estimated_cost_usd -
      global_row.reserved_cost_usd
  );
  IF reservation_cost <= 0 THEN
    RETURN '{"granted":false,"code":"cost_limit"}'::JSONB;
  END IF;

  UPDATE public.free_tier_global_usage SET
    request_count = request_count + 1,
    reserved_cost_usd = reserved_cost_usd + reservation_cost,
    updated_at = pg_catalog.statement_timestamp()
  WHERE usage_day = server_usage_day;
  UPDATE public.free_tier_client_usage SET
    messages_used = messages_used + 1,
    reserved_cost_usd = reserved_cost_usd + reservation_cost,
    is_exhausted = messages_used + 1 >= client_message_limit,
    last_used_at = pg_catalog.statement_timestamp()
  WHERE client_hash = p_client_hash;
  UPDATE public.free_tier_usage SET
    messages_used = messages_used + 1,
    reserved_cost_usd = reserved_cost_usd + reservation_cost,
    is_exhausted = messages_used + 1 >= device_message_limit,
    last_used_at = pg_catalog.statement_timestamp()
  WHERE device_id = p_device_id;

  INSERT INTO public.free_tier_request_reservations(
    request_id, device_id, client_hash, usage_day, reserved_cost_usd
  ) VALUES (
    p_request_id, p_device_id, p_client_hash, server_usage_day,
    reservation_cost
  );

  RETURN pg_catalog.jsonb_build_object(
    'granted', TRUE,
    'code', 'reserved',
    'request_id', p_request_id,
    'reserved_cost_usd', reservation_cost,
    'messages_used', device_row.messages_used + 1,
    'messages_limit', device_message_limit,
    'remaining', GREATEST(
      device_message_limit - device_row.messages_used - 1,
      0
    )
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.settle_free_tier_request(
  p_request_id UUID,
  p_delivered BOOLEAN,
  p_actual_cost_usd NUMERIC DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  device_message_limit CONSTANT INTEGER := 10;
  device_cost_limit CONSTANT NUMERIC := 0.50;
  client_message_limit CONSTANT INTEGER := 20;
  client_cost_limit CONSTANT NUMERIC := 1.00;
  reservation public.free_tier_request_reservations%ROWTYPE;
  charged_cost NUMERIC;
  next_state TEXT;
BEGIN
  IF p_request_id IS NULL OR p_delivered IS NULL THEN
    RAISE EXCEPTION 'Invalid settlement' USING ERRCODE = '22023';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_request_id::TEXT, 0)
  );
  SELECT * INTO reservation
  FROM public.free_tier_request_reservations
  WHERE request_id = p_request_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN '{"settled":false,"code":"not_found"}'::JSONB;
  END IF;
  IF reservation.state <> 'reserved' THEN
    RETURN pg_catalog.jsonb_build_object(
      'settled', TRUE,
      'code', 'idempotent_' || reservation.state,
      'charged_cost_usd', reservation.actual_cost_usd
    );
  END IF;

  IF NOT p_delivered THEN
    UPDATE public.free_tier_global_usage SET
      request_count = GREATEST(request_count - 1, 0),
      reserved_cost_usd = GREATEST(
        reserved_cost_usd - reservation.reserved_cost_usd, 0
      ),
      updated_at = pg_catalog.statement_timestamp()
    WHERE usage_day = reservation.usage_day;
    UPDATE public.free_tier_client_usage SET
      messages_used = GREATEST(messages_used - 1, 0),
      reserved_cost_usd = GREATEST(
        reserved_cost_usd - reservation.reserved_cost_usd, 0
      ),
      is_exhausted = GREATEST(messages_used - 1, 0) >= client_message_limit
        OR total_cost_usd >= client_cost_limit,
      last_used_at = pg_catalog.statement_timestamp()
    WHERE client_hash = reservation.client_hash;
    UPDATE public.free_tier_usage SET
      messages_used = GREATEST(messages_used - 1, 0),
      reserved_cost_usd = GREATEST(
        reserved_cost_usd - reservation.reserved_cost_usd, 0
      ),
      is_exhausted = GREATEST(messages_used - 1, 0) >= device_message_limit
        OR total_cost_usd >= device_cost_limit,
      last_used_at = pg_catalog.statement_timestamp()
    WHERE device_id = reservation.device_id;
    UPDATE public.free_tier_request_reservations SET
      state = 'refunded', actual_cost_usd = 0,
      settled_at = pg_catalog.statement_timestamp()
    WHERE request_id = p_request_id;
    RETURN '{"settled":true,"code":"refunded","charged_cost_usd":0}'::JSONB;
  END IF;

  IF p_actual_cost_usd IS NULL
      OR p_actual_cost_usd < 0
      OR p_actual_cost_usd > 100 THEN
    charged_cost := reservation.reserved_cost_usd;
    next_state := 'fail_safe_charged';
  ELSE
    charged_cost := p_actual_cost_usd;
    next_state := 'settled';
  END IF;

  UPDATE public.free_tier_global_usage SET
    reserved_cost_usd = GREATEST(
      reserved_cost_usd - reservation.reserved_cost_usd, 0
    ),
    estimated_cost_usd = estimated_cost_usd + charged_cost,
    updated_at = pg_catalog.statement_timestamp()
  WHERE usage_day = reservation.usage_day;
  UPDATE public.free_tier_client_usage SET
    reserved_cost_usd = GREATEST(
      reserved_cost_usd - reservation.reserved_cost_usd, 0
    ),
    total_cost_usd = total_cost_usd + charged_cost,
    is_exhausted = messages_used >= client_message_limit
      OR total_cost_usd + charged_cost >= client_cost_limit,
    last_used_at = pg_catalog.statement_timestamp()
  WHERE client_hash = reservation.client_hash;
  UPDATE public.free_tier_usage SET
    reserved_cost_usd = GREATEST(
      reserved_cost_usd - reservation.reserved_cost_usd, 0
    ),
    total_cost_usd = total_cost_usd + charged_cost,
    is_exhausted = messages_used >= device_message_limit
      OR total_cost_usd + charged_cost >= device_cost_limit,
    last_used_at = pg_catalog.statement_timestamp()
  WHERE device_id = reservation.device_id;
  UPDATE public.free_tier_request_reservations SET
    state = next_state,
    actual_cost_usd = charged_cost,
    settled_at = pg_catalog.statement_timestamp()
  WHERE request_id = p_request_id;

  RETURN pg_catalog.jsonb_build_object(
    'settled', TRUE,
    'code', next_state,
    'charged_cost_usd', charged_cost
  );
END;
$$;

REVOKE ALL ON FUNCTION public.reserve_free_tier_request(UUID, TEXT, TEXT)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.settle_free_tier_request(UUID, BOOLEAN, NUMERIC)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reserve_free_tier_request(UUID, TEXT, TEXT)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.settle_free_tier_request(UUID, BOOLEAN, NUMERIC)
  TO service_role;
