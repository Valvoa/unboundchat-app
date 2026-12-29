-- SPDX-License-Identifier: MIT
-- User Subscriptions Table
-- Stores subscription status synced from RevenueCat via webhooks

CREATE TABLE IF NOT EXISTS public.user_subscriptions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,

  -- RevenueCat integration
  revenuecat_app_user_id TEXT,

  -- Subscription details
  plan_id TEXT DEFAULT 'free',           -- 'free', 'pro_monthly', 'pro_yearly'
  is_pro BOOLEAN DEFAULT FALSE,          -- Quick check flag

  -- Subscription dates
  subscription_started_at TIMESTAMPTZ,
  subscription_expires_at TIMESTAMPTZ,
  subscription_renewed_at TIMESTAMPTZ,

  -- Platform info
  original_purchase_platform TEXT,       -- 'play_store', 'stripe', 'app_store'
  current_store TEXT,                    -- Current store for subscription

  -- Status
  status TEXT DEFAULT 'none',            -- 'none', 'active', 'cancelled', 'expired', 'grace_period'
  auto_renew_enabled BOOLEAN DEFAULT FALSE,

  -- Promotional/Override access (for beta testers, friends, lifetime promos)
  has_promo_access BOOLEAN DEFAULT FALSE,        -- Override: grants Pro regardless of subscription
  promo_access_reason TEXT,                      -- Why they have promo access (e.g., 'beta_tester', 'lifetime', 'friend')
  promo_access_expires_at TIMESTAMPTZ,           -- Optional: when promo access expires (null = forever)
  promo_granted_by TEXT,                         -- Who granted the promo (admin email/id)
  promo_granted_at TIMESTAMPTZ,                  -- When promo was granted

  -- Metadata
  created_at TIMESTAMPTZ DEFAULT NOW(),
  updated_at TIMESTAMPTZ DEFAULT NOW(),

  -- Ensure one subscription record per user
  UNIQUE(user_id)
);

-- Enable Row Level Security
ALTER TABLE public.user_subscriptions ENABLE ROW LEVEL SECURITY;

-- Users can view their own subscription
CREATE POLICY "Users can view own subscription"
  ON public.user_subscriptions
  FOR SELECT
  USING (auth.uid() = user_id);

-- Users can insert their own subscription (for initial record creation)
CREATE POLICY "Users can insert own subscription"
  ON public.user_subscriptions
  FOR INSERT
  WITH CHECK (auth.uid() = user_id);

-- Note: UPDATE is handled by service role (Edge Functions with webhook auth)
-- Users cannot directly update their subscription status for security

-- Indexes for faster lookups
CREATE INDEX IF NOT EXISTS idx_user_subscriptions_user_id
  ON public.user_subscriptions(user_id);

CREATE INDEX IF NOT EXISTS idx_user_subscriptions_revenuecat_id
  ON public.user_subscriptions(revenuecat_app_user_id);

CREATE INDEX IF NOT EXISTS idx_user_subscriptions_status
  ON public.user_subscriptions(status);

-- Function to auto-update updated_at timestamp
CREATE OR REPLACE FUNCTION public.update_updated_at_column()
RETURNS TRIGGER AS $$
BEGIN
  NEW.updated_at = NOW();
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- Trigger to auto-update updated_at
CREATE TRIGGER update_user_subscriptions_updated_at
  BEFORE UPDATE ON public.user_subscriptions
  FOR EACH ROW
  EXECUTE FUNCTION public.update_updated_at_column();

-- Grant access to authenticated users
GRANT SELECT, INSERT ON public.user_subscriptions TO authenticated;

-- Grant full access to service role (for Edge Functions)
GRANT ALL ON public.user_subscriptions TO service_role;

-- ============================================================
-- PROMO ACCESS MANAGEMENT FUNCTIONS
-- Use these to grant/revoke free Pro access to specific users
-- ============================================================

-- Grant promo access to a user by email
-- Usage: SELECT grant_promo_access_by_email('user@example.com', 'beta_tester', NULL, 'admin@company.com');
CREATE OR REPLACE FUNCTION public.grant_promo_access_by_email(
  user_email TEXT,
  reason TEXT DEFAULT 'promo',
  expires_at TIMESTAMPTZ DEFAULT NULL,
  granted_by TEXT DEFAULT 'admin'
)
RETURNS BOOLEAN AS $$
DECLARE
  target_user_id UUID;
BEGIN
  -- Find user ID from email
  SELECT id INTO target_user_id
  FROM auth.users
  WHERE email = user_email;

  IF target_user_id IS NULL THEN
    RAISE EXCEPTION 'User with email % not found', user_email;
  END IF;

  -- Upsert subscription record with promo access
  INSERT INTO public.user_subscriptions (
    user_id,
    has_promo_access,
    promo_access_reason,
    promo_access_expires_at,
    promo_granted_by,
    promo_granted_at
  ) VALUES (
    target_user_id,
    TRUE,
    reason,
    expires_at,
    granted_by,
    NOW()
  )
  ON CONFLICT (user_id) DO UPDATE SET
    has_promo_access = TRUE,
    promo_access_reason = reason,
    promo_access_expires_at = expires_at,
    promo_granted_by = granted_by,
    promo_granted_at = NOW(),
    updated_at = NOW();

  RETURN TRUE;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- Grant promo access by user ID
-- Usage: SELECT grant_promo_access('uuid-here', 'lifetime');
CREATE OR REPLACE FUNCTION public.grant_promo_access(
  target_user_id UUID,
  reason TEXT DEFAULT 'promo',
  expires_at TIMESTAMPTZ DEFAULT NULL,
  granted_by TEXT DEFAULT 'admin'
)
RETURNS BOOLEAN AS $$
BEGIN
  INSERT INTO public.user_subscriptions (
    user_id,
    has_promo_access,
    promo_access_reason,
    promo_access_expires_at,
    promo_granted_by,
    promo_granted_at
  ) VALUES (
    target_user_id,
    TRUE,
    reason,
    expires_at,
    granted_by,
    NOW()
  )
  ON CONFLICT (user_id) DO UPDATE SET
    has_promo_access = TRUE,
    promo_access_reason = reason,
    promo_access_expires_at = expires_at,
    promo_granted_by = granted_by,
    promo_granted_at = NOW(),
    updated_at = NOW();

  RETURN TRUE;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- Revoke promo access from a user
-- Usage: SELECT revoke_promo_access_by_email('user@example.com');
CREATE OR REPLACE FUNCTION public.revoke_promo_access_by_email(user_email TEXT)
RETURNS BOOLEAN AS $$
DECLARE
  target_user_id UUID;
BEGIN
  SELECT id INTO target_user_id
  FROM auth.users
  WHERE email = user_email;

  IF target_user_id IS NULL THEN
    RAISE EXCEPTION 'User with email % not found', user_email;
  END IF;

  UPDATE public.user_subscriptions
  SET
    has_promo_access = FALSE,
    promo_access_reason = NULL,
    promo_access_expires_at = NULL,
    updated_at = NOW()
  WHERE user_id = target_user_id;

  RETURN TRUE;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- Revoke promo access by user ID
CREATE OR REPLACE FUNCTION public.revoke_promo_access(target_user_id UUID)
RETURNS BOOLEAN AS $$
BEGIN
  UPDATE public.user_subscriptions
  SET
    has_promo_access = FALSE,
    promo_access_reason = NULL,
    promo_access_expires_at = NULL,
    updated_at = NOW()
  WHERE user_id = target_user_id;

  RETURN TRUE;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- List all users with promo access
-- Usage: SELECT * FROM list_promo_users();
CREATE OR REPLACE FUNCTION public.list_promo_users()
RETURNS TABLE (
  user_id UUID,
  email TEXT,
  promo_reason TEXT,
  expires_at TIMESTAMPTZ,
  granted_by TEXT,
  granted_at TIMESTAMPTZ
) AS $$
BEGIN
  RETURN QUERY
  SELECT
    s.user_id,
    u.email,
    s.promo_access_reason,
    s.promo_access_expires_at,
    s.promo_granted_by,
    s.promo_granted_at
  FROM public.user_subscriptions s
  JOIN auth.users u ON s.user_id = u.id
  WHERE s.has_promo_access = TRUE
    AND (s.promo_access_expires_at IS NULL OR s.promo_access_expires_at > NOW())
  ORDER BY s.promo_granted_at DESC;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- Grant execute permission to service role only
REVOKE ALL ON FUNCTION public.grant_promo_access_by_email FROM PUBLIC;
REVOKE ALL ON FUNCTION public.grant_promo_access FROM PUBLIC;
REVOKE ALL ON FUNCTION public.revoke_promo_access_by_email FROM PUBLIC;
REVOKE ALL ON FUNCTION public.revoke_promo_access FROM PUBLIC;
REVOKE ALL ON FUNCTION public.list_promo_users FROM PUBLIC;

GRANT EXECUTE ON FUNCTION public.grant_promo_access_by_email TO service_role;
GRANT EXECUTE ON FUNCTION public.grant_promo_access TO service_role;
GRANT EXECUTE ON FUNCTION public.revoke_promo_access_by_email TO service_role;
GRANT EXECUTE ON FUNCTION public.revoke_promo_access TO service_role;
GRANT EXECUTE ON FUNCTION public.list_promo_users TO service_role;
