// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { test } from 'node:test';
import AsyncSection from '../components/async-section';
import { createElement } from 'react';
import { renderToStaticMarkup } from 'react-dom/server';

for (const quietTitle of [true, false]) {
  test(`async section renders interactive actions once (quietTitle=${quietTitle})`, () => {
    const markup = renderToStaticMarkup(createElement(AsyncSection, {
      title: 'Registered accounts',
      description: 'Account filters',
      quietTitle,
      loading: false,
      error: null,
      onRetry: () => {},
      hasData: true,
      actions: createElement('label', null, 'Search email',
        createElement('input', { type: 'search', name: 'search' })),
    }, 'Account rows'));

    assert.equal(markup.match(/<input\b/g)?.length, 1);
    assert.equal(markup.match(/Search email/g)?.length, 1);
    assert.match(markup, /<h2\b[^>]*>Registered accounts<\/h2>/);
    assert.match(markup, /Account filters/);
    assert.match(markup, /Account rows/);
    if (quietTitle) {
      assert.match(markup, /class="[^"]*sr-only[^"]*"[^>]*><div[^>]*><h2/);
      assert.match(markup, /<div class="mb-4 flex flex-wrap items-end justify-end gap-3"><label/);
    }
  });
}
