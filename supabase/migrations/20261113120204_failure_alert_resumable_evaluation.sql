-- SPDX-License-Identifier: MIT
-- A failure-alert pass that runs out of budget no longer reports a healthy
-- evaluator. It keeps its fixed snapshot on the config row the evaluator
-- already locks, the next call resumes it, and only a completed pass advances
-- last_evaluated_at.
BEGIN;
SET LOCAL lock_timeout = '5s';
-- At most one deferred pass. All-NULL means none is pending. The snapshot is
-- bounded by max_keys plus the scheduled-job expectations.
ALTER TABLE public.failure_alert_config
  ADD COLUMN IF NOT EXISTS pass_snapshot_at timestamptz,
  ADD COLUMN IF NOT EXISTS pass_snapshot jsonb,
  ADD COLUMN IF NOT EXISTS pass_proxy_totals jsonb,
  ADD COLUMN IF NOT EXISTS pass_next_metric integer,
  ADD COLUMN IF NOT EXISTS pass_deferred_calls integer;
ALTER TABLE public.failure_alert_config
  DROP CONSTRAINT IF EXISTS failure_alert_config_pass_shape;
ALTER TABLE public.failure_alert_config
  ADD CONSTRAINT failure_alert_config_pass_shape CHECK (CASE
    WHEN pass_snapshot_at IS NULL THEN num_nonnulls(pass_snapshot,pass_proxy_totals,
      pass_next_metric,pass_deferred_calls)=0
    WHEN num_nulls(pass_snapshot,pass_proxy_totals,pass_next_metric,pass_deferred_calls)>0 THEN false
    WHEN jsonb_typeof(pass_snapshot)<>'array' OR jsonb_typeof(pass_proxy_totals)<>'object' THEN false
    ELSE pass_next_metric BETWEEN 0 AND jsonb_array_length(pass_snapshot) AND pass_deferred_calls>0 END);

CREATE OR REPLACE FUNCTION public.evaluate_failure_alerts(p_now timestamptz DEFAULT now())
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE c public.failure_alert_config; m jsonb; snapshot jsonb; incident public.failure_incidents;
  opened_keys jsonb := '[]'; recovered_keys jsonb := '[]'; open_id bigint; recovery_id bigint;
  proxy_totals jsonb; proxy_metric jsonb; proxy_failures numeric;
  breach boolean; local_day date; deadline timestamptz := clock_timestamp()+interval '4 seconds';
  pass_at timestamptz; next_metric integer; pass_complete boolean := true;
BEGIN
  -- Serialize cron/replays and daily digest generation in the same transaction.
  -- The same row lock owns the deferred pass.
  SELECT * INTO c FROM public.failure_alert_config WHERE singleton FOR UPDATE;
  IF c.pass_snapshot_at IS NOT NULL THEN
    -- Finish the deferred pass with its own time and inputs. Recomputing could
    -- exhaust the budget at the same point forever and would mix two windows.
    pass_at := c.pass_snapshot_at;
    snapshot := c.pass_snapshot;
    proxy_totals := c.pass_proxy_totals;
    next_metric := c.pass_next_metric;
  ELSE
    pass_at := p_now;
    next_metric := 0;
    snapshot := coalesce(public.failure_snapshot(pass_at),'[]'::jsonb);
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
      WHERE bucket_start>=pass_at-interval '15 minutes' AND bucket_start<pass_at
      GROUP BY operation,traffic_class
    ) totals;
  END IF;
  FOR m IN SELECT metric.value FROM jsonb_array_elements(snapshot) WITH ORDINALITY metric(value,ord)
      WHERE metric.ord>next_metric ORDER BY metric.ord LOOP
    IF clock_timestamp()>deadline THEN pass_complete := false; EXIT; END IF;
    INSERT INTO public.failure_keys(source,event,error_code,first_seen,last_seen)
      VALUES(m->>'source',m->>'event',m->>'error_code',(m->>'first_seen')::timestamptz,pass_at)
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
        UPDATE public.failure_incidents SET last_breach_at=pass_at, metrics=m WHERE id=incident.id;
      ELSIF NOT EXISTS (SELECT 1 FROM public.failure_incidents WHERE source=m->>'source' AND event=m->>'event'
          AND error_code=m->>'error_code' AND cooldown_until>pass_at) THEN
        INSERT INTO public.failure_incidents(source,event,error_code,opened_at,last_breach_at,metrics)
          VALUES(m->>'source',m->>'event',m->>'error_code',pass_at,pass_at,m) RETURNING * INTO incident;
        open_id := coalesce(open_id,incident.id);
        opened_keys := opened_keys || jsonb_build_array(m);
      END IF;
    ELSIF incident.id IS NOT NULL THEN
      UPDATE public.failure_incidents SET metrics=m WHERE id=incident.id;
    END IF;
    next_metric := next_metric+1;
  END LOOP;
  -- Recovery checks incidents against every snapshot metric, so it starts only
  -- after the metric phase; a recovered incident leaves the resumed query.
  -- Client recovery means observed failures subsided. Proxy recovery additionally
  -- requires recent success, so idle traffic cannot announce service recovery.
  IF pass_complete THEN
    FOR incident IN SELECT * FROM public.failure_incidents WHERE recovered_at IS NULL
      AND last_breach_at <= pass_at - make_interval(mins=>c.recovery_minutes)
      AND (EXISTS(SELECT 1 FROM jsonb_array_elements(snapshot) checked_metric WHERE checked_metric->>'source'=source
        AND checked_metric->>'event'=event AND checked_metric->>'error_code'=error_code) OR
        (source='scheduled_job' AND NOT EXISTS(SELECT 1 FROM jsonb_array_elements(snapshot) s
          WHERE s->>'source'='scheduled_job' AND s->>'event'=public.failure_incidents.event
            AND (s->>'rows_hour')::int>0)) OR
        (source='client' AND NOT EXISTS(SELECT 1 FROM public.failure_client_events e
          WHERE e.event=public.failure_incidents.event AND e.error_code=public.failure_incidents.error_code
          AND e.created_at>=pass_at-interval '1 hour' AND e.created_at<pass_at)) OR
        (source='proxy' AND NOT EXISTS(SELECT 1 FROM public.failure_proxy_buckets b
          WHERE public.failure_incidents.event IN ('proxy.'||b.operation||'.failed','proxy.'||b.operation||'.timedOut')
          AND b.outcome IN ('failure','unknown') AND b.bucket_start>=pass_at-interval '15 minutes' AND b.bucket_start<pass_at)))
      AND (source IN ('client','scheduled_job') OR metrics->>'traffic_class'='pre_admission' OR EXISTS(SELECT 1 FROM public.failure_proxy_buckets b
        WHERE public.failure_incidents.event IN ('proxy.'||b.operation||'.failed','proxy.'||b.operation||'.timedOut')
        AND b.outcome='success' AND b.bucket_start >= pass_at-interval '15 minutes' AND b.bucket_start<pass_at))
      ORDER BY last_breach_at LIMIT 100 LOOP
      IF clock_timestamp()>deadline THEN pass_complete := false; EXIT; END IF;
      -- Scheduled health is keyed by job/event; its healthy error code can differ
      -- from the opening cause. Disabled expectations have no snapshot row.
      IF incident.source='scheduled_job' THEN
        incident.metrics := coalesce((SELECT checked_metric
          FROM jsonb_array_elements(snapshot) checked_metric
          WHERE checked_metric->>'source'='scheduled_job'
            AND checked_metric->>'event'=incident.event
            AND (checked_metric->>'rows_hour')::int=0 LIMIT 1), incident.metrics)
          || jsonb_build_object('error_code',incident.error_code,'rows_hour',0,'rows_day',0);
      END IF;
      UPDATE public.failure_incidents SET recovered_at=pass_at, metrics=incident.metrics,
        cooldown_until=pass_at+make_interval(mins=>c.cooldown_minutes) WHERE id=incident.id;
      recovery_id := coalesce(recovery_id,incident.id);
      recovered_keys := recovered_keys || jsonb_build_array(incident.metrics);
    END LOOP;
  END IF;
  -- Incidents found by a deferred call are announced now, not at completion.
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
  IF NOT pass_complete THEN
    -- Health stays at the last completed pass, so claim_failure_alert still
    -- reports a stale evaluator while passes cannot finish. Digest and retention
    -- wait for completion; this call is already past its budget.
    UPDATE public.failure_alert_config SET pass_snapshot_at=pass_at,
      pass_snapshot=coalesce(pass_snapshot,snapshot),
      pass_proxy_totals=coalesce(pass_proxy_totals,proxy_totals),
      pass_next_metric=next_metric,
      pass_deferred_calls=coalesce(pass_deferred_calls,0)+1
      WHERE singleton;
    RETURN;
  END IF;
  local_day := (pass_at AT TIME ZONE 'Europe/Zagreb')::date;
  -- UTC cron runs through both DST seasons. Catch up after a missed 08:00 tick.
  IF (pass_at AT TIME ZONE 'Europe/Zagreb')::time >= time '08:00' THEN
    INSERT INTO public.failure_alert_outbox(dedupe_key,kind,payload)
    VALUES('digest:'||local_day,'digest',jsonb_build_object('keys',
      (SELECT coalesce(jsonb_agg(value),'[]') FROM (SELECT value FROM jsonb_array_elements(snapshot)
       WHERE (value->>'rows_day')::bigint>0 LIMIT 10) top),
      'legacy_uncoded',public.failure_legacy_summary(pass_at),
      'open_incidents',(SELECT coalesce(jsonb_agg(metrics ORDER BY opened_at),'[]') FROM
        (SELECT metrics,opened_at FROM public.failure_incidents WHERE recovered_at IS NULL ORDER BY opened_at LIMIT 50) i),
      'open_incident_count',(SELECT count(*) FROM public.failure_incidents WHERE recovered_at IS NULL),
      'unknown_delivery_count',(SELECT count(*) FROM public.failure_alert_outbox WHERE delivery='unknown' OR
        (delivery='sending' AND attempted_at < pass_at-interval '15 minutes'))))
    ON CONFLICT(dedupe_key) DO NOTHING;
  END IF;
  -- Health is the snapshot time of the completed pass, never a later call's.
  UPDATE public.failure_alert_config SET last_evaluated_at=pass_at,
    pass_snapshot_at=NULL, pass_snapshot=NULL, pass_proxy_totals=NULL,
    pass_next_metric=NULL, pass_deferred_calls=NULL
    WHERE singleton;
  DELETE FROM public.failure_proxy_buckets WHERE ctid IN (SELECT ctid FROM public.failure_proxy_buckets
    WHERE bucket_start<pass_at-interval '30 days' LIMIT 1000);
  DELETE FROM public.failure_incidents WHERE id IN (SELECT id FROM public.failure_incidents
    WHERE last_breach_at<pass_at-interval '30 days' LIMIT 1000);
  DELETE FROM public.failure_keys k WHERE ctid IN (SELECT ctid FROM public.failure_keys
    WHERE last_seen<pass_at-interval '30 days' LIMIT 1000)
    AND NOT EXISTS(SELECT 1 FROM public.failure_incidents i WHERE i.source=k.source AND i.event=k.event AND i.error_code=k.error_code);
  DELETE FROM public.failure_alert_outbox WHERE id IN (SELECT id FROM public.failure_alert_outbox
    WHERE created_at<pass_at-interval '90 days' AND delivery IN ('sent','unknown','coalesced') LIMIT 1000);
END;
$$;

REVOKE ALL ON FUNCTION public.evaluate_failure_alerts(timestamptz) FROM PUBLIC, anon, authenticated;
NOTIFY pgrst, 'reload schema';
COMMIT;
