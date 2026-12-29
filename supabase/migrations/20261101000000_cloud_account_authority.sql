-- SPDX-License-Identifier: MIT
-- Dormant account authority. No client access, backfill activation or relay changes.
BEGIN;
SET LOCAL lock_timeout = '5s';
-- Add diagnostics without rewriting the already-shipped alert registry seed.
INSERT INTO public.failure_registry(kind,token) VALUES
  ('code','cloud_grant_revoked'),('code','subscription_account_required')
  ON CONFLICT DO NOTHING;

CREATE TABLE public.cloud_rollout_controls (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  account_grants_enabled boolean NOT NULL DEFAULT false,
  retention_delete_enabled boolean NOT NULL DEFAULT false
);
INSERT INTO public.cloud_rollout_controls DEFAULT VALUES;
CREATE TABLE public.cloud_account_cohorts (
  account_id uuid PRIMARY KEY,
  enabled boolean NOT NULL DEFAULT false
);
-- No auth FK: deletion leaves only a deny record, never resurrectable authority.
-- 20261124095900 creates this same table first where the Cloud batch is held.
CREATE TABLE IF NOT EXISTS public.cloud_account_tombstones (
  account_id uuid PRIMARY KEY,
  retired_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE public.cloud_account_members (
  account_id uuid PRIMARY KEY,
  member_id uuid NOT NULL UNIQUE REFERENCES public.cloud_members(id)
);
CREATE TABLE public.cloud_account_billing (
  account_id uuid PRIMARY KEY,
  observed_ms bigint NOT NULL CHECK (observed_ms > 0),
  event_ms bigint NOT NULL DEFAULT 0,
  revision bigint NOT NULL DEFAULT 1,
  plan text NOT NULL CHECK (plan IN ('free','personal')),
  paid_until bigint NOT NULL,
  revoked_at bigint NOT NULL DEFAULT 0
);
CREATE TABLE public.cloud_update_outbox (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  account_id uuid NOT NULL,
  revision bigint NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  completed_at timestamptz,
  UNIQUE (account_id, revision)
);
CREATE INDEX cloud_update_pending ON public.cloud_update_outbox(id) WHERE completed_at IS NULL;
ALTER TABLE public.cloud_challenges ADD COLUMN account_id uuid;
-- Customer Info observations can tie while a newer provider event is accepted
-- by the existing writer. Preserve both cursors through the serving projection.
ALTER TABLE public.cloud_subscriptions ADD COLUMN account_event_ms bigint NOT NULL DEFAULT 0;

-- New operator ledgers have no table access, even for BYPASSRLS callers.
-- The existing serving tables retain their legacy privilege/policy boundary:
-- the relay still reads them directly, including with issuance disabled.
DO $$ DECLARE t text; BEGIN
  FOREACH t IN ARRAY ARRAY[
    'cloud_rollout_controls','cloud_account_cohorts',
    'cloud_account_tombstones','cloud_account_members','cloud_account_billing',
    'cloud_update_outbox'
  ] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY',t);
    EXECUTE format('DROP POLICY IF EXISTS live_device_session ON public.%I',t);
    EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC,anon,authenticated,service_role',t);
  END LOOP;
END $$;
REVOKE ALL ON SEQUENCE public.cloud_update_outbox_id_seq FROM PUBLIC,anon,authenticated,service_role;

CREATE FUNCTION public.cloud_rollout_state() RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$
  SELECT jsonb_build_object('account_grants_enabled',account_grants_enabled,
    'retention_delete_enabled',retention_delete_enabled)
  FROM public.cloud_rollout_controls WHERE singleton
$$;

CREATE FUNCTION public.cloud_read_challenge(p_id uuid) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$
  SELECT to_jsonb(c)||jsonb_build_object('challenge_id',c.id)
  FROM public.cloud_challenges c WHERE id=p_id AND expires_at>now()
$$;

-- Called only by the verified Customer Info writer's row trigger or bounded
-- reconciliation. SDK/webhook entitlement assertions never reach this writer.
CREATE FUNCTION public.cloud_project_billing(p public.user_subscriptions) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE prior public.cloud_account_billing; next_revision bigint; revoked bigint;
BEGIN
  LOCK TABLE public.account_deletion_receipts,public.account_deletion_tombstones IN ROW EXCLUSIVE MODE;
  IF p.billing_source IS DISTINCT FROM 'revenuecat'
     OR p.revenuecat_environment IS DISTINCT FROM 'production'
     OR p.revenuecat_observed_at_ms IS NULL OR p.revenuecat_observed_at_ms<=0
     OR p.plan_id NOT IN ('free','pro_monthly','pro_yearly') THEN RETURN; END IF;
  IF p.is_pro AND (p.revenuecat_entitlement_id IS DISTINCT FROM 'UnboundChat Pro'
     OR p.revenuecat_product_id NOT IN ('pro_subscription:monthly-plan','pro_subscription:yearly-plan','pro_yearly_web')
     OR p.revenuecat_product_id IS NULL OR p.plan_id='free') THEN RETURN; END IF;
  IF EXISTS(SELECT 1 FROM public.cloud_account_tombstones WHERE account_id=p.user_id)
     OR EXISTS(SELECT 1 FROM public.account_deletion_receipts WHERE user_id=p.user_id)
     OR EXISTS(SELECT 1 FROM public.account_deletion_tombstones WHERE user_id=p.user_id) THEN RETURN; END IF;
  PERFORM 1 FROM auth.users WHERE id=p.user_id FOR KEY SHARE;
  IF NOT FOUND THEN RETURN; END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('cloud-account:'||p.user_id,0));
  IF EXISTS(SELECT 1 FROM public.cloud_account_tombstones WHERE account_id=p.user_id)
     OR EXISTS(SELECT 1 FROM public.account_deletion_receipts WHERE user_id=p.user_id)
     OR EXISTS(SELECT 1 FROM public.account_deletion_tombstones WHERE user_id=p.user_id) THEN RETURN; END IF;
  SELECT * INTO prior FROM public.cloud_account_billing WHERE account_id=p.user_id FOR UPDATE;
  IF prior.account_id IS NOT NULL AND (p.revenuecat_observed_at_ms<prior.observed_ms
     OR coalesce(p.revenuecat_last_event_at_ms,0)<prior.event_ms
     OR (p.revenuecat_observed_at_ms=prior.observed_ms
         AND coalesce(p.revenuecat_last_event_at_ms,0)=prior.event_ms)) THEN RETURN; END IF;
  next_revision:=coalesce(prior.revision,0)+1;
  -- An ordinary expired term keeps its bounded Cloud grace. A verified absence
  -- before term end (refund/transfer) revokes immediately; no local inference.
  revoked:=CASE WHEN NOT p.is_pro AND prior.revoked_at>0 THEN prior.revoked_at
    WHEN NOT p.is_pro AND (p.subscription_expires_at IS NULL OR extract(epoch FROM p.subscription_expires_at)>extract(epoch FROM now()))
    THEN coalesce(nullif(prior.revoked_at,0),floor(least(p.revenuecat_observed_at_ms,coalesce(nullif(p.revenuecat_last_event_at_ms,0),p.revenuecat_observed_at_ms))/1000)) ELSE 0 END;
  INSERT INTO public.cloud_account_billing(account_id,observed_ms,event_ms,revision,plan,paid_until,revoked_at)
  VALUES(p.user_id,p.revenuecat_observed_at_ms,coalesce(p.revenuecat_last_event_at_ms,0),next_revision,
    CASE WHEN p.is_pro OR p.status='expired' OR prior.plan='personal' THEN 'personal' ELSE 'free' END,
    coalesce(floor(extract(epoch FROM p.subscription_expires_at))::bigint,prior.paid_until,0),revoked)
  ON CONFLICT(account_id) DO UPDATE SET observed_ms=EXCLUDED.observed_ms,event_ms=EXCLUDED.event_ms,
    revision=EXCLUDED.revision,plan=EXCLUDED.plan,paid_until=EXCLUDED.paid_until,revoked_at=EXCLUDED.revoked_at;
  INSERT INTO public.cloud_update_outbox(account_id,revision) VALUES(p.user_id,next_revision);
END $$;
CREATE FUNCTION public.cloud_billing_changed() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN PERFORM public.cloud_project_billing(NEW); RETURN NEW; END $$;
CREATE TRIGGER cloud_verified_billing_changed AFTER INSERT OR UPDATE ON public.user_subscriptions
  FOR EACH ROW EXECUTE FUNCTION public.cloud_billing_changed();

CREATE FUNCTION public.cloud_retire_account(p_account uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('cloud-account:'||p_account,0));
  INSERT INTO public.cloud_account_tombstones(account_id) VALUES(p_account) ON CONFLICT DO NOTHING;
  UPDATE public.cloud_subscriptions SET revoked_at=floor(extract(epoch FROM now())),grant_version=grant_version+1
    WHERE id IN (SELECT m.family_id FROM public.cloud_members m JOIN public.cloud_account_members a ON a.member_id=m.id WHERE a.account_id=p_account);
  UPDATE public.cloud_devices SET revoked=true WHERE member_id IN
    (SELECT member_id FROM public.cloud_account_members WHERE account_id=p_account);
  UPDATE public.cloud_members SET revoked=true WHERE id IN
    (SELECT member_id FROM public.cloud_account_members WHERE account_id=p_account);
  DELETE FROM public.cloud_challenges WHERE account_id=p_account;
  DELETE FROM public.cloud_account_billing WHERE account_id=p_account;
  DELETE FROM public.cloud_update_outbox WHERE account_id=p_account;
  DELETE FROM public.cloud_account_cohorts WHERE account_id=p_account;
  DELETE FROM public.cloud_account_members WHERE account_id=p_account;
END $$;
CREATE FUNCTION public.cloud_account_deleted() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
  IF TG_TABLE_SCHEMA='auth' THEN PERFORM public.cloud_retire_account(OLD.id); RETURN OLD;
  ELSE PERFORM public.cloud_retire_account(NEW.user_id); RETURN NEW; END IF;
END $$;
-- Begin-deletion freezes authority immediately, including while auth still exists.
CREATE TRIGGER cloud_account_deletion_started AFTER INSERT ON public.account_deletion_receipts
  FOR EACH ROW EXECUTE FUNCTION public.cloud_account_deleted();
CREATE TRIGGER cloud_account_auth_deleted BEFORE DELETE ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.cloud_account_deleted();

CREATE FUNCTION public.cloud_require_account(p_account uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
  -- Same table order as billing/deletion. Concurrent deletion cannot pass this
  -- check and commit between enrollment's proof consumption and membership.
  LOCK TABLE public.account_deletion_receipts,public.account_deletion_tombstones IN ROW EXCLUSIVE MODE;
  PERFORM 1 FROM auth.users WHERE id=p_account FOR KEY SHARE;
  IF NOT FOUND OR EXISTS(SELECT 1 FROM public.cloud_account_tombstones WHERE account_id=p_account)
    OR EXISTS(SELECT 1 FROM public.account_deletion_receipts WHERE user_id=p_account)
    OR EXISTS(SELECT 1 FROM public.account_deletion_tombstones WHERE user_id=p_account) THEN
    RAISE EXCEPTION 'cloud_account_retired';
  END IF;
  IF NOT EXISTS(SELECT 1 FROM public.cloud_rollout_controls WHERE account_grants_enabled)
    OR NOT EXISTS(SELECT 1 FROM public.cloud_account_cohorts WHERE account_id=p_account AND enabled) THEN
    RAISE EXCEPTION 'cloud_cohort_disabled';
  END IF;
END $$;

CREATE FUNCTION public.cloud_account_challenge(p_account uuid,p_key text,p_action text,p_payload text,p_nonce text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE result jsonb;
BEGIN
  PERFORM public.cloud_require_account(p_account);
  IF p_action NOT IN ('enroll','grant') THEN RAISE EXCEPTION 'cloud_action_invalid'; END IF;
  result:=public.cloud_create_challenge(p_key,p_action,'{}',p_payload,p_nonce);
  UPDATE public.cloud_challenges SET account_id=p_account WHERE id=(result->>'challenge_id')::uuid;
  RETURN result;
END $$;

-- Retry and application are one SQL transaction: crash/rollback leaves pending
-- rows; newer projections supersede stale work. No external mutation to replay.
CREATE FUNCTION public.cloud_process_updates(p_limit int DEFAULT 100) RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE job public.cloud_update_outbox; b public.cloud_account_billing; processed int:=0;
BEGIN
  IF p_limit<1 OR p_limit>1000 THEN RAISE EXCEPTION 'cloud_batch_invalid'; END IF;
  FOR job IN SELECT * FROM public.cloud_update_outbox WHERE completed_at IS NULL ORDER BY id LIMIT p_limit LOOP
    -- Account lock precedes queue/billing/pool rows, matching retirement and
    -- projection; a deletion never deadlocks against a claimed outbox row.
    PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('cloud-account:'||job.account_id,0));
    PERFORM 1 FROM public.cloud_update_outbox WHERE id=job.id AND completed_at IS NULL FOR UPDATE SKIP LOCKED;
    IF NOT FOUND THEN CONTINUE; END IF;
    SELECT * INTO b FROM public.cloud_account_billing WHERE account_id=job.account_id FOR UPDATE;
    IF b.revision=job.revision AND NOT EXISTS(SELECT 1 FROM public.cloud_account_tombstones WHERE account_id=job.account_id) THEN
      UPDATE public.cloud_subscriptions SET plan=b.plan,paid_until=b.paid_until,revoked_at=b.revoked_at,
        observed_ms=b.observed_ms,account_event_ms=b.event_ms,grant_version=grant_version+1
        WHERE id IN (SELECT m.family_id FROM public.cloud_members m JOIN public.cloud_account_members a ON a.member_id=m.id WHERE a.account_id=job.account_id)
        AND (observed_ms<b.observed_ms OR (observed_ms=b.observed_ms AND account_event_ms<b.event_ms));
    END IF;
    UPDATE public.cloud_update_outbox SET completed_at=now() WHERE id=job.id;
    processed:=processed+1;
  END LOOP;
  RETURN processed;
END $$;

CREATE FUNCTION public.cloud_account_consume(p_account uuid,p_challenge uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE c public.cloud_challenges; d public.cloud_devices; m public.cloud_members; s public.cloud_subscriptions;
  b public.cloud_account_billing; member uuid; family uuid; max_devices int;
BEGIN
  PERFORM public.cloud_require_account(p_account);
  SELECT * INTO c FROM public.cloud_challenges WHERE id=p_challenge AND account_id=p_account AND expires_at>now();
  IF NOT FOUND THEN RAISE EXCEPTION 'cloud_account_scope'; END IF;
  -- Discover the key without locking a challenge row: retirement takes the
  -- account lock before removing challenges, so reversing that order deadlocks.
  -- Match legacy device operations; one physical key cannot join two accounts.
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(c.device_key,11));
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('cloud-account:'||p_account,0));
  -- Retirement/cohort state may have committed while this proof waited.
  PERFORM public.cloud_require_account(p_account);
  DELETE FROM public.cloud_challenges WHERE id=p_challenge AND account_id=p_account AND expires_at>now() RETURNING * INTO c;
  IF NOT FOUND THEN RAISE EXCEPTION 'cloud_account_scope'; END IF;
  SELECT * INTO d FROM public.cloud_devices WHERE device_key=c.device_key FOR UPDATE;
  SELECT member_id INTO member FROM public.cloud_account_members WHERE account_id=p_account;
  IF member IS NULL THEN
    INSERT INTO public.cloud_subscriptions DEFAULT VALUES RETURNING id INTO family;
    INSERT INTO public.cloud_members(family_id,is_owner) VALUES(family,true) RETURNING id INTO member;
    INSERT INTO public.cloud_account_members VALUES(p_account,member);
  END IF;
  IF d.device_key IS NOT NULL AND d.member_id<>member THEN RAISE EXCEPTION 'cloud_device_already_bound'; END IF;
  SELECT * INTO m FROM public.cloud_members WHERE id=member;
  SELECT * INTO s FROM public.cloud_subscriptions WHERE id=m.family_id FOR UPDATE;
  SELECT * INTO b FROM public.cloud_account_billing WHERE account_id=p_account;
  IF b.account_id IS NOT NULL AND (b.observed_ms>s.observed_ms
     OR (b.observed_ms=s.observed_ms AND b.event_ms>s.account_event_ms)) THEN
    UPDATE public.cloud_subscriptions SET plan=b.plan,paid_until=b.paid_until,revoked_at=b.revoked_at,
      observed_ms=b.observed_ms,account_event_ms=b.event_ms,grant_version=grant_version+1 WHERE id=s.id RETURNING * INTO s;
  END IF;
  IF m.revoked OR coalesce(d.revoked,false) THEN RETURN jsonb_build_object('status','revoked'); END IF;
  max_devices:=CASE WHEN s.plan<>'free' AND s.revoked_at=0 AND s.paid_until+604800>extract(epoch FROM now()) THEN 10 ELSE 2 END;
  IF d.device_key IS NULL THEN
    IF c.action<>'enroll' THEN RAISE EXCEPTION 'cloud_device_unenrolled'; END IF;
    IF (SELECT count(*) FROM public.cloud_devices WHERE member_id=member AND NOT revoked)>=max_devices THEN RAISE EXCEPTION 'cloud_device_limit'; END IF;
    INSERT INTO public.cloud_devices VALUES(c.device_key,member,false);
  END IF;
  RETURN jsonb_build_object('family_id',s.id,'member_id',member,'device_key',c.device_key,
    'grant_version',s.grant_version,'plan',s.plan,'paid_until',s.paid_until,'revoked_at',s.revoked_at);
END $$;

CREATE FUNCTION public.cloud_reconcile_billing(p_limit int DEFAULT 100) RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE row public.user_subscriptions; n int:=0;
BEGIN
  IF p_limit<1 OR p_limit>1000 THEN RAISE EXCEPTION 'cloud_batch_invalid'; END IF;
  FOR row IN SELECT u.* FROM public.user_subscriptions u LEFT JOIN public.cloud_account_billing b ON b.account_id=u.user_id
    WHERE u.billing_source='revenuecat' AND u.plan_id IN ('free','pro_monthly','pro_yearly')
      AND (u.revenuecat_observed_at_ms>coalesce(b.observed_ms,0)
        OR (u.revenuecat_observed_at_ms=b.observed_ms AND coalesce(u.revenuecat_last_event_at_ms,0)>b.event_ms))
      AND NOT EXISTS(SELECT 1 FROM public.cloud_account_tombstones t WHERE t.account_id=u.user_id)
      AND NOT EXISTS(SELECT 1 FROM public.account_deletion_receipts r WHERE r.user_id=u.user_id)
      AND NOT EXISTS(SELECT 1 FROM public.account_deletion_tombstones t WHERE t.user_id=u.user_id)
    ORDER BY u.user_id LIMIT p_limit LOOP
    PERFORM public.cloud_project_billing(row); n:=n+1;
  END LOOP;
  RETURN n;
END $$;

-- Maintenance remains inert until operator activation. The existing RevenueCat
-- reconciliation script feeds the same ordered writer for provider refreshes;
-- this job repairs local projection gaps and retries transactional Cloud work.
CREATE FUNCTION public.cloud_account_maintenance() RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
  IF NOT EXISTS(SELECT 1 FROM public.cloud_rollout_controls WHERE account_grants_enabled) THEN RETURN; END IF;
  PERFORM public.cloud_reconcile_billing(100);
  PERFORM public.cloud_process_updates(100);
END $$;
SELECT cron.schedule('cloud-account-maintenance','* * * * *','SELECT public.cloud_account_maintenance()');

-- Only Edge operators invoke RPCs. Trigger helpers remain owner-only.
DO $$ DECLARE f record; BEGIN
  FOR f IN SELECT p.oid::regprocedure AS signature,p.proname FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public' AND p.proname LIKE 'cloud_%' LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC,anon,authenticated,service_role',f.signature);
    IF f.proname IN ('cloud_create_challenge','cloud_consume_operation','cloud_read_challenge',
      'cloud_account_challenge','cloud_account_consume','cloud_process_updates','cloud_reconcile_billing','cloud_rollout_state') THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role',f.signature);
    END IF;
  END LOOP;
END $$;
-- The installed job is inert by default; it neither deletes retention nor
-- calls an external service. Operator-only RPCs are bounded and safe to retry.
NOTIFY pgrst, 'reload schema';
COMMIT;
