// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { describe, test } from 'node:test';
import {
  deletionConfirmationPhrase,
  matchesDeletionConfirmation,
} from '../lib/user-delete-confirmation';

describe('deletion confirmation', () => {
  test('requires the full email, ignoring case and surrounding whitespace', () => {
    assert.equal(matchesDeletionConfirmation('target@example.com', 'target@example.com'), true);
    assert.equal(matchesDeletionConfirmation('  TARGET@EXAMPLE.COM  ', ' target@example.com '), true);
    for (const input of ['other@example.com', 'target', '', '   ', 'DELETE']) {
      assert.equal(matchesDeletionConfirmation(input, 'target@example.com'), false);
    }
  });
  test('unknown or blank email requires the literal DELETE', () => {
    for (const email of [null, undefined, '', '   ']) {
      assert.equal(deletionConfirmationPhrase(email), 'DELETE');
      assert.equal(matchesDeletionConfirmation('DELETE', email), true);
      assert.equal(matchesDeletionConfirmation(' DELETE ', email), true);
      for (const input of ['', 'delete', 'Delete', 'DEL', 'target@example.com']) {
        assert.equal(matchesDeletionConfirmation(input, email), false);
      }
    }
  });
  test('the displayed phrase satisfies the predicate', () => {
    for (const email of [' Target@Example.com ', null, undefined, '']) {
      assert.equal(matchesDeletionConfirmation(deletionConfirmationPhrase(email), email), true);
    }
  });
});
