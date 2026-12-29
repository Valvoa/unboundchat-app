// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { readdirSync, readFileSync, statSync } from 'node:fs';
import path from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { assertFixtureMode, fixtureModeEnabled } from '../dev/fixtures/gate';
import { resolveFixture } from '../dev/fixtures/payloads';
import * as data from '../lib/api/admin-data';

const adminRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');

test('fixture mode is off in production builds, even with the flag set', () => {
  assert.equal(fixtureModeEnabled({ NODE_ENV: 'production', ADMIN_FIXTURES: '1' }), false);
  assert.throws(() => assertFixtureMode({ NODE_ENV: 'production', ADMIN_FIXTURES: '1' }), /local-only/);
});

test('fixture mode needs the explicit flag outside production', () => {
  assert.equal(fixtureModeEnabled({ NODE_ENV: 'development' }), false);
  assert.equal(fixtureModeEnabled({ NODE_ENV: 'development', ADMIN_FIXTURES: 'true' }), false);
  assert.equal(fixtureModeEnabled({ NODE_ENV: 'development', ADMIN_FIXTURES: '1' }), true);
  assert.equal(fixtureModeEnabled({ NODE_ENV: 'test', ADMIN_FIXTURES: '1' }), true);
});

test('the Sentry fixture preload is inert in production', () => {
  const preload = path.join(adminRoot, 'dev/fixtures/sentry-preload.mjs');
  const script = `import(${JSON.stringify(preload)}).then((m) => {
    const before = globalThis.fetch;
    process.stdout.write(JSON.stringify({
      prod: m.fixturePreloadActive({ NODE_ENV: 'production', ADMIN_FIXTURES: '1', ADMIN_FIXTURE_SENTRY_BASE: 'http://127.0.0.1:1/' }),
      remote: m.fixturePreloadActive({ NODE_ENV: 'development', ADMIN_FIXTURES: '1', ADMIN_FIXTURE_SENTRY_BASE: 'https://evil.example/' }),
      patched: globalThis.fetch !== before,
    }));
  });`;
  const out = execFileSync('node', ['--input-type=module', '-e', script], {
    env: { ...process.env, NODE_ENV: 'production', ADMIN_FIXTURES: '1', ADMIN_FIXTURE_SENTRY_BASE: 'http://127.0.0.1:1/' },
  }).toString();
  assert.deepEqual(JSON.parse(out), { prod: false, remote: false, patched: false });
});

function sourceFiles(dir: string): string[] {
  return readdirSync(dir).flatMap((name) => {
    const full = path.join(dir, name);
    if (statSync(full).isDirectory()) return sourceFiles(full);
    return /\.(ts|tsx|js|mjs)$/.test(name) ? [full] : [];
  });
}

test('no shipped module can reach the fixture harness', () => {
  const shipped = [
    ...sourceFiles(path.join(adminRoot, 'app')),
    ...sourceFiles(path.join(adminRoot, 'components')),
    ...sourceFiles(path.join(adminRoot, 'lib')),
    path.join(adminRoot, 'proxy.ts'),
    path.join(adminRoot, 'next.config.js'),
  ];
  for (const file of shipped) {
    assert.doesNotMatch(readFileSync(file, 'utf8'), /dev\/fixtures|ADMIN_FIXTURE/, file);
  }
});

// The design harness serves these; if a contract changes, the fixtures must follow.
test('fixture payloads satisfy the admin data contracts', () => {
  const now = new Date('2026-09-24T12:00:00Z');
  const rpc = (name: string, args: Record<string, unknown>) =>
    resolveFixture({ kind: 'rpc', name, args, query: new URLSearchParams() }, 'default', now).body;
  const caps = { daily_cost_usd: 10, daily_requests: 2000, source: 'default' };
  for (const scenario of ['default', 'empty'] as const) {
    const call = (name: string, args: Record<string, unknown>) =>
      resolveFixture({ kind: 'rpc', name, args, query: new URLSearchParams() }, scenario, now).body;
    data.readGrowth(call('admin_get_growth', { p_days: 30, p_cohort_weeks: 8 }));
    data.readActivationFunnel(call('admin_get_activation_funnel', { p_days: 30 }));
    data.readSubscriptionSummary({ ...(call('admin_get_subscription_summary', { p_limit: 50, p_offset: 0 }) as object), limit: 50, offset: 0 });
    data.readRevenueHealth(call('admin_get_revenue_health', { p_days: 30, p_risk_days: 14 }));
    data.readFreeTierSummary({ ...(call('admin_get_free_tier_summary', { p_days: 30 }) as object), caps });
    data.readCostAnalytics(call('admin_get_analytics', { p_kind: 'costs', p_days: 30 }));
    data.readErrorAnalytics(call('admin_get_error_analytics', { p_days: 30 }));
    data.readOpsHealth(call('admin_get_ops_health', { p_days: 14, p_stale_days: 14 }));
    for (const kind of data.OPS_KINDS) {
      data.readOpsRecords({ ...(call('admin_get_ops_records', { p_kind: kind, p_limit: 50, p_offset: 0 }) as object), kind, limit: 50, offset: 0 });
    }
    data.readUserPage({ ...(call('admin_list_users', { p_sort: 'last_sync', p_limit: 50, p_offset: 0 }) as object), limit: 50, offset: 0 });
    data.readSupportReasons(call('admin_get_support_reasons', { p_days: 7 }));
  }
  const quiet = data.readUserPage({
    ...(rpc('admin_list_users', { p_sort: 'last_used', p_limit: 50, p_offset: 0, p_bucket: 'paying', p_recency: 'dormant' }) as object),
    limit: 50, offset: 0,
  });
  assert.ok(quiet.rows.every((row) => row.bucket === 'paying' && row.recency === 'dormant'));
  data.readDevicePage({ rows: rpc('admin_get_device_users', { p_limit: 200 }), next_after: null });
  data.readUserDetail(rpc('admin_get_user_detail', { p_user_id: '5c1f0e2a-7b3d-4c8e-9a1f-000000000003' }));
  const summary = data.readSubscriptionSummary({ ...(rpc('admin_get_subscription_summary', { p_limit: 50, p_offset: 0 }) as object), limit: 50, offset: 0 });
  assert.equal(summary.total_users, 500);
});
