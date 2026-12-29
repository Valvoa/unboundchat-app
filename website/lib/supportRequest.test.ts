// SPDX-License-Identifier: MIT
import { describe, expect, test } from 'bun:test';

import {
  buildWebsiteSupportRequest,
  SUPPORT_ENDPOINT,
} from './supportRequest';

describe('website support request', () => {
  test('uses the same-origin endpoint and exact public payload', () => {
    const data = new FormData();
    data.set('name', 'Jane');
    data.set('email', 'jane@example.com');
    data.set('subject', 'Help');
    data.set('message', 'A useful description');

    expect(SUPPORT_ENDPOINT).toBe('/api/support');
    expect(buildWebsiteSupportRequest(data, 'turnstile-token')).toEqual({
      name: 'Jane',
      email: 'jane@example.com',
      subject: 'Help',
      message: 'A useful description',
      turnstileToken: 'turnstile-token',
    });
    expect(
      Object.keys(buildWebsiteSupportRequest(data, 'turnstile-token')),
    ).not.toContain('access_key');
  });
});
