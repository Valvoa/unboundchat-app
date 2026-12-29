-- SPDX-License-Identifier: MIT
-- Make sync-version notification increments replay-safe for clients that send
-- a request UUID, while preserving the legacy one-argument RPC contract.

BEGIN;

CREATE TABLE public.sync_version_increment_ledger (
  request_id UUID PRIMARY KEY,
  user_id UUID NOT NULL,
  applied_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

CREATE INDEX sync_version_increment_ledger_user_applied_idx
  ON public.sync_version_increment_ledger(user_id, applied_at);

ALTER TABLE public.sync_version_increment_ledger ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.sync_version_increment_ledger FROM PUBLIC;
REVOKE ALL ON TABLE public.sync_version_increment_ledger FROM anon;
REVOKE ALL ON TABLE public.sync_version_increment_ledger FROM authenticated;
GRANT SELECT, INSERT, DELETE ON TABLE public.sync_version_increment_ledger
  TO authenticated;

CREATE POLICY sync_version_increment_ledger_select_own
  ON public.sync_version_increment_ledger
  FOR SELECT
  TO authenticated
  USING (user_id = (SELECT auth.uid()));

CREATE POLICY sync_version_increment_ledger_insert_own
  ON public.sync_version_increment_ledger
  FOR INSERT
  TO authenticated
  WITH CHECK (user_id = (SELECT auth.uid()));

CREATE POLICY sync_version_increment_ledger_delete_own
  ON public.sync_version_increment_ledger
  FOR DELETE
  TO authenticated
  USING (user_id = (SELECT auth.uid()));

DROP FUNCTION public.increment_sync_version(UUID);

CREATE FUNCTION public.increment_sync_version(
  p_user_id UUID,
  p_request_id UUID DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  inserted_count INTEGER;
BEGIN
  IF p_user_id IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'Cannot increment another user''s sync version'
      USING ERRCODE = '42501';
  END IF;

  IF p_request_id IS NULL THEN
    UPDATE public.user_sync_profiles
    SET sync_version = sync_version + 1,
        updated_at = pg_catalog.now()
    WHERE id = p_user_id;
    RETURN;
  END IF;

  INSERT INTO public.sync_version_increment_ledger(request_id, user_id)
  VALUES (p_request_id, p_user_id)
  ON CONFLICT (request_id) DO NOTHING;

  GET DIAGNOSTICS inserted_count = ROW_COUNT;
  IF inserted_count = 0 THEN
    RETURN;
  END IF;

  UPDATE public.user_sync_profiles
  SET sync_version = sync_version + 1,
      updated_at = pg_catalog.now()
  WHERE id = p_user_id;

  DELETE FROM public.sync_version_increment_ledger
  WHERE user_id = p_user_id
    AND applied_at < pg_catalog.now() - INTERVAL '30 days';
END;
$$;

REVOKE ALL ON FUNCTION public.increment_sync_version(UUID, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.increment_sync_version(UUID, UUID) FROM anon;
REVOKE ALL ON FUNCTION public.increment_sync_version(UUID, UUID)
  FROM authenticated;
GRANT EXECUTE ON FUNCTION public.increment_sync_version(UUID, UUID)
  TO authenticated;

NOTIFY pgrst, 'reload schema';
COMMIT;
