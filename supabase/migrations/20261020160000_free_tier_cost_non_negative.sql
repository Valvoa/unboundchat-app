-- SPDX-License-Identifier: MIT
-- The free-tier proxy once admitted OpenRouter router models whose price is
-- the sentinel "-1" (variable price), and charged them -1 USD per token. That
-- left rows with a negative total_cost_usd. The proxy now rejects sentinel
-- prices, and settlement clamps at zero.
-- This repairs the rows and makes a negative
-- total impossible.
BEGIN;

-- Sentinel charges are whole dollars (-1 per token), so the fractional part
-- is exactly the priced spend recorded on top of them.
UPDATE public.free_tier_usage
SET total_cost_usd = total_cost_usd - pg_catalog.floor(total_cost_usd)
WHERE total_cost_usd < 0;

UPDATE public.free_tier_client_usage
SET total_cost_usd = total_cost_usd - pg_catalog.floor(total_cost_usd)
WHERE total_cost_usd < 0;

ALTER TABLE public.free_tier_usage
  DROP CONSTRAINT IF EXISTS free_tier_usage_total_cost_usd_check;
ALTER TABLE public.free_tier_usage
  ADD CONSTRAINT free_tier_usage_total_cost_usd_check
  CHECK (total_cost_usd >= 0);

ALTER TABLE public.free_tier_client_usage
  DROP CONSTRAINT IF EXISTS free_tier_client_usage_total_cost_usd_check;
ALTER TABLE public.free_tier_client_usage
  ADD CONSTRAINT free_tier_client_usage_total_cost_usd_check
  CHECK (total_cost_usd >= 0);

COMMIT;
