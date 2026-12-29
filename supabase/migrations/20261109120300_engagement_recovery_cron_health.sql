-- SPDX-License-Identifier: MIT
-- Recovery never bypasses completion proof. Rollback-safe attempt clock prevents
-- refusing requests from repeatedly attempting the same bounded maintenance.
BEGIN;
SET LOCAL lock_timeout = '5s';
CREATE SEQUENCE IF NOT EXISTS public.engagement_retention_attempt_epoch
  AS bigint MINVALUE 0 START WITH 0;
REVOKE ALL ON SEQUENCE public.engagement_retention_attempt_epoch FROM PUBLIC, anon, authenticated, service_role;
CREATE OR REPLACE FUNCTION public.admit_engagement_allocation()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
SET lock_timeout = '100ms'
AS $$
DECLARE
  attempt_epoch bigint;
  last_attempt bigint;
  recovery_pass integer;
  server_day CONSTANT DATE :=
    (pg_catalog.statement_timestamp() AT TIME ZONE 'UTC')::DATE;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.telemetry_runtime_state
    WHERE key = 'engagement_retention'
      AND value -> 'complete' = 'true'::JSONB
      AND updated_at >= pg_catalog.clock_timestamp() - INTERVAL '30 minutes'
      AND updated_at <= pg_catalog.clock_timestamp()
  ) THEN
    IF pg_catalog.pg_try_advisory_xact_lock(
      pg_catalog.hashtextextended('unboundchat-engagement-allocations-v1', 0)
    ) THEN
      attempt_epoch := floor(extract(epoch FROM pg_catalog.clock_timestamp()))::bigint;
      SELECT last_value INTO last_attempt FROM public.engagement_retention_attempt_epoch;
      IF attempt_epoch >= last_attempt + 300 THEN
        -- Sequence state survives a PT503 rollback. A table timestamp cannot.
        -- The same advisory lock protects both this test and setval.
        PERFORM pg_catalog.setval('public.engagement_retention_attempt_epoch', attempt_epoch, true);
        BEGIN
          -- Reentrant transaction lock and command visibility make repeated
          -- passes safe: each sees the preceding deletes and completion proof.
          -- Fixed ceiling: 5 passes, <=50,000 deletes per table. Local PG16 on
          -- Xeon 4210R: 1.18-1.31s in five trials with 50,001 expired + 20,000
          -- live rows per table, populated metadata and per-row deletion probes.
          -- This bounds work, not wall time on arbitrary hosts. Never rely on
          -- an inner statement_timeout to stop a running statement.
          -- Above this ceiling PT503 rolls back cleanup as before; the scheduled
          -- engagement-retention job alert below tells the owner to restore cron.
          FOR recovery_pass IN 1..5 LOOP
            PERFORM public.retain_engagement_metrics();
            EXIT WHEN EXISTS (
              SELECT 1 FROM public.telemetry_runtime_state
              WHERE key = 'engagement_retention'
                AND value -> 'complete' = 'true'::JSONB
            );
          END LOOP;
        EXCEPTION WHEN query_canceled OR OTHERS THEN
          RAISE LOG 'engagement.retention.recovery_failed';
        END;
      END IF;
    END IF;
    IF NOT EXISTS (
    SELECT 1 FROM public.telemetry_runtime_state
    WHERE key = 'engagement_retention'
      AND value -> 'complete' = 'true'::JSONB
      AND updated_at >= pg_catalog.clock_timestamp() - INTERVAL '30 minutes'
      AND updated_at <= pg_catalog.clock_timestamp()
  ) THEN
      RAISE EXCEPTION USING ERRCODE = 'PT503', MESSAGE = 'engagement_retention_overdue';
    END IF;
  END IF;

  INSERT INTO public.telemetry_ingest_counters(scope, day, count)
  VALUES ('engagement_allocations', server_day, 1)
  ON CONFLICT (scope, day) DO UPDATE
    SET count = public.telemetry_ingest_counters.count + 1
    WHERE public.telemetry_ingest_counters.count < 20000;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'PT429',
      MESSAGE = 'engagement_allocation_capacity';
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.admit_engagement_allocation()
  FROM PUBLIC, anon, authenticated, service_role;


-- Required expectations are independent of cron.job presence. Dormant Cloud
-- maintenance and optional contact retention are enabled only when installed.
-- Allowances exceed periods plus runtime: 1m/10m, 5m/15m, 15m/20m,
-- hourly/2h, daily/48h. Engagement leaves 10m before the admission cutoff.
CREATE TABLE IF NOT EXISTS public.scheduled_job_expectations (
  jobname text PRIMARY KEY, allowance interval NOT NULL,
  installed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  enabled boolean NOT NULL DEFAULT true
);
ALTER TABLE public.scheduled_job_expectations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.scheduled_job_expectations FROM PUBLIC, anon, authenticated, service_role;
INSERT INTO public.scheduled_job_expectations(jobname,allowance) VALUES
 ('unboundchat-engagement-retention-v1','20 minutes'),
 ('unboundchat-app-logs-retention-v1','48 hours'),
 ('unboundchat-sync-notification-expiry-v1','2 hours'),
 ('unboundchat-free-tier-reservation-reaper-v1','15 minutes'),
 ('unboundchat-error-rate-anomaly-v1','2 hours'),
 ('unboundchat-sync-blob-cleanup-v1','10 minutes'),
 ('unboundchat-ai-report-content-purge-v1','48 hours'),
 ('unboundchat-failure-alerts-v1','20 minutes'),
 ('unboundchat-account-deletion-v1','15 minutes')
ON CONFLICT(jobname) DO NOTHING;
INSERT INTO public.scheduled_job_expectations(jobname,allowance,enabled)
VALUES ('cloud-account-maintenance','10 minutes',
 EXISTS(SELECT 1 FROM cron.job WHERE jobname='cloud-account-maintenance')),
 ('unboundchat-developer-contact-retention-v1','2 hours',
 EXISTS(SELECT 1 FROM cron.job WHERE jobname='unboundchat-developer-contact-retention-v1'))
ON CONFLICT(jobname) DO NOTHING;

-- Source-specific tokens share the existing alert registry.
INSERT INTO public.failure_registry(kind,token) VALUES
 ('code','scheduled_job_missing'),('code','scheduled_job_inactive'),
 ('code','scheduled_job_failed'),('code','scheduled_job_late')
ON CONFLICT(kind,token) DO NOTHING;
INSERT INTO public.failure_registry(kind,token)
SELECT 'event','scheduled.'||replace(jobname,'-','_')||'.failed'
FROM public.scheduled_job_expectations ON CONFLICT(kind,token) DO NOTHING;

CREATE OR REPLACE FUNCTION public.scheduled_job_failure_metrics(p_now timestamptz)
RETURNS SETOF jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
WITH health AS (
 SELECT e.jobname,e.installed_at,
 CASE WHEN j.jobid IS NULL THEN 'scheduled_job_missing'
      WHEN NOT j.active THEN 'scheduled_job_inactive'
      WHEN last_run.status='failed' THEN 'scheduled_job_failed'
      WHEN (success.end_time IS NULL AND p_now>=e.installed_at+e.allowance)
        OR success.end_time < p_now-e.allowance
        THEN 'scheduled_job_late'
      WHEN e.jobname='unboundchat-engagement-retention-v1' AND NOT EXISTS (
        SELECT 1 FROM public.telemetry_runtime_state s WHERE s.key='engagement_retention'
        AND s.value->'complete'='true'::jsonb AND s.updated_at >= p_now-e.allowance
        AND s.updated_at <= p_now) THEN 'scheduled_job_late'
 END AS code
 FROM public.scheduled_job_expectations e LEFT JOIN cron.job j USING(jobname)
 LEFT JOIN LATERAL (SELECT r.status FROM cron.job_run_details r
   WHERE r.jobid=j.jobid AND r.start_time<=p_now ORDER BY r.runid DESC LIMIT 1) last_run ON true
 LEFT JOIN LATERAL (SELECT r.end_time FROM cron.job_run_details r
   WHERE r.jobid=j.jobid AND r.status='succeeded' AND r.end_time<=p_now
   ORDER BY r.end_time DESC LIMIT 1) success ON true
 WHERE e.enabled AND p_now>=e.installed_at+interval '5 minutes'
)
SELECT jsonb_build_object('source','scheduled_job',
 'event','scheduled.'||replace(jobname,'-','_')||'.failed',
 'error_code',coalesce(code,'scheduled_job_late'),
 'rows_hour',CASE WHEN code IS NULL THEN 0 ELSE 1 END,'rows_day',CASE WHEN code IS NULL THEN 0 ELSE 1 END,
 'devices_hour',0,'devices_day',0,'previous_rows',0,'baseline_hour',0,
 'first_seen',installed_at,'versions',jsonb_build_array(),'platforms',jsonb_build_array())
FROM health;
$$;
REVOKE ALL ON FUNCTION public.scheduled_job_failure_metrics(timestamptz) FROM PUBLIC, anon, authenticated, service_role;
CREATE OR REPLACE FUNCTION public.configure_developer_contact_retention(p_enabled boolean)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
  IF p_enabled IS NULL THEN
    RAISE EXCEPTION 'invalid_contact_retention_configuration' USING ERRCODE='22023';
  END IF;
  IF p_enabled THEN
    PERFORM cron.schedule('unboundchat-developer-contact-retention-v1',
      '0 * * * *','SELECT public.purge_developer_contact_content(500);');
  ELSIF EXISTS(SELECT 1 FROM cron.job
      WHERE jobname='unboundchat-developer-contact-retention-v1') THEN
    PERFORM cron.unschedule('unboundchat-developer-contact-retention-v1');
  END IF;
  UPDATE public.scheduled_job_expectations SET enabled=p_enabled,
    installed_at=CASE WHEN p_enabled AND NOT enabled THEN clock_timestamp() ELSE installed_at END
    WHERE jobname='unboundchat-developer-contact-retention-v1';
  RETURN p_enabled;
END $$;
CREATE OR REPLACE FUNCTION public.failure_snapshot(p_now timestamptz)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
WITH grouped AS (
  SELECT event,error_code,
    count(*) FILTER(WHERE created_at >= p_now - interval '1 hour') AS rows_hour,
    count(DISTINCT device_id) FILTER(WHERE created_at >= p_now - interval '1 hour') AS devices_hour,
    count(*) FILTER(WHERE created_at >= p_now - interval '24 hours') AS rows_day,
    count(DISTINCT device_id) FILTER(WHERE created_at >= p_now - interval '24 hours') AS devices_day,
    count(*) FILTER(WHERE created_at < p_now - interval '1 hour' AND created_at >= p_now - interval '169 hours') / 168.0 AS baseline_hour,
    count(*) FILTER(WHERE created_at < p_now - interval '24 hours' AND created_at >= p_now - interval '48 hours') AS previous_rows,
    min(created_at) AS first_seen,
    array_remove(array_agg(DISTINCT version) FILTER(WHERE created_at >= p_now - interval '24 hours'),NULL) AS versions,
    array_remove(array_agg(DISTINCT platform) FILTER(WHERE created_at >= p_now - interval '24 hours'),NULL) AS platforms
  FROM public.failure_client_events
  WHERE event <> 'legacy_uncoded' AND created_at >= p_now - interval '8 days' AND created_at < p_now
  GROUP BY event,error_code
), proxy AS (
  -- Timeouts also need owner awareness, but retain their distinct timedOut key
  -- and unknown outcome; they never become confirmed failure counter rows.
  SELECT b.operation, b.reason, b.status_class, b.outcome, b.traffic_class,
    sum(b.n) FILTER(WHERE b.outcome IN ('failure','unknown') AND b.bucket_start >= p_now - interval '15 minutes') AS failures,
    sum(b.n) FILTER(WHERE b.outcome IN ('failure','unknown') AND b.bucket_start >= p_now - interval '1 hour') AS rows_hour,
    sum(b.n) FILTER(WHERE b.outcome IN ('failure','unknown') AND b.bucket_start >= p_now - interval '24 hours') AS rows_day,
    sum(b.n) FILTER(WHERE b.outcome IN ('failure','unknown') AND b.bucket_start < p_now - interval '24 hours') AS previous_rows,
    min(b.bucket_start) FILTER(WHERE b.outcome IN ('failure','unknown')) AS first_seen
  FROM public.failure_proxy_buckets b
  WHERE b.bucket_start >= p_now - interval '48 hours' AND b.bucket_start < p_now
  GROUP BY b.operation,b.reason,b.status_class,b.outcome,b.traffic_class
), totals AS (
  SELECT operation, traffic_class, coalesce(sum(n) FILTER(WHERE outcome='success'),0) AS successes,
    coalesce(sum(n) FILTER(WHERE outcome IN ('success','failure','unknown')),0) AS sample,
    coalesce(sum(n) FILTER(WHERE outcome='failure'),0) AS failures,
    coalesce(sum(n) FILTER(WHERE outcome='unknown'),0) AS unknowns
  FROM public.failure_proxy_buckets WHERE bucket_start >= p_now - interval '15 minutes' AND bucket_start < p_now
  GROUP BY operation,traffic_class
), rows AS (
  SELECT jsonb_build_object('source','client','event',g.event,'error_code',g.error_code,
    'rows_hour',g.rows_hour,'devices_hour',g.devices_hour,'rows_day',g.rows_day,'devices_day',g.devices_day,
    'baseline_hour',g.baseline_hour,'previous_rows',g.previous_rows,
    'first_seen',coalesce(k.first_seen,g.first_seen),'versions',coalesce(g.versions[1:20],ARRAY[]::text[]),'platforms',coalesce(g.platforms,ARRAY[]::text[])) AS metric, NULL::jsonb AS proxy_totals
  FROM grouped g LEFT JOIN public.failure_keys k ON k.source='client' AND k.event=g.event AND k.error_code=g.error_code
  UNION ALL
  SELECT jsonb_build_object('source','proxy','event','proxy.'||p.operation||CASE WHEN p.outcome='unknown' THEN '.timedOut' ELSE '.failed' END,
    'error_code',p.reason||'_'||p.status_class||'xx','rows_hour',coalesce(p.rows_hour,0),
    'devices_hour',0,'rows_day',coalesce(p.rows_day,0),'devices_day',0,
    'traffic_class',p.traffic_class,'failures',coalesce(p.failures,0),'successes',coalesce(t.successes,0),'sample',coalesce(t.sample,0),
    'baseline_hour',0,'previous_rows',coalesce(p.previous_rows,0),'first_seen',coalesce(k.first_seen,p.first_seen),
    'versions',jsonb_build_array(),'platforms',jsonb_build_array()),
    jsonb_build_object('failure',t.failures,'unknown',t.unknowns) AS proxy_totals
  FROM proxy p LEFT JOIN totals t USING(operation,traffic_class)
  LEFT JOIN public.failure_keys k ON k.source='proxy' AND k.event='proxy.'||p.operation||CASE WHEN p.outcome='unknown' THEN '.timedOut' ELSE '.failed' END AND k.error_code=p.reason||'_'||p.status_class||'xx'
  WHERE coalesce(p.rows_day,0)>0
), ranked AS (
  -- Match the live evaluator's operation-level health rules before max_keys.
  -- Unknowns rank by their own numerator, never by confirmed failures.
  SELECT metric, CASE WHEN metric->>'source'='client' THEN
    (metric->>'devices_hour')::bigint >= c.devices_hour
    OR ((metric->>'devices_hour')::bigint >= c.devices_relative
      AND ((metric->>'baseline_hour')::numeric=0 OR (metric->>'rows_hour')::numeric >=
        c.baseline_multiple*(metric->>'baseline_hour')::numeric))
  ELSE (metric->>'failures')::bigint>0 AND (
    (coalesce((proxy_totals->>CASE WHEN metric->>'event' LIKE '%.timedOut' THEN 'unknown' ELSE 'failure' END)::numeric,0) >=
      c.proxy_zero_success AND (metric->>'successes')::numeric=0)
    OR ((metric->>'sample')::numeric >= c.proxy_min_sample
      AND coalesce((proxy_totals->>CASE WHEN metric->>'event' LIKE '%.timedOut' THEN 'unknown' ELSE 'failure' END)::numeric,0)/greatest(1,(metric->>'sample')::numeric) >=
        c.proxy_failure_ratio)) END AS current_breach
  FROM rows CROSS JOIN public.failure_alert_config c WHERE c.singleton
)
-- Preserve every previously selected client/proxy row and its relative order.
-- Operational metrics are additive; they never consume the legacy max_keys.
SELECT coalesce((SELECT jsonb_agg(metric ORDER BY metric->>'event')
  FROM public.scheduled_job_failure_metrics(p_now) metric), '[]'::jsonb) ||
  coalesce(jsonb_agg(metric ORDER BY current_breach DESC, (metric->>'source'='proxy' AND coalesce(metric->>'traffic_class','admitted')='admitted') DESC,
  (metric->>'devices_hour')::bigint DESC,(metric->>'rows_day')::bigint DESC,metric->>'event',metric->>'error_code'),'[]'::jsonb)
FROM (SELECT metric,current_breach FROM ranked ORDER BY current_breach DESC, (metric->>'source'='proxy' AND coalesce(metric->>'traffic_class','admitted')='admitted') DESC,
  (metric->>'devices_hour')::bigint DESC,(metric->>'rows_day')::bigint DESC,metric->>'event',metric->>'error_code'
  LIMIT (SELECT max_keys FROM public.failure_alert_config WHERE singleton)) bounded_keys;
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
    IF m->>'source'='scheduled_job' THEN
      breach := (m->>'rows_hour')::int>0;
    ELSIF m->>'source'='client' THEN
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
      (source='scheduled_job' AND NOT EXISTS(SELECT 1 FROM jsonb_array_elements(snapshot) s
        WHERE s->>'source'='scheduled_job' AND s->>'event'=public.failure_incidents.event
          AND (s->>'rows_hour')::int>0)) OR
      (source='client' AND NOT EXISTS(SELECT 1 FROM public.failure_client_events e
        WHERE e.event=public.failure_incidents.event AND e.error_code=public.failure_incidents.error_code
        AND e.created_at>=p_now-interval '1 hour' AND e.created_at<p_now)) OR
      (source='proxy' AND NOT EXISTS(SELECT 1 FROM public.failure_proxy_buckets b
        WHERE public.failure_incidents.event IN ('proxy.'||b.operation||'.failed','proxy.'||b.operation||'.timedOut')
        AND b.outcome IN ('failure','unknown') AND b.bucket_start>=p_now-interval '15 minutes' AND b.bucket_start<p_now)))
    AND (source IN ('client','scheduled_job') OR metrics->>'traffic_class'='pre_admission' OR EXISTS(SELECT 1 FROM public.failure_proxy_buckets b
      WHERE public.failure_incidents.event IN ('proxy.'||b.operation||'.failed','proxy.'||b.operation||'.timedOut')
      AND b.outcome='success' AND b.bucket_start >= p_now-interval '15 minutes' AND b.bucket_start<p_now))
    ORDER BY last_breach_at LIMIT 100 LOOP
    EXIT WHEN clock_timestamp()>deadline;
    -- Scheduled health is keyed by job/event; its healthy error code can differ
    -- from the opening cause. Disabled expectations have no snapshot row.
    IF incident.source='scheduled_job' THEN
      incident.metrics := coalesce((SELECT checked_metric
        FROM jsonb_array_elements(evaluated) checked_metric
        WHERE checked_metric->>'source'='scheduled_job'
          AND checked_metric->>'event'=incident.event
          AND (checked_metric->>'rows_hour')::int=0 LIMIT 1), incident.metrics)
        || jsonb_build_object('error_code',incident.error_code,'rows_hour',0,'rows_day',0);
    END IF;
    UPDATE public.failure_incidents SET recovered_at=p_now, metrics=incident.metrics,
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

CREATE OR REPLACE FUNCTION public.claim_failure_alert()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE item public.failure_alert_outbox; c public.failure_alert_config; checked timestamptz;
  hourly bigint; daily bigint; selected_ids bigint[]; keys jsonb; total bigint; summary boolean;
BEGIN
  -- Serialize budget reservations across concurrent Workers, including unknown
  -- sends. A failed/ambiguous attempt consumes budget just like a confirmed send.
  SELECT * INTO c FROM public.failure_alert_config WHERE singleton FOR UPDATE;
  checked := coalesce(c.last_evaluated_at,c.installed_at);
  IF checked IS NULL OR checked < now()-interval '45 minutes' THEN
    INSERT INTO public.failure_alert_outbox(dedupe_key,kind,payload)
      VALUES('stale:'||coalesce(checked::text,'never'),'evaluator_stale',jsonb_build_object('keys',jsonb_build_array())) ON CONFLICT DO NOTHING;
  END IF;
  -- Relay polls independently of the database scheduler. Preserve stale-evaluator
  -- evidence above, then refresh incidents through the existing evaluator.
  PERFORM public.evaluate_failure_alerts(now());
  UPDATE public.failure_alert_outbox SET delivery='unknown', finished_at=now()
    WHERE delivery='sending' AND attempted_at<now()-interval '15 minutes';
  SELECT count(*) FILTER(WHERE attempted_at>now()-interval '1 hour'),count(*) INTO hourly,daily
    FROM public.failure_alert_outbox WHERE attempted_at>now()-interval '24 hours';
  -- Rank current impact, even if an incident grew while delivery was deferred.
  UPDATE public.failure_alert_outbox o SET payload=jsonb_set(o.payload,'{keys}',
    (SELECT coalesce(jsonb_agg(coalesce(i.metrics,k)),'[]')
      FROM jsonb_array_elements(o.payload->'keys') k LEFT JOIN public.failure_incidents i
        ON i.source=k->>'source' AND i.event=k->>'event' AND i.error_code=k->>'error_code'
        AND i.recovered_at IS NULL))
    WHERE o.delivery='pending' AND o.kind IN ('opened','summary');
  summary := hourly>=c.mail_hour-1 OR daily>=c.mail_day-1;
  SELECT o.* INTO item FROM public.failure_alert_outbox o WHERE delivery='pending'
    ORDER BY (kind='evaluator_stale') DESC,
      coalesce((SELECT max((k->>'source'='proxy' AND coalesce(k->>'traffic_class','admitted')='admitted')::int) FROM jsonb_array_elements(payload->'keys') k),0) DESC,
      coalesce((SELECT max((k->>'devices_hour')::bigint) FROM jsonb_array_elements(payload->'keys') k),0) DESC,
      created_at DESC,id DESC LIMIT 1 FOR UPDATE SKIP LOCKED;
  IF item.id IS NULL THEN RETURN NULL; END IF;
  -- One bounded message replaces a wave, keeping the highest-impact keys first.
  -- Coalesced rows retain audit evidence but never become a FIFO mail backlog.
  SELECT array_agg(id) INTO selected_ids FROM public.failure_alert_outbox
    WHERE delivery='pending' AND ((summary AND item.kind<>'digest' AND kind<>'digest') OR kind=item.kind);
  SELECT coalesce(jsonb_agg(k ORDER BY (k->>'source'='proxy' AND coalesce(k->>'traffic_class','admitted')='admitted') DESC,
    (k->>'devices_hour')::bigint DESC,(k->>'rows_hour')::bigint DESC),'[]') INTO keys
    FROM (SELECT k FROM (SELECT DISTINCT ON(k->>'source',k->>'event',k->>'error_code') k
      FROM public.failure_alert_outbox o,LATERAL jsonb_array_elements(o.payload->'keys') k WHERE o.id=ANY(selected_ids)
      ORDER BY k->>'source',k->>'event',k->>'error_code',o.created_at DESC,o.id DESC) latest
      ORDER BY (k->>'source'='proxy' AND coalesce(k->>'traffic_class','admitted')='admitted') DESC,(k->>'devices_hour')::bigint DESC,(k->>'rows_hour')::bigint DESC LIMIT c.max_keys) top;
  SELECT coalesce(sum(coalesce((payload->>'alert_count')::bigint,CASE WHEN kind='digest' THEN jsonb_array_length(payload->'keys') ELSE greatest(1,jsonb_array_length(payload->'keys')) END)),0) INTO total
    FROM public.failure_alert_outbox WHERE id=ANY(selected_ids);
  UPDATE public.failure_alert_outbox SET delivery='coalesced',finished_at=now()
    WHERE id=ANY(selected_ids) AND id<>item.id;
  item.payload := item.payload || jsonb_build_object('keys',keys,'alert_count',total);
  IF summary AND item.kind<>'digest' THEN item.kind := 'summary'; END IF;
  IF hourly>=c.mail_hour OR daily>=c.mail_day THEN
    UPDATE public.failure_alert_outbox SET kind=item.kind,payload=item.payload WHERE id=item.id;
    RETURN NULL;
  END IF;
  UPDATE public.failure_alert_outbox SET delivery='sending',attempted_at=now(),kind=item.kind,payload=item.payload
    WHERE id=item.id;
  RETURN jsonb_build_object('id',item.id,'kind',item.kind,'payload',jsonb_set(item.payload,'{keys}',
    (SELECT coalesce(jsonb_agg(value),'[]') FROM (SELECT value FROM jsonb_array_elements(keys) LIMIT 10) email_keys)));
END;
$$;

REVOKE ALL ON FUNCTION public.failure_snapshot(timestamptz), public.evaluate_failure_alerts(timestamptz),
 public.claim_failure_alert(), public.configure_developer_contact_retention(boolean) FROM PUBLIC, anon, authenticated;
NOTIFY pgrst, 'reload schema';
COMMIT;
