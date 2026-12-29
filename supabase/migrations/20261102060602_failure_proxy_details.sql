-- SPDX-License-Identifier: MIT
BEGIN;

ALTER TABLE public.failure_proxy_buckets
  ADD COLUMN upstream_status smallint CHECK (upstream_status BETWEEN 100 AND 599),
  ADD COLUMN detail text CHECK (length(detail) <= 64 AND detail ~ '^[a-z][a-z0-9_]{0,63}$');

-- Nullable dimensions cannot be a primary key. Treat NULLs as equal so older
-- writers and failures without an upstream response still accumulate once.
ALTER TABLE public.failure_proxy_buckets
  DROP CONSTRAINT failure_proxy_buckets_pkey,
  ADD CONSTRAINT failure_proxy_buckets_identity_key UNIQUE NULLS NOT DISTINCT
    (bucket_start, operation, reason, status_class, outcome, upstream_status, detail);

-- Replace rather than overload: PostgREST must resolve both old four-argument
-- callers and upgraded callers unambiguously during an Edge rollout.
DROP FUNCTION public.record_failure_proxy_outcome(text,text,integer,text);
CREATE FUNCTION public.record_failure_proxy_outcome(
  p_operation text, p_reason text, p_status integer, p_outcome text,
  p_upstream_status integer DEFAULT NULL, p_detail text DEFAULT NULL
)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
  INSERT INTO public.failure_proxy_buckets
    (bucket_start, operation, reason, status_class, outcome, upstream_status, detail)
  VALUES (date_trunc('minute', statement_timestamp()), p_operation, p_reason,
    greatest(0, least(5, p_status / 100)), p_outcome, p_upstream_status, p_detail)
  ON CONFLICT ON CONSTRAINT failure_proxy_buckets_identity_key
  DO UPDATE SET n = public.failure_proxy_buckets.n + 1;
$$;
REVOKE ALL ON FUNCTION public.record_failure_proxy_outcome(text,text,integer,text,integer,text)
  FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.record_failure_proxy_outcome(text,text,integer,text,integer,text)
  TO service_role;

COMMIT;
