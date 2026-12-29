// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { createElement } from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
// @ts-expect-error -- Bun runtime module mocks, matching the existing route tests.
import { mock } from 'bun:test';
import { readFailures } from '../lib/api/failures';
import { FailuresView } from '../components/views/failures-view';

const key = { source: 'client', event: 'api.provider.failed', error_code: 'provider_invalid_request', devices_hour: 60, devices_day: 60, rows_hour: 1200, rows_day: 1200, previous_rows: 2, versions: ['1.5.190', '1.5.195'], platforms: ['android', 'windows', 'linux'], first_seen: '2026-10-29T05:00:00Z' };
const payload = { top_keys: [key], open_incidents: [key], last_evaluated_at: '2026-10-29T05:15:00Z', unknown_deliveries: 1 };
let allowed = true, calls = 0;
mock.module('@/lib/auth/admin-guard', () => ({
  requireAdmin: async () => allowed ? { ok: true } : { ok: false, response: Response.json({ error: 'FORBIDDEN' }, { status: 403 }) },
  jsonOk: (body: unknown) => Response.json(body), jsonError: (error: string, status: number) => Response.json({ error }, { status }), logAdminRouteError: () => {},
}));
mock.module('@/lib/supabase/server', () => ({ createAdminClient: () => ({ rpc: async (name: string, args: unknown) => {
  calls++; assert.equal(name, 'admin_get_failures'); assert.deepEqual(args, {}); return { data: payload, error: null };
} }) }));
test('Failures route and existing ledger rendering carry incidents, counts, platforms and day change', async () => {
  const { GET } = await import('../app/api/supabase/failures/route');
  const response = await GET(); assert.equal(response.status, 200);
  const data = readFailures(await response.json());
  const html = renderToStaticMarkup(createElement(FailuresView, { data })).replace(/<!--.*?-->/g, "");
  for (const text of ['Open incidents', 'Top 10 failure keys', 'api.provider.failed', 'provider_invalid_request', '60 / 60', '1.2K / 1.2K', '+1.2K', 'android, windows, linux', '1.5.195', 'Email attempts requiring review']) assert.ok(html.includes(text), text);
  assert.ok(html.includes('class="ledger"')); assert.ok(html.includes('/dashboard/logs?event='));
  const prior = calls; allowed = false;
  assert.equal((await GET()).status, 403); assert.equal(calls, prior); allowed = true;
});
test('Failures empty tables and malformed SQL shape remain explicit', () => {
  const html = renderToStaticMarkup(createElement(FailuresView, { data: { ...payload, top_keys: [], open_incidents: [] } }));
  assert.ok(html.includes('No failures in this window'));
  assert.throws(() => readFailures({ ...payload, top_keys: [{ ...key, devices_day: '60' }] }));
});
