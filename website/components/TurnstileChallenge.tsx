// SPDX-License-Identifier: MIT
'use client';

import { useEffect, useRef, useState } from 'react';

const TURNSTILE_SCRIPT =
  'https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit';
const TURNSTILE_SITE_KEY =
  process.env.NEXT_PUBLIC_TURNSTILE_SITE_KEY ?? '';

type TurnstileApi = {
  render(
    container: HTMLElement,
    options: {
      sitekey: string;
      action: string;
      callback: (token: string) => void;
      'expired-callback': () => void;
      'error-callback': () => void;
    }
  ): string;
  reset(widgetId: string): void;
  remove(widgetId: string): void;
};

declare global {
  interface Window {
    turnstile?: TurnstileApi;
  }
}

type TurnstileChallengeProps = {
  action: string;
  resetSignal: number;
  onTokenChange: (token: string) => void;
};


// Loader failure belongs to the document, even if the last widget unmounted
// before the error arrived. A later mount must never inherit a failed script.
export function attachTurnstileScript(onLoad: () => void, onError: () => void) {
  const existingScript = document.querySelector<HTMLScriptElement>(
    `script[src="${TURNSTILE_SCRIPT}"]`
  );
  const script = existingScript ?? document.createElement('script');
  script.addEventListener('load', onLoad);
  script.addEventListener('error', onError);
  if (!existingScript) {
    const started = performance.now();
    console.info(JSON.stringify({ event: 'support.challenge_load.started' }));
    script.addEventListener('error', () => {
      script.remove();
      console.warn(JSON.stringify({
        event: 'support.challenge_load.failed',
        errorCode: 'verification_script_unavailable',
        errorType: 'ScriptLoadError',
        elapsedMs: Math.round(performance.now() - started),
      }));
    }, { once: true });
    script.addEventListener('load', () => {
      console.info(JSON.stringify({
        event: 'support.challenge_load.ok',
        elapsedMs: Math.round(performance.now() - started),
      }));
    }, { once: true });
    script.src = TURNSTILE_SCRIPT;
    script.async = true;
    script.defer = true;
    document.head.appendChild(script);
  } else if (window.turnstile) {
    onLoad();
  }
  return () => {
    script.removeEventListener('load', onLoad);
    script.removeEventListener('error', onError);
  };
}

export default function TurnstileChallenge({
  action,
  resetSignal,
  onTokenChange,
}: TurnstileChallengeProps) {
  const [challengeError, setChallengeError] = useState(
    TURNSTILE_SITE_KEY ? '' : 'Verification is temporarily unavailable.'
  );
  const challengeContainerRef = useRef<HTMLDivElement>(null);
  const challengeWidgetRef = useRef<string | null>(null);
  const lastResetSignalRef = useRef(resetSignal);

  useEffect(() => {
    if (!TURNSTILE_SITE_KEY) return;

    let active = true;
    const renderChallenge = () => {
      if (
        !active ||
        challengeWidgetRef.current !== null ||
        !challengeContainerRef.current ||
        !window.turnstile
      ) {
        return;
      }
      challengeWidgetRef.current = window.turnstile.render(
        challengeContainerRef.current,
        {
          sitekey: TURNSTILE_SITE_KEY,
          action,
          callback: (token) => {
            if (!active) return;
            onTokenChange(token);
            setChallengeError('');
          },
          'expired-callback': () => {
            if (!active) return;
            onTokenChange('');
            setChallengeError('Verification expired. Please try it again.');
          },
          'error-callback': () => {
            if (!active) return;
            onTokenChange('');
            setChallengeError(
              'Verification could not load. Check your connection and try again.'
            );
          },
        }
      );
    };

    const detachLoader = attachTurnstileScript(renderChallenge, () => {
      if (!active) return;
      onTokenChange('');
      setChallengeError(
        'Verification could not load. Check your connection and try again.'
      );
    });

    return () => {
      active = false;
      detachLoader();
      const widgetId = challengeWidgetRef.current;
      if (widgetId !== null && window.turnstile) {
        window.turnstile.remove(widgetId);
      }
      challengeWidgetRef.current = null;
    };
  }, [action, onTokenChange]);

  useEffect(() => {
    if (lastResetSignalRef.current === resetSignal) return;
    lastResetSignalRef.current = resetSignal;
    onTokenChange('');
    const widgetId = challengeWidgetRef.current;
    if (widgetId !== null) window.turnstile?.reset(widgetId);
  }, [onTokenChange, resetSignal]);

  return (
    <div>
      <div ref={challengeContainerRef} />
      {challengeError && (
        <p role="alert" className="text-sm text-red-300 mt-2">
          {challengeError}
        </p>
      )}
    </div>
  );
}
