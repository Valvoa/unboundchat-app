// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { createElement } from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import { readSentryIssuePage } from '../lib/api/admin-data';
import { SentryIssuesView } from '../components/views/crashes-view';

const issue = { id: '1', title: 'Synthetic crash', culprit: null, count: '10000', userCount: 2,
  lastSeen: '2026-09-24T00:00:00Z', level: 'error', status: 'unresolved', permalink: 'https://sentry.example.invalid/1' };
const page = (stats?: unknown) => readSentryIssuePage({ rows: [{ ...issue, stats }], total: 1, limit: 100 });
const html = (stats?: unknown) => renderToStaticMarkup(createElement(SentryIssuesView, { data: page(stats) }));

test('14-day issue events use the returned timeline rather than lifetime count', () => {
  assert.equal(page({ '14d': [[1700000000, 1], [1700003600, 2]] }).rows[0].events14d, 3);
  assert.match(html({ '14d': [[1700000000, 1], [1700003600, 2]] }), /Events \(14d\).*?>3</);
  assert.doesNotMatch(html({ '14d': [[1700000000, 1], [1700003600, 2]] }), /10,000|10000/);
  assert.equal(page({ '14d': [[1700000000, 0]] }).rows[0].events14d, 0);
});

test('missing or malformed timeline is explicitly unavailable and never fabricated zero', () => {
  for (const stats of [undefined, null, {}, { '14d': [] }, { '14d': [[1, -1]] },
    { '14d': [[2, 1], [1, 2]] }, { '14d': [[1, 1], [1, 2]] },
    { '14d': [[1, Number.MAX_SAFE_INTEGER], [2, 1]] }, { '14d': [[1, '3']] }]) {
    assert.equal(page(stats).rows[0].events14d, null);
    assert.match(html(stats), /Events \(14d\) unavailable/);
    assert.doesNotMatch(html(stats), /10,000|10000/);
  }
});
