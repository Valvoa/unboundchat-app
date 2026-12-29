// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { Children, createElement, isValidElement, type ReactElement, type ReactNode } from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import LogsTable from '../components/views/logs-view';
import { SubscriptionRowsView } from '../components/views/subscriptions-view';
import type { AppLog, SubscriptionRow } from '../lib/api/admin-data';
import { readSubscriptionSummary } from '../lib/api/admin-data';
import { subscriptionPayload } from './fixtures/admin-payloads';
import { formatDateTime } from '../lib/utils/format';

const summary = readSubscriptionSummary({ ...subscriptionPayload, limit: 50, offset: 0 });
const paid = '2026-09-22T12:00:00Z';
const promo = '2026-09-23T12:00:00Z';
const trial = '2026-10-01T12:00:00Z';
function ends(overrides: Partial<SubscriptionRow>): string {
  const row: SubscriptionRow = { ...summary.rows[0], expires_at: paid, promo_expires_at: promo, trial_expires_at: trial, ...overrides };
  const markup = renderToStaticMarkup(createElement(SubscriptionRowsView, { data: { ...summary, as_of: '2026-09-24T12:00:00Z', rows: [row] } }));
  const cells = [...markup.matchAll(/<td\b[^>]*>([\s\S]*?)<\/td>/g)];
  return cells[5][1];
}

test('Ends follows the effective bucket despite historical expiries', () => {
  assert.equal(ends({ bucket: 'paying' }), formatDateTime(paid));
  assert.equal(ends({ bucket: 'promo' }), formatDateTime(promo));
  assert.equal(ends({ bucket: 'promo', promo_expires_at: null }), 'no expiry');
  assert.equal(ends({ bucket: 'trial' }), formatDateTime(trial));
  assert.equal(ends({ bucket: 'trial', trial_expires_at: null }), '—');
  assert.equal(ends({ bucket: 'free' }), '—');
});

test('grace shows an identifiable deadline and never guesses the eligible source', () => {
  assert.equal(ends({ bucket: 'grace', promo_expires_at: null }), formatDateTime('2026-09-29T12:00:00Z'));
  assert.equal(ends({ bucket: 'grace', expires_at: null }), formatDateTime('2026-09-30T12:00:00Z'));
  assert.equal(ends({ bucket: 'grace' }), '—');
  assert.equal(ends({ bucket: 'grace', expires_at: '2026-08-01T00:00:00Z' }), formatDateTime('2026-09-30T12:00:00Z'));
  assert.equal(ends({ bucket: 'grace', promo_expires_at: paid }), formatDateTime('2026-09-29T12:00:00Z'));
  assert.equal(ends({ bucket: 'grace', expires_at: null, promo_expires_at: null }), '—');
});

const message = '<script>alert("synthetic")</script> ' + 'long diagnostic message '.repeat(60) + '\nfinal diagnostic line';
const log: AppLog = {
  id: 'log-1', message, level: 'error', event: null, error_code: null, error: null,
  stack_trace: null, stack_digest: null, device_id: null, device_model: null,
  os_version: null, app_version: null, fields: null, extra_data: null,
  created_at: '2026-09-24T12:00:00Z',
};

function detailButton(node: ReactNode): ReactElement<{ 'aria-expanded': boolean; onClick: () => void }> | undefined {
  for (const child of Children.toArray(node)) {
    if (!isValidElement<{ children?: ReactNode; 'aria-label'?: string }>(child)) continue;
    if (child.type === 'button' && child.props['aria-label']?.endsWith('log details')) {
      return child as ReactElement<{ 'aria-expanded': boolean; onClick: () => void }>;
    }
    const found = detailButton(child.props.children);
    if (found) return found;
  }
}

// A render-phase click exercises the real handler and state with the server
// renderer; no global React mocks or additional DOM dependency are needed.
function OpenLog({ entry }: { entry: AppLog }) {
  const tree = LogsTable({ logs: [entry] });
  const button = detailButton(tree);
  assert.ok(button, 'nonempty message has a details button');
  if (!button.props['aria-expanded']) button.props.onClick();
  return tree;
}

test('message-only logs offer details while empty logs do not', () => {
  const markup = renderToStaticMarkup(createElement(LogsTable, { logs: [log] }));
  assert.match(markup, /aria-label="Show log details"/);
  assert.match(markup, /max-w-md truncate/);
  const empty = renderToStaticMarkup(createElement(LogsTable, { logs: [{ ...log, message: '' }] }));
  assert.doesNotMatch(empty, /aria-label="Show log details"/);
});

for (const error of [null, 'synthetic error']) {
  test(`expanded log retains the complete escaped message (other detail=${Boolean(error)})`, () => {
    const markup = renderToStaticMarkup(createElement(OpenLog, { entry: { ...log, error } }));
    assert.match(markup, /aria-expanded="true"/);
    const pre = markup.match(/<pre\b[^>]*>([\s\S]*?)<\/pre>/)?.[1];
    assert.equal(pre, message.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;'));
    assert.doesNotMatch(markup, /<script>/);
    if (error) assert.match(markup, /synthetic error/);
  });
}
