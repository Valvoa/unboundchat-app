// SPDX-License-Identifier: MIT
import { describe, expect, test } from 'bun:test';

import {
  ACCOUNT_DELETION_ENDPOINT,
  buildAccountDeletionRequest,
} from './accountDeletionRequest';

describe('account deletion request', () => {
  test('uses the same-origin endpoint and exact minimized payload', () => {
    const data = new FormData();
    data.set('accountIdentifier', 'jane@example.com');
    data.set('replyEmail', 'reply@example.com');
    data.set('accountType', 'google');
    data.set('confirmed', 'on');

    expect(ACCOUNT_DELETION_ENDPOINT).toBe('/api/account-deletion');
    expect(buildAccountDeletionRequest(data, 'turnstile-token')).toEqual({
      accountIdentifier: 'jane@example.com',
      replyEmail: 'reply@example.com',
      accountType: 'google',
      confirmed: true,
      turnstileToken: 'turnstile-token',
    });
  });

  test('fails closed for an unknown account type and absent confirmation', () => {
    const data = new FormData();
    data.set('accountIdentifier', 'account-id');
    data.set('replyEmail', 'reply@example.com');
    data.set('accountType', 'unknown');

    expect(buildAccountDeletionRequest(data, '')).toEqual({
      accountIdentifier: 'account-id',
      replyEmail: 'reply@example.com',
      accountType: '',
      confirmed: false,
      turnstileToken: '',
    });
  });
});
