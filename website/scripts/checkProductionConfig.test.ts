// SPDX-License-Identifier: MIT
import { describe, expect, test } from 'bun:test';

import { productionConfigError } from './checkProductionConfig';

describe('production website configuration', () => {
  test('rejects missing, blank, and Cloudflare test site keys', () => {
    expect(productionConfigError(undefined)).toContain('required');
    expect(productionConfigError('   ')).toContain('required');
    expect(productionConfigError('1x00000000000000000000AA')).toContain(
      'test site key'
    );
  });

  test('accepts a configured non-test site key', () => {
    expect(productionConfigError('production-site-key')).toBe(null);
  });
});
