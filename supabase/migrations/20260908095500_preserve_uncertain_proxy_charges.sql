-- SPDX-License-Identifier: MIT
-- A durable reservation is uncertain until a caller proves no provider work
-- was dispatched. Cleanup cannot refund it merely because the process vanished.
BEGIN;

ALTER TABLE public.free_tier_request_reservations
  ADD COLUMN IF NOT EXISTS dispatch_started_at TIMESTAMPTZ;

CREATE OR REPLACE FUNCTION public.mark_free_tier_request_dispatched(p_request_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(p_request_id::TEXT, 0)
  );
  UPDATE public.free_tier_request_reservations
  SET dispatch_started_at = COALESCE(dispatch_started_at, pg_catalog.statement_timestamp())
  WHERE request_id = p_request_id AND state = 'reserved';
  RETURN FOUND;
END;
$$;
REVOKE ALL ON FUNCTION public.mark_free_tier_request_dispatched(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mark_free_tier_request_dispatched(UUID) TO service_role;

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
  cost_adjustment NUMERIC;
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
  -- A cleanup or lost usage result may have charged the reservation estimate.
  -- Later authoritative evidence replaces that charge exactly once.
  IF reservation.state = 'fail_safe_charged' AND (
    NOT p_delivered OR (p_actual_cost_usd >= 0 AND p_actual_cost_usd <= 100)
  ) THEN
    charged_cost := CASE WHEN p_delivered THEN p_actual_cost_usd ELSE 0 END;
    cost_adjustment := charged_cost - reservation.actual_cost_usd;
    next_state := CASE WHEN p_delivered THEN 'settled' ELSE 'refunded' END;
    UPDATE public.free_tier_global_usage SET
      request_count = GREATEST(request_count - CASE WHEN p_delivered THEN 0 ELSE 1 END, 0),
      estimated_cost_usd = GREATEST(estimated_cost_usd + cost_adjustment, 0),
      updated_at = pg_catalog.statement_timestamp()
    WHERE usage_day = reservation.usage_day;
    UPDATE public.free_tier_client_usage SET
      messages_used = GREATEST(messages_used - CASE WHEN NOT p_delivered AND reservation.kind = 'chat' THEN 1 ELSE 0 END, 0),
      total_cost_usd = GREATEST(total_cost_usd + cost_adjustment, 0),
      is_exhausted = GREATEST(messages_used - CASE WHEN NOT p_delivered AND reservation.kind = 'chat' THEN 1 ELSE 0 END, 0) >= client_message_limit
        OR GREATEST(total_cost_usd + cost_adjustment, 0) >= client_cost_limit,
      last_used_at = pg_catalog.statement_timestamp()
    WHERE client_hash = reservation.client_hash;
    UPDATE public.free_tier_usage SET
      messages_used = GREATEST(messages_used - CASE WHEN NOT p_delivered AND reservation.kind = 'chat' THEN 1 ELSE 0 END, 0),
      total_cost_usd = GREATEST(total_cost_usd + cost_adjustment, 0),
      is_exhausted = GREATEST(messages_used - CASE WHEN NOT p_delivered AND reservation.kind = 'chat' THEN 1 ELSE 0 END, 0) >= device_message_limit
        OR GREATEST(total_cost_usd + cost_adjustment, 0) >= device_cost_limit,
      last_used_at = pg_catalog.statement_timestamp()
    WHERE device_id = reservation.device_id;
    UPDATE public.free_tier_request_reservations SET
      state = next_state, actual_cost_usd = charged_cost,
      settled_at = pg_catalog.statement_timestamp()
    WHERE request_id = p_request_id;
    RETURN pg_catalog.jsonb_build_object(
      'settled', TRUE, 'code', next_state, 'charged_cost_usd', charged_cost
    );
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
      messages_used = CASE
        WHEN reservation.kind = 'chat'
          THEN GREATEST(messages_used - 1, 0)
        ELSE messages_used
      END,
      reserved_cost_usd = GREATEST(
        reserved_cost_usd - reservation.reserved_cost_usd, 0
      ),
      is_exhausted = (
        CASE
          WHEN reservation.kind = 'chat'
            THEN GREATEST(messages_used - 1, 0)
          ELSE messages_used
        END
      ) >= client_message_limit OR total_cost_usd >= client_cost_limit,
      last_used_at = pg_catalog.statement_timestamp()
    WHERE client_hash = reservation.client_hash;
    UPDATE public.free_tier_usage SET
      messages_used = CASE
        WHEN reservation.kind = 'chat'
          THEN GREATEST(messages_used - 1, 0)
        ELSE messages_used
      END,
      reserved_cost_usd = GREATEST(
        reserved_cost_usd - reservation.reserved_cost_usd, 0
      ),
      is_exhausted = (
        CASE
          WHEN reservation.kind = 'chat'
            THEN GREATEST(messages_used - 1, 0)
          ELSE messages_used
        END
      ) >= device_message_limit OR total_cost_usd >= device_cost_limit,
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
REVOKE ALL ON FUNCTION public.settle_free_tier_request(UUID, BOOLEAN, NUMERIC) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.settle_free_tier_request(UUID, BOOLEAN, NUMERIC) TO service_role;

CREATE OR REPLACE FUNCTION public.reap_stale_free_tier_reservations()
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  pending_request UUID;
  result JSONB;
  reaped_count INTEGER := 0;
BEGIN
  -- Settlement takes the request advisory lock before its row lock. Do not
  -- take the row lock here first and invert that order against dispatch.
  FOR pending_request IN
    SELECT request_id FROM public.free_tier_request_reservations
    WHERE state = 'reserved'
      AND created_at < pg_catalog.statement_timestamp() - INTERVAL '15 minutes'
    ORDER BY created_at
  LOOP
    -- This also covers older proxy builds that cannot write dispatch markers.
    -- Only an explicit no-dispatch/error response can safely refund a request.
    result := public.settle_free_tier_request(pending_request, TRUE, NULL);
    IF result ->> 'code' = 'fail_safe_charged' THEN
      reaped_count := reaped_count + 1;
    END IF;
  END LOOP;
  RETURN reaped_count;
END;
$$;
REVOKE ALL ON FUNCTION public.reap_stale_free_tier_reservations() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reap_stale_free_tier_reservations() TO service_role;

NOTIFY pgrst, 'reload schema';
COMMIT;
