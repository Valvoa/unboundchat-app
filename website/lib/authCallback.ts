// SPDX-License-Identifier: MIT
export const AUTH_CALLBACK_PATH = '/auth-callback/';
export const MAX_AUTH_CALLBACK_BYTES = 8192;
export const MAX_AUTH_CODE_BYTES = 4096;

/** Protect the whole route namespace, even malformed aliases; parse more strictly. */
export function isAuthCallbackPath(pathname: string): boolean {
  if (/^\/auth-callback(?:\/|$)/.test(pathname)) return true;
  if (pathname.length > 512) return false;
  try {
    return /^\/auth-callback(?:\/|$)/.test(decodeURIComponent(pathname));
  } catch {
    return false;
  }
}

function isExactAuthCallbackPath(pathname: string): boolean {
  if (pathname.length > 512) return false;
  const decoded = decodeURIComponent(pathname);
  return !hasControlOrSpace(decoded) &&
    /^\/auth-callback(?:\/(?:index\.html)?)?$/.test(decoded);
}

function hasControlOrSpace(value: string): boolean {
  for (let index = 0; index < value.length; index++) {
    const unit = value.charCodeAt(index);
    if (unit <= 0x20 || (unit >= 0x7f && unit <= 0x9f)) return true;
  }
  return false;
}

/** No implicit sessions, error descriptions, redirect targets or extra fields. */
function parseAuthCallback(address: string): { code: string; state: string | null } | null {
  if (
    address.length > MAX_AUTH_CALLBACK_BYTES ||
    new TextEncoder().encode(address).byteLength > MAX_AUTH_CALLBACK_BYTES ||
    hasControlOrSpace(address) ||
    address.includes('#')
  ) return null;
  try {
    const url = new URL(address);
    if (
      url.origin !== 'https://unboundchat.net' ||
      url.username !== '' || url.password !== '' ||
      !isExactAuthCallbackPath(url.pathname)
    ) return null;
    // Require the literal unique key, then strict decoding (URLSearchParams
    // alone replaces malformed UTF-8 and accepts malformed percent escapes).
    const match = /^\?(?:state=([a-f0-9]{64})&)?code=([^&]+)(?:&state=([a-f0-9]{64}))?$/.exec(url.search);
    if (match === null || (match[1] !== undefined && match[3] !== undefined)) return null;
    const code = decodeURIComponent(match[2]);
    const state = match[1] ?? match[3] ?? null;
    return code.length <= MAX_AUTH_CODE_BYTES && !hasControlOrSpace(code) &&
      /^[A-Za-z0-9._~-]+$/.test(code) ? { code, state } : null;
  } catch {
    return null;
  }
}

export function parseAuthCallbackCode(address: string): string | null {
  return parseAuthCallback(address)?.code ?? null;
}

export interface AuthCallbackBrowser {
  readonly address: string;
  replaceAddress(): void;
  openApp(address: string): void;
}

export interface AuthCallbackHandoff {
  readonly available: boolean;
  open(): boolean;
  discard(): void;
}

/** Keeps the code only in a closure; never creates a DOM href or stored value. */
export function captureAuthCallback(
  browser: AuthCallbackBrowser,
): AuthCallbackHandoff {
  let original: string;
  try {
    original = browser.address;
    // Strip before parsing, rendering state, invoking a provider or other work.
    browser.replaceAddress();
  } catch {
    return { available: false, open: () => false, discard() {} };
  }
  let callback = parseAuthCallback(original);
  original = '';
  return {
    get available() { return callback !== null; },
    discard() { callback = null; },
    open() {
      if (callback === null) return false;
      const handoff = `unboundchat://auth-callback?code=${encodeURIComponent(callback.code)}${callback.state === null ? '' : `&state=${callback.state}`}`;
      callback = null; // Consume before navigation, including a refused/throwing OS handoff.
      try {
        browser.openApp(handoff);
        return true;
      } catch {
        return false;
      }
    },
  };
}
