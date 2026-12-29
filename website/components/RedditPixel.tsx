// SPDX-License-Identifier: MIT
'use client';

import Script from 'next/script';
import { usePathname } from 'next/navigation';
import { useEffect, useLayoutEffect, useRef, useState } from 'react';
import { AUTH_CALLBACK_PATH, isAuthCallbackPath } from '@/lib/authCallback';

import {
  redditPixelAllowed,
  requiresFreshDocument,
  requiresReloadForWithdrawal,
  type RedditConsent,
} from '@/lib/redditConsent';

const REDDIT_PIXEL_ID = 'a2_if94andgwbje';
const CONSENT_STORAGE_KEY = 'unboundchat_reddit_pixel_consent';
const CONSENT_COOKIE_NAME = 'unboundchat_reddit_pixel_consent';
const CONSENT_CHANNEL_NAME = 'unboundchat_reddit_pixel_consent';

declare global {
  interface Window {
    rdt?: (...args: unknown[]) => void;
    unboundRedditConsent?: boolean;
  }
}

let trackerLoadedInThisDocument = false;

function hasTrackerLoadedInThisDocument(): boolean {
  return trackerLoadedInThisDocument ||
    (typeof window !== 'undefined' && window.rdt !== undefined);
}

function asConsent(value: unknown): RedditConsent | null {
  return value === 'granted' || value === 'denied' ? value : null;
}

function readCookieConsent(): RedditConsent | null {
  try {
    const prefix = `${CONSENT_COOKIE_NAME}=`;
    const value = document.cookie
      .split(';')
      .map((part) => part.trim())
      .find((part) => part.startsWith(prefix))
      ?.slice(prefix.length);
    return asConsent(value);
  } catch {
    return null;
  }
}

function readConsent(): RedditConsent | null {
  try {
    const consent = asConsent(
      window.localStorage.getItem(CONSENT_STORAGE_KEY),
    );
    if (consent !== null) return consent;
  } catch {
    // Fall through to the first-party consent cookie.
  }
  return readCookieConsent();
}

function persistConsent(consent: RedditConsent): boolean {
  let localStorageSaved = false;
  try {
    window.localStorage.setItem(CONSENT_STORAGE_KEY, consent);
    localStorageSaved =
      window.localStorage.getItem(CONSENT_STORAGE_KEY) === consent;
  } catch {
    // Fall through to the first-party consent cookie.
  }

  if (localStorageSaved) {
    try {
      document.cookie = `${CONSENT_COOKIE_NAME}=; Path=/; Max-Age=0; SameSite=Lax`;
    } catch {
      // Local storage is authoritative; stale fallback cookies are ignored.
    }
    return true;
  }

  try {
    const secure = window.location.protocol === 'https:' ? '; Secure' : '';
    document.cookie = `${CONSENT_COOKIE_NAME}=${consent}; Path=/; Max-Age=31536000; SameSite=Lax${secure}`;
    return readCookieConsent() === consent;
  } catch {
    return false;
  }
}

export default function RedditPixel() {
  const pathname = usePathname();
  const authCallback = isAuthCallbackPath(pathname);
  const [consent, setConsent] = useState<RedditConsent | null>();
  const [showChoices, setShowChoices] = useState(false);
  const consentChannel = useRef<BroadcastChannel | null>(null);

  const [storageError, setStorageError] = useState(false);
  const freshDocumentRequested = useRef(false);
  const pixelAllowed = !authCallback && redditPixelAllowed(consent, pathname);

  useLayoutEffect(() => {
    if (!authCallback || !hasTrackerLoadedInThisDocument()) return;
    // A soft navigation cannot unload an already-running third-party script.
    // Discard this link and reload a clean, tracker-free fallback document.
    window.history.replaceState(null, '', AUTH_CALLBACK_PATH);
    window.unboundRedditConsent = false;
    window.location.reload();
  }, [authCallback]);

  useLayoutEffect(() => {
    // Mark the committed Script before its afterInteractive effect can load Reddit.
    if (pixelAllowed) trackerLoadedInThisDocument = true;
  }, [pixelAllowed]);

  useEffect(() => {
    if (authCallback) return;
    if (
      !freshDocumentRequested.current &&
      requiresFreshDocument(pathname, hasTrackerLoadedInThisDocument())
    ) {
      freshDocumentRequested.current = true;
      // A fresh deletion document has no window.rdt and disallows the pixel, so this cannot loop.
      window.location.reload();
    }
  }, [pathname, authCallback]);

  useEffect(() => {
    if (authCallback) {
      window.unboundRedditConsent = false;
      return;
    }
    const applyExternalConsent = (nextConsent: RedditConsent | null) => {
      const mustReload = requiresReloadForWithdrawal(
        nextConsent,
        hasTrackerLoadedInThisDocument(),
      );
      window.unboundRedditConsent = nextConsent === 'granted';
      setConsent(nextConsent);
      setStorageError(false);
      setShowChoices(false);
      if (mustReload) {
        window.location.reload();
      }
    };

    applyExternalConsent(readConsent());

    const syncStoredConsent = () => applyExternalConsent(readConsent());
    const syncLocalStorageConsent = (event: StorageEvent) => {
      if (event.key === CONSENT_STORAGE_KEY) {
        applyExternalConsent(asConsent(event.newValue));
      }
    };

    let channel: BroadcastChannel | null = null;
    try {
      channel = new BroadcastChannel(CONSENT_CHANNEL_NAME);
      channel.onmessage = (event: MessageEvent<unknown>) => {
        const nextConsent = asConsent(event.data);
        if (nextConsent !== null) applyExternalConsent(nextConsent);
      };
      consentChannel.current = channel;
    } catch {
      // Focus and pageshow checks cover browsers without BroadcastChannel.
    }

    window.addEventListener('storage', syncLocalStorageConsent);
    window.addEventListener('focus', syncStoredConsent);
    window.addEventListener('pageshow', syncStoredConsent);
    return () => {
      window.removeEventListener('storage', syncLocalStorageConsent);
      window.removeEventListener('focus', syncStoredConsent);
      window.removeEventListener('pageshow', syncStoredConsent);
      channel?.close();
      if (consentChannel.current === channel) consentChannel.current = null;
    };
  }, [authCallback]);

  const choose = (nextConsent: RedditConsent) => {
    const mustReload = requiresReloadForWithdrawal(
      nextConsent,
      hasTrackerLoadedInThisDocument(),
    );
    if (!persistConsent(nextConsent)) {
      // If the browser blocks both storage mechanisms, do not activate
      // tracking and keep the failure visible.
      window.unboundRedditConsent = false;
      setConsent('denied');
      setStorageError(true);
      setShowChoices(true);
      consentChannel.current?.postMessage('denied');
      // After reload, blocked storage makes readConsent() return null: choices reappear, the pixel stays off, and failure stays visible.
      if (requiresReloadForWithdrawal('denied', hasTrackerLoadedInThisDocument())) {
        window.location.reload();
      }
      return;
    }

    setStorageError(false);
    window.unboundRedditConsent = nextConsent === 'granted';
    setConsent(nextConsent);
    setShowChoices(false);
    consentChannel.current?.postMessage(nextConsent);
    // Once loaded, third-party script state cannot be reliably unwound.
    // Reload into the denied state so no further Reddit code runs.
    if (mustReload) {
      window.location.reload();
    }
  };

  if (authCallback || consent === undefined) return null;

  const displayChoices = consent === null || showChoices;

  return (
    <>
      {pixelAllowed && (
        <Script
          id="reddit-pixel"
          strategy="afterInteractive"
          dangerouslySetInnerHTML={{
            __html: `
              !function(w,d){if(!w.rdt){var p=w.rdt=function(){p.sendEvent?p.sendEvent.apply(p,arguments):p.callQueue.push(arguments)};p.callQueue=[];var t=d.createElement("script");t.src="https://www.redditstatic.com/ads/pixel.js",t.async=!0;var s=d.getElementsByTagName("script")[0];s.parentNode.insertBefore(t,s)}}(window,document);
              rdt('init','${REDDIT_PIXEL_ID}');
              rdt('track','PageVisit');
            `,
          }}
        />
      )}

      {displayChoices ? (
        <section
          aria-label="Website analytics choices"
          className="fixed inset-x-4 bottom-4 z-50 mx-auto max-w-2xl rounded-2xl border border-white/15 bg-slate-950/95 p-5 shadow-2xl shadow-black/40 backdrop-blur md:p-6"
        >
          <div className="flex flex-col gap-5 md:flex-row md:items-end md:justify-between">
            <div className="max-w-xl">
              <p className="mb-2 text-xs font-semibold uppercase tracking-[0.18em] text-accent">
                Your privacy choice
              </p>
              <h2 className="text-lg font-semibold text-white">
                Optional Reddit analytics
              </h2>
              <p className="mt-2 text-sm leading-6 text-gray-300">
                With your permission, Reddit can measure page visits and
                download clicks for our ads. Reddit may use cookies or similar
                identifiers. We do not load its pixel unless you allow it.{' '}
                <a
                  href="/privacy/"
                  className="font-medium text-accent underline decoration-accent/40 underline-offset-4 hover:decoration-accent"
                >
                  Read the privacy policy
                </a>
                .
              </p>
              {consent !== null && (
                <p className="mt-2 text-xs text-gray-400">
                  Current choice:{' '}
                  {consent === 'granted' ? 'Allowed' : 'Declined'}
                </p>
              )}
              {storageError && (
                <p
                  role="alert"
                  className="mt-3 text-sm leading-5 text-amber-300"
                >
                  Your browser blocked saving this choice. Reddit analytics
                  remains off for this page. Enable site storage to remember
                  your selection.
                </p>
              )}
            </div>
            <div className="flex shrink-0 flex-col-reverse gap-2 sm:flex-row">
              <button
                type="button"
                onClick={() => choose('denied')}
                className="min-h-11 rounded-xl border border-white/15 px-4 py-2 text-sm font-semibold text-white transition-colors hover:bg-white/10 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-accent"
              >
                Decline
              </button>
              <button
                type="button"
                onClick={() => choose('granted')}
                className="min-h-11 rounded-xl bg-primary px-4 py-2 text-sm font-semibold text-white transition-colors hover:bg-blue-500 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-accent"
              >
                Allow Reddit analytics
              </button>
            </div>
          </div>
        </section>
      ) : (
        <button
          type="button"
          onClick={() => setShowChoices(true)}
          className="fixed bottom-4 left-4 z-40 min-h-11 rounded-xl border border-white/15 bg-slate-950/90 px-3 py-2 text-xs font-semibold text-gray-200 shadow-lg shadow-black/30 backdrop-blur transition-colors hover:bg-slate-900 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-accent"
        >
          Privacy choices
        </button>
      )}
    </>
  );
}

/**
 * Fire a Reddit conversion event only after explicit website consent.
 */
export function trackRedditConversion(eventName: string = 'Lead') {
  if (
    typeof window !== 'undefined' &&
    !isAuthCallbackPath(window.location.pathname) &&
    window.unboundRedditConsent === true &&
    window.rdt
  ) {
    window.rdt('track', eventName);
  }
}
