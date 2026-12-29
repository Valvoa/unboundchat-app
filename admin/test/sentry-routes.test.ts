// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { after, beforeEach, test } from 'node:test';
// @ts-expect-error -- Bun provides runtime module mocks without @types/bun.
import { mock } from 'bun:test';

const anchor = '2026-09-24T12:00:00.000Z';
const RealDate = Date;
const realFetch = globalThis.fetch;
const requested: string[] = [];
let sentryBody: unknown = [];
let sentryHeaders: Record<string, string> = {};
let sentryStatus = 200;

mock.module('@/lib/auth/admin-guard', () => ({
  requireAdmin: async () => ({ ok: true }),
  jsonOk: (body: unknown) => Response.json(body),
  jsonError: (error: string, status: number) => Response.json({ error }, { status }),
  logAdminRouteError: () => {},
}));

beforeEach(() => {
  requested.length = 0;
  sentryBody = [];
  sentryHeaders = {};
  sentryStatus = 200;
  process.env.SENTRY_AUTH_TOKEN = 'token';
  process.env.SENTRY_ORG = 'org';
  process.env.SENTRY_PROJECT = 'project';
  globalThis.fetch = (async (input: RequestInfo | URL) => {
    requested.push(String(input));
    return new Response(JSON.stringify(sentryBody), { status: sentryStatus, headers: sentryHeaders });
  }) as typeof fetch;
});
after(() => { globalThis.fetch = realFetch; });

const issue = {
  id: '1', title: 'Crash', culprit: 'main', count: '12', userCount: 3,
  lastSeen: anchor, level: 'error', status: 'unresolved', permalink: 'https://sentry.io/x',
};

test('missing Sentry configuration is its own 503, without a network call', async () => {
  const { GET } = await import('../app/api/sentry/issues/route');
  delete process.env.SENTRY_AUTH_TOKEN;
  const response = await GET(new Request('https://admin.example.invalid/api/sentry/issues'));
  assert.equal(response.status, 503);
  assert.deepEqual(await response.json(), { error: 'SENTRY_NOT_CONFIGURED' });
  assert.equal(requested.length, 0);
});

test('issues report Sentry\'s total so a capped list can say so', async () => {
  const { GET } = await import('../app/api/sentry/issues/route');
  sentryBody = [issue];
  sentryHeaders = { 'x-hits': '87' };
  const response = await GET(new Request('https://admin.example.invalid/api/sentry/issues?limit=50'));
  assert.deepEqual(await response.json(), { rows: [{ ...issue, events14d: null }], total: 87, limit: 50 });
  assert.equal(new URL(requested[0]).searchParams.get('statsPeriod'), '14d');
  sentryBody = [{ ...issue, count: '10000', stats: { '14d': [[1700000000, 1], [1700003600, 2]] } }];
  const timelineResponse = await GET(new Request('https://admin.example.invalid/api/sentry/issues'));
  const timeline = await timelineResponse.json();
  assert.equal(timeline.rows[0].events14d, 3);
  assert.equal(timeline.rows[0].count, '10000');
  // The client reader preserves the same distinction after the server envelope.
  const { readSentryIssuePage } = await import('../lib/api/admin-data');
  assert.equal(readSentryIssuePage(timeline).rows[0].events14d, 3);
  sentryBody = [{ id: 1 }];
  assert.equal((await GET(new Request('https://admin.example.invalid/api/sentry/issues'))).status, 500);
});

test('stats request an explicit 30-UTC-day window and drop older buckets', async () => {
  const { GET } = await import('../app/api/sentry/stats/route');
  const since = Date.parse('2026-08-26T00:00:00Z') / 1000;
  sentryBody = [[since - 86400, 5], [since, 2], [since + 86400, 3]];
  globalThis.Date = class extends RealDate {
    constructor(value?: string | number) { super(value ?? anchor); }
    static now() { return new RealDate(anchor).getTime(); }
  } as DateConstructor;
  try {
    const response = await GET(new Request('https://admin.example.invalid/api/sentry/stats?days=30'));
    assert.deepEqual(await response.json(), {
      days: 30, since: '2026-08-26T00:00:00.000Z', points: [[since, 2], [since + 86400, 3]],
    });
  } finally {
    globalThis.Date = RealDate;
  }
  assert.match(requested[0], new RegExp(`since=${since}`));
  sentryStatus = 502;
  assert.equal((await GET(new Request('https://admin.example.invalid/api/sentry/stats'))).status, 500);
});
