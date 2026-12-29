// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { createElement } from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import { buildChecks, WatchBoard, type CheckSources } from '../components/views/overview-view';
import * as data from '../lib/api/admin-data';
import { currentQueryData } from '../lib/hooks/use-admin-query';
import { AdminApiError } from '../lib/api/client';
import { errorPayload, freeTierSql, opsHealthPayload, revenuePayload, subscriptionPayload } from './fixtures/admin-payloads';

const healthy: CheckSources = {
  freeTier: data.readFreeTierSummary({ ...freeTierSql, caps: { daily_cost_usd: 10, daily_requests: 2000, source: 'default' }, stuck_reservations: { count: 0, reserved_cost_usd: 0, oldest_created_at: null } }),
  errors: data.readErrorAnalytics({ ...errorPayload, by_version: [] }),
  health: data.readOpsHealth({ ...opsHealthPayload, sync: { ...opsHealthPayload.sync, profiles_with_failed_decryption: 0, stale_paying_users: 0 }, telemetry: { ...opsHealthPayload.telemetry, capacity_guard_active: false, app_logs_measured_bytes: 10, daily: [] } }),
  revenue: data.readRevenueHealth({ ...revenuePayload, at_risk: { risk_days: 14, total: 0, rows: [] } }),
  subscriptions: data.readSubscriptionSummary({ ...subscriptionPayload, buckets: { ...subscriptionPayload.buckets, grace: 0, free: 7 }, limit: 50, offset: 0 }),
  quietCustomers: 0,
};
const markup = (sources: CheckSources) => renderToStaticMarkup(createElement(WatchBoard, { checks: buildChecks(sources), settled: true, asOf: null }));

test('each missing required reading has stable unknown signals, then recovers', () => {
  const ids = buildChecks(healthy).map(check => check.id).sort();
  for (const source of Object.keys(healthy) as (keyof CheckSources)[]) {
    const unavailable = { ...healthy, [source]: null };
    assert.deepEqual(buildChecks(unavailable).map(check => check.id).sort(), ids, source);
    assert.ok(buildChecks(unavailable).some(check => check.tone === 'unknown'), source);
    assert.doesNotMatch(markup(unavailable), /All quiet/);
  }
  assert.match(markup(healthy), /All quiet/);
});

test('retained healthy data cannot certify a failed or pending refresh', () => {
  for (const source of Object.keys(healthy) as (keyof CheckSources)[]) {
    const oldData = healthy[source];
    const error = new AdminApiError('SUPABASE_QUERY_FAILED', 500);
    for (const query of [{ data: oldData, loading: false, error }, { data: oldData, loading: true, error: null }]) {
      assert.doesNotMatch(markup({ ...healthy, [source]: currentQueryData(query) }), /All quiet/, source);
    }
    assert.equal(currentQueryData({ data: oldData, loading: false, error: null }), oldData);
  }
});
