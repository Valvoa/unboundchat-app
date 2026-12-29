// SPDX-License-Identifier: MIT
// Payloads in the exact shape the SQL functions return (see the PGlite
// contract tests in supabase/functions/_shared/admin_console_refresh_migration_test.ts).

export const USER_A = '00000000-0000-4000-8000-000000000001';
export const USER_B = '00000000-0000-4000-8000-000000000002';

const window30 = { days: 30, start_date: '2026-08-26', end_date_exclusive: '2026-09-25' };

export const funnelPayload = {
  window: window30,
  steps: [
    { step: 'install', devices: 120 },
    { step: 'first_conversation', devices: 80 },
    { step: 'first_message', devices: 60 },
  ],
  api_key_added: 12,
  cohorts: [
    { week_start: '2026-09-21', installs: 40, first_conversation: 30, first_message: 20, api_key_added: 4 },
    { week_start: '2026-09-14', installs: 80, first_conversation: 50, first_message: 40, api_key_added: 8 },
  ],
};

// What admin_get_funnel_stats returns: the shape that crashed the old page.
export const legacyWeeklyFunnel = [
  {
    week_start: '2026-09-21', installs: 9, api_key_added: 1, first_message: 3,
    first_conversation: 4, install_to_apikey_pct: 11.1, apikey_to_message_pct: 300,
    message_to_conv_pct: 133.3,
  },
];

export const subscriptionPayload = {
  as_of: '2026-09-24T12:00:00+00:00',
  total_users: 12,
  buckets: { paying: 2, promo: 2, trial: 1, grace: 2, free: 5 },
  paying_by_plan: [{ key: 'pro_monthly', count: 1 }, { key: 'pro_yearly', count: 1 }],
  paying_by_store: [{ key: 'play_store', count: 2 }],
  paying_by_status: [{ key: 'active', count: 1 }, { key: 'cancelled', count: 1 }],
  unverified_pro_rows: 3,
  sandbox_rows: 1,
  orphan_subscription_rows: 1,
  apple_byok_free_sync: false,
  rows_total: 12,
  rows: [
    {
      user_id: USER_A, email: 'payer@example.com', bucket: 'paying', plan_id: 'pro_monthly',
      status: 'active', store: 'play_store', environment: 'production', is_pro: true,
      auto_renew_enabled: true, expires_at: '2026-10-20T00:00:00+00:00', trial_expires_at: null,
      promo_reason: null, promo_expires_at: null, updated_at: '2026-09-20T00:00:00+00:00',
    },
    {
      user_id: USER_B, email: 'free@example.com', bucket: 'free', plan_id: null, status: null,
      store: null, environment: null, is_pro: false, auto_renew_enabled: null, expires_at: null,
      trial_expires_at: null, promo_reason: null, promo_expires_at: null, updated_at: null,
    },
  ],
};

// What the old /api/supabase/subscriptions route returned: raw rows.
export const legacySubscriptionRows = [
  { user_id: USER_A, plan_id: 'pro_monthly', is_pro: true, status: 'active', has_promo_access: false },
];

export const revenuePayload = {
  window: window30,
  webhook_events: [
    { date: '2026-09-24', event_type: 'RENEWAL', outcome: 'applied', count: 2 },
  ],
  webhook_totals: [{ event_type: 'RENEWAL', outcome: 'applied', count: 2 }],
  churn: { paying_now: 3, churned_in_window: 1, churn_rate: 0.25 },
  at_risk: {
    risk_days: 14,
    total: 1,
    rows: [{
      user_id: USER_A, email: 'payer@example.com', plan_id: 'pro_monthly', status: 'active',
      auto_renew_enabled: false, expires_at: '2026-09-30T00:00:00+00:00',
    }],
  },
  trials: { started_in_window: 2, still_trialing: 1, converted: 1 },
};

export const costPayload = {
  event_count: 2, total_cost: 1.25, total_search_cost: 0.5, total_tokens: 18,
  unique_users: 1, unique_models: 2,
  by_model: [{ model: 'm1', cost: 1, search_cost: 0.5, count: 1 }],
  daily_cost: [
    { date: '2026-09-22', cost: 0.25, search_cost: 0, events: 1 },
    { date: '2026-09-23', cost: 0, search_cost: 0, events: 0 },
    { date: '2026-09-24', cost: 1, search_cost: 0.5, events: 1 },
  ],
  by_user: [{ user_id: USER_A, cost: 1.25, search_cost: 0.5, events: 2 }],
};

export const freeTierSql = {
  window: { days: 3, start_date: '2026-09-22', end_date_exclusive: '2026-09-25' },
  daily: [
    { date: '2026-09-22', requests: 10, estimated_cost_usd: 0.5, reserved_cost_usd: 0 },
    { date: '2026-09-23', requests: 0, estimated_cost_usd: 0, reserved_cost_usd: 0 },
    { date: '2026-09-24', requests: 40, estimated_cost_usd: 1.25, reserved_cost_usd: 0.05 },
  ],
  reservations: [
    { state: 'fail_safe_charged', kind: 'chat', count: 1, reserved_cost_usd: 0.02, actual_cost_usd: 0.02 },
    { state: 'settled', kind: 'chat', count: 1, reserved_cost_usd: 0.02, actual_cost_usd: 0.01 },
  ],
  stuck_reservations: { count: 1, reserved_cost_usd: 0.02, oldest_created_at: '2026-09-24T11:00:00+00:00' },
  devices: { total: 2, active_in_window: 1, exhausted: 1 },
  clients: { total: 1, active_in_window: 1, exhausted: 0 },
};

export const errorPayload = {
  window: window30,
  by_version: [
    { app_version: '1.1', platform: 'android', active_devices: 1, error_count: 0,
      devices_with_errors: 0, errors_per_1000_active_devices: 0 },
    { app_version: '1.0', platform: 'android', active_devices: 1, error_count: 2,
      devices_with_errors: 1, errors_per_1000_active_devices: 2000 },
    { app_version: '0.9', platform: 'unknown', active_devices: 0, error_count: 0,
      devices_with_errors: 0, errors_per_1000_active_devices: null },
  ],
  unmatched_error_count: 1,
  top_groups: [{
    event: 'sync_failed', error_code: 'E1', stack_digest: 'dg1', occurrences: 3, devices: 2,
    first_seen: '2026-09-20T01:00:00+00:00', last_seen: '2026-09-20T04:00:00+00:00', versions: ['1.0'],
  }],
};

export const userPagePayload = {
  total: 3,
  rows: [{
    user_id: USER_A, email: 'payer@example.com', account_created_at: '2026-01-01T00:00:00+00:00',
    last_sign_in_at: null, last_sync_at: '2026-09-20T00:00:00+00:00', device_count: 1,
    conversation_count: 2, message_count: 3, attachment_count: 0, storage_bytes: 0, bucket: 'paying',
    last_used_at: '2026-09-24T09:30:00+00:00', recency: 'today', linked_devices: 1,
    sessions_7d: 3, minutes_7d: 12, sessions_30d: 6, minutes_30d: 42,
  }],
};

export const userDetailPayload = {
  user: {
    user_id: USER_A, email: 'payer@example.com', account_created_at: '2026-01-01T00:00:00+00:00',
    last_sign_in_at: null, last_sync_at: '2026-09-20T00:00:00+00:00',
    sync_enabled_at: '2026-01-02T00:00:00+00:00', device_count: 1, failed_decryption_attempts: 0,
  },
  counts: { conversations: 2, messages: 3, attachments: 0, storage_bytes: 0, agent_runs: 1, support_submissions: 0 },
  subscription: {
    bucket: 'paying', plan_id: 'pro_monthly', status: 'active', is_pro: true, store: 'play_store',
    environment: 'production', auto_renew_enabled: true, started_at: '2026-09-01T00:00:00+00:00',
    expires_at: '2026-10-20T00:00:00+00:00', trial_started_at: null, trial_expires_at: null,
    has_promo_access: false, promo_reason: null, promo_expires_at: null, promo_granted_at: null,
    updated_at: '2026-09-20T00:00:00+00:00',
  },
  devices: [{
    device_id: 'dev1', device_name: 'Pixel', platform: 'android', app_version: '1.5.124',
    is_active: true, first_registered_at: '2026-01-02T00:00:00+00:00', last_active_at: '2026-09-20T00:00:00+00:00',
    last_used_at: '2026-09-24T09:30:00+00:00', last_seen_version: '1.5.124',
    sessions_30d: 3, minutes_30d: 12, messages_30d: 6, active_days_30d: 2,
  }],
  activity: {
    last_used_at: '2026-09-24T09:30:00+00:00', recency: 'today',
    sessions_7d: 3, minutes_7d: 12, sessions_30d: 3, minutes_30d: 12, messages_30d: 6,
  },
  free_tier: { devices: 1, messages_used: 10, total_cost_usd: 0.5, exhausted_devices: 1, last_used_at: null },
  costs: { window_days: 90, events: 1205, cost: 12.05, search_cost: 1.205, prompt_tokens: 0, completion_tokens: 0 },
  deletion: { receipt: null, tombstoned: false },
};

export const growthPayload = {
  window: { days: 3, start_date: '2026-09-22', end_date_exclusive: '2026-09-25' },
  signups: [
    { date: '2026-09-22', signups: 1, sync_enabled: 0 },
    { date: '2026-09-23', signups: 0, sync_enabled: 0 },
    { date: '2026-09-24', signups: 1, sync_enabled: 1 },
  ],
  signups_total: 2,
  engagement: [
    { date: '2026-09-22', dau: 0, wau: 1, mau: 3, stickiness: 0 },
    { date: '2026-09-23', dau: 1, wau: 2, mau: 3, stickiness: 0.333 },
    { date: '2026-09-24', dau: 1, wau: 2, mau: 3, stickiness: 0.333 },
  ],
  retention: [{
    week_start: '2026-09-14', installs: 2, d1_eligible: 2, d1_retained: 2,
    d7_eligible: 2, d7_retained: 0, d30_eligible: 0, d30_retained: 0,
  }],
  distribution: {
    active_devices_30d: 3,
    platform: [{ key: 'android', count: 2 }, { key: 'windows', count: 1 }],
    app_version: [{ key: '1.2', count: 3 }],
    locale: [{ key: 'hr', count: 3 }],
  },
};

export const opsHealthPayload = {
  as_of: '2026-09-24T12:00:00+00:00',
  sync: {
    profiles: 2, synced_7d: 1, profiles_with_failed_decryption: 1, failed_decryption_attempts: 3,
    paying_users: 2, stale_days: 14, stale_paying_users: 1,
    stale_rows: [{ user_id: USER_A, email: 'payer@example.com', last_sync_at: '2026-09-01T00:00:00+00:00' }],
  },
  telemetry: {
    global_daily_cap: 20000, device_daily_cap: 500, app_logs_budget_bytes: 1000,
    app_logs_measured_bytes: 2000, capacity_guard_active: true,
    daily: [
      { date: '2026-09-23', global_admitted: 0, devices_reporting: 1, devices_at_cap: 0 },
      { date: '2026-09-24', global_admitted: 20000, devices_reporting: 2, devices_at_cap: 1 },
    ],
  },
};

export const supportReasonsPayload = {
  total: 6,
  reasons: [{ key: 'bug', count: 3 }, { key: 'unspecified', count: 2 }, { key: 'feedback', count: 1 }],
};

export const opsRecordsSql = {
  total: 1,
  tombstones: 1,
  summary: [{ key: 'completed', count: 1 }],
  rows: [{
    operation_id: '00000000-0000-4000-8000-0000000000aa', user_id: USER_A, status: 'completed',
    caller_kind: 'admin', attempt_count: 1, last_error_code: null, hermes_policy: 'verified',
    hermes_verified: true, created_at: '2026-09-24T00:00:00+00:00',
    updated_at: '2026-09-24T01:00:00+00:00', completed_at: '2026-09-24T01:00:00+00:00',
  }],
};
