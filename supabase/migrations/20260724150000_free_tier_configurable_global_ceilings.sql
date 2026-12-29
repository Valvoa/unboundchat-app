-- SPDX-License-Identifier: MIT
-- Parameterize the global free-tier ceilings while preserving legacy
-- three-argument calls through trailing defaults.
--
-- PostgreSQL function identity includes every input argument type. Drop the
-- historical three-argument function before creating the defaulted
-- five-argument replacement so exact three-argument calls do not remain bound
-- to the old hardcoded implementation.
--
-- DEPLOY NOTE: because the old function is dropped and recreated, the function
-- OID changes. Reload PostgREST's schema cache after applying this migration
-- (Supabase dashboard "Reload schema cache", or NOTIFY pgrst, 'reload schema')
-- before relying on the new ceilings, or in-flight PostgREST workers may keep
-- resolving the stale entry. Deploy the updated free-tier-proxy function in the
-- same window so the configured ceilings are actually passed.
DROP FUNCTION public.reserve_free_tier_request(UUID, TEXT, TEXT);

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

  IF global_row.request_count >= p_global_request_limit
      OR global_row.estimated_cost_usd + global_row.reserved_cost_usd >=
        p_global_cost_limit THEN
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
    p_global_cost_limit - global_row.estimated_cost_usd -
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

REVOKE ALL ON FUNCTION public.reserve_free_tier_request(
  UUID, TEXT, TEXT, INTEGER, NUMERIC
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reserve_free_tier_request(
  UUID, TEXT, TEXT, INTEGER, NUMERIC
) TO service_role;
