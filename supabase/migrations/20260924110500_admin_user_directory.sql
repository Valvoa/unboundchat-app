-- SPDX-License-Identifier: MIT
BEGIN;

-- Paged account directory: one bounded page of auth users with a total, and
-- per-user counts computed only for the users on that page.
CREATE FUNCTION public.admin_list_users(
  p_search text DEFAULT NULL,
  p_sort text DEFAULT 'last_sync',
  p_limit integer DEFAULT 50,
  p_offset integer DEFAULT 0,
  p_now timestamptz DEFAULT statement_timestamp()
) RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  pattern text;
  result jsonb;
BEGIN
  IF p_sort IS NULL OR p_sort NOT IN ('last_sync', 'created', 'last_sign_in', 'email') THEN
    RAISE EXCEPTION 'Invalid user sort' USING ERRCODE = '22023';
  END IF;
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 200 THEN
    RAISE EXCEPTION 'Invalid user page size' USING ERRCODE = '22023';
  END IF;
  IF p_offset IS NULL OR p_offset < 0 OR p_offset > 100000 THEN
    RAISE EXCEPTION 'Invalid user offset' USING ERRCODE = '22023';
  END IF;
  IF p_search IS NOT NULL AND pg_catalog.char_length(p_search) > 254 THEN
    RAISE EXCEPTION 'Invalid user search' USING ERRCODE = '22023';
  END IF;
  IF p_now IS NULL OR NOT isfinite(p_now) THEN
    RAISE EXCEPTION 'Invalid user anchor' USING ERRCODE = '22023';
  END IF;

  IF p_search IS NOT NULL AND pg_catalog.btrim(p_search) <> '' THEN
    pattern := '%' || pg_catalog.replace(pg_catalog.replace(pg_catalog.replace(
      pg_catalog.lower(pg_catalog.btrim(p_search)), '\', '\\'), '%', '\%'), '_', '\_') || '%';
  END IF;

  WITH matched AS MATERIALIZED (
    SELECT u.id, u.email::text AS email, u.created_at, u.last_sign_in_at,
      p.last_sync_at, COALESCE(p.device_count, 0) AS device_count
    FROM auth.users u
    LEFT JOIN public.user_sync_profiles p ON p.id = u.id
    WHERE pattern IS NULL OR pg_catalog.lower(u.email::text) LIKE pattern ESCAPE '\'
  ),
  page AS MATERIALIZED (
    SELECT ranked.* FROM (
      SELECT matched.*, row_number() OVER (ORDER BY
        CASE WHEN p_sort = 'last_sync' THEN matched.last_sync_at END DESC NULLS LAST,
        CASE WHEN p_sort = 'created' THEN matched.created_at END DESC NULLS LAST,
        CASE WHEN p_sort = 'last_sign_in' THEN matched.last_sign_in_at END DESC NULLS LAST,
        CASE WHEN p_sort = 'email' THEN matched.email END ASC,
        matched.id
      ) AS position
      FROM matched
    ) ranked
    WHERE ranked.position > p_offset AND ranked.position <= p_offset + p_limit
  ),
  conversations AS (
    SELECT c.user_id, count(*) AS n FROM public.sync_conversations c
    WHERE NOT c.is_deleted AND c.user_id IN (SELECT id FROM page) GROUP BY c.user_id
  ),
  messages AS (
    SELECT s.user_id, count(*) AS n FROM public.sync_messages s
    WHERE NOT s.is_deleted AND s.user_id IN (SELECT id FROM page) GROUP BY s.user_id
  ),
  attachments AS (
    SELECT a.user_id, count(*) AS n, COALESCE(sum(a.file_size), 0) AS bytes
    FROM public.sync_attachments a
    WHERE NOT a.is_deleted AND a.user_id IN (SELECT id FROM page) GROUP BY a.user_id
  )
  SELECT jsonb_build_object(
    'total', (SELECT count(*) FROM matched),
    'rows', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'user_id', p.id,
        'email', p.email,
        'account_created_at', p.created_at,
        'last_sign_in_at', p.last_sign_in_at,
        'last_sync_at', p.last_sync_at,
        'device_count', p.device_count,
        'conversation_count', COALESCE(c.n, 0),
        'message_count', COALESCE(m.n, 0),
        'attachment_count', COALESCE(a.n, 0),
        'storage_bytes', COALESCE(a.bytes, 0),
        'bucket', public.admin_subscription_bucket(s, p_now)
      ) ORDER BY p.position), '[]'::jsonb)
      FROM page p
      LEFT JOIN conversations c ON c.user_id = p.id
      LEFT JOIN messages m ON m.user_id = p.id
      LEFT JOIN attachments a ON a.user_id = p.id
      LEFT JOIN public.user_subscriptions s ON s.user_id = p.id
    )
  ) INTO result;

  RETURN result;
END;
$$;

-- Everything the console shows for one account, in one read. Returns NULL
-- when the account does not exist. Cost totals are computed in SQL over the
-- whole window, never summed from a capped client page.
CREATE FUNCTION public.admin_get_user_detail(
  p_user_id uuid,
  p_cost_days integer DEFAULT 90,
  p_now timestamptz DEFAULT statement_timestamp()
) RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  cost_start timestamptz;
  cost_end timestamptz;
  result jsonb;
BEGIN
  IF p_user_id IS NULL THEN
    RAISE EXCEPTION 'Invalid user id' USING ERRCODE = '22023';
  END IF;
  IF p_cost_days IS NULL OR p_cost_days < 1 OR p_cost_days > 365 THEN
    RAISE EXCEPTION 'Invalid cost window' USING ERRCODE = '22023';
  END IF;
  IF p_now IS NULL OR NOT isfinite(p_now) THEN
    RAISE EXCEPTION 'Invalid user anchor' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM auth.users u WHERE u.id = p_user_id) THEN
    RETURN NULL;
  END IF;

  cost_start := (((p_now AT TIME ZONE 'UTC')::date - (p_cost_days - 1))::timestamp) AT TIME ZONE 'UTC';
  cost_end := (((p_now AT TIME ZONE 'UTC')::date + 1)::timestamp) AT TIME ZONE 'UTC';

  SELECT jsonb_build_object(
    'user', (
      SELECT jsonb_build_object(
        'user_id', u.id,
        'email', u.email::text,
        'account_created_at', u.created_at,
        'last_sign_in_at', u.last_sign_in_at,
        'last_sync_at', p.last_sync_at,
        'sync_enabled_at', p.created_at,
        'device_count', COALESCE(p.device_count, 0),
        'failed_decryption_attempts', COALESCE(p.failed_decryption_attempts, 0)
      )
      FROM auth.users u
      LEFT JOIN public.user_sync_profiles p ON p.id = u.id
      WHERE u.id = p_user_id
    ),
    'counts', jsonb_build_object(
      'conversations', (SELECT count(*) FROM public.sync_conversations c
        WHERE c.user_id = p_user_id AND NOT c.is_deleted),
      'messages', (SELECT count(*) FROM public.sync_messages m
        WHERE m.user_id = p_user_id AND NOT m.is_deleted),
      'attachments', (SELECT count(*) FROM public.sync_attachments a
        WHERE a.user_id = p_user_id AND NOT a.is_deleted),
      'storage_bytes', (SELECT COALESCE(sum(a.file_size), 0) FROM public.sync_attachments a
        WHERE a.user_id = p_user_id AND NOT a.is_deleted),
      'agent_runs', (SELECT count(*) FROM public.sync_agent_runs r
        WHERE r.user_id = p_user_id AND NOT r.is_deleted),
      'support_submissions', (SELECT count(*) FROM public.developer_contacts d
        WHERE d.user_id = p_user_id)
    ),
    'subscription', (
      SELECT jsonb_build_object(
        'bucket', public.admin_subscription_bucket(s, p_now),
        'plan_id', s.plan_id,
        'status', s.status,
        'is_pro', COALESCE(s.is_pro, false),
        'store', COALESCE(s.current_store, s.original_purchase_platform),
        'environment', s.revenuecat_environment,
        'auto_renew_enabled', s.auto_renew_enabled,
        'started_at', s.subscription_started_at,
        'expires_at', s.subscription_expires_at,
        'trial_started_at', s.trial_started_at,
        'trial_expires_at', s.trial_expires_at,
        'has_promo_access', COALESCE(s.has_promo_access, false),
        'promo_reason', s.promo_access_reason,
        'promo_expires_at', s.promo_access_expires_at,
        'promo_granted_at', s.promo_granted_at,
        'updated_at', s.updated_at
      )
      FROM (SELECT 1) one
      LEFT JOIN public.user_subscriptions s ON s.user_id = p_user_id
    ),
    'devices', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'device_id', d.device_id,
        'device_name', d.device_name,
        'platform', d.platform,
        'app_version', d.app_version,
        'is_active', d.is_active,
        'first_registered_at', d.first_registered_at,
        'last_active_at', d.last_active_at
      ) ORDER BY d.last_active_at DESC NULLS LAST, d.device_id), '[]'::jsonb)
      FROM (
        SELECT * FROM public.user_devices ud WHERE ud.user_id = p_user_id
        ORDER BY ud.last_active_at DESC NULLS LAST, ud.device_id LIMIT 50
      ) d
    ),
    'free_tier', (
      SELECT jsonb_build_object(
        'devices', count(f.device_id),
        'messages_used', COALESCE(sum(f.messages_used), 0),
        'total_cost_usd', COALESCE(sum(f.total_cost_usd), 0),
        'exhausted_devices', count(*) FILTER (WHERE f.is_exhausted),
        'last_used_at', max(f.last_used_at)
      )
      FROM public.free_tier_usage f
      WHERE f.device_id IN (
        SELECT ud.device_id FROM public.user_devices ud WHERE ud.user_id = p_user_id
      )
    ),
    'costs', (
      SELECT jsonb_build_object(
        'window_days', p_cost_days,
        'events', count(*),
        'cost', COALESCE(sum(e.cost), 0),
        'search_cost', COALESCE(sum(e.search_cost), 0),
        'prompt_tokens', COALESCE(sum(e.prompt_tokens), 0),
        'completion_tokens', COALESCE(sum(e.completion_tokens), 0)
      )
      FROM public.sync_cost_events e
      WHERE e.user_id = p_user_id
        AND e.event_created_at >= cost_start AND e.event_created_at < cost_end
    ),
    'deletion', (
      SELECT jsonb_build_object(
        'receipt', (
          SELECT jsonb_build_object(
            'status', r.status,
            'attempt_count', r.attempt_count,
            'last_error_code', r.last_error_code,
            'created_at', r.created_at,
            'updated_at', r.updated_at,
            'completed_at', r.completed_at
          )
          FROM public.account_deletion_receipts r
          WHERE r.user_id = p_user_id
          ORDER BY r.created_at DESC LIMIT 1
        ),
        'tombstoned', EXISTS (
          SELECT 1 FROM public.account_deletion_tombstones t WHERE t.user_id = p_user_id
        )
      )
    )
  ) INTO result;

  RETURN result;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_list_users(text, text, integer, integer, timestamptz) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_list_users(text, text, integer, integer, timestamptz) FROM anon;
REVOKE ALL ON FUNCTION public.admin_list_users(text, text, integer, integer, timestamptz) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.admin_list_users(text, text, integer, integer, timestamptz) TO service_role;

REVOKE ALL ON FUNCTION public.admin_get_user_detail(uuid, integer, timestamptz) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.admin_get_user_detail(uuid, integer, timestamptz) FROM anon;
REVOKE ALL ON FUNCTION public.admin_get_user_detail(uuid, integer, timestamptz) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.admin_get_user_detail(uuid, integer, timestamptz) TO service_role;

COMMENT ON FUNCTION public.admin_list_users(text, text, integer, integer, timestamptz) IS
  'Read-only admin directory. Service role only. One bounded page of auth users with a total; counts only for the page.';
COMMENT ON FUNCTION public.admin_get_user_detail(uuid, integer, timestamptz) IS
  'Read-only admin detail for one account. Service role only. NULL when the account does not exist.';

COMMIT;
