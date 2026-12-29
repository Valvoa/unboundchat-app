// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { test } from 'node:test';
import { createElement, type ReactElement } from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import {
  errorPayload,
  freeTierSql,
  funnelPayload,
  opsHealthPayload,
  revenuePayload,
  subscriptionPayload,
} from './fixtures/admin-payloads';
import * as data from '../lib/api/admin-data';
import { readAggregateStats } from '../lib/api/analytics';
import { AdminApiError } from '../lib/api/client';
import { readThemePreference } from '../lib/theme';
import AsyncSection from '../components/async-section';
import QueryBlock from '../components/ui/query-block';
import Masthead from '../components/ui/masthead';
import TrendChart from '../components/viz/trend-chart';
import ColumnChart from '../components/viz/column-chart';
import { niceTicks, rampAlpha } from '../components/viz/scale';
import FunnelView from '../components/views/funnel-view';
import LogsTable from '../components/views/logs-view';
import SupportTable from '../components/views/support-view';
import { ErrorAnalyticsView, SentryIssuesView } from '../components/views/crashes-view';
import { RevenueHealthView, SubscriptionSummaryView } from '../components/views/subscriptions-view';
import { FreeTierView } from '../components/views/costs-view';
import { OpsRecordsView } from '../components/views/operations-view';
import {
  AccountsInstrument,
  SpendInstrument,
  WatchBoard,
  buildChecks,
} from '../components/views/overview-view';

// Views are rendered from payloads that went through their readers, so a
// shape change still fails here before it can reach a page.
const html = (element: ReactElement) => renderToStaticMarkup(element);
const text = (markup: string) => markup.replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ');
const caps = { daily_cost_usd: 10, daily_requests: 2000, source: 'default' as const };
const NOW = Date.parse('2026-09-24T12:00:00Z');

const freeTier = data.readFreeTierSummary({ ...freeTierSql, caps });
const errors = data.readErrorAnalytics(errorPayload);
const health = data.readOpsHealth(opsHealthPayload);
const revenue = data.readRevenueHealth(revenuePayload);
const subscriptions = data.readSubscriptionSummary({ ...subscriptionPayload, limit: 50, offset: 0 });

test('overview: the watch flags what needs attention, worst first, and links to it', () => {
  const checks = buildChecks({ freeTier, errors, health, revenue, subscriptions });
  const ids = checks.map((check) => check.id);
  // capacity guard active is critical, so it sorts to the top
  assert.equal(checks[0].id, 'log-storage');
  assert.equal(checks[0].tone, 'crit');
  assert.ok(ids.includes('stale-paying') && ids.includes('grace') && ids.includes('stuck'));
  const spend = checks.find((check) => check.id === 'spend');
  assert.equal(spend?.tone, 'ok');
  assert.match(spend?.detail ?? '', /\$1\.30 of the \$10\.00 daily cap · 40 requests/);
  const out = html(createElement(WatchBoard, { checks, settled: true, asOf: 'Thu 24 Sep, 12:00 UTC' }));
  assert.match(text(out), /things need a look\./);
  assert.match(out, /href="\/dashboard\/health"/);
  assert.doesNotMatch(out, /NaN|undefined/);
});

test('overview: a source that has not loaded is unknown, never a silent pass', () => {
  const checks = buildChecks({ freeTier: null, errors: null, health: null, revenue: null, subscriptions: null });
  assert.ok(checks.length > 0);
  assert.ok(checks.every((check) => check.tone === 'unknown'));
  const out = text(html(createElement(WatchBoard, { checks, settled: false, asOf: null })));
  assert.match(out, /Taking readings…/);
  assert.doesNotMatch(out, /All quiet/);
  const failed = text(html(createElement(WatchBoard, { checks, settled: true, asOf: null })));
  assert.match(failed, /Some readings are missing\./);
  assert.doesNotMatch(failed, /All quiet/);
});

test('overview: all quiet only when every check passed', () => {
  const calm = data.readOpsHealth({
    ...opsHealthPayload,
    sync: { ...opsHealthPayload.sync, profiles_with_failed_decryption: 0, stale_paying_users: 0, stale_rows: [] },
    telemetry: { ...opsHealthPayload.telemetry, capacity_guard_active: false, app_logs_measured_bytes: 10, daily: [] },
  });
  const quietFree = data.readFreeTierSummary({ ...freeTierSql, caps, stuck_reservations: { count: 0, reserved_cost_usd: 0, oldest_created_at: null } });
  const quietErrors = data.readErrorAnalytics({ ...errorPayload, by_version: [] });
  const quietSubs = data.readSubscriptionSummary({ ...subscriptionPayload, buckets: { ...subscriptionPayload.buckets, grace: 0, free: 7 }, limit: 50, offset: 0 });
  const quietRevenue = data.readRevenueHealth({ ...revenuePayload, at_risk: { risk_days: 14, total: 0, rows: [] } });
  const checks = buildChecks({ freeTier: quietFree, errors: quietErrors, health: calm, revenue: quietRevenue, subscriptions: quietSubs, quietCustomers: 0 });
  assert.ok(checks.every((check) => check.tone === 'ok'), JSON.stringify(checks.filter((c) => c.tone !== 'ok')));
  assert.match(text(html(createElement(WatchBoard, { checks, settled: true, asOf: null }))), /All quiet\./);
});

test('overview instruments: spend gauge against the cap, accounts lens', () => {
  const spend = text(html(createElement(SpendInstrument, { data: freeTier })));
  assert.match(spend, /\$1\.30 of \$10\.00 today \$8\.70 headroom/);
  const accounts = text(html(createElement(AccountsInstrument, { data: subscriptions })));
  assert.match(accounts, /2 paying of 12/);
  assert.match(accounts, /7 have Pro access \(58\.3%\); 5 are free\./);
});

test('aggregate-stats reader: a malformed row is an error, not zeros', () => {
  assert.throws(() => readAggregateStats({ total_users: '12' }), /unreadable response/);
  const stats = readAggregateStats({
    total_users: 1, users_with_data: 1, active_users_7d: 1, active_users_30d: 1, total_conversations: 1,
    total_messages: 1, total_attachments: 0, total_storage_bytes: 0, total_storage_mb: 0,
  });
  assert.equal(stats.total_users, 1);
});

test('charts: server-rendered with a keyboard group and a table view, no NaN', () => {
  const trend = html(createElement(TrendChart, {
    label: 'Active devices', labels: ['Sep 22', 'Sep 23'], series: [
      { key: 'dau', label: 'DAU', color: 's1', values: [3, null] },
      { key: 'mau', label: 'MAU', color: 's2', values: [9, 10] },
    ],
  }));
  assert.match(trend, /role="group" aria-label="Active devices\. Use arrow keys to read values\."/);
  assert.match(text(trend), /Sep 22 3 9 Sep 23 — 10/);
  assert.doesNotMatch(trend, /NaN/);
  const columns = html(createElement(ColumnChart, {
    label: 'Spend', valueLabel: 'Spend', ceiling: { value: 10, label: 'cap $10.00' },
    columns: [{ label: 'Sep 24', value: 12 }, { label: 'Sep 23', value: 0 }],
  }));
  assert.match(text(columns), /cap \$10\.00/);
  assert.match(text(columns), /Sep 24 12 Sep 23 0/);
  assert.match(text(html(createElement(TrendChart, { label: 'x', labels: [], series: [] }))), /No points in this window/);
  assert.deepEqual(niceTicks(9.7), [0, 2.5, 5, 7.5, 10]);
  assert.ok(rampAlpha(1) <= 0.75, 'heat cells must keep ink text at AA');
});

test('async section: loading, error and "updating" states are all announced', () => {
  const base = { title: 'Costs', onRetry: () => {}, children: 'content' };
  const loading = html(createElement(AsyncSection, { ...base, loading: true, error: null, hasData: false }));
  assert.match(loading, /aria-busy="true"/);
  assert.match(loading, /role="status"[^>]*>Loading Costs…/);
  assert.doesNotMatch(loading, /content/);
  const failed = html(createElement(AsyncSection, { ...base, loading: false, error: new AdminApiError('SUPABASE_QUERY_FAILED', 500), hasData: false }));
  assert.match(failed, /role="alert"/);
  assert.match(text(failed), /Admin data is temporarily unavailable\. Try again\./);
  assert.match(failed, /<button type="button"[^>]*>.*Try again<\/button>/);
  const updating = html(createElement(AsyncSection, { ...base, loading: true, error: null, hasData: true }));
  assert.match(text(updating), /Updating… content/);
  const expired = text(html(QueryBlock<number>({
    query: { data: null, error: new AdminApiError('UNAUTHORIZED', 401), loading: false, reload: () => {} },
    label: 'x',
    children: () => 'never',
  }) as ReactElement));
  assert.match(expired, /Sign in/);
  assert.doesNotMatch(expired, /never/);
});

test('empty states are designed, not blank', () => {
  const noInstalls = data.readActivationFunnel({
    ...funnelPayload,
    steps: funnelPayload.steps.map((step) => ({ ...step, devices: 0 })),
    api_key_added: 0,
    cohorts: [],
  });
  assert.match(text(html(createElement(FunnelView, { data: noInstalls }))), /No installs in this window/);
  assert.match(text(html(createElement(LogsTable, { logs: [] }))), /No logs match these filters/);
  assert.match(text(html(createElement(SupportTable, { contacts: [] }))), /No support submissions found/);
  assert.match(text(html(createElement(SentryIssuesView, { data: { rows: [], total: 0, limit: 50 } }))), /No unresolved issues/);
  const quiet = data.readErrorAnalytics({ ...errorPayload, by_version: [], top_groups: [] });
  const out = text(html(createElement(ErrorAnalyticsView, { data: quiet })));
  assert.match(out, /No active devices in this window/);
  assert.match(out, /No errors in this window/);
});

test('crashes matrix hatches cells with no active devices instead of showing zero', () => {
  const markup = html(createElement(ErrorAnalyticsView, { data: errors }));
  assert.match(markup, /class="hatch[^"]*"[^>]*title="No active devices">—/);
});

test('subscriptions: lens glossary, runway countdown and webhook matrix', () => {
  const summary = text(html(createElement(SubscriptionSummaryView, { data: subscriptions })));
  assert.match(summary, /7 with Pro access/);
  assert.match(summary, /Grace period 2 16\.7% of accounts Lapsed billing/);
  const runway = html(createElement(RevenueHealthView, { data: revenue, now: NOW }));
  assert.match(text(runway), /5d payer@example\.com pro_monthly · active · auto-renew Off/);
  assert.match(runway, /href="\/dashboard\/users\/00000000-0000-4000-8000-000000000001"/);
  assert.match(text(runway), /RENEWAL 2/);
});

test('costs: the receipt names every line the old cards did', () => {
  const out = text(html(createElement(FreeTierView, { data: freeTier })));
  for (const line of ['Spend, last 3 days', 'Days at a cap', 'Stuck reservations', 'Fail-safe charges', 'Devices', 'Install clients']) {
    assert.ok(out.includes(line), line);
  }
  assert.match(out, /Reservations created in window/);
});

test('operations: the audit log renders as a timeline with links and no secrets', () => {
  const audit = data.readOpsRecords({
    kind: 'admin_operation_events', total: 1, limit: 50, offset: 0,
    summary: [{ key: 'user_delete · failed', count: 1 }],
    rows: [{
      event_id: 'e1', created_at: '2026-09-24T10:15:00+00:00', action: 'user_delete', stage: 'failed',
      error_code: 'DELETE_SAGA_UNAVAILABLE', target_user_id: '00000000-0000-4000-8000-000000000001', operation_id: 'op-1',
    }],
  });
  const markup = html(createElement(OpsRecordsView, { data: audit }));
  assert.match(text(markup), /Sep 24, 2026 10:15 user_delete failed DELETE_SAGA_UNAVAILABLE/);
  assert.match(markup, /href="\/dashboard\/users\/00000000-0000-4000-8000-000000000001"/);
  assert.doesNotMatch(markup, /capability|lease/);
});

test('masthead: one h1 per page with the section kicker', () => {
  const out = html(createElement(Masthead, { section: 'Money', title: 'Costs', lede: 'Lede' }));
  assert.equal(out.match(/<h1/g)?.length, 1);
  assert.match(text(out), /Money Costs Lede/);
});

test('theme preference: only light and dark are stored; anything else follows the system', () => {
  assert.equal(readThemePreference('dark'), 'dark');
  assert.equal(readThemePreference('light'), 'light');
  assert.equal(readThemePreference('system'), 'system');
  assert.equal(readThemePreference('<script>'), 'system');
  assert.equal(readThemePreference(undefined), 'system');
});

test('navigation reaches every dashboard page', () => {
  const sidebar = readFileSync(new URL('../components/sidebar.tsx', import.meta.url), 'utf8');
  const pages = readdirSync(new URL('../app/dashboard/', import.meta.url), { withFileTypes: true })
    .filter((entry) => entry.isDirectory())
    .map((entry) => `/dashboard/${entry.name}`);
  for (const href of ['/dashboard', ...pages]) {
    assert.match(sidebar, new RegExp(`href: '${href}'`), href);
  }
  assert.match(sidebar, /aria-expanded=\{open\}/);
  assert.match(sidebar, /aria-controls="admin-sidebar"/);
  assert.match(sidebar, /aria-current=\{active \? 'page' : undefined\}/);
});
