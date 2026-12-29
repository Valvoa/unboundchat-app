// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { createElement, type ReactElement } from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import {
  errorPayload,
  growthPayload,
  subscriptionPayload,
  supportReasonsPayload,
  userDetailPayload,
  userPagePayload,
} from './fixtures/admin-payloads';
import * as data from '../lib/api/admin-data';
import { readRailCollapsed } from '../lib/theme';
import { DevicesTable, RegisteredUsersTable } from '../components/views/users-view';
import { UserDetailView } from '../components/views/user-detail-view';
import { ReasonTally } from '../components/views/support-view';
import { ErrorAnalyticsView } from '../components/views/crashes-view';
import { GrowthView } from '../components/views/growth-view';
import { AccountsInstrument, buildChecks } from '../components/views/overview-view';

const html = (element: ReactElement) => renderToStaticMarkup(element);
const text = (markup: string) => markup.replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ');
const NOW = Date.parse('2026-09-24T12:00:00Z');

test('accounts list: last used with recency word, 7/30-day sessions and minutes, linked devices', () => {
  const page = data.readUserPage({ ...userPagePayload, limit: 50, offset: 0 });
  const markup = html(createElement(RegisteredUsersTable, { rows: page.rows }));
  const out = text(markup);
  assert.match(out, /Last used Last 7 days Last 30 days Devices/);
  assert.match(out, /Today .* 3 sess · 12 min 6 sess · 42 min/);
  assert.match(out, /never signed in/);
  assert.match(markup, /href="\/dashboard\/users\/00000000-0000-4000-8000-000000000001"/);
});

test('accounts contract: recency and activity fields are required and bounded', () => {
  const row = userPagePayload.rows[0];
  for (const bad of [
    { ...row, recency: 'recent' },
    { ...row, last_used_at: 'not a date' },
    { ...row, sessions_7d: -1 },
    { ...row, minutes_30d: undefined },
  ]) {
    assert.throws(() => data.readUserPage({ total: 1, limit: 50, offset: 0, rows: [bad] }), /unreadable response/);
  }
});

test('devices tab: last used, 30-day sessions and minutes, signed-in marker', () => {
  const page = data.readDevicePage({
    next_after: null,
    rows: [{
      device_id: 'dev-anon', last_active: '2026-09-24T09:00:00Z', first_seen: '2026-09-01', total_sessions: 12,
      total_messages: 40, total_duration_seconds: 3600, active_days: 5, latest_version: '1.5.124', platform: 'linux',
      installed_at: '2026-09-01T00:00:00Z', install_version: '1.5.100', sessions_30d: 4, minutes_30d: 21, signed_in: true,
    }],
  });
  const out = text(html(createElement(DevicesTable, { rows: page.rows })));
  assert.match(out, /dev-anon signed in linux/);
  assert.match(out, /4 sess · 21 min/);
  assert.match(out, /Minutes .* 60 /);
  assert.throws(() => data.readDevicePage({ next_after: null, rows: [{ ...page.rows[0], signed_in: 'yes' }] }));
});

test('account detail: activity strip and per-device last used and 30-day activity', () => {
  const detail = data.readUserDetail(userDetailPayload);
  const markup = html(createElement(UserDetailView, { data: detail, now: NOW }));
  const out = text(markup);
  assert.match(out, /Last used Today .* Last 7 days 3 sessions · 12 min Last 30 days 3 sessions · 12 min Messages · 30 days 6/);
  assert.match(out, /Pixel dev1 Active Platform android Version 1\.5\.124 Last used/);
  assert.match(out, /Sessions 3 Minutes 12 Messages 6 Days 2 last 30 UTC days/);
  // Phones get a vertical timeline instead of a sideways scroll.
  assert.match(markup, /<ol class="relative my-3 space-y-3 border-l[^"]*sm:hidden" aria-label="Account timeline">/);
  assert.match(out, /Last used Sep 24, 2026/);
});

test('support: reason counts cover the whole window and are one-click filters', () => {
  const reasons = data.readSupportReasons(supportReasonsPayload);
  const markup = html(createElement(ReasonTally, { data: reasons, days: 7, selected: 'bug', onSelect: () => {} }));
  const out = text(markup);
  assert.match(out, /all 6 submissions in 7 UTC days/);
  assert.match(out, /bug 3 50%/);
  assert.match(markup, /<button type="button" aria-pressed="true"[^>]*>.*bug/);
  // "unspecified" cannot be matched exactly, so it is not a button.
  assert.doesNotMatch(markup, /<button[^>]*>(?:(?!<\/button>).)*unspecified/);
  assert.throws(() => data.readSupportReasons({ total: 1, reasons: supportReasonsPayload.reasons }));
});

test('overview: customer signal links to the filtered list; quiet payers become a check', () => {
  const summary = data.readSubscriptionSummary({ ...subscriptionPayload, limit: 50, offset: 0 });
  const markup = html(createElement(AccountsInstrument, { data: summary, customers: { active7d: 1, quiet: 1 } }));
  assert.match(text(markup), /Active customers 1 of 2 paying used the app in 7 days/);
  assert.match(markup, /href="\/dashboard\/users\?bucket=paying&amp;recency=7d"/);
  assert.match(markup, /href="\/dashboard\/users\?bucket=paying&amp;recency=dormant"/);
  const checks = buildChecks({ freeTier: null, errors: null, health: null, revenue: null, subscriptions: null, quietCustomers: 2 });
  const quiet = checks.find((check) => check.id === 'quiet-customers');
  assert.equal(quiet?.tone, 'warn');
  assert.equal(quiet?.href, '/dashboard/users?bucket=paying&recency=dormant');
  const page = readFileSync(new URL('../app/dashboard/page.tsx', import.meta.url), 'utf8');
  assert.match(page, /\/api\/supabase\/users\?bucket=paying&recency=7d&limit=1/);
});

test('phones: retention and crash grids stack instead of scrolling sideways', () => {
  const growth = html(createElement(GrowthView, { data: data.readGrowth(growthPayload) }));
  assert.match(growth, /<ol class="space-y-2 sm:hidden" aria-label="Install-cohort retention by week">/);
  assert.match(text(growth), /Sep 14, 2026 2 installs Day 1 100\.0% 2\/2 Day 7 0\.0% 0\/2 Day 30 —/);
  const crashes = html(createElement(ErrorAnalyticsView, { data: data.readErrorAnalytics(errorPayload) }));
  assert.match(crashes, /<ol class="space-y-3 sm:hidden">/);
  assert.match(text(crashes), /1\.0 android 2\.0K 2 \/ 1d/);
});

test('navigation rail: collapse state is remembered and announced', () => {
  assert.equal(readRailCollapsed('collapsed'), true);
  assert.equal(readRailCollapsed('expanded'), false);
  assert.equal(readRailCollapsed(undefined), false);
  const sidebar = readFileSync(new URL('../components/sidebar.tsx', import.meta.url), 'utf8');
  assert.match(sidebar, /aria-expanded=\{!collapsed\}/);
  assert.match(sidebar, /rememberRail\(!value\)/);
  const layout = readFileSync(new URL('../app/dashboard/layout.tsx', import.meta.url), 'utf8');
  assert.match(layout, /readRailCollapsed\(store\.get\(RAIL_COOKIE\)\?\.value\)/);
});
