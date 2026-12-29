-- SPDX-License-Identifier: MIT
-- Current breaches precede historical volume, with admission classes kept separate.
BEGIN;
SET LOCAL lock_timeout = '5s';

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
SELECT coalesce(jsonb_agg(metric ORDER BY current_breach DESC, (metric->>'source'='proxy' AND coalesce(metric->>'traffic_class','admitted')='admitted') DESC,
  (metric->>'devices_hour')::bigint DESC,(metric->>'rows_day')::bigint DESC,metric->>'event',metric->>'error_code'),'[]'::jsonb)
FROM (SELECT metric,current_breach FROM ranked ORDER BY current_breach DESC, (metric->>'source'='proxy' AND coalesce(metric->>'traffic_class','admitted')='admitted') DESC,
  (metric->>'devices_hour')::bigint DESC,(metric->>'rows_day')::bigint DESC,metric->>'event',metric->>'error_code'
  LIMIT (SELECT max_keys FROM public.failure_alert_config WHERE singleton)) bounded_keys;
$$;

COMMIT;
