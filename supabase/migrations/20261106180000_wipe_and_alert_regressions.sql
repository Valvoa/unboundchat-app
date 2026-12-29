-- SPDX-License-Identifier: MIT
-- Complete legacy account retirement and evaluate content-free health evidence
-- at its operation/release boundary. Function-only forward fix; existing
-- grants, RPC shapes, generation fencing and cleanup ownership remain intact.
BEGIN;
SET LOCAL lock_timeout = '5s';

-- Based on 20261106150000: do not reintroduce global wipe table locks.
-- wipe_own_sync_data already contains all thirteen tables in this inventory.
CREATE OR REPLACE FUNCTION public.guard_sync_profile_encryption_identity()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  transition_name TEXT := COALESCE(
    pg_catalog.current_setting(
      'unboundchat.sync_encryption_transition',
      TRUE
    ),
    ''
  );
  decoded_salt BYTEA;
  verifier_changed BOOLEAN;
  legacy_initialization_enabled BOOLEAN;
  deletion_state_changed BOOLEAN;
  settings_changed BOOLEAN;
BEGIN
  IF TG_OP='INSERT' THEN
    PERFORM private.try_sync_owner_admission(ARRAY[NEW.id]);
  ELSE
    PERFORM private.try_sync_owner_admission(ARRAY[OLD.id,NEW.id]);
  END IF;
  IF TG_OP = 'INSERT' THEN
    IF transition_name = '' THEN
      IF EXISTS (
        SELECT 1
        FROM public.sync_encryption_reset_guards AS reset_guard
        WHERE reset_guard.user_id = NEW.id
      ) THEN
        RAISE EXCEPTION 'Explicit encryption reset initialization required';
      END IF;

      SELECT config.legacy_profile_initialization_enabled
      INTO legacy_initialization_enabled
      FROM public.sync_encryption_rollout_config AS config
      WHERE config.singleton = TRUE;
      IF COALESCE(legacy_initialization_enabled, FALSE) = FALSE THEN
        RAISE EXCEPTION 'Legacy encryption initialization is disabled';
      END IF;
    END IF;

    IF NEW.encryption_salt IS NULL
       OR pg_catalog.btrim(NEW.encryption_salt) = ''
       OR NEW.encryption_salt = 'DELETED'
       OR pg_catalog.length(NEW.encryption_salt) > 128
       OR COALESCE(NEW.is_deleted, FALSE) = TRUE THEN
      RAISE EXCEPTION 'Invalid encryption salt';
    END IF;

    BEGIN
      decoded_salt := pg_catalog.decode(NEW.encryption_salt, 'base64');
    EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION 'Invalid encryption salt';
    END;
    IF pg_catalog.octet_length(decoded_salt) NOT IN (16, 32) THEN
      RAISE EXCEPTION 'Invalid encryption salt';
    END IF;

    IF NULLIF(pg_catalog.btrim(NEW.verifier_ciphertext), '') IS NOT NULL
       OR NULLIF(pg_catalog.btrim(NEW.verifier_nonce), '') IS NOT NULL THEN
      IF NEW.verifier_ciphertext IS NULL
         OR pg_catalog.btrim(NEW.verifier_ciphertext) = ''
         OR pg_catalog.length(NEW.verifier_ciphertext) > 8192
         OR NEW.verifier_nonce IS NULL
         OR pg_catalog.btrim(NEW.verifier_nonce) = ''
         OR pg_catalog.length(NEW.verifier_nonce) > 1024 THEN
        RAISE EXCEPTION 'Invalid passphrase verifier';
      END IF;
    END IF;
    RETURN NEW;
  END IF;

  verifier_changed :=
    NEW.verifier_ciphertext IS DISTINCT FROM OLD.verifier_ciphertext
    OR NEW.verifier_nonce IS DISTINCT FROM OLD.verifier_nonce;
  deletion_state_changed :=
    COALESCE(NEW.is_deleted, FALSE)
    IS DISTINCT FROM COALESCE(OLD.is_deleted, FALSE);
  settings_changed :=
    NEW.encrypted_api_keys IS DISTINCT FROM OLD.encrypted_api_keys
    OR NEW.api_keys_nonce IS DISTINCT FROM OLD.api_keys_nonce
    OR NEW.encrypted_model_settings IS DISTINCT FROM OLD.encrypted_model_settings
    OR NEW.model_settings_nonce IS DISTINCT FROM OLD.model_settings_nonce
    OR NEW.encrypted_web_search_settings
       IS DISTINCT FROM OLD.encrypted_web_search_settings
    OR NEW.web_search_settings_nonce
       IS DISTINCT FROM OLD.web_search_settings_nonce
    OR NEW.encrypted_title_gen_settings
       IS DISTINCT FROM OLD.encrypted_title_gen_settings
    OR NEW.title_gen_settings_nonce IS DISTINCT FROM OLD.title_gen_settings_nonce
    OR NEW.encrypted_system_prompts
       IS DISTINCT FROM OLD.encrypted_system_prompts
    OR NEW.system_prompts_nonce IS DISTINCT FROM OLD.system_prompts_nonce
    OR NEW.encrypted_chat_retention_settings
       IS DISTINCT FROM OLD.encrypted_chat_retention_settings
    OR NEW.chat_retention_settings_nonce
       IS DISTINCT FROM OLD.chat_retention_settings_nonce;

  -- Released clients wipe by writing the direct tombstone. Preserve that
  -- protocol during rollout, but turn the write into the same atomic boundary
  -- as the RPC. Its nonce is deliberately never disclosed, so it can retire
  -- data but cannot reinitialize the encryption identity.
  IF transition_name = ''
     AND COALESCE(OLD.is_deleted, FALSE) = FALSE
     AND COALESCE(NEW.is_deleted, FALSE) = TRUE
     AND NEW.encryption_salt IS NOT DISTINCT FROM 'DELETED'
     AND NEW.sync_version IS NOT DISTINCT FROM 0 THEN
    IF NOT public.is_current_sync_session_generation(OLD.id) THEN
      RAISE EXCEPTION 'Stale sync reset generation';
    END IF;

    -- Match the RPC inventory under the existing account-scoped fence.

    DELETE FROM public.sync_attachments WHERE user_id = OLD.id;
    DELETE FROM public.sync_tool_data WHERE user_id = OLD.id;
    DELETE FROM public.sync_agent_memories WHERE user_id = OLD.id;
    DELETE FROM public.sync_agent_runs WHERE user_id = OLD.id;
    DELETE FROM public.sync_agent_skill_files WHERE user_id = OLD.id;
    DELETE FROM public.sync_conversation_preferences WHERE user_id = OLD.id;
    DELETE FROM public.sync_agent_skills WHERE user_id = OLD.id;
    DELETE FROM public.sync_tasks WHERE user_id = OLD.id;
    DELETE FROM public.sync_workspace_files WHERE user_id = OLD.id;
    DELETE FROM public.sync_cost_events WHERE user_id = OLD.id;
    DELETE FROM public.sync_messages WHERE user_id = OLD.id;
    DELETE FROM public.sync_conversations WHERE user_id = OLD.id;
    DELETE FROM public.sync_folders WHERE user_id = OLD.id;

    INSERT INTO public.sync_encryption_reset_guards AS reset_guard (
      user_id,
      reset_generation,
      nonce_hash,
      created_at
    ) VALUES (
      OLD.id,
      OLD.reset_generation + 1,
      extensions.digest(extensions.gen_random_bytes(32), 'sha256'),
      pg_catalog.now()
    )
    ON CONFLICT (user_id) DO NOTHING;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'A sync encryption reset is already pending';
    END IF;

    INSERT INTO public.sync_session_reset_generations (
      session_id,
      user_id,
      reset_generation
    )
    SELECT session.id, OLD.id, OLD.reset_generation
    FROM auth.sessions AS session
    WHERE session.user_id = OLD.id
    ON CONFLICT (session_id) DO NOTHING;

    NEW.reset_generation := OLD.reset_generation + 1;
    NEW.failed_decryption_attempts := 0;
    NEW.verifier_ciphertext := NULL;
    NEW.verifier_nonce := NULL;
    NEW.encrypted_api_keys := NULL;
    NEW.api_keys_nonce := NULL;
    NEW.encrypted_model_settings := NULL;
    NEW.model_settings_nonce := NULL;
    NEW.encrypted_web_search_settings := NULL;
    NEW.web_search_settings_nonce := NULL;
    NEW.encrypted_title_gen_settings := NULL;
    NEW.title_gen_settings_nonce := NULL;
    NEW.encrypted_system_prompts := NULL;
    NEW.system_prompts_nonce := NULL;
    NEW.encrypted_chat_retention_settings := NULL;
    NEW.chat_retention_settings_nonce := NULL;
    NEW.last_sync_at := NULL;
    NEW.updated_at := pg_catalog.now();
    RETURN NEW;
  END IF;

  IF transition_name = 'wipe' THEN
    IF COALESCE(NEW.is_deleted, FALSE) = FALSE
       OR NEW.encryption_salt IS DISTINCT FROM 'DELETED'
       OR NEW.sync_version IS DISTINCT FROM 0
       OR NEW.verifier_ciphertext IS NOT NULL
       OR NEW.verifier_nonce IS NOT NULL THEN
      RAISE EXCEPTION 'Invalid encryption identity wipe tombstone';
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.reset_generation IS DISTINCT FROM OLD.reset_generation THEN
    RAISE EXCEPTION 'Reset generation cannot be changed directly';
  END IF;

  IF settings_changed
     AND OLD.reset_generation > 0
     AND NOT public.is_current_sync_session_generation(OLD.id) THEN
    RAISE EXCEPTION 'Stale sync reset generation';
  END IF;

  IF NEW.encryption_salt IS NOT DISTINCT FROM OLD.encryption_salt
     AND NOT verifier_changed
     AND NOT deletion_state_changed
     AND NOT settings_changed THEN
    RETURN NEW;
  END IF;



  IF transition_name = '' AND deletion_state_changed THEN
    RAISE EXCEPTION 'Encryption identity deletion state cannot be changed';
  END IF;
  IF transition_name = 'initialize' THEN
    IF COALESCE(OLD.is_deleted, FALSE) = TRUE
       OR OLD.encryption_salt = 'DELETED' THEN
      RAISE EXCEPTION 'Deleted encryption identity cannot be reactivated';
    END IF;
    IF OLD.encryption_salt IS NOT NULL
       AND pg_catalog.btrim(OLD.encryption_salt) <> ''
       AND OLD.encryption_salt <> 'DELETED'
       AND (
         NEW.encryption_salt IS DISTINCT FROM OLD.encryption_salt
         OR NOT (
           (
             NULLIF(pg_catalog.btrim(OLD.verifier_ciphertext), '') IS NULL
             AND NULLIF(pg_catalog.btrim(OLD.verifier_nonce), '') IS NULL
           )
           OR (
             NEW.verifier_ciphertext IS NOT DISTINCT FROM OLD.verifier_ciphertext
             AND NEW.verifier_nonce IS NOT DISTINCT FROM OLD.verifier_nonce
           )
         )
       ) THEN
      RAISE EXCEPTION 'Existing encryption identity cannot be replaced';
    END IF;
  ELSIF transition_name = 'migrate' THEN
    IF NEW.encryption_salt IS DISTINCT FROM OLD.encryption_salt
       OR deletion_state_changed THEN
      RAISE EXCEPTION 'Encryption migration cannot replace identity ownership';
    END IF;
  ELSE
    IF NEW.encryption_salt IS DISTINCT FROM OLD.encryption_salt
       AND COALESCE(OLD.is_deleted, FALSE) = FALSE
       AND (
         OLD.encryption_salt IS NULL
         OR pg_catalog.btrim(OLD.encryption_salt) = ''
       ) THEN
      SELECT config.legacy_profile_initialization_enabled
      INTO legacy_initialization_enabled
      FROM public.sync_encryption_rollout_config AS config
      WHERE config.singleton = TRUE;

      IF COALESCE(legacy_initialization_enabled, FALSE) = FALSE THEN
        RAISE EXCEPTION 'Legacy encryption initialization is disabled';
      END IF;
    END IF;
    IF NEW.encryption_salt IS DISTINCT FROM OLD.encryption_salt
       AND NOT (
         COALESCE(OLD.is_deleted, FALSE) = FALSE
         AND (
           OLD.encryption_salt IS NULL
           OR pg_catalog.btrim(OLD.encryption_salt) = ''
         )
       ) THEN
      RAISE EXCEPTION 'Existing encryption identity cannot be replaced';
    END IF;

    IF verifier_changed
       AND NOT (
         NULLIF(pg_catalog.btrim(OLD.verifier_ciphertext), '') IS NULL
         AND NULLIF(pg_catalog.btrim(OLD.verifier_nonce), '') IS NULL
       ) THEN
      RAISE EXCEPTION 'Existing encryption identity cannot be replaced';
    END IF;
  END IF;

  IF NEW.encryption_salt IS NULL
     OR pg_catalog.btrim(NEW.encryption_salt) = ''
     OR NEW.encryption_salt = 'DELETED'
     OR pg_catalog.length(NEW.encryption_salt) > 128
     OR COALESCE(NEW.is_deleted, FALSE) = TRUE THEN
    RAISE EXCEPTION 'Invalid encryption salt';
  END IF;

  BEGIN
    decoded_salt := pg_catalog.decode(NEW.encryption_salt, 'base64');
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Invalid encryption salt';
  END;

  IF pg_catalog.octet_length(decoded_salt) NOT IN (16, 32) THEN
    RAISE EXCEPTION 'Invalid encryption salt';
  END IF;

  IF transition_name = 'initialize' OR verifier_changed THEN
    IF NEW.verifier_ciphertext IS NULL
       OR pg_catalog.btrim(NEW.verifier_ciphertext) = ''
       OR pg_catalog.length(NEW.verifier_ciphertext) > 8192
       OR NEW.verifier_nonce IS NULL
       OR pg_catalog.btrim(NEW.verifier_nonce) = ''
       OR pg_catalog.length(NEW.verifier_nonce) > 1024 THEN
      RAISE EXCEPTION 'Invalid passphrase verifier';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.evaluate_failure_alerts(p_now timestamptz DEFAULT now())
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE c public.failure_alert_config; m jsonb; snapshot jsonb; incident public.failure_incidents;
  opened_keys jsonb := '[]'; recovered_keys jsonb := '[]'; open_id bigint; recovery_id bigint;
  proxy_totals jsonb; proxy_metric jsonb; proxy_failures numeric;
  breach boolean; local_day date; evaluated jsonb := '[]'; deadline timestamptz := clock_timestamp()+interval '4 seconds';
BEGIN
  -- Serialize cron/replays and daily digest generation in the same transaction.
  SELECT * INTO c FROM public.failure_alert_config WHERE singleton FOR UPDATE;
  snapshot := public.failure_snapshot(p_now);
  -- Admission is an operation boundary, not a reason boundary. Calculate once
  -- from all buckets, before the diagnostic reason ranking/limit can omit any.
  -- Unknown outcomes retain their own numerator and timedOut incident keys.
  SELECT coalesce(jsonb_object_agg(operation||':'||traffic_class,
    jsonb_build_object('failure',failures,'unknown',unknowns,
      'successes',successes,'sample',sample)), '{}'::jsonb)
  INTO proxy_totals
  FROM (
    SELECT operation,traffic_class,
      coalesce(sum(n) FILTER(WHERE outcome='failure'),0) AS failures,
      coalesce(sum(n) FILTER(WHERE outcome='unknown'),0) AS unknowns,
      coalesce(sum(n) FILTER(WHERE outcome='success'),0) AS successes,
      coalesce(sum(n) FILTER(WHERE outcome IN ('success','failure','unknown')),0) AS sample
    FROM public.failure_proxy_buckets
    WHERE bucket_start>=p_now-interval '15 minutes' AND bucket_start<p_now
    GROUP BY operation,traffic_class
  ) totals;
  FOR m IN SELECT value FROM jsonb_array_elements(snapshot) LOOP
    EXIT WHEN clock_timestamp()>deadline;
    evaluated := evaluated || jsonb_build_array(m);
    INSERT INTO public.failure_keys(source,event,error_code,first_seen,last_seen)
      VALUES(m->>'source',m->>'event',m->>'error_code',(m->>'first_seen')::timestamptz,p_now)
      ON CONFLICT(source,event,error_code) DO UPDATE SET last_seen=excluded.last_seen;
    IF m->>'source'='client' THEN
      breach := (m->>'devices_hour')::int >= c.devices_hour OR
        ((m->>'devices_hour')::int >= c.devices_relative AND
          ((m->>'baseline_hour')::numeric = 0 OR
           (m->>'rows_hour')::numeric >= c.baseline_multiple * (m->>'baseline_hour')::numeric));
    ELSE
      proxy_metric := proxy_totals -> (split_part(m->>'event','.',2)||':'||(m->>'traffic_class'));
      proxy_failures := coalesce((proxy_metric ->> CASE
        WHEN m->>'event' LIKE '%.timedOut' THEN 'unknown' ELSE 'failure' END)::numeric,0);
      -- Preserve reason-level metrics/keys for diagnosis and existing clients.
      -- A historical reason alone must not open a fresh incident today.
      breach := (m->>'failures')::bigint > 0 AND (
        (proxy_failures >= c.proxy_zero_success AND (proxy_metric->>'successes')::numeric=0) OR
        ((proxy_metric->>'sample')::numeric >= c.proxy_min_sample AND
          proxy_failures / greatest(1,(proxy_metric->>'sample')::numeric) >= c.proxy_failure_ratio));
    END IF;
    SELECT * INTO incident FROM public.failure_incidents
      WHERE source=m->>'source' AND event=m->>'event' AND error_code=m->>'error_code' AND recovered_at IS NULL;
    IF breach THEN
      IF incident.id IS NOT NULL THEN
        UPDATE public.failure_incidents SET last_breach_at=p_now, metrics=m WHERE id=incident.id;
      ELSIF NOT EXISTS (SELECT 1 FROM public.failure_incidents WHERE source=m->>'source' AND event=m->>'event'
          AND error_code=m->>'error_code' AND cooldown_until>p_now) THEN
        INSERT INTO public.failure_incidents(source,event,error_code,opened_at,last_breach_at,metrics)
          VALUES(m->>'source',m->>'event',m->>'error_code',p_now,p_now,m) RETURNING * INTO incident;
        open_id := coalesce(open_id,incident.id);
        opened_keys := opened_keys || jsonb_build_array(m);
      END IF;
    ELSIF incident.id IS NOT NULL THEN
      UPDATE public.failure_incidents SET metrics=m WHERE id=incident.id;
    END IF;
  END LOOP;
  -- Client recovery means observed failures subsided. Proxy recovery additionally
  -- requires recent success, so idle traffic cannot announce service recovery.
  FOR incident IN SELECT * FROM public.failure_incidents WHERE recovered_at IS NULL
    AND last_breach_at <= p_now - make_interval(mins=>c.recovery_minutes)
    AND (EXISTS(SELECT 1 FROM jsonb_array_elements(evaluated) checked_metric WHERE checked_metric->>'source'=source
      AND checked_metric->>'event'=event AND checked_metric->>'error_code'=error_code) OR
      (source='client' AND NOT EXISTS(SELECT 1 FROM public.failure_client_events e
        WHERE e.event=public.failure_incidents.event AND e.error_code=public.failure_incidents.error_code
        AND e.created_at>=p_now-interval '1 hour' AND e.created_at<p_now)) OR
      (source='proxy' AND NOT EXISTS(SELECT 1 FROM public.failure_proxy_buckets b
        WHERE public.failure_incidents.event IN ('proxy.'||b.operation||'.failed','proxy.'||b.operation||'.timedOut')
        AND b.outcome IN ('failure','unknown') AND b.bucket_start>=p_now-interval '15 minutes' AND b.bucket_start<p_now)))
    AND (source='client' OR metrics->>'traffic_class'='pre_admission' OR EXISTS(SELECT 1 FROM public.failure_proxy_buckets b
      WHERE public.failure_incidents.event IN ('proxy.'||b.operation||'.failed','proxy.'||b.operation||'.timedOut')
      AND b.outcome='success' AND b.bucket_start >= p_now-interval '15 minutes' AND b.bucket_start<p_now))
    ORDER BY last_breach_at LIMIT 100 LOOP
    EXIT WHEN clock_timestamp()>deadline;
    UPDATE public.failure_incidents SET recovered_at=p_now,
      cooldown_until=p_now+make_interval(mins=>c.cooldown_minutes) WHERE id=incident.id;
    recovery_id := coalesce(recovery_id,incident.id);
    recovered_keys := recovered_keys || jsonb_build_array(incident.metrics);
  END LOOP;
  IF open_id IS NOT NULL THEN
    INSERT INTO public.failure_alert_outbox(dedupe_key,kind,payload) VALUES('open:'||open_id,'opened',
      jsonb_build_object('keys',opened_keys,
        'alert_count',jsonb_array_length(opened_keys)));
  END IF;
  IF recovery_id IS NOT NULL THEN
    INSERT INTO public.failure_alert_outbox(dedupe_key,kind,payload) VALUES('recovery:'||recovery_id,'recovered',
      jsonb_build_object('keys',recovered_keys,
        'alert_count',jsonb_array_length(recovered_keys)));
  END IF;
  local_day := (p_now AT TIME ZONE 'Europe/Zagreb')::date;
  -- UTC cron runs through both DST seasons. Catch up after a missed 08:00 tick.
  IF (p_now AT TIME ZONE 'Europe/Zagreb')::time >= time '08:00' THEN
    INSERT INTO public.failure_alert_outbox(dedupe_key,kind,payload)
    VALUES('digest:'||local_day,'digest',jsonb_build_object('keys',
      (SELECT coalesce(jsonb_agg(value),'[]') FROM (SELECT value FROM jsonb_array_elements(snapshot)
       WHERE (value->>'rows_day')::bigint>0 LIMIT 10) top),
      'legacy_uncoded',public.failure_legacy_summary(p_now),
      'open_incidents',(SELECT coalesce(jsonb_agg(metrics ORDER BY opened_at),'[]') FROM
        (SELECT metrics,opened_at FROM public.failure_incidents WHERE recovered_at IS NULL ORDER BY opened_at LIMIT 50) i),
      'open_incident_count',(SELECT count(*) FROM public.failure_incidents WHERE recovered_at IS NULL),
      'unknown_delivery_count',(SELECT count(*) FROM public.failure_alert_outbox WHERE delivery='unknown' OR
        (delivery='sending' AND attempted_at < p_now-interval '15 minutes'))))
    ON CONFLICT(dedupe_key) DO NOTHING;
  END IF;
  UPDATE public.failure_alert_config SET last_evaluated_at=p_now WHERE singleton;
  DELETE FROM public.failure_proxy_buckets WHERE ctid IN (SELECT ctid FROM public.failure_proxy_buckets
    WHERE bucket_start<p_now-interval '30 days' LIMIT 1000);
  DELETE FROM public.failure_incidents WHERE id IN (SELECT id FROM public.failure_incidents
    WHERE last_breach_at<p_now-interval '30 days' LIMIT 1000);
  DELETE FROM public.failure_keys k WHERE ctid IN (SELECT ctid FROM public.failure_keys
    WHERE last_seen<p_now-interval '30 days' LIMIT 1000)
    AND NOT EXISTS(SELECT 1 FROM public.failure_incidents i WHERE i.source=k.source AND i.event=k.event AND i.error_code=k.error_code);
  DELETE FROM public.failure_alert_outbox WHERE id IN (SELECT id FROM public.failure_alert_outbox
    WHERE created_at<p_now-interval '90 days' AND delivery IN ('sent','unknown','coalesced') LIMIT 1000);
END;
$$;

CREATE OR REPLACE FUNCTION public.check_app_logs_error_rate_anomaly()
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  -- A version needs this many active devices before its rate means anything;
  -- below it, one unlucky device dominates the ratio.
  min_active_devices CONSTANT INTEGER := 25;
  min_error_events CONSTANT INTEGER := 10;
  min_error_devices CONSTANT INTEGER := 3;
  error_devices BIGINT;
  -- Trip when the newest version is this many times worse than the median of
  -- the versions it is replacing, and is above an absolute floor. Both
  -- conditions are required: a jump from 0.2 to 1.0 errors per 1,000 devices
  -- is a 5x change and still nothing.
  ratio_threshold CONSTANT NUMERIC := 3.0;
  absolute_floor CONSTANT NUMERIC := 50.0;
  newest RECORD;
  baseline NUMERIC;
  tripped BOOLEAN := FALSE;
  verdict JSONB;
  ingest JSONB;
  comparable_versions TEXT[];
  invalid_versions BIGINT;
BEGIN
  -- Anonymous versions are untrusted. CASE guards the numeric conversion;
  -- NUMERIC holds every digit of the bounded input without INT overflow.
  -- Keep numeric-prefix ordering and +build/-prerelease client formats,
  -- but reject malformed suffixes as well as malformed/overflowing numbers.
  WITH parsed AS MATERIALIZED (
    SELECT app_version,
      CASE WHEN pg_catalog.length(app_version) BETWEEN 1 AND 64
        AND app_version ~ '^[0-9]+(\.[0-9]+)*(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?(\+[0-9]+)?$'
      THEN pg_catalog.string_to_array(
        pg_catalog.regexp_replace(app_version, '[^0-9.].*$', ''), '.'
      )::NUMERIC[] END AS parts
    FROM public.app_logs_error_rate_by_version
    WHERE active_devices >= min_active_devices
  ), classified AS (
    SELECT app_version, parts, COALESCE(
      0 <= ALL(parts) AND 2147483647 >= ALL(parts), FALSE
    ) AS valid
    FROM parsed
  )
  SELECT pg_catalog.array_agg(app_version ORDER BY parts DESC, app_version DESC)
      FILTER (WHERE valid),
    pg_catalog.count(*) FILTER (WHERE NOT valid)
  INTO comparable_versions, invalid_versions
  FROM classified;

  SELECT app_version, error_count, active_devices, errors_per_1000_active_devices
  INTO newest
  FROM public.app_logs_error_rate_by_version
  WHERE app_version = comparable_versions[1]
  LIMIT 1;

  IF newest IS NULL THEN
    verdict := pg_catalog.jsonb_build_object(
      'state', 'insufficient_data',
      'checked_at', pg_catalog.statement_timestamp()
    );
  ELSE
    SELECT pg_catalog.percentile_cont(0.5) WITHIN GROUP (
             ORDER BY errors_per_1000_active_devices
           )
    INTO baseline
    FROM public.app_logs_error_rate_by_version
    WHERE active_devices >= min_active_devices
      AND app_version <> newest.app_version
      AND app_version = ANY(comparable_versions);

    -- Match the view's population and rolling window exactly. Repeated
    -- failures from one installation are not evidence of a bad release.
    SELECT pg_catalog.count(DISTINCT device_id)
    INTO error_devices
    FROM public.app_logs
    WHERE app_version = newest.app_version
      AND created_at >= pg_catalog.statement_timestamp() - INTERVAL '30 days'
      AND device_id IS NOT NULL
      AND device_id <> ''
      AND level IN ('error', 'fatal');

    tripped := newest.error_count >= min_error_events
      AND error_devices >= min_error_devices
      AND baseline IS NOT NULL
      AND newest.errors_per_1000_active_devices >= absolute_floor
      -- A zero baseline has no ratio; retain the absolute and sample floors.
      AND (baseline = 0 OR newest.errors_per_1000_active_devices >= baseline * ratio_threshold);

    verdict := pg_catalog.jsonb_build_object(
      'state', CASE WHEN tripped THEN 'anomalous' ELSE 'ok' END,
      'app_version', newest.app_version,
      'errors_per_1000_active_devices', newest.errors_per_1000_active_devices,
      'baseline_median', baseline,
      'active_devices', newest.active_devices,
      'error_count', newest.error_count,
      'error_devices', error_devices,
      'checked_at', pg_catalog.statement_timestamp()
    );
  END IF;

  -- Report counts, never the rejected caller-supplied version strings.
  verdict := verdict || pg_catalog.jsonb_build_object(
    'invalid_version_count', invalid_versions
  );
  IF invalid_versions > 0 THEN
    RAISE LOG 'storage.error_rate_versions.degraded invalid_version_count=%',
      invalid_versions;
  END IF;

  INSERT INTO public.telemetry_runtime_state(key, value, updated_at)
  VALUES ('error_rate_anomaly', verdict, pg_catalog.statement_timestamp())
  ON CONFLICT (key) DO UPDATE
    SET value = EXCLUDED.value, updated_at = EXCLUDED.updated_at;

  -- Push edge. The ingest endpoint and its public client key live in
  -- telemetry_runtime_state under 'sentry_ingest', not in this file: a Sentry
  -- DSN is a public client-side key, but a key-shaped literal in a migration
  -- trips the repository's secret scanner, and keeping it in configuration
  -- makes rotation a one-row UPDATE instead of a migration. When the row is
  -- absent the check still records its verdict and simply does not push.
  --
  -- Raising the anomaly as a Sentry event means the alert rules that already
  -- page on production issues carry it, so this check needs no notification
  -- channel of its own. net.http_post is asynchronous: a delivery failure
  -- lands in net._http_response and can never fail the cron job or hold a
  -- transaction open.
  IF tripped THEN
    SELECT value INTO ingest
    FROM public.telemetry_runtime_state
    WHERE key = 'sentry_ingest';

    IF ingest IS NOT NULL
        AND ingest ? 'store_url'
        AND ingest ? 'client_key' THEN
      PERFORM net.http_post(
        url := ingest ->> 'store_url',
        headers := pg_catalog.jsonb_build_object(
          'Content-Type', 'application/json',
          'X-Sentry-Auth',
          'Sentry sentry_version=7, sentry_client=supabase-pg-cron/1.0, '
          || 'sentry_key=' || (ingest ->> 'client_key')
        ),
        body := pg_catalog.jsonb_build_object(
          'platform', 'other',
          'level', 'error',
          'environment', 'production',
          'logger', 'supabase.telemetry',
          'message', 'storage.error_rate_anomaly.degraded',
          'fingerprint', pg_catalog.jsonb_build_array(
            'storage.error_rate_anomaly.degraded',
            verdict ->> 'app_version'
          ),
          'tags', pg_catalog.jsonb_build_object(
            'source', 'supabase_anomaly',
            'app_version', verdict ->> 'app_version'
          ),
          'extra', verdict
        ),
        timeout_milliseconds := 3000
      );
    END IF;
  END IF;

  RETURN verdict;
END;
$$;

COMMENT ON FUNCTION public.check_app_logs_error_rate_anomaly() IS
  'Compares valid sampled release versions: 25 active devices, 10 error/fatal '
  'events from at least 3 devices and 50 errors per 1,000 devices. Requires '
  '3x the median baseline unless that baseline is zero. Malformed versions '
  'stay in log views but cannot participate in release selection/baselines. '
  'Accepts bounded numeric versions with optional prerelease/numeric build; '
  'reports invalid sampled version counts without logging their values. '
  'Writes its verdict to telemetry_runtime_state under error_rate_anomaly.';

COMMIT;
