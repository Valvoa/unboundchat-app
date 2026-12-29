-- SPDX-License-Identifier: MIT
CREATE TABLE public.admin_operation_events (
  event_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  operation_id UUID NOT NULL,
  actor_user_id UUID NOT NULL,
  action TEXT NOT NULL CHECK (action IN ('promo.grant', 'promo.revoke', 'user.delete')),
  stage TEXT NOT NULL CHECK (stage IN ('attempted', 'succeeded', 'failed')),
  target_user_id UUID,
  target_ref TEXT,
  error_code TEXT,
  metadata JSONB NOT NULL DEFAULT '{}'::jsonb
    CHECK (jsonb_typeof(metadata) = 'object'),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT admin_operation_events_target_shape CHECK (
    (action IN ('promo.grant', 'promo.revoke')
      AND target_user_id IS NULL
      AND target_ref IS NOT NULL
      AND target_ref ~ '^[0-9a-f]{64}$')
    OR
    (action = 'user.delete'
      AND target_user_id IS NOT NULL
      AND target_ref IS NULL)
  ),
  CONSTRAINT admin_operation_events_error_shape CHECK (
    (stage = 'failed'
      AND error_code IS NOT NULL
      AND error_code ~ '^[A-Z][A-Z0-9_]{0,63}$')
    OR
    (stage IN ('attempted', 'succeeded') AND error_code IS NULL)
  )
);

CREATE INDEX admin_operation_events_operation_chronology_idx
  ON public.admin_operation_events (operation_id, created_at, event_id);

CREATE INDEX admin_operation_events_actor_action_chronology_idx
  ON public.admin_operation_events (actor_user_id, action, created_at DESC, event_id);

ALTER TABLE public.admin_operation_events ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.admin_operation_events FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT, INSERT ON TABLE public.admin_operation_events TO service_role;
