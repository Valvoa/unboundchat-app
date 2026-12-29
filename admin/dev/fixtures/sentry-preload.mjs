// SPDX-License-Identifier: MIT
// Loaded only by dev/fixtures/run.ts (NODE_OPTIONS=--import). Sends the Sentry
// API calls of the local fixture console to the fake backend. Inert unless
// ADMIN_FIXTURES=1 and NODE_ENV is not 'production' (same gate as gate.ts).
const SENTRY_BASE = 'https://sentry.io/api/0';

export function fixturePreloadActive(env) {
  return env.NODE_ENV !== 'production' && env.ADMIN_FIXTURES === '1'
    && typeof env.ADMIN_FIXTURE_SENTRY_BASE === 'string'
    && /^http:\/\/127\.0\.0\.1:\d+\//.test(env.ADMIN_FIXTURE_SENTRY_BASE);
}

if (fixturePreloadActive(process.env)) {
  const target = process.env.ADMIN_FIXTURE_SENTRY_BASE.replace(/\/$/, '');
  const originalFetch = globalThis.fetch;
  globalThis.fetch = (input, init) => {
    const url = typeof input === 'string' ? input : input instanceof URL ? input.href : null;
    if (url && url.startsWith(SENTRY_BASE)) {
      return originalFetch(target + url.slice(SENTRY_BASE.length), init);
    }
    return originalFetch(input, init);
  };
}
