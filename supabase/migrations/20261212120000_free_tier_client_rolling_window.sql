-- SPDX-License-Identifier: MIT
-- Free-tier per-address (client_hash) limit becomes a rolling 24-hour window.
-- Issue #2436.
--
-- free_tier_client_usage holds lifetime counters per client_hash. One address
-- can serve many devices, so a lifetime limit would in time refuse every new
-- device behind it. 20260727143000 counts install admissions in a window for the
-- same reason.
--
-- The per-address message and cost checks (and the per-address share of

-- the reservation size) in reserve_free_tier_request and
-- reserve_free_tier_naming_request count only reservations created in the
-- last 24 hours, read from free_tier_request_reservations through
-- free_tier_client_window_usage below. Old usage ages out on its own, so
-- previously exhausted addresses recover without manual repair. The limits
-- (20 messages / $1.00), the device limits (10 messages / $0.50, lifetime) and
-- the global daily ceilings are unchanged.
--
-- Window usage per address:
--   messages_used = chat reservations in state reserved, settled or
--                   fail_safe_charged;
--   cost_usd      = reserved_cost_usd while reserved, actual_cost_usd once
--                   settled or fail_safe_charged, 0 when refunded or reaped;
--                   all kinds (chat and naming).
-- In-flight holds therefore keep counting, and a later settlement or refund
-- changes the window exactly as it changes the reservation row.
--
-- Status read: messages_used, total_cost_usd, reserved_cost_usd and
-- is_exhausted on free_tier_client_usage stay as LIFETIME statistics, still
-- maintained by reserve, settle_free_tier_request and
-- reap_stale_free_tier_reservations (all unchanged). Nothing limits on them
-- any more and they must not be used to decide whether an address is limited.
-- A status path must call public.free_tier_client_window_usage(client_hash)
-- and compare it with the same 20 / $1.00 limits.
--
-- CREATE OR REPLACE keeps both reserve signatures and OIDs. The new helper is
-- an RPC for service_role only, so PostgREST is asked to reload its schema.
BEGIN;

CREATE INDEX IF NOT EXISTS free_tier_request_reservations_client_created_idx
  ON public.free_tier_request_reservations(client_hash, created_at);

CREATE OR REPLACE FUNCTION public.free_tier_client_window_usage(
  p_client_hash TEXT
)
RETURNS TABLE (messages_used INTEGER, cost_usd NUMERIC)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT
    (pg_catalog.count(*) FILTER (
      WHERE reservation.kind = 'chat'
        AND reservation.state IN ('reserved', 'settled', 'fail_safe_charged')
    ))::INTEGER,
    COALESCE(pg_catalog.sum(
      CASE reservation.state
        WHEN 'reserved' THEN reservation.reserved_cost_usd
        WHEN 'settled' THEN reservation.actual_cost_usd
        WHEN 'fail_safe_charged' THEN reservation.actual_cost_usd
        ELSE 0
      END
    ), 0)
  FROM public.free_tier_request_reservations reservation
  WHERE reservation.client_hash = p_client_hash
    AND reservation.created_at >=
      pg_catalog.statement_timestamp() - INTERVAL '24 hours';
$$;
REVOKE ALL ON FUNCTION public.free_tier_client_window_usage(TEXT)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.free_tier_client_window_usage(TEXT)
  TO service_role;

CREATE OR REPLACE FUNCTION public.reserve_free_tier_request(
  p_request_id UUID,
  p_device_id TEXT,
  p_client_hash TEXT,
  p_global_request_limit INTEGER DEFAULT 2000,
  p_global_cost_limit NUMERIC DEFAULT 10.00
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
  -- Named server-owned ceiling for a single upstream request reservation.
  per_request_reservation_cap CONSTANT NUMERIC := 0.05;
  server_usage_day CONSTANT DATE :=
    (pg_catalog.statement_timestamp() AT TIME ZONE 'UTC')::DATE;
  device_row public.free_tier_usage%ROWTYPE;
  client_row public.free_tier_client_usage%ROWTYPE;
  global_row public.free_tier_global_usage%ROWTYPE;
  existing_row public.free_tier_request_reservations%ROWTYPE;
  client_window_messages INTEGER;
  client_window_cost NUMERIC;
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

  -- The client row lock serializes every reservation for this address, so the
  -- window read below cannot miss a concurrent reservation of the same address.
  SELECT client_window.messages_used, client_window.cost_usd
    INTO client_window_messages, client_window_cost
  FROM public.free_tier_client_window_usage(p_client_hash) AS client_window;

  IF global_row.request_count >= p_global_request_limit
      OR global_row.estimated_cost_usd + global_row.reserved_cost_usd >=
        p_global_cost_limit THEN
    RETURN '{"granted":false,"code":"global_limit"}'::JSONB;
  END IF;
  IF client_window_messages >= client_message_limit
      OR client_window_cost >= client_cost_limit THEN
    RETURN '{"granted":false,"code":"client_limit"}'::JSONB;
  END IF;
  IF device_row.messages_used < device_message_limit
      AND device_row.total_cost_usd < device_cost_limit
      AND device_row.total_cost_usd + device_row.reserved_cost_usd >=
        device_cost_limit THEN
    RETURN '{"granted":false,"code":"device_busy"}'::JSONB;
  END IF;
  IF device_row.is_exhausted
      OR device_row.messages_used >= device_message_limit
      OR device_row.total_cost_usd + device_row.reserved_cost_usd >=
        device_cost_limit THEN
    RETURN '{"granted":false,"code":"device_limit"}'::JSONB;
  END IF;

  -- Reserve no more than one request cap while allowing a smaller positive
  -- remainder at any device, client, or global ceiling.
  reservation_cost := LEAST(
    device_cost_limit - device_row.total_cost_usd - device_row.reserved_cost_usd,
    client_cost_limit - client_window_cost,
    p_global_cost_limit - global_row.estimated_cost_usd -
      global_row.reserved_cost_usd,
    per_request_reservation_cap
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
REVOKE ALL ON FUNCTION public.reserve_free_tier_request(
  UUID, TEXT, TEXT, INTEGER, NUMERIC
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reserve_free_tier_request(
  UUID, TEXT, TEXT, INTEGER, NUMERIC
) TO service_role;

CREATE OR REPLACE FUNCTION public.reserve_free_tier_naming_request(
  p_request_id UUID,
  p_device_id TEXT,
  p_client_hash TEXT,
  p_global_request_limit INTEGER DEFAULT 2000,
  p_global_cost_limit NUMERIC DEFAULT 10.00
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  device_message_limit CONSTANT INTEGER := 10;
  device_cost_limit CONSTANT NUMERIC := 0.50;
  client_cost_limit CONSTANT NUMERIC := 1.00;
  naming_reservation_cap CONSTANT NUMERIC := 0.01;
  naming_daily_limit CONSTANT INTEGER := 50;
  server_usage_day CONSTANT DATE :=
    (pg_catalog.statement_timestamp() AT TIME ZONE 'UTC')::DATE;
  server_day_start CONSTANT TIMESTAMPTZ :=
    pg_catalog.date_trunc(
      'day',
      pg_catalog.statement_timestamp() AT TIME ZONE 'UTC'
    ) AT TIME ZONE 'UTC';
  device_row public.free_tier_usage%ROWTYPE;
  client_row public.free_tier_client_usage%ROWTYPE;
  global_row public.free_tier_global_usage%ROWTYPE;
  existing_row public.free_tier_request_reservations%ROWTYPE;
  naming_count INTEGER;
  client_window_cost NUMERIC;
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

  -- Lock in the same fixed order as chat admission. The device lock also
  -- serializes the indexed daily-cap count for concurrent naming requests,
  -- and the client lock serializes the per-address window read.
  SELECT * INTO global_row FROM public.free_tier_global_usage
    WHERE usage_day = server_usage_day FOR UPDATE;
  SELECT * INTO client_row FROM public.free_tier_client_usage
    WHERE client_hash = p_client_hash FOR UPDATE;
  SELECT * INTO device_row FROM public.free_tier_usage
    WHERE device_id = p_device_id FOR UPDATE;

  SELECT pg_catalog.count(*)::INTEGER INTO naming_count
  FROM public.free_tier_request_reservations
  WHERE device_id = p_device_id
    AND kind = 'naming'
    AND created_at >= server_day_start;
  IF naming_count >= naming_daily_limit THEN
    RETURN '{"granted":false,"code":"naming_limit"}'::JSONB;
  END IF;

  IF global_row.request_count >= p_global_request_limit
      OR global_row.estimated_cost_usd + global_row.reserved_cost_usd >=
        p_global_cost_limit THEN
    RETURN '{"granted":false,"code":"global_limit"}'::JSONB;
  END IF;
  -- Naming is uncounted, so message ceilings do not deny it. Per-address cost
  -- of the last 24 hours remains authoritative.
  SELECT client_window.cost_usd INTO client_window_cost
  FROM public.free_tier_client_window_usage(p_client_hash) AS client_window;
  IF client_window_cost >= client_cost_limit THEN
    RETURN '{"granted":false,"code":"client_limit"}'::JSONB;
  END IF;
  IF device_row.total_cost_usd < device_cost_limit
      AND device_row.total_cost_usd + device_row.reserved_cost_usd >=
        device_cost_limit THEN
    RETURN '{"granted":false,"code":"device_busy"}'::JSONB;
  END IF;
  IF device_row.total_cost_usd + device_row.reserved_cost_usd >=
      device_cost_limit THEN
    RETURN '{"granted":false,"code":"device_limit"}'::JSONB;
  END IF;

  reservation_cost := LEAST(
    device_cost_limit - device_row.total_cost_usd - device_row.reserved_cost_usd,
    client_cost_limit - client_window_cost,
    p_global_cost_limit - global_row.estimated_cost_usd -
      global_row.reserved_cost_usd,
    naming_reservation_cap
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
    reserved_cost_usd = reserved_cost_usd + reservation_cost,
    last_used_at = pg_catalog.statement_timestamp()
  WHERE client_hash = p_client_hash;
  UPDATE public.free_tier_usage SET
    reserved_cost_usd = reserved_cost_usd + reservation_cost,
    last_used_at = pg_catalog.statement_timestamp()
  WHERE device_id = p_device_id;

  INSERT INTO public.free_tier_request_reservations(
    request_id, device_id, client_hash, usage_day, reserved_cost_usd, kind
  ) VALUES (
    p_request_id, p_device_id, p_client_hash, server_usage_day,
    reservation_cost, 'naming'
  );

  RETURN pg_catalog.jsonb_build_object(
    'granted', TRUE,
    'code', 'reserved',
    'request_id', p_request_id,
    'reserved_cost_usd', reservation_cost,
    'messages_used', device_row.messages_used,
    'messages_limit', device_message_limit,
    'remaining', GREATEST(
      device_message_limit - device_row.messages_used,
      0
    )
  );
END;
$$;
REVOKE ALL ON FUNCTION public.reserve_free_tier_naming_request(
  UUID, TEXT, TEXT, INTEGER, NUMERIC
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reserve_free_tier_naming_request(
  UUID, TEXT, TEXT, INTEGER, NUMERIC
) TO service_role;

NOTIFY pgrst, 'reload schema';
COMMIT;
