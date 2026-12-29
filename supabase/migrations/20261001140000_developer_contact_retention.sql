-- SPDX-License-Identifier: MIT
BEGIN;

-- Preserve opaque accounting only after expiry. Holds require an explicit live
-- service purpose and have a dated maximum; renewal never resets created_at.
ALTER TABLE public.developer_contacts
  ADD COLUMN closed_at timestamptz,
  ADD COLUMN content_purged_at timestamptz,
  ADD COLUMN hold_purpose text,
  ADD COLUMN hold_set_at timestamptz,
  ADD COLUMN hold_until timestamptz,
  ADD CONSTRAINT developer_contact_hold_shape CHECK (
    (hold_purpose IS NULL AND hold_set_at IS NULL AND hold_until IS NULL)
    OR (hold_purpose IS NOT NULL AND hold_purpose IN ('support','security','legal') AND hold_set_at IS NOT NULL
        AND hold_until IS NOT NULL AND hold_until > hold_set_at
        AND hold_until <= hold_set_at + interval '90 days'
        AND content_purged_at IS NULL)
  );
CREATE INDEX developer_contact_inactive_retention
  ON public.developer_contacts(created_at,id) WHERE content_purged_at IS NULL;
CREATE INDEX developer_contact_closed_retention
  ON public.developer_contacts(closed_at,id)
  WHERE content_purged_at IS NULL AND closed_at IS NOT NULL;

CREATE FUNCTION public.close_developer_contact(p_contact_id uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
  IF p_contact_id IS NULL THEN
    RAISE EXCEPTION 'invalid_contact' USING ERRCODE='22023';
  END IF;
  UPDATE public.developer_contacts
    SET closed_at=COALESCE(closed_at,statement_timestamp())
    WHERE id=p_contact_id AND content_purged_at IS NULL;
  RETURN FOUND;
END $$;

CREATE FUNCTION public.set_developer_contact_hold(
  p_contact_id uuid, p_purpose text, p_until timestamptz
) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE moment timestamptz:=statement_timestamp();
        contact public.developer_contacts%ROWTYPE;
BEGIN
  IF p_contact_id IS NULL OR (p_purpose IS NULL) <> (p_until IS NULL)
     OR (p_purpose IS NOT NULL AND
       (p_purpose NOT IN ('support','security','legal') OR p_until <= moment
        OR p_until > moment + interval '90 days')) THEN
    RAISE EXCEPTION 'invalid_contact_hold' USING ERRCODE='22023';
  END IF;
  SELECT * INTO contact FROM public.developer_contacts WHERE id=p_contact_id
    FOR UPDATE;
  IF NOT FOUND THEN RETURN FALSE; END IF;
  IF contact.content_purged_at IS NOT NULL THEN
    RAISE EXCEPTION 'contact_content_expired' USING ERRCODE='55000';
  END IF;
  UPDATE public.developer_contacts
    SET hold_purpose=p_purpose,
        hold_set_at=CASE WHEN p_purpose IS NULL THEN NULL ELSE moment END,
        hold_until=p_until WHERE id=p_contact_id;
  RETURN TRUE;
END $$;

CREATE FUNCTION public.purge_developer_contact_content(p_limit integer DEFAULT 500)
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE moment timestamptz:=statement_timestamp(); purged integer;
BEGIN
  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 500 THEN
    RAISE EXCEPTION 'invalid_contact_retention_batch' USING ERRCODE='22023';
  END IF;
  WITH expired AS (
    SELECT id FROM public.developer_contacts
    WHERE content_purged_at IS NULL
      AND (created_at <= moment - interval '365 days'
        OR closed_at <= moment - interval '30 days')
      AND (hold_until IS NULL OR hold_until <= moment)
    ORDER BY created_at,id LIMIT p_limit FOR UPDATE SKIP LOCKED
  )
  UPDATE public.developer_contacts c
    SET device_id=NULL,user_id=NULL,session_id=NULL,app_version=NULL,
        platform=NULL,os_version=NULL,locale=NULL,reason='expired',user_note=NULL,
        provider=NULL,model_id=NULL,conversation_local_id=NULL,
        message_local_id=NULL,message_role=NULL,message_status=NULL,
        content_excerpt=NULL,image_url=NULL,logs=NULL,metadata=NULL,
        hold_purpose=NULL,hold_set_at=NULL,hold_until=NULL,
        content_purged_at=moment
    FROM expired WHERE c.id=expired.id;
  GET DIAGNOSTICS purged=ROW_COUNT;
  RETURN purged;
END $$;

-- Deliberately disabled at source installation. An operator must explicitly
-- enable the fixed hourly bounded drain after approving the retention policy.
-- This migration neither schedules a job nor asserts hosted cron execution.
CREATE FUNCTION public.configure_developer_contact_retention(p_enabled boolean)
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
  RETURN p_enabled;
END $$;

REVOKE ALL ON FUNCTION public.close_developer_contact(uuid),
  public.set_developer_contact_hold(uuid,text,timestamptz),
  public.purge_developer_contact_content(integer),
  public.configure_developer_contact_retention(boolean)
  FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.close_developer_contact(uuid),
  public.set_developer_contact_hold(uuid,text,timestamptz),
  public.purge_developer_contact_content(integer),
  public.configure_developer_contact_retention(boolean)
  TO service_role;
-- The bounded anonymous ingestion RPC remains the sole client writer. No role
-- receives table mutation access to create an undated or indefinite hold.
REVOKE ALL ON public.developer_contacts FROM PUBLIC,anon,authenticated;

COMMIT;
