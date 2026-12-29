-- SPDX-License-Identifier: MIT
BEGIN;

-- A separate marker distinguishes expired content from a report that was
-- submitted without content. Metadata and the report row remain available.
ALTER TABLE public.ai_content_reports
  ADD COLUMN content_purged_at timestamptz;

ALTER TABLE public.admin_operation_events
  DROP CONSTRAINT admin_operation_events_action_check,
  DROP CONSTRAINT admin_operation_events_target_shape;
ALTER TABLE public.admin_operation_events
  ADD CONSTRAINT admin_operation_events_action_check
    CHECK (action IN ('promo.grant', 'promo.revoke', 'user.delete', 'report.reveal')),
  ADD CONSTRAINT admin_operation_events_target_shape CHECK (
    (action IN ('promo.grant', 'promo.revoke')
      AND target_user_id IS NULL AND target_ref IS NOT NULL
      AND target_ref ~ '^[0-9a-f]{64}$')
    OR (action = 'user.delete' AND target_user_id IS NOT NULL AND target_ref IS NULL)
    OR (action = 'report.reveal' AND target_user_id IS NULL
      AND target_ref IS NOT NULL
      AND target_ref ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')
  );

CREATE FUNCTION public.admin_reveal_report_content(p_report_id uuid, p_actor text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  report public.ai_content_reports%ROWTYPE;
  actor_id uuid;
  expired boolean;
BEGIN
  IF p_report_id IS NULL OR p_actor IS NULL OR
     pg_catalog.length(pg_catalog.btrim(p_actor)) < 3 THEN
    RAISE EXCEPTION 'Invalid reveal request' USING ERRCODE = '22023';
  END IF;
  SELECT id INTO actor_id FROM auth.users
    WHERE pg_catalog.lower(email) = pg_catalog.lower(pg_catalog.btrim(p_actor));
  IF actor_id IS NULL THEN
    RAISE EXCEPTION 'Unknown admin actor' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO report FROM public.ai_content_reports WHERE id = p_report_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Report not found' USING ERRCODE = 'P0002';
  END IF;

  expired := report.content_purged_at IS NOT NULL
    OR report.created_at <= pg_catalog.now() - interval '90 days';
  INSERT INTO public.admin_operation_events
    (operation_id, actor_user_id, action, stage, target_ref, metadata)
  VALUES
    (pg_catalog.gen_random_uuid(), actor_id, 'report.reveal', 'succeeded',
     p_report_id::text, pg_catalog.jsonb_build_object(
       'actor_email', pg_catalog.lower(pg_catalog.btrim(p_actor))));

  RETURN pg_catalog.jsonb_build_object(
    'content_excerpt', CASE WHEN expired THEN NULL ELSE report.content_excerpt END,
    'user_note', CASE WHEN expired THEN NULL ELSE report.user_note END,
    'image_url', CASE WHEN expired THEN NULL ELSE report.image_url END,
    'content_removed', expired);
END;
$$;

CREATE FUNCTION public.purge_ai_report_content(
  p_older_than interval DEFAULT interval '90 days'
) RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  purged integer;
BEGIN
  IF p_older_than IS NULL OR p_older_than < interval '90 days' THEN
    RAISE EXCEPTION 'Retention window must be at least 90 days'
      USING ERRCODE = '22023';
  END IF;
  UPDATE public.ai_content_reports
    SET content_excerpt = NULL, user_note = NULL, image_url = NULL,
        content_purged_at = pg_catalog.now()
    WHERE created_at <= pg_catalog.now() - p_older_than
      AND content_purged_at IS NULL
      AND (content_excerpt IS NOT NULL OR user_note IS NOT NULL OR image_url IS NOT NULL);
  GET DIAGNOSTICS purged = ROW_COUNT;
  RETURN purged;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_reveal_report_content(uuid, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_reveal_report_content(uuid, text)
  TO service_role;
REVOKE ALL ON FUNCTION public.purge_ai_report_content(interval)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.purge_ai_report_content(interval)
  TO service_role;

CREATE OR REPLACE FUNCTION public.admin_get_ops_records(
  p_kind text,
  p_limit integer DEFAULT 50,
  p_offset integer DEFAULT 0
) RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  result jsonb;
BEGIN
  IF p_kind IS NULL OR p_kind NOT IN (
    'ai_content_reports', 'admin_operation_events', 'account_deletions'
  ) THEN
    RAISE EXCEPTION 'Invalid ops kind' USING ERRCODE = '22023';
  END IF;
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 200 THEN
    RAISE EXCEPTION 'Invalid ops page size' USING ERRCODE = '22023';
  END IF;
  IF p_offset IS NULL OR p_offset < 0 OR p_offset > 100000 THEN
    RAISE EXCEPTION 'Invalid ops offset' USING ERRCODE = '22023';
  END IF;

  CASE p_kind
    WHEN 'ai_content_reports' THEN
      SELECT jsonb_build_object(
        'total', (SELECT count(*) FROM public.ai_content_reports),
        'purged_count', (SELECT count(*) FROM public.ai_content_reports WHERE content_purged_at IS NOT NULL),
        'summary', (
          SELECT COALESCE(jsonb_agg(jsonb_build_object('key', k, 'count', n) ORDER BY n DESC, k), '[]'::jsonb)
          FROM (SELECT COALESCE(reason, 'unknown') AS k, count(*) AS n
                FROM public.ai_content_reports GROUP BY 1) x
        ),
        'rows', (
          SELECT COALESCE(jsonb_agg(jsonb_build_object(
            'id', r.id,
            'created_at', r.created_at,
            'reason', r.reason,
            'provider', r.provider,
            'model_id', r.model_id,
            'message_role', r.message_role,
            'platform', r.platform,
            'app_version', r.app_version,
            'has_note', r.user_note IS NOT NULL AND r.user_note <> '',
            'has_image', r.image_url IS NOT NULL AND r.image_url <> '',
            'content_removed', r.content_purged_at IS NOT NULL
              OR r.created_at <= pg_catalog.now() - interval '90 days'
          ) ORDER BY r.created_at DESC, r.id), '[]'::jsonb)
          FROM (
            SELECT * FROM public.ai_content_reports
            ORDER BY created_at DESC, id LIMIT p_limit OFFSET p_offset
          ) r
        )
      ) INTO result;

    WHEN 'admin_operation_events' THEN
      SELECT jsonb_build_object(
        'total', (SELECT count(*) FROM public.admin_operation_events),
        'summary', (
          SELECT COALESCE(jsonb_agg(jsonb_build_object('key', k, 'count', n) ORDER BY n DESC, k), '[]'::jsonb)
          FROM (SELECT action || ':' || stage AS k, count(*) AS n
                FROM public.admin_operation_events GROUP BY 1) x
        ),
        'rows', (
          SELECT COALESCE(jsonb_agg(jsonb_build_object(
            'event_id', e.event_id,
            'operation_id', e.operation_id,
            'created_at', e.created_at,
            'action', e.action,
            'stage', e.stage,
            'error_code', e.error_code,
            'target_user_id', e.target_user_id
          ) ORDER BY e.created_at DESC, e.event_id), '[]'::jsonb)
          FROM (
            SELECT * FROM public.admin_operation_events
            ORDER BY created_at DESC, event_id LIMIT p_limit OFFSET p_offset
          ) e
        )
      ) INTO result;

    WHEN 'account_deletions' THEN
      SELECT jsonb_build_object(
        'total', (SELECT count(*) FROM public.account_deletion_receipts),
        'tombstones', (SELECT count(*) FROM public.account_deletion_tombstones),
        'summary', (
          SELECT COALESCE(jsonb_agg(jsonb_build_object('key', k, 'count', n) ORDER BY n DESC, k), '[]'::jsonb)
          FROM (SELECT COALESCE(status, 'unknown') AS k, count(*) AS n
                FROM public.account_deletion_receipts GROUP BY 1) x
        ),
        'rows', (
          SELECT COALESCE(jsonb_agg(jsonb_build_object(
            'operation_id', r.operation_id,
            'user_id', r.user_id,
            'status', r.status,
            'caller_kind', r.caller_kind,
            'attempt_count', r.attempt_count,
            'last_error_code', r.last_error_code,
            'hermes_policy', r.hermes_policy,
            'hermes_verified', r.hermes_verified,
            'created_at', r.created_at,
            'updated_at', r.updated_at,
            'completed_at', r.completed_at
          ) ORDER BY r.updated_at DESC NULLS LAST, r.created_at DESC, r.operation_id), '[]'::jsonb)
          FROM (
            SELECT * FROM public.account_deletion_receipts
            ORDER BY updated_at DESC NULLS LAST, created_at DESC, operation_id
            LIMIT p_limit OFFSET p_offset
          ) r
        )
      ) INTO result;
  END CASE;

  RETURN result;
END;
$$;

-- The repository already schedules daily maintenance with pg_cron.
SELECT cron.unschedule(jobid) FROM cron.job
  WHERE jobname = 'unboundchat-ai-report-content-purge-v1';
SELECT cron.schedule(
  'unboundchat-ai-report-content-purge-v1',
  '15 3 * * *',
  $job$SELECT public.purge_ai_report_content();$job$
);

COMMIT;
