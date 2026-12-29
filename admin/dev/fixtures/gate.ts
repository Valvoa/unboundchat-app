// SPDX-License-Identifier: MIT
// The local fixture harness (dev/fixtures) renders the console against a fake
// Supabase + Sentry backend so the UI can be designed and screenshotted without
// a live magic-link + TOTP session. It is never imported by app/, components/,
// lib/ or proxy.ts, and it refuses to start unless BOTH conditions hold:
//   - NODE_ENV is not 'production' (next build/start always set 'production');
//   - ADMIN_FIXTURES is exactly '1'.
// test/fixture-mode.test.ts pins both guarantees.

export const FIXTURE_FLAG = 'ADMIN_FIXTURES';

export function fixtureModeEnabled(env: Record<string, string | undefined>): boolean {
  return env.NODE_ENV !== 'production' && env[FIXTURE_FLAG] === '1';
}

export function assertFixtureMode(env: Record<string, string | undefined>): void {
  if (!fixtureModeEnabled(env)) {
    throw new Error(
      `Fixture mode is local-only: it needs ${FIXTURE_FLAG}=1 and a non-production NODE_ENV.`
    );
  }
}
