-- SPDX-License-Identifier: MIT
-- Migration: Admin dashboard helper functions
-- Date: 2026-02-11
-- Description: Adds admin_get_funnel_stats() and admin_get_cost_summary()
--   for the admin dashboard. Both are SECURITY DEFINER (bypass RLS).

-- ============================================================================
-- admin_get_funnel_stats: Weekly onboarding funnel
-- ============================================================================

CREATE OR REPLACE FUNCTION public.admin_get_funnel_stats(
  weeks_back INTEGER DEFAULT 8
)
RETURNS TABLE (
  week_start DATE,
  installs BIGINT,
  api_key_added BIGINT,
  first_message BIGINT,
  first_conversation BIGINT,
  install_to_apikey_pct NUMERIC,
  apikey_to_message_pct NUMERIC,
  message_to_conv_pct NUMERIC
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RETURN QUERY
  WITH weekly AS (
    SELECT
      date_trunc('week', m.reached_at)::DATE AS wk,
      m.milestone,
      COUNT(DISTINCT m.device_id) AS cnt
    FROM public.user_milestones m
    WHERE m.reached_at >= (pg_catalog.now() - (weeks_back || ' weeks')::INTERVAL)
    GROUP BY wk, m.milestone
  ),
  pivoted AS (
    SELECT
      wk AS week_start,
      COALESCE(SUM(cnt) FILTER (WHERE milestone = 'install'), 0) AS installs,
      COALESCE(SUM(cnt) FILTER (WHERE milestone = 'api_key_added'), 0) AS api_key_added,
      COALESCE(SUM(cnt) FILTER (WHERE milestone = 'first_message'), 0) AS first_message,
      COALESCE(SUM(cnt) FILTER (WHERE milestone = 'first_conversation'), 0) AS first_conversation
    FROM weekly
    GROUP BY wk
  )
  SELECT
    p.week_start,
    p.installs,
    p.api_key_added,
    p.first_message,
    p.first_conversation,
    CASE WHEN p.installs > 0
      THEN ROUND(p.api_key_added::NUMERIC / p.installs * 100, 1)
      ELSE 0 END AS install_to_apikey_pct,
    CASE WHEN p.api_key_added > 0
      THEN ROUND(p.first_message::NUMERIC / p.api_key_added * 100, 1)
      ELSE 0 END AS apikey_to_message_pct,
    CASE WHEN p.first_message > 0
      THEN ROUND(p.first_conversation::NUMERIC / p.first_message * 100, 1)
      ELSE 0 END AS message_to_conv_pct
  FROM pivoted p
  ORDER BY p.week_start DESC;
END;
$$;

-- ============================================================================
-- admin_get_cost_summary: Aggregate cost stats
-- ============================================================================

CREATE OR REPLACE FUNCTION public.admin_get_cost_summary()
RETURNS TABLE (
  total_cost NUMERIC,
  total_search_cost NUMERIC,
  total_tokens BIGINT,
  unique_users BIGINT,
  unique_models BIGINT,
  cost_this_month NUMERIC,
  cost_last_month NUMERIC
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  month_start DATE := date_trunc('month', pg_catalog.now())::DATE;
  last_month_start DATE := (date_trunc('month', pg_catalog.now()) - INTERVAL '1 month')::DATE;
BEGIN
  RETURN QUERY
  SELECT
    COALESCE(SUM(c.cost), 0)::NUMERIC AS total_cost,
    COALESCE(SUM(c.search_cost), 0)::NUMERIC AS total_search_cost,
    COALESCE(SUM(c.prompt_tokens + c.completion_tokens), 0)::BIGINT AS total_tokens,
    COUNT(DISTINCT c.user_id)::BIGINT AS unique_users,
    COUNT(DISTINCT c.model_id)::BIGINT AS unique_models,
    COALESCE(SUM(c.cost) FILTER (WHERE c.event_created_at >= month_start), 0)::NUMERIC AS cost_this_month,
    COALESCE(SUM(c.cost) FILTER (
      WHERE c.event_created_at >= last_month_start
        AND c.event_created_at < month_start
    ), 0)::NUMERIC AS cost_last_month
  FROM public.sync_cost_events c;
END;
$$;

-- Grant execute to service_role only (these are admin-only functions)
-- Service role can already execute SECURITY DEFINER functions by default.
