// SPDX-License-Identifier: MIT
import {
  type Json,
  type KeyCount,
  type Page,
  type UtcWindow,
  isCount,
  isDate,
  isKeyCounts,
  isNumber,
  isOptionalBoolean,
  isOptionalNumber,
  isOptionalString,
  isOptionalTimestamp,
  isRecord,
  isString,
  isTimestamp,
  isUtcWindow,
  readPage,
  readRecord,
  ensure,
  rowsMatch,
} from '@/lib/api/shape';

// Typed contracts for every admin read, shared by the route (which validates
// what SQL returned) and the page (which validates what the route returned).

/* ------------------------------ funnel ------------------------------ */

export const FUNNEL_STEPS = ['install', 'first_conversation', 'first_message'] as const;

export interface ActivationFunnel {
  window: UtcWindow;
  steps: { step: (typeof FUNNEL_STEPS)[number]; devices: number }[];
  api_key_added: number;
  cohorts: {
    week_start: string;
    installs: number;
    first_conversation: number;
    first_message: number;
    api_key_added: number;
  }[];
}

export function readActivationFunnel(value: unknown): ActivationFunnel {
  const body = readRecord(value);
  ensure(isUtcWindow(body.window) && isCount(body.api_key_added));
  ensure(Array.isArray(body.steps) && body.steps.length === FUNNEL_STEPS.length
    && body.steps.every((row, index) => isRecord(row)
      && row.step === FUNNEL_STEPS[index] && isCount(row.devices)));
  ensure(rowsMatch(body.cohorts, (row) => isDate(row.week_start)
    && isCount(row.installs) && isCount(row.first_conversation)
    && isCount(row.first_message) && isCount(row.api_key_added)));
  return body as unknown as ActivationFunnel;
}

/* --------------------------- subscriptions --------------------------- */

export const SUBSCRIPTION_BUCKETS = ['paying', 'grace', 'trial', 'promo', 'free'] as const;
export type SubscriptionBucket = (typeof SUBSCRIPTION_BUCKETS)[number];

export function isSubscriptionBucket(value: unknown): value is SubscriptionBucket {
  return typeof value === 'string'
    && (SUBSCRIPTION_BUCKETS as readonly string[]).includes(value);
}

export interface SubscriptionRow {
  user_id: string;
  email: string | null;
  bucket: SubscriptionBucket;
  plan_id: string | null;
  status: string | null;
  store: string | null;
  environment: string | null;
  is_pro: boolean;
  auto_renew_enabled: boolean | null;
  expires_at: string | null;
  trial_expires_at: string | null;
  promo_reason: string | null;
  promo_expires_at: string | null;
  updated_at: string | null;
}

export interface SubscriptionSummary {
  as_of: string;
  total_users: number;
  buckets: Record<SubscriptionBucket, number>;
  paying_by_plan: KeyCount[];
  paying_by_store: KeyCount[];
  paying_by_status: KeyCount[];
  unverified_pro_rows: number;
  sandbox_rows: number;
  orphan_subscription_rows: number;
  apple_byok_free_sync: boolean;
  rows_total: number;
  rows: SubscriptionRow[];
  limit: number;
  offset: number;
}

function isSubscriptionRow(row: Json): boolean {
  return isString(row.user_id) && isOptionalString(row.email)
    && isSubscriptionBucket(row.bucket) && isOptionalString(row.plan_id)
    && isOptionalString(row.status) && isOptionalString(row.store)
    && isOptionalString(row.environment) && typeof row.is_pro === 'boolean'
    && isOptionalBoolean(row.auto_renew_enabled) && isOptionalTimestamp(row.expires_at)
    && isOptionalTimestamp(row.trial_expires_at) && isOptionalString(row.promo_reason)
    && isOptionalTimestamp(row.promo_expires_at) && isOptionalTimestamp(row.updated_at);
}

export function readSubscriptionSummary(value: unknown): SubscriptionSummary {
  const body = readRecord(value);
  const buckets = readRecord(body.buckets);
  ensure(SUBSCRIPTION_BUCKETS.every((bucket) => isCount(buckets[bucket])));
  ensure(isTimestamp(body.as_of) && isCount(body.total_users)
    && isKeyCounts(body.paying_by_plan) && isKeyCounts(body.paying_by_store)
    && isKeyCounts(body.paying_by_status) && isCount(body.unverified_pro_rows)
    && isCount(body.sandbox_rows) && isCount(body.orphan_subscription_rows)
    && typeof body.apple_byok_free_sync === 'boolean' && isCount(body.rows_total)
    && rowsMatch(body.rows, isSubscriptionRow) && isCount(body.limit) && isCount(body.offset));
  const sum = SUBSCRIPTION_BUCKETS.reduce((total, bucket) => total + (buckets[bucket] as number), 0);
  ensure(sum === body.total_users);
  return body as unknown as SubscriptionSummary;
}

export interface RevenueHealth {
  window: UtcWindow;
  webhook_events: { date: string; event_type: string; outcome: string; count: number }[];
  webhook_totals: { event_type: string; outcome: string; count: number }[];
  churn: { paying_now: number; churned_in_window: number; churn_rate: number | null };
  at_risk: {
    risk_days: number;
    total: number;
    rows: {
      user_id: string;
      email: string | null;
      plan_id: string | null;
      status: string | null;
      auto_renew_enabled: boolean | null;
      expires_at: string | null;
    }[];
  };
  trials: { started_in_window: number; still_trialing: number; converted: number };
}

export function readRevenueHealth(value: unknown): RevenueHealth {
  const body = readRecord(value);
  const churn = readRecord(body.churn);
  const atRisk = readRecord(body.at_risk);
  const trials = readRecord(body.trials);
  ensure(isUtcWindow(body.window)
    && rowsMatch(body.webhook_events, (row) => isDate(row.date) && isString(row.event_type)
      && isString(row.outcome) && isCount(row.count))
    && rowsMatch(body.webhook_totals, (row) => isString(row.event_type)
      && isString(row.outcome) && isCount(row.count))
    && isCount(churn.paying_now) && isCount(churn.churned_in_window)
    && isOptionalNumber(churn.churn_rate)
    && isCount(atRisk.risk_days) && isCount(atRisk.total)
    && rowsMatch(atRisk.rows, (row) => isString(row.user_id) && isOptionalString(row.email)
      && isOptionalString(row.plan_id) && isOptionalString(row.status)
      && isOptionalBoolean(row.auto_renew_enabled) && isOptionalTimestamp(row.expires_at))
    && isCount(trials.started_in_window) && isCount(trials.still_trialing)
    && isCount(trials.converted));
  return body as unknown as RevenueHealth;
}

/* ------------------------------- costs ------------------------------- */

export interface CostAnalytics {
  event_count: number;
  total_cost: number;
  total_search_cost: number;
  total_tokens: number;
  unique_users: number;
  unique_models: number;
  by_model: { model: string; cost: number; search_cost: number; count: number }[];
  daily_cost: { date: string; cost: number; search_cost: number; events: number }[];
  by_user: { user_id: string; cost: number; search_cost: number; events: number }[];
}

export function readCostAnalytics(value: unknown): CostAnalytics {
  const body = readRecord(value);
  ensure(isCount(body.event_count) && isNumber(body.total_cost)
    && isNumber(body.total_search_cost) && isCount(body.total_tokens)
    && isCount(body.unique_users) && isCount(body.unique_models)
    && rowsMatch(body.by_model, (row) => isString(row.model) && isNumber(row.cost)
      && isNumber(row.search_cost) && isCount(row.count))
    && rowsMatch(body.daily_cost, (row) => isDate(row.date) && isNumber(row.cost)
      && isNumber(row.search_cost) && isCount(row.events))
    && rowsMatch(body.by_user, (row) => isString(row.user_id) && isNumber(row.cost)
      && isNumber(row.search_cost) && isCount(row.events)));
  return body as unknown as CostAnalytics;
}

export interface FreeTierCaps {
  daily_cost_usd: number;
  daily_requests: number;
  source: 'environment' | 'default';
}

export interface FreeTierSummary {
  window: UtcWindow;
  caps: FreeTierCaps;
  daily: { date: string; requests: number; estimated_cost_usd: number; reserved_cost_usd: number }[];
  reservations: {
    state: string; kind: string; count: number;
    reserved_cost_usd: number; actual_cost_usd: number;
  }[];
  stuck_reservations: { count: number; reserved_cost_usd: number; oldest_created_at: string | null };
  devices: { total: number; active_in_window: number; exhausted: number };
  clients: { total: number; active_in_window: number; exhausted: number };
}

function isUsageCounts(value: unknown): boolean {
  return isRecord(value) && isCount(value.total)
    && isCount(value.active_in_window) && isCount(value.exhausted);
}

export function readFreeTierSummary(value: unknown): FreeTierSummary {
  const body = readRecord(value);
  const caps = readRecord(body.caps);
  const stuck = readRecord(body.stuck_reservations);
  ensure(isUtcWindow(body.window)
    && isNumber(caps.daily_cost_usd) && isCount(caps.daily_requests)
    && (caps.source === 'environment' || caps.source === 'default')
    && rowsMatch(body.daily, (row) => isDate(row.date) && isCount(row.requests)
      && isNumber(row.estimated_cost_usd) && isNumber(row.reserved_cost_usd))
    && rowsMatch(body.reservations, (row) => isString(row.state) && isString(row.kind)
      && isCount(row.count) && isNumber(row.reserved_cost_usd) && isNumber(row.actual_cost_usd))
    && isCount(stuck.count) && isNumber(stuck.reserved_cost_usd)
    && isOptionalTimestamp(stuck.oldest_created_at)
    && isUsageCounts(body.devices) && isUsageCounts(body.clients));
  return body as unknown as FreeTierSummary;
}

/* ------------------------------- errors ------------------------------ */

export interface ErrorAnalytics {
  window: UtcWindow;
  by_version: {
    app_version: string;
    platform: string;
    active_devices: number;
    error_count: number;
    devices_with_errors: number;
    errors_per_1000_active_devices: number | null;
  }[];
  unmatched_error_count: number;
  top_groups: {
    event: string | null;
    error_code: string | null;
    stack_digest: string | null;
    occurrences: number;
    devices: number;
    first_seen: string;
    last_seen: string;
    versions: string[];
  }[];
}

export function readErrorAnalytics(value: unknown): ErrorAnalytics {
  const body = readRecord(value);
  ensure(isUtcWindow(body.window) && isCount(body.unmatched_error_count)
    && rowsMatch(body.by_version, (row) => isString(row.app_version) && isString(row.platform)
      && isCount(row.active_devices) && isCount(row.error_count)
      && isCount(row.devices_with_errors) && isOptionalNumber(row.errors_per_1000_active_devices))
    && rowsMatch(body.top_groups, (row) => isOptionalString(row.event)
      && isOptionalString(row.error_code) && isOptionalString(row.stack_digest)
      && isCount(row.occurrences) && isCount(row.devices)
      && isTimestamp(row.first_seen) && isTimestamp(row.last_seen)
      && Array.isArray(row.versions) && row.versions.every(isString)));
  return body as unknown as ErrorAnalytics;
}

export interface SentryIssue {
  id: string;
  title: string;
  culprit: string | null;
  count: string;
  /** Validated returned 14-day timeline; lifetime count is a separate value. */
  events14d: number | null;
  userCount: number;
  lastSeen: string;
  level: string;
  status: string;
  permalink: string;
}

export function readSentryIssues(value: unknown): SentryIssue[] {
  ensure(rowsMatch(value, (row) => isString(row.id) && isString(row.title)
    && isOptionalString(row.culprit) && isString(row.count) && isCount(row.userCount)
    && isTimestamp(row.lastSeen) && isString(row.level) && isString(row.status)
    && isString(row.permalink)));
  return (value as Record<string, unknown>[]).map(row => ({
    ...row, events14d: sentryTimelineTotal(row.stats),
  })) as unknown as SentryIssue[];
}

function sentryTimelineTotal(stats: unknown): number | null {
  if (stats === null || typeof stats !== 'object' || Array.isArray(stats)) return null;
  const timeline = (stats as Record<string, unknown>)['14d'];
  if (!Array.isArray(timeline) || timeline.length === 0 || timeline.length > 1000) return null;
  let total = 0;
  let previous = -1;
  for (const point of timeline) {
    if (!Array.isArray(point) || point.length !== 2
      || !Number.isSafeInteger(point[0]) || point[0] < 0 || point[0] <= previous
      || !Number.isSafeInteger(point[1]) || point[1] < 0) return null;
    previous = point[0];
    total += point[1];
    if (!Number.isSafeInteger(total)) return null;
  }
  return total;
}

export function readSentryStats(value: unknown): [number, number][] {
  ensure(Array.isArray(value) && value.every((point) => Array.isArray(point)
    && point.length === 2 && isNumber(point[0]) && isCount(point[1])));
  return value as [number, number][];
}

/* -------------------------------- users ------------------------------ */

export interface UserListRow {
  user_id: string;
  email: string | null;
  account_created_at: string | null;
  last_sign_in_at: string | null;
  last_sync_at: string | null;
  device_count: number;
  conversation_count: number;
  message_count: number;
  attachment_count: number;
  storage_bytes: number;
  bucket: SubscriptionBucket;
  last_used_at: string | null;
  recency: Recency;
  linked_devices: number;
  sessions_7d: number;
  minutes_7d: number;
  sessions_30d: number;
  minutes_30d: number;
}

// Last used = the latest daily_active_users.updated_at or
// user_devices.last_active_at across an account's devices, bucketed by UTC day.
export const RECENCIES = ['today', 'week', 'month', 'dormant', 'never'] as const;
export type Recency = (typeof RECENCIES)[number];
// Directory filter values: cumulative windows plus the two tails.
export const RECENCY_FILTERS = ['today', '7d', '30d', 'dormant', 'never'] as const;
export type RecencyFilter = (typeof RECENCY_FILTERS)[number];

export function isRecency(value: unknown): value is Recency {
  return typeof value === 'string' && (RECENCIES as readonly string[]).includes(value);
}

export function readUserPage(value: unknown): Page<UserListRow> {
  return readPage<UserListRow>(value, (row) => isString(row.user_id)
    && isOptionalString(row.email) && isOptionalTimestamp(row.account_created_at)
    && isOptionalTimestamp(row.last_sign_in_at) && isOptionalTimestamp(row.last_sync_at)
    && isCount(row.device_count) && isCount(row.conversation_count)
    && isCount(row.message_count) && isCount(row.attachment_count)
    && isCount(row.storage_bytes) && isSubscriptionBucket(row.bucket)
    && isOptionalTimestamp(row.last_used_at) && isRecency(row.recency)
    && isCount(row.linked_devices) && isCount(row.sessions_7d) && isCount(row.minutes_7d)
    && isCount(row.sessions_30d) && isCount(row.minutes_30d));
}

export interface DeviceUser {
  device_id: string;
  last_active: string;
  first_seen: string;
  total_sessions: number;
  total_messages: number;
  total_duration_seconds: number;
  active_days: number;
  latest_version: string;
  platform: string;
  installed_at: string;
  install_version: string;
  sessions_30d: number;
  minutes_30d: number;
  signed_in: boolean;
}

export interface DevicePage {
  rows: DeviceUser[];
  next_after: string | null;
}

export function readDevicePage(value: unknown): DevicePage {
  const body = readRecord(value);
  ensure(isOptionalString(body.next_after)
    && rowsMatch(body.rows, (row) => isString(row.device_id) && isString(row.last_active)
      && isString(row.first_seen) && isCount(row.total_sessions)
      && isCount(row.total_messages) && isCount(row.total_duration_seconds)
      && isCount(row.active_days) && isString(row.latest_version)
      && isString(row.platform) && isString(row.installed_at)
      && isString(row.install_version) && isCount(row.sessions_30d)
      && isCount(row.minutes_30d) && typeof row.signed_in === 'boolean'));
  return body as unknown as DevicePage;
}

export interface UserDetail {
  user: {
    user_id: string;
    email: string | null;
    account_created_at: string | null;
    last_sign_in_at: string | null;
    last_sync_at: string | null;
    sync_enabled_at: string | null;
    device_count: number;
    failed_decryption_attempts: number;
  };
  counts: {
    conversations: number;
    messages: number;
    attachments: number;
    storage_bytes: number;
    agent_runs: number;
    support_submissions: number;
  };
  subscription: {
    bucket: SubscriptionBucket;
    plan_id: string | null;
    status: string | null;
    is_pro: boolean;
    store: string | null;
    environment: string | null;
    auto_renew_enabled: boolean | null;
    started_at: string | null;
    expires_at: string | null;
    trial_started_at: string | null;
    trial_expires_at: string | null;
    has_promo_access: boolean;
    promo_reason: string | null;
    promo_expires_at: string | null;
    promo_granted_at: string | null;
    updated_at: string | null;
  };
  devices: {
    device_id: string;
    device_name: string | null;
    platform: string | null;
    app_version: string | null;
    is_active: boolean | null;
    first_registered_at: string | null;
    last_active_at: string | null;
    last_used_at: string | null;
    last_seen_version: string | null;
    sessions_30d: number;
    minutes_30d: number;
    messages_30d: number;
    active_days_30d: number;
  }[];
  activity: {
    last_used_at: string | null;
    recency: Recency;
    sessions_7d: number;
    minutes_7d: number;
    sessions_30d: number;
    minutes_30d: number;
    messages_30d: number;
  };
  free_tier: {
    devices: number;
    messages_used: number;
    total_cost_usd: number;
    exhausted_devices: number;
    last_used_at: string | null;
  };
  costs: {
    window_days: number;
    events: number;
    cost: number;
    search_cost: number;
    prompt_tokens: number;
    completion_tokens: number;
  };
  deletion: {
    receipt: {
      status: string | null;
      attempt_count: number | null;
      last_error_code: string | null;
      created_at: string | null;
      updated_at: string | null;
      completed_at: string | null;
    } | null;
    tombstoned: boolean;
  };
}

export function readUserDetail(value: unknown): UserDetail {
  const body = readRecord(value);
  const user = readRecord(body.user);
  const counts = readRecord(body.counts);
  const sub = readRecord(body.subscription);
  const free = readRecord(body.free_tier);
  const costs = readRecord(body.costs);
  const deletion = readRecord(body.deletion);
  const activity = readRecord(body.activity);
  const receipt = deletion.receipt;
  ensure(isString(user.user_id) && isOptionalString(user.email)
    && isOptionalTimestamp(user.account_created_at) && isOptionalTimestamp(user.last_sign_in_at)
    && isOptionalTimestamp(user.last_sync_at) && isOptionalTimestamp(user.sync_enabled_at)
    && isCount(user.device_count) && isCount(user.failed_decryption_attempts));
  ensure(['conversations', 'messages', 'attachments', 'storage_bytes', 'agent_runs',
    'support_submissions'].every((key) => isCount(counts[key])));
  ensure(isSubscriptionBucket(sub.bucket) && isOptionalString(sub.plan_id)
    && isOptionalString(sub.status) && typeof sub.is_pro === 'boolean'
    && isOptionalString(sub.store) && isOptionalString(sub.environment)
    && isOptionalBoolean(sub.auto_renew_enabled)
    && typeof sub.has_promo_access === 'boolean' && isOptionalString(sub.promo_reason)
    && ['started_at', 'expires_at', 'trial_started_at', 'trial_expires_at',
      'promo_expires_at', 'promo_granted_at', 'updated_at']
      .every((key) => isOptionalTimestamp(sub[key])));
  ensure(rowsMatch(body.devices, (row) => isString(row.device_id)
    && isOptionalString(row.device_name) && isOptionalString(row.platform)
    && isOptionalString(row.app_version) && isOptionalBoolean(row.is_active)
    && isOptionalTimestamp(row.first_registered_at) && isOptionalTimestamp(row.last_active_at)
    && isOptionalTimestamp(row.last_used_at) && isOptionalString(row.last_seen_version)
    && ['sessions_30d', 'minutes_30d', 'messages_30d', 'active_days_30d'].every((key) => isCount(row[key]))));
  ensure(isOptionalTimestamp(activity.last_used_at) && isRecency(activity.recency)
    && ['sessions_7d', 'minutes_7d', 'sessions_30d', 'minutes_30d', 'messages_30d']
      .every((key) => isCount(activity[key])));
  ensure(isCount(free.devices) && isCount(free.messages_used)
    && isNumber(free.total_cost_usd) && isCount(free.exhausted_devices)
    && isOptionalTimestamp(free.last_used_at));
  ensure(isCount(costs.window_days) && isCount(costs.events) && isNumber(costs.cost)
    && isNumber(costs.search_cost) && isCount(costs.prompt_tokens)
    && isCount(costs.completion_tokens));
  ensure(typeof deletion.tombstoned === 'boolean' && (receipt === null || (isRecord(receipt)
    && isOptionalString(receipt.status) && isOptionalNumber(receipt.attempt_count)
    && isOptionalString(receipt.last_error_code))));
  return body as unknown as UserDetail;
}

export interface CostEvent {
  model_id: string | null;
  cost: number | null;
  search_cost: number | null;
  prompt_tokens: number | null;
  completion_tokens: number | null;
  event_created_at: string;
}

export function readCostEventPage(value: unknown): Page<CostEvent> {
  return readPage<CostEvent>(value, (row) => isOptionalString(row.model_id)
    && isOptionalNumber(row.cost) && isOptionalNumber(row.search_cost)
    && isOptionalNumber(row.prompt_tokens) && isOptionalNumber(row.completion_tokens)
    && isTimestamp(row.event_created_at));
}

/* ------------------------------- growth ------------------------------ */

export interface Growth {
  window: UtcWindow;
  signups: { date: string; signups: number; sync_enabled: number }[];
  signups_total: number;
  engagement: { date: string; dau: number; wau: number; mau: number; stickiness: number | null }[];
  retention: {
    week_start: string;
    installs: number;
    d1_eligible: number; d1_retained: number;
    d7_eligible: number; d7_retained: number;
    d30_eligible: number; d30_retained: number;
  }[];
  distribution: {
    active_devices_30d: number;
    platform: KeyCount[];
    app_version: KeyCount[];
    locale: KeyCount[];
  };
}

export function readGrowth(value: unknown): Growth {
  const body = readRecord(value);
  const distribution = readRecord(body.distribution);
  ensure(isUtcWindow(body.window) && isCount(body.signups_total)
    && rowsMatch(body.signups, (row) => isDate(row.date) && isCount(row.signups)
      && isCount(row.sync_enabled))
    && rowsMatch(body.engagement, (row) => isDate(row.date) && isCount(row.dau)
      && isCount(row.wau) && isCount(row.mau) && isOptionalNumber(row.stickiness))
    && rowsMatch(body.retention, (row) => isDate(row.week_start) && isCount(row.installs)
      && ['d1', 'd7', 'd30'].every((d) => isCount(row[`${d}_eligible`])
        && isCount(row[`${d}_retained`])))
    && isCount(distribution.active_devices_30d) && isKeyCounts(distribution.platform)
    && isKeyCounts(distribution.app_version) && isKeyCounts(distribution.locale));
  return body as unknown as Growth;
}

/* --------------------------- ops and health -------------------------- */

export interface OpsHealth {
  as_of: string;
  sync: {
    profiles: number;
    synced_7d: number;
    profiles_with_failed_decryption: number;
    failed_decryption_attempts: number;
    paying_users: number;
    stale_days: number;
    stale_paying_users: number;
    stale_rows: { user_id: string; email: string | null; last_sync_at: string | null }[];
  };
  telemetry: {
    global_daily_cap: number;
    device_daily_cap: number;
    app_logs_budget_bytes: number | null;
    app_logs_measured_bytes: number | null;
    capacity_guard_active: boolean;
    daily: { date: string; global_admitted: number; devices_reporting: number; devices_at_cap: number }[];
  };
}

export function readOpsHealth(value: unknown): OpsHealth {
  const body = readRecord(value);
  const sync = readRecord(body.sync);
  const telemetry = readRecord(body.telemetry);
  ensure(isTimestamp(body.as_of)
    && ['profiles', 'synced_7d', 'profiles_with_failed_decryption', 'failed_decryption_attempts',
      'paying_users', 'stale_days', 'stale_paying_users'].every((key) => isCount(sync[key]))
    && rowsMatch(sync.stale_rows, (row) => isString(row.user_id)
      && isOptionalString(row.email) && isOptionalTimestamp(row.last_sync_at))
    && isCount(telemetry.global_daily_cap) && isCount(telemetry.device_daily_cap)
    && isOptionalNumber(telemetry.app_logs_budget_bytes)
    && isOptionalNumber(telemetry.app_logs_measured_bytes)
    && typeof telemetry.capacity_guard_active === 'boolean'
    && rowsMatch(telemetry.daily, (row) => isDate(row.date) && isCount(row.global_admitted)
      && isCount(row.devices_reporting) && isCount(row.devices_at_cap)));
  return body as unknown as OpsHealth;
}

export const OPS_KINDS = ['ai_content_reports', 'admin_operation_events', 'account_deletions'] as const;
export type OpsKind = (typeof OPS_KINDS)[number];

export interface OpsRecords {
  kind: OpsKind;
  total: number;
  limit: number;
  offset: number;
  tombstones?: number;
  purged_count?: number;
  summary: KeyCount[];
  rows: Json[];
}

export function readOpsRecords(value: unknown): OpsRecords {
  const body = readRecord(value);
  ensure((OPS_KINDS as readonly unknown[]).includes(body.kind) && isCount(body.total)
    && isCount(body.limit) && isCount(body.offset) && isKeyCounts(body.summary)
    && (body.tombstones === undefined || isCount(body.tombstones))
    && (body.purged_count === undefined || isCount(body.purged_count))
    && rowsMatch(body.rows, (row) => Object.values(row).every((field) =>
      field === null || ['string', 'number', 'boolean'].includes(typeof field))));
  return body as unknown as OpsRecords;
}

export interface InactiveUser {
  user_id: string;
  email: string | null;
  last_sync_at: string | null;
  last_sign_in_at: string | null;
  days_inactive: number | null;
  conversation_count: number;
  message_count: number;
  storage_bytes: number;
}

export function readInactiveUsers(value: unknown): Page<InactiveUser> {
  return readPage<InactiveUser>(value, (row) => isString(row.user_id)
    && isOptionalString(row.email) && isOptionalTimestamp(row.last_sync_at)
    && isOptionalTimestamp(row.last_sign_in_at) && isOptionalNumber(row.days_inactive)
    && isCount(row.conversation_count) && isCount(row.message_count)
    && isCount(row.storage_bytes));
}

/* ------------------------------ records ------------------------------ */

export interface AppLog {
  id: string;
  level: string;
  message: string | null;
  event: string | null;
  error_code: string | null;
  error: string | null;
  stack_trace: string | null;
  stack_digest: string | null;
  device_id: string | null;
  device_model: string | null;
  os_version: string | null;
  app_version: string | null;
  fields: Record<string, unknown> | null;
  extra_data: Record<string, unknown> | null;
  created_at: string;
}

export function readAppLogPage(value: unknown): Page<AppLog> {
  return readPage<AppLog>(value, (row) => isString(row.id) && isString(row.level)
    && isOptionalString(row.message) && isOptionalString(row.event)
    && isOptionalString(row.error_code) && isTimestamp(row.created_at));
}

export interface DeveloperContact {
  id: string;
  created_at: string;
  device_id: string | null;
  session_id: string | null;
  user_id: string | null;
  app_version: string | null;
  platform: string | null;
  os_version: string | null;
  locale: string | null;
  reason: string | null;
  user_note: string | null;
  provider: string | null;
  model_id: string | null;
  message_role: string | null;
  message_status: string | null;
  content_excerpt: string | null;
  logs: string | null;
  metadata: Record<string, unknown> | null;
}

export function readDeveloperContactPage(value: unknown): Page<DeveloperContact> {
  return readPage<DeveloperContact>(value, (row) => isString(row.id)
    && isTimestamp(row.created_at) && isOptionalString(row.reason)
    && isOptionalString(row.user_note));
}

export interface SupportReasons {
  total: number;
  reasons: KeyCount[];
}

// Reason counts over every submission in the window (not one page).
export function readSupportReasons(value: unknown): SupportReasons {
  const body = readRecord(value);
  ensure(isCount(body.total) && isKeyCounts(body.reasons)
    && (body.reasons as KeyCount[]).reduce((sum, row) => sum + row.count, 0) <= (body.total as number));
  return body as unknown as SupportReasons;
}

/* ------------------------------- sentry ------------------------------ */

export interface SentryIssuePage {
  rows: SentryIssue[];
  total: number | null;
  limit: number;
}

export function readSentryIssuePage(value: unknown): SentryIssuePage {
  const body = readRecord(value);
  const rows = readSentryIssues(body.rows);
  ensure((body.total === null || isCount(body.total)) && isCount(body.limit));
  return { ...body, rows } as unknown as SentryIssuePage;
}

export interface SentryStatsWindow {
  days: number;
  since: string;
  points: [number, number][];
}

export function readSentryStatsWindow(value: unknown): SentryStatsWindow {
  const body = readRecord(value);
  readSentryStats(body.points);
  ensure(isCount(body.days) && isTimestamp(body.since));
  return body as unknown as SentryStatsWindow;
}
