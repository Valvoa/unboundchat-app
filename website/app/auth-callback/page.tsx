// SPDX-License-Identifier: MIT
'use client';

import Image from 'next/image';
import Link from 'next/link';
import { useLayoutEffect, useRef, useState } from 'react';
import {
  AUTH_CALLBACK_PATH,
  captureAuthCallback,
  isAuthCallbackPath,
  type AuthCallbackHandoff,
} from '@/lib/authCallback';

export default function AuthCallbackPage() {
  const handoff = useRef<AuthCallbackHandoff | null>(null);
  const [available, setAvailable] = useState(false);
  const [opened, setOpened] = useState(false);

  useLayoutEffect(() => {
    // Retain the same ephemeral handoff across StrictMode's effect replay.
    if (handoff.current === null) handoff.current = captureAuthCallback({
      address: window.location.href,
      replaceAddress: () => window.history.replaceState(null, '', AUTH_CALLBACK_PATH),
      openApp: (address) => window.location.assign(address),
    });
    setAvailable(handoff.current.available);
    const discardNavigation = () => {
      handoff.current?.discard();
      // A different document/route may be leaving this page; never trap it.
      if (isAuthCallbackPath(window.location.pathname)) {
        window.history.replaceState(null, '', AUTH_CALLBACK_PATH);
      }
      setAvailable(false);
      setOpened(false);
    };
    window.addEventListener('hashchange', discardNavigation);
    window.addEventListener('popstate', discardNavigation);
    // Reattach even when StrictMode retained the already captured handoff.
    return () => {
      window.removeEventListener('hashchange', discardNavigation);
      window.removeEventListener('popstate', discardNavigation);
    };
  }, []);

  const openApp = () => {
    const didOpen = handoff.current?.open() === true;
    setAvailable(false);
    setOpened(didOpen);
  };

  return (
    <main className="flex min-h-screen items-center px-6 py-16 sm:px-10">
      <div className="mx-auto w-full max-w-xl">
        <Link href="/" prefetch={false} onClick={(event) => { event.preventDefault(); window.location.assign('/'); }} className="mb-12 inline-flex min-h-11 items-center gap-3 text-lg font-semibold text-white">
          <Image src="/logo.svg" alt="" width={40} height={40} />
          UnboundChat
        </Link>
        <h1 className="font-display text-4xl leading-tight text-white sm:text-5xl">
          Continue in UnboundChat
        </h1>
        <div aria-live="polite" className="mt-6 max-w-prose text-base leading-7 text-gray-300">
          {available ? (
            <p>Open the app on the device where you requested this link to continue securely.</p>
          ) : opened ? (
            <p>Continue in the app. If it did not open, open UnboundChat and request a new password reset link.</p>
          ) : (
            <p>This link is expired or cannot be used here. Open UnboundChat and request a new password reset link.</p>
          )}
        </div>
        {available && (
          <button type="button" onClick={openApp} className="mt-8 min-h-12 rounded-xl bg-accent px-6 py-3 font-semibold text-[var(--ink)] hover:bg-[var(--cyan-bright)]">
            Open UnboundChat
          </button>
        )}
        <p className="mt-10 border-t border-[var(--hairline)] pt-6 text-sm leading-6 text-gray-400">
          Request a new link from the app’s sign-in screen using Forgot password. Use the newest email on the same device.
        </p>
      </div>
    </main>
  );
}
