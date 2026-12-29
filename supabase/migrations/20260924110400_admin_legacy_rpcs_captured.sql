-- SPDX-License-Identifier: MIT
BEGIN;

-- Bring the admin RPCs that were created out of band (they existed only in
-- production and docs/supabase_sync_schema.sql) under version control.
--
-- Signatures and result columns match the live definitions exactly, so any
-- caller keeps working. Changes:
--   * search_path is pinned to '' and every relation is schema-qualified;
--   * admin_get_user_stats and admin_get_inactive_users count per user with
--     one grouped pass per table instead of correlated sub-selects per user;
--   * admin_get_aggregate_stats, admin_get_cost_summary and
--     admin_get_funnel_stats keep their live semantics (the console now reads
--     admin_get_activation_funnel; admin_get_funnel_stats is kept only for
--     compatibility with ad-hoc SQL use).
-- The legacy partial delete admin_delete_user_data(uuid) is dropped: it has
-- no caller in admin/ or supabase/functions/ (account deletion runs through
-- the durable delete-user saga) and it removed only part of an account.

CREATE OR REPLACE FUNCTION public.admin_get_user_stats()
RETURNS TABLE(
  user_id uuid,
  email text,
  last_sign_in_at timestamptz,
  last_sync_at timestamptz,
  device_count integer,
  conversation_count bigint,
  message_count bigint,
  attachment_count bigint,
  storage_bytes bigint,
  account_created_at timestamptz
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RETURN QUERY
  WITH conversations AS (
    SELECT c.user_id, count(*) AS n
    FROM public.sync_conversations c WHERE NOT c.is_deleted GROUP BY c.user_id
  ),
  messages AS (
    SELECT m.user_id, count(*) AS n
    FROM public.sync_messages m WHERE NOT m.is_deleted GROUP BY m.user_id
  ),
  attachments AS (
    SELECT a.user_id, count(*) AS n, COALESCE(sum(a.file_size), 0) AS bytes
    FROM public.sync_attachments a WHERE NOT a.is_deleted GROUP BY a.user_id
  )
  SELECT
    u.id,
    u.email::text,
    u.last_sign_in_at,
    p.last_sync_at,
    COALESCE(p.device_count, 0)::integer,
    COALESCE(c.n, 0)::bigint,
    COALESCE(m.n, 0)::bigint,
    COALESCE(a.n, 0)::bigint,
    COALESCE(a.bytes, 0)::bigint,
    COALESCE(p.created_at, u.created_at)
  FROM auth.users u
  LEFT JOIN public.user_sync_profiles p ON p.id = u.id
  LEFT JOIN conversations c ON c.user_id = u.id
  LEFT JOIN messages m ON m.user_id = u.id
  LEFT JOIN attachments a ON a.user_id = u.id
  ORDER BY p.last_sync_at DESC NULLS LAST, u.id;
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_get_inactive_users(inactive_days integer DEFAULT 90)
RETURNS TABLE(
  user_id uuid,
  email text,
  last_sync_at timestamptz,
  last_sign_in_at timestamptz,
  days_inactive integer,
  conversation_count bigint,
  message_count bigint,
  storage_bytes bigint
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF inactive_days IS NULL OR inactive_days < 1 OR inactive_days > 3650 THEN
    RAISE EXCEPTION 'Invalid inactive days' USING ERRCODE = '22023';
  END IF;

  RETURN QUERY
  WITH inactive AS MATERIALIZED (
    SELECT u.id, u.email::text AS email, p.last_sync_at, u.last_sign_in_at,
      COALESCE(p.last_sync_at, p.created_at, u.created_at) AS last_seen
    FROM auth.users u
    LEFT JOIN public.user_sync_profiles p ON p.id = u.id
    WHERE COALESCE(p.last_sync_at, p.created_at, u.created_at)
      < pg_catalog.now() - pg_catalog.make_interval(days => inactive_days)
  ),
  conversations AS (
    SELECT c.user_id, count(*) AS n
    FROM public.sync_conversations c
    WHERE NOT c.is_deleted AND c.user_id IN (SELECT id FROM inactive)
    GROUP BY c.user_id
  ),
  messages AS (
    SELECT m.user_id, count(*) AS n
    FROM public.sync_messages m
    WHERE NOT m.is_deleted AND m.user_id IN (SELECT id FROM inactive)
    GROUP BY m.user_id
  ),
  attachments AS (
    SELECT a.user_id, COALESCE(sum(a.file_size), 0) AS bytes
    FROM public.sync_attachments a
    WHERE NOT a.is_deleted AND a.user_id IN (SELECT id FROM inactive)
    GROUP BY a.user_id
  )
  SELECT
    i.id,
    i.email,
    i.last_sync_at,
    i.last_sign_in_at,
    EXTRACT(DAY FROM pg_catalog.now() - i.last_seen)::integer,
    COALESCE(c.n, 0)::bigint,
    COALESCE(m.n, 0)::bigint,
    COALESCE(a.bytes, 0)::bigint
  FROM inactive i
  LEFT JOIN conversations c ON c.user_id = i.id
  LEFT JOIN messages m ON m.user_id = i.id
  LEFT JOIN attachments a ON a.user_id = i.id
  ORDER BY i.last_seen ASC NULLS FIRST, i.id;
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_get_aggregate_stats()
RETURNS TABLE(
  total_users bigint,
  users_with_data bigint,
  active_users_7d bigint,
  active_users_30d bigint,
  total_conversations bigint,
  total_messages bigint,
  total_attachments bigint,
  total_storage_bytes bigint,
  total_storage_mb numeric
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  storage_total bigint;
BEGIN
  SELECT COALESCE(sum(a.file_size), 0) INTO storage_total
  FROM public.sync_attachments a WHERE NOT a.is_deleted;

  RETURN QUERY
  SELECT
    (SELECT count(*) FROM auth.users),
    (SELECT count(*) FROM public.user_sync_profiles),
    (SELECT count(*) FROM public.user_sync_profiles p
      WHERE p.last_sync_at > pg_catalog.now() - INTERVAL '7 days'),
    (SELECT count(*) FROM public.user_sync_profiles p
      WHERE p.last_sync_at > pg_catalog.now() - INTERVAL '30 days'),
    (SELECT count(*) FROM public.sync_conversations c WHERE NOT c.is_deleted),
    (SELECT count(*) FROM public.sync_messages m WHERE NOT m.is_deleted),
    (SELECT count(*) FROM public.sync_attachments a WHERE NOT a.is_deleted),
    storage_total,
    round(storage_total / 1048576.0, 2);
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_get_cost_summary()
RETURNS TABLE(
  total_cost numeric,
  total_search_cost numeric,
  total_tokens bigint,
  unique_users bigint,
  unique_models bigint,
  cost_this_month numeric,
  cost_last_month numeric
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  month_start date := date_trunc('month', pg_catalog.now())::date;
  last_month_start date := (date_trunc('month', pg_catalog.now()) - INTERVAL '1 month')::date;
BEGIN
  RETURN QUERY
  SELECT
    COALESCE(sum(c.cost), 0)::numeric,
    COALESCE(sum(c.search_cost), 0)::numeric,
    COALESCE(sum(c.prompt_tokens + c.completion_tokens), 0)::bigint,
    count(DISTINCT c.user_id)::bigint,
    count(DISTINCT c.model_id)::bigint,
    COALESCE(sum(c.cost) FILTER (WHERE c.event_created_at >= month_start), 0)::numeric,
    COALESCE(sum(c.cost) FILTER (
      WHERE c.event_created_at >= last_month_start
        AND c.event_created_at < month_start
    ), 0)::numeric
  FROM public.sync_cost_events c;
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_get_funnel_stats(weeks_back integer DEFAULT 8)
RETURNS TABLE(
  week_start date,
  installs bigint,
  api_key_added bigint,
  first_message bigint,
  first_conversation bigint,
  install_to_apikey_pct numeric,
  apikey_to_message_pct numeric,
  message_to_conv_pct numeric
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RETURN QUERY
  WITH weekly AS (
    SELECT
      date_trunc('week', m.reached_at)::date AS wk,
      m.milestone,
      count(DISTINCT m.device_id) AS cnt
    FROM public.user_milestones m
    WHERE m.reached_at >= (pg_catalog.now() - (weeks_back || ' weeks')::interval)
    GROUP BY wk, m.milestone
  ),
  pivoted AS (
    SELECT
      wk AS week_start,
      COALESCE(sum(cnt) FILTER (WHERE milestone = 'install'), 0) AS installs,
      COALESCE(sum(cnt) FILTER (WHERE milestone = 'api_key_added'), 0) AS api_key_added,
      COALESCE(sum(cnt) FILTER (WHERE milestone = 'first_message'), 0) AS first_message,
      COALESCE(sum(cnt) FILTER (WHERE milestone = 'first_conversation'), 0) AS first_conversation
    FROM weekly
    GROUP BY wk
  )
  SELECT
    p.week_start,
    p.installs::bigint,
    p.api_key_added::bigint,
    p.first_message::bigint,
    p.first_conversation::bigint,
    CASE WHEN p.installs > 0
      THEN round(p.api_key_added::numeric / p.installs * 100, 1) ELSE 0 END,
    CASE WHEN p.api_key_added > 0
      THEN round(p.first_message::numeric / p.api_key_added * 100, 1) ELSE 0 END,
    CASE WHEN p.first_message > 0
      THEN round(p.first_conversation::numeric / p.first_message * 100, 1) ELSE 0 END
  FROM pivoted p
  ORDER BY p.week_start DESC;
END;
$$;

DO $$
DECLARE
  fn regprocedure;
BEGIN
  FOREACH fn IN ARRAY ARRAY[
    'public.admin_get_user_stats()'::regprocedure,
    'public.admin_get_inactive_users(integer)'::regprocedure,
    'public.admin_get_aggregate_stats()'::regprocedure,
    'public.admin_get_cost_summary()'::regprocedure,
    'public.admin_get_funnel_stats(integer)'::regprocedure
  ] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', fn);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', fn);
  END LOOP;
END $$;

DROP FUNCTION IF EXISTS public.admin_delete_user_data(uuid);

COMMIT;
