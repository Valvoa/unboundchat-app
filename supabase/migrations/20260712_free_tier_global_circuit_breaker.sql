-- SPDX-License-Identifier: MIT
-- Daily global circuit breaker and transactional reservation refunds for the
-- keyless free-tier proxy. These RPCs are callable only by the service role.

CREATE TABLE IF NOT EXISTS public.free_tier_global_usage (
  usage_day DATE PRIMARY KEY,
  request_count INTEGER NOT NULL DEFAULT 0 CHECK (request_count >= 0),
  estimated_cost_usd NUMERIC NOT NULL DEFAULT 0 CHECK (estimated_cost_usd >= 0),
  updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW()
);

ALTER TABLE public.free_tier_global_usage ENABLE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION public.reserve_free_tier_global_usage(
  p_usage_day DATE,
  p_max_requests INTEGER,
  p_max_cost NUMERIC
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  reservation_granted BOOLEAN := FALSE;
BEGIN
  INSERT INTO public.free_tier_global_usage (
    usage_day,
    request_count,
    estimated_cost_usd,
    updated_at
  )
  SELECT p_usage_day, 1, 0, NOW()
  WHERE p_max_requests > 0 AND p_max_cost > 0
  ON CONFLICT (usage_day) DO UPDATE
  SET request_count = free_tier_global_usage.request_count + 1,
      updated_at = NOW()
  WHERE free_tier_global_usage.request_count < p_max_requests
    AND free_tier_global_usage.estimated_cost_usd < p_max_cost
  RETURNING TRUE INTO reservation_granted;

  RETURN COALESCE(reservation_granted, FALSE);
END;
$$;

CREATE OR REPLACE FUNCTION public.add_free_tier_global_cost(
  p_usage_day DATE,
  p_cost_usd NUMERIC
)
RETURNS VOID
LANGUAGE sql
SECURITY DEFINER
SET search_path = public
AS $$
  UPDATE public.free_tier_global_usage
  SET estimated_cost_usd = estimated_cost_usd + GREATEST(p_cost_usd, 0),
      updated_at = NOW()
  WHERE usage_day = p_usage_day;
$$;

CREATE OR REPLACE FUNCTION public.refund_free_tier_reservations(
  p_usage_day DATE,
  p_device_id TEXT DEFAULT NULL,
  p_client_hash TEXT DEFAULT NULL,
  p_device_message_limit INTEGER DEFAULT 10,
  p_device_cost_limit NUMERIC DEFAULT 0.50,
  p_client_message_limit INTEGER DEFAULT 20,
  p_client_cost_limit NUMERIC DEFAULT 1.00
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  UPDATE public.free_tier_global_usage
  SET request_count = GREATEST(request_count - 1, 0),
      updated_at = NOW()
  WHERE usage_day = p_usage_day;

  IF p_client_hash IS NOT NULL THEN
    UPDATE public.free_tier_client_usage
    SET messages_used = GREATEST(messages_used - 1, 0),
        is_exhausted = GREATEST(messages_used - 1, 0) >= p_client_message_limit
          OR total_cost_usd >= p_client_cost_limit,
        last_used_at = NOW()
    WHERE client_hash = p_client_hash;
  END IF;

  IF p_device_id IS NOT NULL THEN
    UPDATE public.free_tier_usage
    SET messages_used = GREATEST(messages_used - 1, 0),
        is_exhausted = GREATEST(messages_used - 1, 0) >= p_device_message_limit
          OR total_cost_usd >= p_device_cost_limit,
        last_used_at = NOW()
    WHERE device_id = p_device_id;
  END IF;
END;
$$;

REVOKE ALL ON TABLE public.free_tier_global_usage FROM PUBLIC;
REVOKE ALL ON TABLE public.free_tier_global_usage FROM anon;
REVOKE ALL ON TABLE public.free_tier_global_usage FROM authenticated;
GRANT ALL ON TABLE public.free_tier_global_usage TO service_role;

REVOKE ALL ON FUNCTION public.reserve_free_tier_global_usage(DATE, INTEGER, NUMERIC) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.reserve_free_tier_global_usage(DATE, INTEGER, NUMERIC) FROM anon;
REVOKE ALL ON FUNCTION public.reserve_free_tier_global_usage(DATE, INTEGER, NUMERIC) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.reserve_free_tier_global_usage(DATE, INTEGER, NUMERIC) TO service_role;

REVOKE ALL ON FUNCTION public.add_free_tier_global_cost(DATE, NUMERIC) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.add_free_tier_global_cost(DATE, NUMERIC) FROM anon;
REVOKE ALL ON FUNCTION public.add_free_tier_global_cost(DATE, NUMERIC) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.add_free_tier_global_cost(DATE, NUMERIC) TO service_role;

REVOKE ALL ON FUNCTION public.refund_free_tier_reservations(DATE, TEXT, TEXT, INTEGER, NUMERIC, INTEGER, NUMERIC) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.refund_free_tier_reservations(DATE, TEXT, TEXT, INTEGER, NUMERIC, INTEGER, NUMERIC) FROM anon;
REVOKE ALL ON FUNCTION public.refund_free_tier_reservations(DATE, TEXT, TEXT, INTEGER, NUMERIC, INTEGER, NUMERIC) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.refund_free_tier_reservations(DATE, TEXT, TEXT, INTEGER, NUMERIC, INTEGER, NUMERIC) TO service_role;
