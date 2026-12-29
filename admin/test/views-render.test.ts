// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { beforeEach, test } from 'node:test';
import { createElement, type ReactElement } from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
// @ts-expect-error -- Bun provides runtime module mocks without @types/bun.
import { mock } from 'bun:test';
import {
  USER_A,
  costPayload,
  errorPayload,
  freeTierSql,
  funnelPayload,
  growthPayload,
  legacySubscriptionRows,
  legacyWeeklyFunnel,
  opsHealthPayload,
  opsRecordsSql,
  revenuePayload,
  subscriptionPayload,
  userDetailPayload,
} from './fixtures/admin-payloads';
import * as data from '../lib/api/admin-data';
import FunnelView from '../components/views/funnel-view';
import {
  RevenueHealthView,
  SubscriptionRowsView,
  SubscriptionSummaryView,
} from '../components/views/subscriptions-view';
import { ByokCostView, FreeTierView } from '../components/views/costs-view';
import { ErrorAnalyticsView, SentryIssuesView } from '../components/views/crashes-view';
import { GrowthView } from '../components/views/growth-view';
import { UserDetailView } from '../components/views/user-detail-view';
import { SyncHealthView, TelemetryHealthView } from '../components/views/health-view';
import { OpsRecordsView } from '../components/views/operations-view';
import LogsTable from '../components/views/logs-view';
import DataTable from '../components/data-table';
import Pager from '../components/pager';

// Each view is rendered from what its ROUTE returns (the route runs against the
// SQL-shaped fixture and its reader), so a route/page shape mismatch fails here.
let rpcResult: unknown = null;
mock.module('@/lib/auth/admin-guard', () => ({
  requireAdmin: async () => ({ ok: true }),
  jsonOk: (body: unknown) => Response.json(body),
  jsonError: (error: string, status: number) => Response.json({ error }, { status }),
  logAdminRouteError: () => {},
}));
mock.module('@/lib/supabase/server', () => ({
  createAdminClient: () => ({
    rpc: async () => ({ data: rpcResult, error: null }),
  }),
}));
beforeEach(() => { rpcResult = null; });

async function viaRoute<T>(
  load: () => Promise<{ GET: (request: Request) => Promise<Response> }>,
  path: string,
  sql: unknown,
  read: (value: unknown) => T
): Promise<T> {
  rpcResult = sql;
  const { GET } = await load();
  const response = await GET(new Request(`https://admin.example.invalid${path}`));
  assert.equal(response.status, 200);
  return read(await response.json());
}

const html = (element: ReactElement) => renderToStaticMarkup(element);
const text = (markup: string) => markup.replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ');

test('report rows offer click-only reveal and mark purged content', () => {
  const report = {
    kind: 'ai_content_reports' as const, total: 2, limit: 50, offset: 0,
    purged_count: 1, summary: [{ key: 'bad', count: 2 }],
    rows: [
      { id: USER_A, created_at: '2026-09-24T12:00:00Z', reason: 'bad',
        content_removed: false, has_note: true, has_image: false },
      { id: '00000000-0000-4000-8000-000000000002',
        created_at: '2026-01-01T12:00:00Z', reason: 'bad',
        content_removed: true, has_note: false, has_image: false },
    ],
  };
  const out = html(createElement(OpsRecordsView, { data: report }));
  assert.match(out, /Show content/);
  assert.match(out, /Content removed after 90 days/);
  assert.match(out, /Content retained for 90 days; 1 purged/);
  assert.doesNotMatch(out, /reply text|user note|image_url|content_excerpt/);
});

test('funnel: route → reader → view renders bounded conversions', async () => {
  const funnel = await viaRoute(
    () => import('../app/api/supabase/funnel/route'),
    '/api/supabase/funnel?days=30', funnelPayload, data.readActivationFunnel,
  );
  const out = text(html(createElement(FunnelView, { data: funnel })));
  assert.match(out, /Sent a message 60 75\.0% of previous step · 50\.0% of installs/);
  assert.match(out, /Added their own API key: 12 \(10\.0% of installs\)/);
  assert.doesNotMatch(out, /NaN|undefined|Baseline/);
});

test('funnel: the weekly legacy payload that crashed the page is rejected, not rendered', () => {
  assert.throws(() => data.readActivationFunnel(legacyWeeklyFunnel), /unreadable response/);
  const page = readFileSync(new URL('../app/dashboard/funnel/page.tsx', import.meta.url), 'utf8');
  assert.match(page, /useAdminQuery\(`\/api\/supabase\/funnel\?days=\$\{days\}`, readActivationFunnel\)/);
});

test('subscriptions: buckets add up to every account and rows link to the account', async () => {
  const summary = await viaRoute(
    () => import('../app/api/supabase/subscriptions/route'),
    '/api/supabase/subscriptions', subscriptionPayload, data.readSubscriptionSummary,
  );
  const out = text(html(createElement(SubscriptionSummaryView, { data: summary })));
  assert.match(out, /All accounts 12/);
  assert.match(out, /Paying 2 16\.7% of accounts/);
  assert.match(out, /3 row\(s\) are marked Pro without verified paid billing \(1 sandbox\)/);
  const rows = html(createElement(SubscriptionRowsView, { data: summary }));
  assert.match(rows, new RegExp(`href="/dashboard/users/${USER_A}"`));
  assert.throws(() => data.readSubscriptionSummary(legacySubscriptionRows));
  const health = await viaRoute(
    () => import('../app/api/supabase/revenue-health/route'),
    '/api/supabase/revenue-health', revenuePayload, data.readRevenueHealth,
  );
  const healthOut = text(html(createElement(RevenueHealthView, { data: health, now: Date.parse('2026-09-24T12:00:00Z') })));
  assert.match(healthOut, /Counts only/);
  assert.match(healthOut, /25\.0% of paying \+ churned/);
  assert.match(healthOut, /payer@example\.com/);
});

test('costs: operator free-tier spend against the cap, BYOK spend with search cost', async () => {
  const free = await viaRoute(
    () => import('../app/api/supabase/free-tier/route'),
    '/api/supabase/free-tier?days=3', freeTierSql, data.readFreeTierSummary,
  );
  const freeOut = text(html(createElement(FreeTierView, { data: free })));
  assert.match(freeOut, /Today \(UTC\) \$1\.30 13\.0% of cost cap · 40 requests/);
  assert.match(freeOut, /Daily cap: \$10\.00 and 2\.0K requests/);
  assert.match(freeOut, /Stuck reservations 1/);
  const byok = await viaRoute(
    () => import('../app/api/supabase/cost-analytics/route'),
    '/api/supabase/cost-analytics?days=3', costPayload, data.readCostAnalytics,
  );
  const byokOut = text(html(createElement(ByokCostView, { data: byok, days: 3 })));
  assert.match(byokOut, /Total user spend \$1\.75 \$1\.25 model \+ \$0\.50 web search/);
});

test('crashes: a missing rate shows as —, and a capped Sentry list says so', async () => {
  const errors = await viaRoute(
    () => import('../app/api/supabase/errors/route'),
    '/api/supabase/errors', errorPayload, data.readErrorAnalytics,
  );
  const markup = html(createElement(ErrorAnalyticsView, { data: errors }));
  const out = text(markup);
  assert.match(out, /1\.0 android 1 2 1 2000\.0/);
  assert.match(out, /0\.9 unknown 0 0 0 —/);
  const href = markup.match(/href="([^"]*dashboard\/logs[^"]*)"/)![1].replaceAll('&amp;', '&');
  const link = new URL(href, 'https://admin.example.invalid');
  assert.equal(link.searchParams.get('level'), 'error-or-fatal');
  assert.deepEqual(JSON.parse(link.searchParams.get('group')!), { event: 'sync_failed', error_code: 'E1', stack_digest: 'dg1' });
  assert.equal(link.searchParams.get('startDate'), errors.window.start_date);
  assert.equal(link.searchParams.get('endDate'), errors.window.end_date_exclusive);
  const issues = data.readSentryIssuePage({
    rows: [{
      id: '1', title: 'Crash', culprit: null, count: '12', userCount: 3, lastSeen: '2026-09-24T00:00:00Z',
      level: 'error', status: 'unresolved', permalink: 'https://sentry.io/x',
    }],
    total: 87,
    limit: 1,
  });
  assert.match(text(html(createElement(SentryIssuesView, { data: issues }))), /first 1 unresolved issues of 87/);
});

test('growth: stickiness, retention and device mix render from the route payload', async () => {
  const growth = await viaRoute(
    () => import('../app/api/supabase/growth/route'),
    '/api/supabase/growth?days=3', growthPayload, data.readGrowth,
  );
  const out = text(html(createElement(GrowthView, { data: growth })));
  assert.match(out, /Stickiness 33\.3%/);
  assert.match(out, /WAU \/ MAU 2 \/ 3/);
  assert.match(out, /Sep 14, 2026 2 100\.0% 2\/2 0\.0% 0\/2 —/);
  assert.match(out, /android 2 66\.7%/);
});

test('user detail: SQL totals past 1,000 events, entitlement, devices', async () => {
  const detail = await viaRoute(
    () => import('../app/api/supabase/user-detail/route'),
    `/api/supabase/user-detail?userId=${USER_A}`, userDetailPayload, data.readUserDetail,
  );
  const out = text(html(createElement(UserDetailView, { data: detail, now: Date.parse('2026-09-24T12:00:00Z') })));
  assert.match(out, /Total \$13\.2550/);
  assert.match(out, /Requests 1\.2K/);
  assert.match(out, /Bucket Paying/);
  assert.match(out, /Pixel dev1 Active Platform android Version 1\.5\.124/);
  assert.match(out, /No deletion requested/);
});

test('health and operations render counts without content fields', async () => {
  const health = await viaRoute(
    () => import('../app/api/supabase/ops-health/route'),
    '/api/supabase/ops-health', opsHealthPayload, data.readOpsHealth,
  );
  assert.match(text(html(createElement(SyncHealthView, { data: health }))), /Paying, no sync in 14\+ days 1 50\.0% of paying accounts/);
  assert.match(text(html(createElement(TelemetryHealthView, { data: health }))), /Storage guard ACTIVE/);
  const records = await viaRoute(
    () => import('../app/api/supabase/ops-records/route'),
    '/api/supabase/ops-records?kind=account_deletions', opsRecordsSql, data.readOpsRecords,
  );
  const out = html(createElement(OpsRecordsView, { data: records }));
  assert.match(text(out), /Deletion tombstones 1/);
  assert.doesNotMatch(out, /capability|lease/);
});

test('logs: details open with a real button that reports its state', () => {
  const out = html(createElement(LogsTable, {
    logs: [{
      id: 'l1', level: 'error', message: '', event: 'sync_failed', error_code: 'E1', error: 'boom',
      stack_trace: null, stack_digest: 'dg1', device_id: 'd', device_model: 'Pixel', os_version: '14',
      app_version: '1.0', fields: null, extra_data: null, created_at: '2026-09-24T00:00:00Z',
    }],
  }));
  assert.match(out, /<button type="button" aria-expanded="false" aria-label="Show log details"/);
  assert.doesNotMatch(out, /<tr[^>]*onClick/);
});

test('data table: sortable headers are buttons with aria-sort, navigable rows are links', () => {
  const out = html(createElement(DataTable<{ id: string; name: string }>, {
    data: [{ id: 'u1', name: 'Ana' }],
    columns: [{ key: 'name', header: 'Name' }, { key: 'id', header: 'ID', sortable: false }],
    rowHref: (row) => `/dashboard/users/${row.id}`,
  }));
  assert.match(out, /<th scope="col" aria-sort="none"><button type="button"/);
  assert.match(out, /<th scope="col">ID<\/th>/);
  assert.match(out, /<a[^>]*href="\/dashboard\/users\/u1"/);
});

test('pager says when more records exist beyond the current page', () => {
  const out = text(html(createElement(Pager, {
    offset: 0, limit: 100, total: 321, shown: 100, noun: 'logs', onChange: () => {},
  })));
  assert.match(out, /Showing 1–100 of 321 logs \(more records available\)/);
});

test('crashes page loads its four sources independently (no all-or-nothing Promise.all)', () => {
  const page = readFileSync(new URL('../app/dashboard/crashes/page.tsx', import.meta.url), 'utf8');
  assert.doesNotMatch(page, /Promise\.all\(/);
  assert.match(page, /useAdminQuery\(`\/api\/supabase\/errors\?days=\$\{WINDOW_DAYS\}`, readErrorAnalytics\)/);
  assert.match(page, /useAdminQuery\(`\/api\/sentry\/stats\?days=\$\{WINDOW_DAYS\}`, readSentryStatsWindow\)/);
  assert.match(page, /useAdminQuery\(`\/api\/sentry\/issues\?limit=\$\{ISSUE_LIMIT\}`, readSentryIssuePage\)/);
  assert.match(page, /useAdminQuery\('\/api\/supabase\/failures', readFailures\)/);
  assert.equal(page.match(/<AsyncSection/g)?.length, 4);
});
