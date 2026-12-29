-- SPDX-License-Identifier: MIT
-- Grant sync writes to Apple clients per request, behind a server-side switch.
--
-- Product decision (2026-07-17): the iOS/macOS build is pure BYOK. It sells
-- nothing, so it has no RevenueCat entitlement, no trial and no promo row, and
-- therefore fails every branch of public.can_user_sync — every sync write from
-- an Apple device is denied with 42501 while the client correctly reports full
-- access. This migration adds the one missing branch.
--
-- Mechanism: the client asserts its platform in a request-scoped
-- `x-unbound-platform` header, which PostgREST exposes (lowercased) in the
-- `request.headers` GUC. The grant is evaluated per request, so nothing is
-- persisted on the account: an Apple-created account gives an Android device on
-- the same account no write access whatsoever, and revocation is immediate.
--
-- The header selects the rule for the platform of the request. Builds for other
-- platforms send their own name and do not take this branch.
--
--
--
--
--
--
--
-- Shape: this is deliberately the structural successor of the old launch-promo
-- branch (20260302_launch_promo_sync_access.sql, dropped from the gate by
-- 20260705_sync_agent_memories.sql) — an early `IF ... RETURN TRUE` placed
-- after the mandatory write-format guard. It does not inherit its semantics:
-- the promo branch was account-wide, platform-blind and time-boxed by a
-- compiled-in constant. This one is per-request, platform-scoped, and switched
-- off from the server.
--
-- Backward compatibility: purely additive. Clients at or below 1.5.135 send no
-- `x-unbound-platform` header, so the lookup yields NULL, the branch is skipped
-- and can_user_sync behaves byte-identically to 20260726120000 for every
-- existing client on every platform.
--
-- Read side is unchanged on purpose: SELECT policies never called
-- can_user_sync (20260803120000_hoist_sync_rls_helpers.sql), so an Android
-- device on an Apple-created account can still pull rows the Apple device
-- pushed. It cannot write. Accepted; closing it is a separate, larger change.
--
-- Scope: only the new branch changes. Every other branch of can_user_sync, and
-- the function's attributes, are byte-identical to the deployed 20260726120000
-- definition. CREATE OR REPLACE preserves the function OID, so the hoisted
-- `(SELECT public.can_user_sync(...))` InitPlans installed by 20260803120000
-- keep working and no policy is re-pointed — deliberately no ALTER POLICY here
-- (that is what deadlocked in 20260803120000).

BEGIN;

-- Kill switch. Single row, service-role only.
CREATE TABLE IF NOT EXISTS public.sync_entitlement_config (
  id BOOLEAN PRIMARY KEY DEFAULT TRUE CHECK (id),
  apple_byok_free_sync_enabled BOOLEAN NOT NULL DEFAULT TRUE,
  -- Optional cutoff. NULL means "no cutoff"; a timestamp turns the grant into
  -- a grace period that lapses without a further UPDATE.
  apple_byok_free_sync_until TIMESTAMPTZ,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

INSERT INTO public.sync_entitlement_config (
  id,
  apple_byok_free_sync_enabled,
  apple_byok_free_sync_until
) VALUES (TRUE, TRUE, NULL)
ON CONFLICT (id) DO NOTHING;

-- No policies: RLS on with an empty policy set denies anon and authenticated
-- outright, and service_role bypasses RLS. The switch state is never readable
-- by a client, so it cannot be probed.
ALTER TABLE public.sync_entitlement_config ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.sync_entitlement_config FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.stamp_sync_entitlement_config()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  NEW.updated_at := pg_catalog.now();
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.stamp_sync_entitlement_config()
  FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS stamp_sync_entitlement_config
  ON public.sync_entitlement_config;
CREATE TRIGGER stamp_sync_entitlement_config
BEFORE UPDATE ON public.sync_entitlement_config
FOR EACH ROW
EXECUTE FUNCTION public.stamp_sync_entitlement_config();

-- can_user_sync is SECURITY INVOKER and runs as `authenticated`, which has no
-- SELECT on the config table by design. This narrow SECURITY DEFINER reader is
-- the only thing that can read it. COALESCE(..., FALSE) makes a missing row
-- fail closed, matching the rest of the sync gate.
CREATE OR REPLACE FUNCTION public.apple_byok_free_sync_enabled()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(
    (
      SELECT config.apple_byok_free_sync_enabled
         AND (
           config.apple_byok_free_sync_until IS NULL
           OR config.apple_byok_free_sync_until > pg_catalog.now()
         )
      FROM public.sync_entitlement_config AS config
      LIMIT 1
    ),
    FALSE
  )
$$;

REVOKE ALL ON FUNCTION public.apple_byok_free_sync_enabled() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.apple_byok_free_sync_enabled() TO authenticated;

CREATE OR REPLACE FUNCTION public.can_user_sync(check_user_id UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  sub RECORD;
  current_user_id UUID := auth.uid();
  has_verified_active_billing BOOLEAN := FALSE;
  has_verified_expired_billing BOOLEAN := FALSE;
  request_platform TEXT;
BEGIN
  IF current_user_id IS NULL OR current_user_id <> check_user_id THEN
    RETURN FALSE;
  END IF;

  IF NOT public.is_sync_write_format_compatible(check_user_id) THEN
    RETURN FALSE;
  END IF;

  -- Apple pure-BYOK grant. Placed after the write-format guard so format
  -- compatibility and every revision guard still apply to Apple writes, and
  -- before the user_subscriptions SELECT so an Apple account with no
  -- subscription row at all is granted instead of hitting `IF NOT FOUND`.
  --
  -- request.headers is unset outside a PostgREST request (cron, psql,
  -- service-role jobs) and may hold a non-JSON value, so the cast is guarded:
  -- a raising cast must not turn into a denial of service for the whole gate.
  BEGIN
    request_platform :=
      pg_catalog.current_setting('request.headers', TRUE)::pg_catalog.json
        ->> 'x-unbound-platform';
  EXCEPTION WHEN OTHERS THEN
    request_platform := NULL;
  END;

  -- Exact match only. No trimming, no case folding: the client sends one of a
  -- fixed vocabulary verbatim, and anything else — including 'IOS', ' ios ' or
  -- arbitrary attacker-supplied text — is not a platform this branch knows.
  IF request_platform IN ('ios', 'macos')
     AND public.apple_byok_free_sync_enabled() THEN
    RETURN TRUE;
  END IF;

  SELECT
    is_pro,
    plan_id,
    status,
    subscription_expires_at,
    has_promo_access,
    promo_access_expires_at,
    trial_expires_at,
    trial_started_at,
    billing_source,
    billing_verified_at,
    revenuecat_product_id,
    revenuecat_entitlement_id,
    revenuecat_environment,
    revenuecat_observed_at_ms
  INTO sub
  FROM public.user_subscriptions
  WHERE user_id = check_user_id;

  IF NOT FOUND THEN
    RETURN FALSE;
  END IF;

  has_verified_active_billing :=
    sub.billing_source = 'revenuecat' AND
    sub.billing_verified_at IS NOT NULL AND
    sub.revenuecat_environment = 'production' AND
    (
      (sub.plan_id = 'pro_monthly' AND
       sub.revenuecat_product_id = 'pro_subscription:monthly-plan')
      OR
      (sub.plan_id = 'pro_yearly' AND
       sub.revenuecat_product_id IN (
         'pro_subscription:yearly-plan',
         'pro_yearly_web'
       ))
    ) AND
    sub.is_pro = TRUE AND
    sub.status IN ('active', 'cancelled', 'grace_period') AND
    sub.revenuecat_entitlement_id = 'UnboundChat Pro' AND
    sub.revenuecat_observed_at_ms IS NOT NULL AND
    sub.revenuecat_observed_at_ms > 0 AND
    sub.subscription_expires_at IS NOT NULL AND
    sub.subscription_expires_at > pg_catalog.now();

  IF has_verified_active_billing THEN
    RETURN TRUE;
  END IF;

  has_verified_expired_billing :=
    sub.billing_source = 'revenuecat' AND
    sub.billing_verified_at IS NOT NULL AND
    sub.revenuecat_environment = 'production' AND
    sub.plan_id = 'free' AND
    sub.is_pro = FALSE AND
    sub.status = 'expired' AND
    sub.revenuecat_product_id IN (
      'pro_subscription:monthly-plan',
      'pro_subscription:yearly-plan',
      'pro_yearly_web'
    ) AND
    sub.revenuecat_entitlement_id = 'UnboundChat Pro' AND
    sub.revenuecat_observed_at_ms IS NOT NULL AND
    sub.revenuecat_observed_at_ms > 0 AND
    sub.subscription_expires_at IS NOT NULL AND
    sub.subscription_expires_at <= pg_catalog.now();

  IF sub.has_promo_access = TRUE AND (
    sub.promo_access_expires_at IS NULL OR
    sub.promo_access_expires_at > pg_catalog.now()
  ) THEN
    RETURN TRUE;
  END IF;

  -- Trial branch. A concrete, unexpired trial_expires_at now grants sync for
  -- any plan_id, because RevenueCat pins plan_id to 'free' for every
  -- non-paying account. status is still checked, so a lapsed paid subscriber
  -- ('expired') falls through to the grace branch below instead of silently
  -- reviving an old trial.
  --
  -- The open-ended trial_expires_at IS NULL case stays restricted to
  -- plan_id = 'trial'. That shape only exists on grandfathered pre-RevenueCat
  -- rows and already passed this gate; admitting it for any plan_id would turn
  -- a legacy quirk into an unbounded entitlement.
  IF sub.trial_started_at IS NOT NULL
     AND sub.status IN ('none', 'active')
     AND (
       sub.trial_expires_at > pg_catalog.now()
       OR (sub.trial_expires_at IS NULL AND sub.plan_id = 'trial')
     )
  THEN
    RETURN TRUE;
  END IF;

  IF has_verified_expired_billing AND
     sub.subscription_expires_at + INTERVAL '7 days' > pg_catalog.now() THEN
    RETURN TRUE;
  END IF;

  IF sub.has_promo_access = FALSE AND
     sub.promo_access_expires_at IS NOT NULL AND
     sub.promo_access_expires_at + INTERVAL '7 days' > pg_catalog.now() THEN
    RETURN TRUE;
  END IF;

  RETURN FALSE;
END;
$$;

REVOKE ALL ON FUNCTION public.can_user_sync(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_user_sync(UUID) TO authenticated;

COMMIT;
