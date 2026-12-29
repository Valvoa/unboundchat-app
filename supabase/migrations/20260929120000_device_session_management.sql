-- SPDX-License-Identifier: MIT
-- Install the hook, policies and grants atomically; abort busy DDL promptly.
BEGIN;
SET LOCAL lock_timeout = '5s';

-- Device metadata is not an auth boundary. Only a live Auth session may bind
-- itself; clients cannot write bindings, revocation history, or reactivate one.
ALTER TABLE public.user_devices
  ADD COLUMN IF NOT EXISTS auth_session_ids uuid[] NOT NULL DEFAULT '{}',
  ADD COLUMN IF NOT EXISTS sign_out_audit jsonb NOT NULL DEFAULT '[]';
REVOKE INSERT, UPDATE, DELETE ON public.user_devices FROM authenticated, anon;
-- The device RPC returns display metadata only. Do not expose session/audit IDs.
REVOKE SELECT ON public.user_devices FROM authenticated, anon;
GRANT SELECT (id, user_id, device_id, device_name, platform, is_active,
  last_active_at, first_registered_at) ON public.user_devices TO authenticated;

CREATE OR REPLACE FUNCTION public.is_own_auth_session_live()
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT 1 FROM auth.sessions s
    WHERE s.id = nullif(auth.jwt()->>'session_id', '')::uuid AND s.user_id = auth.uid()
      AND (s.not_after IS NULL OR s.not_after > now())
  );
$$;
REVOKE ALL ON FUNCTION public.is_own_auth_session_live() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_own_auth_session_live() TO authenticated;

-- PostgREST also calls this before SECURITY DEFINER RPCs (which bypass RLS).
-- The one read-only probe must be able to answer false after revocation.
CREATE OR REPLACE FUNCTION public.require_live_auth_session()
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF auth.role() = 'authenticated'
     AND current_setting('request.path', true) IS DISTINCT FROM '/rpc/is_own_auth_session_live'
     AND NOT public.is_own_auth_session_live() THEN
    RAISE SQLSTATE 'PT401' USING MESSAGE = 'device_session_revoked';
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.require_live_auth_session() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.require_live_auth_session() TO authenticated, anon, service_role;

-- Fail instead of replacing an operator's existing pre-request boundary.
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM pg_catalog.pg_db_role_setting r,
      LATERAL unnest(r.setconfig) setting
    WHERE r.setrole = (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = 'authenticator')
      AND setting LIKE 'pgrst.db_pre_request=%'
      AND setting <> 'pgrst.db_pre_request=public.require_live_auth_session'
  ) THEN
    RAISE EXCEPTION 'Compose existing PostgREST pre-request hook before deployment';
  END IF;
END;
$$;
ALTER ROLE authenticator SET pgrst.db_pre_request = 'public.require_live_auth_session';
NOTIFY pgrst, 'reload config';

-- Restrictive policies preserve every existing ownership/entitlement policy.
-- They cover Storage and Realtime, which do not run the PostgREST hook.
DO $$
DECLARE t record;
BEGIN
  FOR t IN SELECT n.nspname, c.relname FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE (n.nspname = 'public' OR (n.nspname = 'storage' AND c.relname = 'objects')) AND c.relrowsecurity
      AND c.relkind IN ('r', 'p')
  LOOP
    EXECUTE format('DROP POLICY IF EXISTS live_device_session ON %I.%I', t.nspname, t.relname);
    EXECUTE format('CREATE POLICY live_device_session ON %I.%I AS RESTRICTIVE FOR ALL TO authenticated USING ((SELECT public.is_own_auth_session_live())) WITH CHECK ((SELECT public.is_own_auth_session_live()))', t.nspname, t.relname);
  END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION public.register_own_device_session(
  p_device_id text, p_device_name text, p_platform text
) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE uid uuid := auth.uid(); sid uuid; bound_device text; install_device text;
BEGIN
  IF NOT public.is_own_auth_session_live() THEN
    RAISE SQLSTATE 'PT401' USING MESSAGE = 'device_session_revoked';
  END IF;
  sid := (auth.jwt()->>'session_id')::uuid;
  IF p_device_id IS NULL OR length(p_device_id) NOT BETWEEN 1 AND 128
     OR length(p_device_name) > 128
     OR p_platform IS NULL OR p_platform NOT IN ('android','ios','windows','macos','linux','unknown') THEN
    RAISE EXCEPTION 'Invalid device metadata' USING ERRCODE = '22023';
  END IF;
  -- One account lock orders binding, sign-out, and admission across devices.
  PERFORM 1 FROM auth.users WHERE id = uid FOR UPDATE;
  IF NOT public.is_own_auth_session_live() THEN
    RAISE SQLSTATE 'PT401' USING MESSAGE = 'device_session_revoked';
  END IF;
  SELECT device_id INTO bound_device FROM public.user_devices
    WHERE user_id = uid AND sid = ANY(auth_session_ids);
  install_device := p_device_id;
  -- Copied metadata cannot make another live session the caller's device.
  -- A collision gets a server-owned session key, stable across heartbeats.
  IF EXISTS (SELECT 1 FROM public.user_devices d JOIN auth.sessions s
    ON s.user_id = d.user_id AND s.id = ANY(d.auth_session_ids)
    WHERE d.user_id = uid AND d.device_id = install_device AND s.id <> sid
      AND (s.not_after IS NULL OR s.not_after > now())) THEN
    install_device := 'install-session:' || sid::text;
  END IF;
  -- Only this caller's sid moves. Other bindings and their audit stay intact.
  IF bound_device IS NOT NULL AND bound_device <> install_device THEN
    UPDATE public.user_devices d SET
      auth_session_ids = array_remove(d.auth_session_ids, sid),
      is_active = EXISTS (SELECT 1 FROM auth.sessions s
        WHERE s.user_id = uid AND s.id <> sid AND s.id = ANY(d.auth_session_ids)
          AND (s.not_after IS NULL OR s.not_after > now()))
      WHERE d.user_id = uid AND d.device_id = bound_device;
  END IF;
  INSERT INTO public.user_devices AS d
    (user_id, device_id, device_name, platform, auth_session_ids, is_active, last_active_at)
  VALUES (uid, install_device, p_device_name, p_platform, ARRAY[sid], true, now())
  ON CONFLICT (user_id, device_id) DO UPDATE SET
    device_name = EXCLUDED.device_name, platform = EXCLUDED.platform,
    auth_session_ids = ARRAY(SELECT s.id FROM auth.sessions s
      WHERE s.user_id = uid AND (s.id = sid OR s.id = ANY(d.auth_session_ids))),
    is_active = true, last_active_at = now();
END;
$$;

CREATE OR REPLACE FUNCTION public.list_own_signed_in_devices()
RETURNS TABLE(id text, device_id text, device_name text, platform text,
  last_active_at timestamptz, first_registered_at timestamptz, is_current_device boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  IF NOT public.is_own_auth_session_live() THEN
    RAISE SQLSTATE 'PT401' USING MESSAGE = 'device_session_revoked';
  END IF;
  RETURN QUERY
  SELECT coalesce(d.id::text, s.id::text),
    coalesce(d.device_id, 'session:' || s.id::text), d.device_name,
    coalesce(d.platform, CASE
      WHEN s.user_agent ILIKE '%android%' THEN 'android'
      WHEN s.user_agent ILIKE '%iphone%' OR s.user_agent ILIKE '%ipad%' THEN 'ios'
      WHEN s.user_agent ILIKE '%windows%' THEN 'windows'
      WHEN s.user_agent ILIKE '%mac%' THEN 'macos'
      WHEN s.user_agent ILIKE '%linux%' THEN 'linux' ELSE 'unknown' END),
    greatest(max(s.updated_at), max(d.last_active_at)), min(s.created_at),
    bool_or(s.id = nullif(auth.jwt()->>'session_id', '')::uuid)
  FROM auth.sessions s LEFT JOIN public.user_devices d
    ON d.user_id = s.user_id AND s.id = ANY(d.auth_session_ids)
  WHERE s.user_id = auth.uid() AND (s.not_after IS NULL OR s.not_after > now())
  GROUP BY coalesce(d.id::text, s.id::text),
    coalesce(d.device_id, 'session:' || s.id::text), d.device_name,
    coalesce(d.platform, CASE
      WHEN s.user_agent ILIKE '%android%' THEN 'android'
      WHEN s.user_agent ILIKE '%iphone%' OR s.user_agent ILIKE '%ipad%' THEN 'ios'
      WHEN s.user_agent ILIKE '%windows%' THEN 'windows'
      WHEN s.user_agent ILIKE '%mac%' THEN 'macos'
      WHEN s.user_agent ILIKE '%linux%' THEN 'linux' ELSE 'unknown' END)
  ORDER BY bool_or(s.id = nullif(auth.jwt()->>'session_id', '')::uuid) DESC,
    greatest(max(s.updated_at), max(d.last_active_at)) DESC;
END;
$$;

CREATE OR REPLACE FUNCTION public.sign_out_own_device(p_device_id text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE uid uuid := auth.uid(); sid uuid; targets uuid[]; actor uuid; used integer;
BEGIN
  IF NOT public.is_own_auth_session_live() THEN
    RAISE SQLSTATE 'PT401' USING MESSAGE = 'device_session_revoked';
  END IF;
  sid := (auth.jwt()->>'session_id')::uuid;
  PERFORM 1 FROM auth.users WHERE id = uid FOR UPDATE;
  IF NOT public.is_own_auth_session_live() THEN
    RAISE SQLSTATE 'PT401' USING MESSAGE = 'device_session_revoked';
  END IF;
  SELECT d.id INTO actor FROM public.user_devices d
    WHERE d.user_id = uid AND sid = ANY(d.auth_session_ids);
  IF actor IS NULL THEN
    RAISE EXCEPTION 'Register this session first' USING ERRCODE = '42501';
  END IF;
  SELECT count(*) INTO used FROM public.user_devices d,
    LATERAL jsonb_array_elements(d.sign_out_audit) e
    WHERE d.user_id = uid AND (e->>'at')::timestamptz > now() - interval '1 minute';
  IF used >= 10 THEN
    RAISE SQLSTATE 'PT429' USING MESSAGE = 'device_sign_out_rate_limited';
  END IF;
  SELECT array_agg(s.id) INTO targets FROM auth.sessions s
    WHERE s.user_id = uid AND (
      ('session:' || s.id::text) = p_device_id OR EXISTS (
        SELECT 1 FROM public.user_devices d WHERE d.user_id = uid
          AND d.device_id = p_device_id AND s.id = ANY(d.auth_session_ids)));
  IF targets IS NULL THEN
    -- Idempotent retry after a lost acknowledgement; ownership is still checked.
    RETURN EXISTS (SELECT 1 FROM public.user_devices d WHERE d.user_id = uid
      AND d.device_id = p_device_id AND d.is_active = false)
      OR EXISTS (SELECT 1 FROM public.user_devices d,
        LATERAL jsonb_array_elements(d.sign_out_audit) e
        WHERE d.user_id = uid AND e->>'target' = p_device_id);
  END IF;
  IF sid = ANY(targets) THEN
    RAISE EXCEPTION 'Cannot remotely sign out this device' USING ERRCODE = '42501';
  END IF;
  -- GoTrue refresh_tokens.session_id references auth.sessions ON DELETE CASCADE.
  -- Deleting sessions invalidates refresh and live-session checks atomically.
  DELETE FROM auth.sessions WHERE user_id = uid AND id = ANY(targets);
  UPDATE public.user_devices SET is_active = false
    WHERE user_id = uid AND device_id = p_device_id;
  UPDATE public.user_devices SET sign_out_audit =
    (SELECT coalesce(jsonb_agg(e ORDER BY n), '[]') FROM
      (SELECT e, n FROM jsonb_array_elements(sign_out_audit) WITH ORDINALITY a(e,n)
       ORDER BY n DESC LIMIT 19) recent)
    || jsonb_build_array(jsonb_build_object('at', now(), 'target', p_device_id,
      'actor_session', sid, 'session_count', cardinality(targets))) WHERE id = actor;
  RETURN true;
END;
$$;
REVOKE ALL ON FUNCTION public.register_own_device_session(text,text,text),
  public.list_own_signed_in_devices(), public.sign_out_own_device(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.register_own_device_session(text,text,text),
  public.list_own_signed_in_devices(), public.sign_out_own_device(text) TO authenticated;
NOTIFY pgrst, 'reload schema';

COMMIT;
