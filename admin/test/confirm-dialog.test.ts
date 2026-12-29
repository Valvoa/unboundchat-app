// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { describe, test } from 'node:test';
import { createElement } from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import { AdminApiError } from '../lib/api/client';
import {
  canSubmitPromoGrant,
  initialPromoGrantState,
  promoGrantReducer,
  type PromoGrantState,
} from '../lib/promo-grant-state';
import ConfirmDialog from '../components/confirm-dialog';
import * as deletionConfirmation from '../lib/user-delete-confirmation';

function renderPromoDialog(confirmDisabled: boolean): string {
  return renderToStaticMarkup(
    createElement(
      ConfirmDialog,
      {
        open: true,
        title: 'Grant Promo Access',
        message: 'Grant Pro access to target@example.com.',
        confirmLabel: 'Grant Access',
        confirmDisabled,
        error: createElement('p', null, 'The request failed. Retry available.'),
        onConfirm: () => {},
        onCancel: () => {},
      },
      createElement('input', {
        value: 'beta_tester',
        readOnly: true,
        'aria-label': 'Reason',
      })
    )
  );
}

describe('ConfirmDialog controlled content', () => {
  test('preserves input and error content while allowing a retry', () => {
    const markup = renderPromoDialog(false);
    const confirmButton = markup.match(/<button[^>]*>Grant Access<\/button>/)?.[0];

    assert.match(markup, /<input[^>]*value="beta_tester"/);
    assert.match(markup, /The request failed\. Retry available\./);
    assert.ok(confirmButton);
    assert.doesNotMatch(confirmButton, /\sdisabled=""/);
  });

  test('can disable confirmation without disabling cancellation', () => {
    const markup = renderPromoDialog(true);
    const cancelButton = markup.match(/<button[^>]*>Cancel<\/button>/)?.[0];
    const confirmButton = markup.match(/<button[^>]*>Grant Access<\/button>/)?.[0];

    assert.ok(cancelButton);
    assert.ok(confirmButton);
    assert.doesNotMatch(cancelButton, /\sdisabled=""/);
    assert.match(confirmButton, /\sdisabled=""/);
  });
});

describe('promo grant lifecycle', () => {
  test('retains the reason after failure and resets only after success', () => {
    let state: PromoGrantState = promoGrantReducer(
      initialPromoGrantState,
      { type: 'open' }
    );
    state = promoGrantReducer(state, {
      type: 'reasonChanged',
      reason: 'beta_tester',
    });
    state = promoGrantReducer(state, { type: 'submit' });

    assert.equal(state.busy, true);
    assert.equal(state.reason, 'beta_tester');

    const busyState = state;
    assert.strictEqual(
      promoGrantReducer(state, { type: 'cancel' }),
      busyState
    );
    assert.strictEqual(
      promoGrantReducer(state, {
        type: 'reasonChanged',
        reason: 'discarded',
      }),
      busyState
    );

    const failure = new AdminApiError('RPC_FAILED', 503);
    state = promoGrantReducer(state, { type: 'failed', error: failure });

    assert.equal(state.open, true);
    assert.equal(state.busy, false);
    assert.equal(state.reason, 'beta_tester');
    assert.strictEqual(state.error, failure);
    assert.equal(canSubmitPromoGrant(state), true);

    state = promoGrantReducer(state, { type: 'submit' });
    assert.equal(state.busy, true);
    assert.equal(state.reason, 'beta_tester');
    assert.equal(state.error, null);

    state = promoGrantReducer(state, { type: 'succeeded' });
    assert.deepEqual(state, {
      ...initialPromoGrantState,
      status: 'Promo access granted.',
    });
  });

  test('rejects a blank reason without entering the busy state', () => {
    let state: PromoGrantState = promoGrantReducer(
      initialPromoGrantState,
      { type: 'open' }
    );
    state = promoGrantReducer(state, {
      type: 'reasonChanged',
      reason: '   ',
    });

    assert.equal(canSubmitPromoGrant(state), false);
    assert.strictEqual(
      promoGrantReducer(state, { type: 'submit' }),
      state
    );
    assert.equal(state.busy, false);
  });
});

// Render the actual page dialog so this checks the page's wiring, not a copy.
async function renderDeleteDialog(confirmation: string, historical = false): Promise<string> {
  const { readFileSync } = await import('node:fs');
  const ts = await import('typescript');
  const source = readFileSync(new URL('../app/dashboard/users/[userId]/page.tsx', import.meta.url), 'utf8');
  const page = ts.createSourceFile('page.tsx', source, ts.ScriptTarget.Latest, true, ts.ScriptKind.TSX);
  let dialog: string | undefined;
  function visit(node: import('typescript').Node) {
    if (ts.isJsxElement(node) && node.openingElement.tagName.getText(page) === 'ConfirmDialog'
      && node.openingElement.attributes.properties.some((attribute) =>
        ts.isJsxAttribute(attribute) && attribute.name.getText(page) === 'open'
        && attribute.initializer?.getText(page) === '{showDelete}')) {
      dialog = node.getText(page);
    }
    ts.forEachChild(node, visit);
  }
  visit(page);
  assert.ok(dialog, 'The page must retain its delete dialog');
  const scope = {
    React: { createElement }, ConfirmDialog, ...deletionConfirmation,
    showDelete: true, user: { email: 'target@example.com' },
    deleting: false, deleteHistorical: historical, deletePausedReason: null,
    deleteConfirmation: confirmation, deleteError: null, deleteProgress: null,
    handleDelete: () => {}, cancelDelete: () => {}, setDeleteConfirmation: () => {},
  };
  const compiled = ts.transpileModule(`return (${dialog});`, {
    compilerOptions: { jsx: ts.JsxEmit.React, target: ts.ScriptTarget.ES2017 },
  }).outputText;
  return renderToStaticMarkup(new Function(...Object.keys(scope), compiled)(...Object.values(scope)));
}

describe('delete dialog typed confirmation', () => {
  test('empty confirmation disables Delete Everything but leaves Cancel enabled', async () => {
    const markup = await renderDeleteDialog('');
    const confirm = markup.match(/<button[^>]*>Delete Everything<\/button>/)?.[0];
    const cancel = markup.match(/<button[^>]*>Cancel<\/button>/)?.[0];
    assert.ok(confirm);
    assert.ok(cancel);
    assert.match(confirm, /\sdisabled=""/);
    assert.doesNotMatch(cancel, /\sdisabled=""/);
  });
  test('matching email enables Delete Everything', async () => {
    const markup = await renderDeleteDialog('target@example.com');
    const confirm = markup.match(/<button[^>]*>Delete Everything<\/button>/)?.[0];
    assert.ok(confirm);
    assert.doesNotMatch(confirm, /\sdisabled=""/);
  });
  test('completed historical deletion stays disabled with matching confirmation', async () => {
    const markup = await renderDeleteDialog('target@example.com', true);
    const confirm = markup.match(/<button[^>]*>Deletion complete<\/button>/)?.[0];
    assert.ok(confirm);
    assert.match(confirm, /\sdisabled=""/);
  });
});
