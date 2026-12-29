-- SPDX-License-Identifier: MIT
-- Bound refresh work and retain completed delivery evidence for seven days.
BEGIN;
SET LOCAL lock_timeout = '5s';

CREATE OR REPLACE FUNCTION public.cloud_project_billing(p public.user_subscriptions) RETURNS void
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
    THEN coalesce(nullif(prior.revoked_at,0),floor((CASE WHEN coalesce(p.revenuecat_last_event_at_ms,0)>coalesce(prior.event_ms,0)
      THEN least(p.revenuecat_observed_at_ms,p.revenuecat_last_event_at_ms)
      ELSE p.revenuecat_observed_at_ms END)/1000)) ELSE 0 END;
  INSERT INTO public.cloud_account_billing(account_id,observed_ms,event_ms,revision,plan,paid_until,revoked_at)
  VALUES(p.user_id,p.revenuecat_observed_at_ms,coalesce(p.revenuecat_last_event_at_ms,0),next_revision,
    CASE WHEN p.is_pro OR p.status='expired' OR prior.plan='personal' THEN 'personal' ELSE 'free' END,
    coalesce(floor(extract(epoch FROM p.subscription_expires_at))::bigint,prior.paid_until,0),revoked)
  ON CONFLICT(account_id) DO UPDATE SET observed_ms=EXCLUDED.observed_ms,event_ms=EXCLUDED.event_ms,
    revision=EXCLUDED.revision,plan=EXCLUDED.plan,paid_until=EXCLUDED.paid_until,revoked_at=EXCLUDED.revoked_at;
  -- Delivery reads the latest ledger under this same account lock. Older pending
  -- revisions carry no independent delta and can be removed transactionally.
  DELETE FROM public.cloud_update_outbox WHERE account_id=p.user_id AND completed_at IS NULL;
  INSERT INTO public.cloud_update_outbox(account_id,revision) VALUES(p.user_id,next_revision);
END $$;

CREATE OR REPLACE FUNCTION public.cloud_account_maintenance() RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
  -- Bounded retention also runs while grants are disabled; it cannot grant access.
  DELETE FROM public.cloud_update_outbox WHERE id IN (
    SELECT id FROM public.cloud_update_outbox
    WHERE completed_at < now()-interval '7 days'
    ORDER BY completed_at,id LIMIT 1000
  );
  IF NOT EXISTS(SELECT 1 FROM public.cloud_rollout_controls WHERE account_grants_enabled) THEN RETURN; END IF;
  PERFORM public.cloud_reconcile_billing(100);
  PERFORM public.cloud_process_updates(100);
END $$;

COMMIT;
