// SPDX-License-Identifier: MIT
import { describe, expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';
import { trackRedditConversion } from '../components/RedditPixel';
import {
  AUTH_CALLBACK_PATH,
  MAX_AUTH_CALLBACK_BYTES,
  MAX_AUTH_CODE_BYTES,
  captureAuthCallback,
  isAuthCallbackPath,
  parseAuthCallbackCode,
} from './authCallback';

const base = 'https://unboundchat.net/auth-callback/';
const code = '12345678-abcd-4321-abcd-1234567890ab';

describe('strict callback parsing', () => {
  test('accepts a unique bounded PKCE code, including valid escaped characters', () => {
    expect(parseAuthCallbackCode(`${base}?code=${code}`)).toBe(code);
    expect(parseAuthCallbackCode(`${base}?code=opaque%2Dcode%5F1`)).toBe('opaque-code_1');
    expect(parseAuthCallbackCode(`${base}?code=${'a'.repeat(MAX_AUTH_CODE_BYTES)}`)).toBe('a'.repeat(MAX_AUTH_CODE_BYTES));
  });

  for (const suffix of [
    '', '?code=', '?code=a&code=b', '?code=a&%63ode=b', '?%63ode=a',
    '?code=a&code=a', '?code=a&redirect_to=https%3A%2F%2Fevil.invalid',
    '?code=a&next=%2F', '?code=a&type=recovery', '?code=a&error=access_denied',
    '?error=access_denied&error_description=private-provider-description',
    '?error=otp_expired', '?access_token=secret&refresh_token=secret',
    '?token_hash=secret&type=recovery', '#access_token=secret',
    '?code=a#access_token=secret', '?code=a#', '?code=%', '?code=%zz',
    '?code=%C0%AF', '?code=%ED%A0%80', '?code=a%00b', '?code=a%0Db',
    '?code=a%0A', '?code=a%0D', '?code=%0A',
    '?code=%C2%85', '?code=a+b', '?code=https%3A%2F%2Fevil.invalid',
    '?code=a%26redirect_to%3Devil', '?code=a&', '?code=a;next=evil',
    `?code=${'a'.repeat(MAX_AUTH_CODE_BYTES + 1)}`,
    `?code=${'%41'.repeat(MAX_AUTH_CODE_BYTES)}`,
  ]) {
    test(`refuses malformed callback category ${suffix.slice(0, 65)}`, () => {
      expect(parseAuthCallbackCode(base + suffix)).toBeNull();
    });
  }

  test('refuses foreign origins, authority tricks, controls and encoded-byte overflow', () => {
    for (const address of [
      `https://evil.invalid/auth-callback/?code=${code}`,
      `http://unboundchat.net/auth-callback/?code=${code}`,
      `https://unboundchat.net.evil.invalid/auth-callback/?code=${code}`,
      `https://user@unboundchat.net/auth-callback/?code=${code}`,
      `https://unboundchat.net:444/auth-callback/?code=${code}`,
      `https://unboundchat.net/support/?code=${code}`,
      `https://unboundchat.net/auth-callback/%0A?code=${code}`,
      `${base}?code=ab\ncd`,
      `${base}?code=${'é'.repeat(MAX_AUTH_CALLBACK_BYTES / 2)}`,
    ]) expect(parseAuthCallbackCode(address)).toBeNull();
  });

  test('malformed aliases stay tracker-free without admitting codes', () => {
    for (const path of ['/auth-callback/%0A', '/auth-callback/%0D', '/auth-callback/%00']) {
      expect(isAuthCallbackPath(path)).toBe(true);
      expect(parseAuthCallbackCode(`https://unboundchat.net${path}?code=${code}`)).toBeNull();
    }
    expect(isAuthCallbackPath('/auth-callback-unrelated/')).toBe(false);
  });
});

describe('ephemeral explicit handoff', () => {
  test('clears address before parsing or opening, never opens automatically, consumes once', () => {
    const effects: string[] = [];
    const opened: string[] = [];
    let address = `${base}?code=${code}`;
    const handoff = captureAuthCallback({
      get address() { effects.push('capture'); return address; },
      replaceAddress() { effects.push('strip'); address = base; },
      openApp(target) { effects.push('open'); opened.push(target); },
    });
    expect(address).toBe(base);
    expect(effects).toEqual(['capture', 'strip']);
    expect(handoff.available).toBe(true);
    expect(opened).toHaveLength(0);
    expect(handoff.open()).toBe(true);
    expect(opened).toEqual([`unboundchat://auth-callback?code=${code}`]);
    expect(handoff.open()).toBe(false);
    expect(opened).toHaveLength(1);
    expect(captureAuthCallback({ address, replaceAddress() {}, openApp() {} }).available).toBe(false);
  });

  test('discard permanently revokes an admitted code without an OS handoff', () => {
    const opened: string[] = [];
    const handoff = captureAuthCallback({
      address: `${base}?code=${code}`, replaceAddress() {},
      openApp(target) { opened.push(target); },
    });
    expect(handoff.available).toBe(true);
    handoff.discard();
    expect(handoff.available).toBe(false);
    expect(handoff.open()).toBe(false);
    handoff.discard();
    expect(handoff.open()).toBe(false);
    expect(opened).toEqual([]);
  });

  test('failed OS handoff cannot replay the consumed code', () => {
    let attempts = 0;
    const handoff = captureAuthCallback({
      address: `${base}?code=${code}`, replaceAddress() {},
      openApp() { attempts++; throw new Error('fixture OS refusal'); },
    });
    expect(handoff.open()).toBe(false);
    expect(handoff.open()).toBe(false);
    expect(attempts).toBe(1);
  });

  test('failed address stripping never admits or opens a code', () => {
    let attempts = 0;
    const handoff = captureAuthCallback({
      address: `${base}?code=${code}`,
      replaceAddress() { throw new Error('fixture history refusal'); },
      openApp() { attempts++; },
    });
    expect(handoff.available).toBe(false);
    expect(handoff.open()).toBe(false);
    expect(attempts).toBe(0);
  });

  test('invalid/error/implicit links are scrubbed but never sent to an app', () => {
    for (const suffix of ['?error=otp_expired&error_description=secret', '#access_token=secret', '?code=a&code=b']) {
      const effects: string[] = [];
      const handoff = captureAuthCallback({
        address: base + suffix,
        replaceAddress() { effects.push('strip'); },
        openApp() { effects.push('open'); },
      });
      expect(handoff.available).toBe(false);
      expect(handoff.open()).toBe(false);
      expect(effects).toEqual(['strip']);
    }
  });
});

describe('tracking exclusion in the actual conversion entrypoint', () => {
  test('callback aliases refuse conversion even with granted consent and a loaded pixel', () => {
    const original = Object.getOwnPropertyDescriptor(globalThis, 'window');
    const calls: unknown[][] = [];
    const location = { pathname: AUTH_CALLBACK_PATH };
    Object.defineProperty(globalThis, 'window', {
      configurable: true,
      value: { location, unboundRedditConsent: true, rdt: (...args: unknown[]) => calls.push(args) },
    });
    try {
      for (const path of ['/auth-callback', AUTH_CALLBACK_PATH, '/auth-callback/index.html', '/%61uth-callback/', '/auth-callback/%0A']) {
        expect(isAuthCallbackPath(path)).toBe(true);
        location.pathname = path;
        trackRedditConversion();
      }
      expect(calls).toHaveLength(0);
      location.pathname = '/support/';
      trackRedditConversion('Lead');
      expect(calls).toEqual([['track', 'Lead']]);
    } finally {
      if (original) Object.defineProperty(globalThis, 'window', original);
      else Reflect.deleteProperty(globalThis, 'window');
    }
  });

  test('route wiring keeps callback values outside DOM and analytics initialization', () => {
    const page = readFileSync(new URL('../app/auth-callback/page.tsx', import.meta.url), 'utf8');
    const pixel = readFileSync(new URL('../components/RedditPixel.tsx', import.meta.url), 'utf8');
    expect(page).toContain('captureAuthCallback(');
    expect(page).toContain('window.history.replaceState(null');
    expect(page).toContain('onClick={openApp}');
    expect(page).not.toContain('href={');
    expect(page).not.toContain('dangerouslySetInnerHTML');
    expect(page).not.toContain('localStorage');
    expect(page).not.toContain('fetch(');
    expect(pixel).toContain('!authCallback && redditPixelAllowed');
    expect(pixel).toMatch(/useEffect\(\(\) => \{\s*if \(authCallback\) \{[\s\S]*?return;\s*\}[\s\S]*?applyExternalConsent\(readConsent\(\)\)/);
    expect(pixel).toContain('if (authCallback || consent === undefined) return null;');
  });
});

const state = 'ab'.repeat(32);
for (const query of [`state=${state}&code=fixture-code`, `code=fixture-code&state=${state}`]) {
  test(`handoff preserves exact request state: ${query.slice(0, 12)}`, () => {
    const effects: string[] = [];
    expect(parseAuthCallbackCode(`${base}?${query}`)).toBe('fixture-code');
    const callback = captureAuthCallback({ address: `${base}?${query}`, replaceAddress() { effects.push('strip'); }, openApp(address) { effects.push(address); } });
    expect(effects).toEqual(['strip']);
    expect(callback.available).toBe(true);
    expect(callback.open()).toBe(true);
    expect(callback.open()).toBe(false);
    expect(effects).toEqual(['strip', `unboundchat://auth-callback?code=fixture-code&state=${state}`]);
  });
}
for (const query of [`state=wrong&code=fixture-code`, `state=${state}&state=${state}&code=fixture-code`, `%73tate=${state}&code=fixture-code`, `state=${state.toUpperCase()}&code=fixture-code`, `state=${state.slice(1)}&code=fixture-code`, `state=${state}0&code=fixture-code`, `state=${state}&code=fixture-code&next=other`]) {
  test(`rejects malformed state: ${query.slice(0, 14)}`, () => {
    expect(parseAuthCallbackCode(`${base}?${query}`)).toBeNull();
    const callback = captureAuthCallback({ address: `${base}?${query}`, replaceAddress() {}, openApp() { throw new Error('Must not open'); } });
    expect(callback.available).toBe(false);
    expect(callback.open()).toBe(false);
  });
}
test('discard revokes code and state and legacy handoffs remain compatible', () => {
  const callback = captureAuthCallback({ address: `${base}?state=${state}&code=fixture-code`, replaceAddress() {}, openApp() { throw new Error('Must not open'); } });
  expect(callback.available).toBe(true);
  callback.discard();
  expect(callback.available).toBe(false);
  expect(callback.open()).toBe(false);
  expect(parseAuthCallbackCode(`${base}?code=legacy-code`)).toBe('legacy-code');
});
