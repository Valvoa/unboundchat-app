-- SPDX-License-Identifier: MIT
-- Content-free operational alerts. The Edge Function claims/acks via service-role RPCs.
BEGIN;
CREATE TABLE public.failure_registry (
  kind text NOT NULL CHECK(kind IN ('event','code')),
  token text NOT NULL,
  PRIMARY KEY(kind,token)
);
-- Registry snapshots are separate generated migrations, including future updates.
ALTER TABLE public.failure_registry ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.failure_registry FROM PUBLIC,anon,authenticated,service_role;

CREATE TABLE public.failure_alert_config (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  devices_hour integer NOT NULL DEFAULT 5 CHECK (devices_hour > 0),
  devices_relative integer NOT NULL DEFAULT 3 CHECK (devices_relative > 0),
  baseline_multiple numeric NOT NULL DEFAULT 3 CHECK (baseline_multiple >= 1),
  proxy_zero_success integer NOT NULL DEFAULT 5 CHECK (proxy_zero_success > 0),
  proxy_min_sample integer NOT NULL DEFAULT 10 CHECK (proxy_min_sample > 0),
  proxy_failure_ratio numeric NOT NULL DEFAULT 0.8 CHECK (proxy_failure_ratio BETWEEN 0 AND 1),
  recovery_minutes integer NOT NULL DEFAULT 60 CHECK (recovery_minutes >= 15),
  cooldown_minutes integer NOT NULL DEFAULT 60 CHECK (cooldown_minutes >= 0),
  max_keys integer NOT NULL DEFAULT 100 CHECK (max_keys BETWEEN 10 AND 100),
  mail_hour integer NOT NULL DEFAULT 6 CHECK(mail_hour BETWEEN 2 AND 6),
  mail_day integer NOT NULL DEFAULT 30 CHECK(mail_day BETWEEN 2 AND 30),
  last_evaluated_at timestamptz,
  installed_at timestamptz NOT NULL DEFAULT now()
);
INSERT INTO public.failure_alert_config DEFAULT VALUES;

-- Minute buckets allow the rolling 15-minute rule at hourly boundaries. The
-- hourly view sums durable buckets; no request, device or network identifiers.
CREATE TABLE public.failure_proxy_buckets (
  bucket_start timestamptz NOT NULL,
  operation text NOT NULL CHECK (operation IN ('chat', 'naming', 'admission', 'status', 'models', 'other')),
  reason text NOT NULL CHECK (reason ~ '^[a-z][a-z0-9_]{0,63}$'),
  status_class integer NOT NULL CHECK (status_class BETWEEN 0 AND 5),
  outcome text NOT NULL CHECK (outcome IN ('success', 'failure', 'refused', 'cancelled', 'unknown')),
  n bigint NOT NULL DEFAULT 1 CHECK (n > 0),
  traffic_class text GENERATED ALWAYS AS (CASE WHEN reason IN (
    'admission_invalid','admission_nonce_invalid','body_too_large','body_invalid',
    'model_invalid','messages_invalid','tools_invalid','tool_choice_invalid',
    'plugins_invalid','web_search_options_invalid','provider_preferences_invalid','input_limit'
  ) OR reason LIKE 'http_4%' THEN 'pre_admission' ELSE 'admitted' END) STORED,
  PRIMARY KEY (bucket_start, operation, reason, status_class, outcome)
);
CREATE VIEW public.failure_proxy_hours AS
SELECT date_trunc('hour', bucket_start) AS hour_start, operation, reason, status_class, outcome, sum(n) AS n
FROM public.failure_proxy_buckets GROUP BY 1,2,3,4,5;

CREATE FUNCTION public.record_failure_proxy_outcome(p_operation text, p_reason text, p_status integer, p_outcome text)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
  INSERT INTO public.failure_proxy_buckets(bucket_start, operation, reason, status_class, outcome)
  VALUES (date_trunc('minute', statement_timestamp()), p_operation, p_reason, greatest(0, least(5, p_status / 100)), p_outcome)
  ON CONFLICT (bucket_start, operation, reason, status_class, outcome)
  DO UPDATE SET n = public.failure_proxy_buckets.n + 1;
$$;

CREATE TABLE public.failure_keys (
  source text NOT NULL, event text NOT NULL, error_code text NOT NULL,
  first_seen timestamptz NOT NULL,
  last_seen timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY(source,event,error_code)
);
CREATE TABLE public.failure_incidents (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  source text NOT NULL, event text NOT NULL, error_code text NOT NULL,
  opened_at timestamptz NOT NULL, last_breach_at timestamptz NOT NULL,
  recovered_at timestamptz, cooldown_until timestamptz,
  metrics jsonb NOT NULL
);
CREATE UNIQUE INDEX failure_incident_open_key ON public.failure_incidents(source,event,error_code) WHERE recovered_at IS NULL;
CREATE TABLE public.failure_alert_outbox (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  dedupe_key text NOT NULL UNIQUE,
  kind text NOT NULL CHECK(kind IN ('opened','recovered','digest','evaluator_stale','summary')),
  payload jsonb NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  attempted_at timestamptz,
  delivery text NOT NULL DEFAULT 'pending' CHECK(delivery IN ('pending','sending','sent','unknown','coalesced')),
  finished_at timestamptz
);
CREATE INDEX failure_alert_attempted ON public.failure_alert_outbox(attempted_at) WHERE attempted_at IS NOT NULL;
CREATE INDEX failure_alert_pending ON public.failure_alert_outbox(id) WHERE delivery = 'pending';
CREATE INDEX failure_logs_window ON public.app_logs(created_at, event, error_code) WHERE level IN ('error','fatal');

-- Project only explicitly permitted fields; legacy prose/extra_data never leave
-- the database. Invalid legacy tokens collapse to a fixed marker.
CREATE VIEW public.failure_client_events AS
SELECT created_at, device_id,
  CASE WHEN EXISTS(SELECT 1 FROM public.failure_registry WHERE kind='event' AND token=l.event)
    AND EXISTS(SELECT 1 FROM public.failure_registry WHERE kind='code' AND token=l.error_code)
    THEN event ELSE 'unregistered' END AS event,
  CASE WHEN EXISTS(SELECT 1 FROM public.failure_registry WHERE kind='event' AND token=l.event)
    AND EXISTS(SELECT 1 FROM public.failure_registry WHERE kind='code' AND token=l.error_code)
    THEN error_code ELSE 'unregistered' END AS error_code,
  CASE WHEN app_version ~ '^[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}(\+[0-9]{1,8})?$' THEN app_version ELSE 'unknown' END AS version,
  CASE
    WHEN lower(os_version) LIKE 'android%' THEN 'android'
    WHEN lower(os_version) LIKE 'windows%' THEN 'windows'
    WHEN lower(os_version) LIKE 'linux%' THEN 'linux'
    WHEN lower(os_version) LIKE 'ios%' THEN 'ios'
    WHEN lower(os_version) LIKE 'mac%' THEN 'macos'
    ELSE coalesce((SELECT m.platform FROM public.user_milestones m
      WHERE m.device_id=l.device_id AND m.platform IN ('android','windows','linux','ios','macos')
      ORDER BY m.reached_at DESC,m.id DESC LIMIT 1),'unknown') END AS platform
FROM public.app_logs l WHERE level IN ('error','fatal');

-- Registry snapshots backfill first-seen after installing their token set.

CREATE FUNCTION public.failure_snapshot(p_now timestamptz)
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
  WHERE created_at >= p_now - interval '8 days' AND created_at < p_now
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
    coalesce(sum(n) FILTER(WHERE outcome IN ('success','failure','unknown')),0) AS sample
  FROM public.failure_proxy_buckets WHERE bucket_start >= p_now - interval '15 minutes' AND bucket_start < p_now
  GROUP BY operation,traffic_class
), rows AS (
  SELECT jsonb_build_object('source','client','event',g.event,'error_code',g.error_code,
    'rows_hour',g.rows_hour,'devices_hour',g.devices_hour,'rows_day',g.rows_day,'devices_day',g.devices_day,
    'baseline_hour',g.baseline_hour,'previous_rows',g.previous_rows,
    'first_seen',coalesce(k.first_seen,g.first_seen),'versions',coalesce(g.versions[1:20],ARRAY[]::text[]),'platforms',coalesce(g.platforms,ARRAY[]::text[])) AS metric
  FROM grouped g LEFT JOIN public.failure_keys k ON k.source='client' AND k.event=g.event AND k.error_code=g.error_code
  UNION ALL
  SELECT jsonb_build_object('source','proxy','event','proxy.'||p.operation||CASE WHEN p.outcome='unknown' THEN '.timedOut' ELSE '.failed' END,
    'error_code',p.reason||'_'||p.status_class||'xx','rows_hour',coalesce(p.rows_hour,0),
    'devices_hour',0,'rows_day',coalesce(p.rows_day,0),'devices_day',0,
    'traffic_class',p.traffic_class,'failures',coalesce(p.failures,0),'successes',coalesce(t.successes,0),'sample',coalesce(t.sample,0),
    'baseline_hour',0,'previous_rows',coalesce(p.previous_rows,0),'first_seen',coalesce(k.first_seen,p.first_seen),
    'versions',jsonb_build_array(),'platforms',jsonb_build_array())
  FROM proxy p LEFT JOIN totals t USING(operation,traffic_class)
  LEFT JOIN public.failure_keys k ON k.source='proxy' AND k.event='proxy.'||p.operation||CASE WHEN p.outcome='unknown' THEN '.timedOut' ELSE '.failed' END AND k.error_code=p.reason||'_'||p.status_class||'xx'
  WHERE coalesce(p.rows_day,0)>0
)
SELECT coalesce(jsonb_agg(metric ORDER BY (metric->>'source'='proxy' AND coalesce(metric->>'traffic_class','admitted')='admitted') DESC,
  (metric->>'devices_hour')::bigint DESC,(metric->>'rows_day')::bigint DESC,metric->>'event',metric->>'error_code'),'[]'::jsonb)
FROM (SELECT metric FROM rows ORDER BY (metric->>'source'='proxy' AND coalesce(metric->>'traffic_class','admitted')='admitted') DESC,
  (metric->>'devices_hour')::bigint DESC,(metric->>'rows_day')::bigint DESC,metric->>'event',metric->>'error_code'
  LIMIT (SELECT max_keys FROM public.failure_alert_config WHERE singleton)) bounded_keys;
$$;

CREATE FUNCTION public.evaluate_failure_alerts(p_now timestamptz DEFAULT now())
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE c public.failure_alert_config; m jsonb; snapshot jsonb; incident public.failure_incidents;
  opened_keys jsonb := '[]'; recovered_keys jsonb := '[]'; open_id bigint; recovery_id bigint;
  breach boolean; local_day date; evaluated jsonb := '[]'; deadline timestamptz := clock_timestamp()+interval '4 seconds';
BEGIN
  -- Serialize cron/replays and daily digest generation in the same transaction.
  SELECT * INTO c FROM public.failure_alert_config WHERE singleton FOR UPDATE;
  snapshot := public.failure_snapshot(p_now);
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
      breach := ((m->>'failures')::bigint >= c.proxy_zero_success AND (m->>'successes')::bigint=0) OR
        ((m->>'sample')::bigint >= c.proxy_min_sample AND
          (m->>'failures')::numeric / greatest(1,(m->>'sample')::numeric) >= c.proxy_failure_ratio);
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

CREATE FUNCTION public.admin_get_failures()
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
SELECT jsonb_build_object('top_keys',(SELECT coalesce(jsonb_agg(value),'[]') FROM
  (SELECT value FROM jsonb_array_elements(public.failure_snapshot(now())) WHERE (value->>'rows_day')::bigint>0 LIMIT 10) t),
  'open_incidents',(SELECT coalesce(jsonb_agg(metrics ORDER BY opened_at),'[]') FROM public.failure_incidents WHERE recovered_at IS NULL),
  'last_evaluated_at',(SELECT last_evaluated_at FROM public.failure_alert_config WHERE singleton),
  'unknown_deliveries',(SELECT count(*) FROM public.failure_alert_outbox WHERE delivery='unknown' OR (delivery='sending' AND attempted_at<now()-interval '15 minutes')));
$$;

-- The Edge Function exposes these two RPCs behind a narrow dispatch secret.
-- The relay holds no database credential; service_role has no table privileges.
CREATE FUNCTION public.claim_failure_alert()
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
    WHERE delivery='pending' AND (summary OR kind=item.kind);
  SELECT coalesce(jsonb_agg(k ORDER BY (k->>'source'='proxy' AND coalesce(k->>'traffic_class','admitted')='admitted') DESC,
    (k->>'devices_hour')::bigint DESC,(k->>'rows_hour')::bigint DESC),'[]') INTO keys
    FROM (SELECT k FROM (SELECT DISTINCT ON(k->>'source',k->>'event',k->>'error_code') k
      FROM public.failure_alert_outbox o,LATERAL jsonb_array_elements(o.payload->'keys') k WHERE o.id=ANY(selected_ids)
      ORDER BY k->>'source',k->>'event',k->>'error_code',o.created_at DESC,o.id DESC) latest
      ORDER BY (k->>'source'='proxy' AND coalesce(k->>'traffic_class','admitted')='admitted') DESC,(k->>'devices_hour')::bigint DESC,(k->>'rows_hour')::bigint DESC LIMIT c.max_keys) top;
  SELECT coalesce(sum(coalesce((payload->>'alert_count')::bigint,greatest(1,jsonb_array_length(payload->'keys')))),0) INTO total
    FROM public.failure_alert_outbox WHERE id=ANY(selected_ids);
  UPDATE public.failure_alert_outbox SET delivery='coalesced',finished_at=now()
    WHERE id=ANY(selected_ids) AND id<>item.id;
  item.payload := item.payload || jsonb_build_object('keys',keys,'alert_count',total);
  IF summary THEN item.kind := 'summary'; END IF;
  IF hourly>=c.mail_hour OR daily>=c.mail_day THEN
    UPDATE public.failure_alert_outbox SET kind='summary',payload=item.payload WHERE id=item.id;
    RETURN NULL;
  END IF;
  UPDATE public.failure_alert_outbox SET delivery='sending',attempted_at=now(),kind=item.kind,payload=item.payload
    WHERE id=item.id;
  RETURN jsonb_build_object('id',item.id,'kind',item.kind,'payload',jsonb_set(item.payload,'{keys}',
    (SELECT coalesce(jsonb_agg(value),'[]') FROM (SELECT value FROM jsonb_array_elements(keys) LIMIT 10) email_keys)));
END;
$$;
CREATE FUNCTION public.finish_failure_alert(p_id bigint,p_sent boolean)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
  UPDATE public.failure_alert_outbox SET delivery=CASE WHEN p_sent THEN 'sent' ELSE 'unknown' END,finished_at=now()
    WHERE id=p_id AND delivery='sending';
$$;

ALTER TABLE public.failure_alert_config ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.failure_proxy_buckets ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.failure_keys ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.failure_incidents ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.failure_alert_outbox ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.failure_alert_config,public.failure_proxy_buckets,public.failure_proxy_hours,public.failure_keys,public.failure_incidents,public.failure_alert_outbox,public.failure_client_events FROM PUBLIC,anon,authenticated,service_role;
-- Operator-only state: every reader and writer is a SECURITY DEFINER RPC above,
-- so no client or service role keeps direct table access.
REVOKE ALL ON FUNCTION public.record_failure_proxy_outcome(text,text,integer,text),public.failure_snapshot(timestamptz),public.evaluate_failure_alerts(timestamptz),public.admin_get_failures(),public.claim_failure_alert(),public.finish_failure_alert(bigint,boolean) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.record_failure_proxy_outcome(text,text,integer,text),public.evaluate_failure_alerts(timestamptz),public.admin_get_failures() TO service_role;
GRANT EXECUTE ON FUNCTION public.claim_failure_alert(),public.finish_failure_alert(bigint,boolean) TO service_role;

CREATE EXTENSION IF NOT EXISTS pg_cron;
SELECT cron.schedule('unboundchat-failure-alerts-v1','*/15 * * * *',$job$SET statement_timeout='5s'; SELECT public.evaluate_failure_alerts();$job$);
COMMIT;
