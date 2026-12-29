-- SPDX-License-Identifier: MIT
-- Uncoded/old clients are digest-only; current unknown codes retain their identity.
BEGIN;
-- 1.5.87+472 introduced the record_app_log_v2 client cutover (PR #406,
-- 2026-07-31): source-declared errorCode and event ids survive obfuscation.
-- Later releases still have uncoded call sites, so NULL codes are always legacy.
-- Compare numeric release components; build metadata does not change eligibility.
ALTER TABLE public.failure_alert_config ADD COLUMN client_code_version_floor text
  NOT NULL DEFAULT '1.5.87'
  CHECK (client_code_version_floor ~ '^[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}$');

CREATE OR REPLACE VIEW public.failure_client_events AS
SELECT created_at, device_id,
  CASE WHEN legacy THEN 'legacy_uncoded'
    WHEN registered THEN event
    ELSE 'unregistered:' || safe_event || '/' || safe_code END AS event,
  CASE WHEN legacy THEN 'legacy_uncoded' ELSE safe_code END AS error_code,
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
FROM public.app_logs l
CROSS JOIN public.failure_alert_config c
CROSS JOIN LATERAL (SELECT
  l.app_version ~ '^[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}(\+[0-9]{1,8})?$' AS valid_version,
  EXISTS(SELECT 1 FROM public.failure_registry WHERE kind='event' AND token=l.event)
    AND EXISTS(SELECT 1 FROM public.failure_registry WHERE kind='code' AND token=l.error_code) AS registered,
  CASE WHEN EXISTS(SELECT 1 FROM public.failure_registry WHERE kind='event' AND token=l.event)
    OR l.event ~ '^[a-z]{2,16}\.[a-z][a-z0-9_]{0,63}\.(failed|timedOut|timed_out)$'
    THEN l.event ELSE 'unknown' END AS safe_event,
  CASE WHEN l.error_code ~ '^[a-z][a-z0-9_]{0,63}$' THEN l.error_code ELSE 'unknown' END AS safe_code
) tokens
CROSS JOIN LATERAL (SELECT l.error_code IS NULL OR NOT coalesce(valid_version,false) OR
  CASE WHEN valid_version THEN
    string_to_array(split_part(l.app_version,'+',1),'.')::integer[] <
    string_to_array(c.client_code_version_floor,'.')::integer[]
  ELSE true END AS legacy) classification
WHERE c.singleton AND level IN ('error','fatal');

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

-- Separate from the bounded incident ranking: legacy volume cannot displace a
-- genuine failure, and every daily digest can include exactly one summary.
CREATE FUNCTION public.failure_legacy_summary(p_now timestamptz)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
SELECT jsonb_build_object('source','client','event','legacy_uncoded','error_code','legacy_uncoded',
  'rows_hour',count(*) FILTER(WHERE created_at>=p_now-interval '1 hour'),
  'devices_hour',count(DISTINCT device_id) FILTER(WHERE created_at>=p_now-interval '1 hour'),
  'rows_day',count(*),'devices_day',count(DISTINCT device_id),
  'previous_rows',0,'first_seen',min(created_at),
  'versions',(array_agg(DISTINCT version ORDER BY version))[1:20],
  'platforms',array_agg(DISTINCT platform ORDER BY platform))
FROM public.failure_client_events
WHERE event='legacy_uncoded' AND created_at>=p_now-interval '24 hours' AND created_at<p_now
HAVING count(*)>0;
$$;
REVOKE ALL ON FUNCTION public.failure_legacy_summary(timestamptz) FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.evaluate_failure_alerts(p_now timestamptz DEFAULT now())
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
-- Retire the old mixed bucket without announcing a false recovery. Preserve
-- historical delivery evidence, but never dispatch an already queued old alert.
UPDATE public.failure_incidents SET recovered_at=now(),cooldown_until=now()
WHERE source='client' AND event IN ('unregistered','legacy_uncoded') AND recovered_at IS NULL;
DELETE FROM public.failure_keys WHERE source='client' AND event IN ('unregistered','legacy_uncoded');
UPDATE public.failure_alert_outbox o SET payload=jsonb_set(o.payload,'{alert_count}',
  to_jsonb(greatest(0,(o.payload->>'alert_count')::bigint -
    (SELECT count(*) FROM jsonb_array_elements(o.payload->'keys') k
     WHERE k->>'source'='client' AND k->>'event' IN ('unregistered','legacy_uncoded')))))
WHERE delivery='pending' AND payload ? 'alert_count';
UPDATE public.failure_alert_outbox o SET payload=jsonb_set(o.payload,'{keys}',
  (SELECT coalesce(jsonb_agg(k),'[]') FROM jsonb_array_elements(o.payload->'keys') k
   WHERE NOT (k->>'source'='client' AND k->>'event' IN ('unregistered','legacy_uncoded'))))
WHERE delivery='pending';
-- Refresh a queued pre-upgrade digest too; ON CONFLICT in the evaluator
-- intentionally keeps one digest per day, so it cannot repair that row later.
UPDATE public.failure_alert_outbox o SET payload=o.payload || jsonb_build_object(
  'legacy_uncoded',public.failure_legacy_summary(o.created_at),
  'open_incidents',(SELECT coalesce(jsonb_agg(metrics ORDER BY opened_at),'[]') FROM
    (SELECT metrics,opened_at FROM public.failure_incidents WHERE recovered_at IS NULL ORDER BY opened_at LIMIT 50) i),
  'open_incident_count',(SELECT count(*) FROM public.failure_incidents WHERE recovered_at IS NULL))
WHERE delivery='pending' AND kind='digest';
UPDATE public.failure_alert_outbox SET delivery='coalesced',finished_at=now()
WHERE delivery='pending' AND kind IN ('opened','recovered','summary') AND payload->'keys'='[]'::jsonb;

COMMIT;
