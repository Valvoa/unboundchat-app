// SPDX-License-Identifier: MIT
'use client';

import { useEffect, useRef, useState } from 'react';
import { Copy, KeyRound, ShieldCheck } from 'lucide-react';
import Image from 'next/image';
import { useRouter } from 'next/navigation';
import {
  isAuthApiError,
  isAuthSessionMissingError,
} from '@supabase/supabase-js';
import { createBrowserSupabase } from '@/lib/supabase/client';
import {
  decideMfaSetup,
  isSixDigitMfaCode,
} from '@/lib/auth/mfa-policy';

type MfaScreen =
  | { readonly kind: 'loading' }
  | { readonly kind: 'failed' }
  | { readonly kind: 'challenge'; readonly factorId: string }
  | {
      readonly kind: 'enroll';
      readonly factorId: string;
      readonly qrCode: string;
      readonly secret: string;
    };

type MfaInitializationResult =
  | Exclude<MfaScreen, { kind: 'loading' } | { kind: 'failed' }>
  | { readonly kind: 'redirect'; readonly destination: '/login' | '/dashboard' };

class MfaSetupFailure extends Error {}

async function initializeMfa(): Promise<MfaInitializationResult> {
  const supabase = createBrowserSupabase();
  const userResult = await supabase.auth.getUser();

  if (userResult.error) {
    if (isAuthSessionMissingError(userResult.error)) {
      return { kind: 'redirect', destination: '/login' };
    }
    throw new MfaSetupFailure(
      'We could not confirm your session. Check your connection and try again.'
    );
  }
  if (!userResult.data.user) {
    return { kind: 'redirect', destination: '/login' };
  }

  const assuranceResult =
    await supabase.auth.mfa.getAuthenticatorAssuranceLevel();
  if (assuranceResult.error) {
    if (isAuthSessionMissingError(assuranceResult.error)) {
      return { kind: 'redirect', destination: '/login' };
    }
    throw new MfaSetupFailure(
      'We could not check your verification status. Check your connection and try again.'
    );
  }
  if (!assuranceResult.data) {
    throw new MfaSetupFailure(
      'We could not check your verification status. Try again.'
    );
  }

  const assuranceDecision = decideMfaSetup(
    assuranceResult.data.currentLevel,
    []
  );
  if (assuranceDecision.kind === 'already-aal2') {
    return { kind: 'redirect', destination: '/dashboard' };
  }

  const factorsResult = await supabase.auth.mfa.listFactors();
  if (factorsResult.error) {
    if (isAuthSessionMissingError(factorsResult.error)) {
      return { kind: 'redirect', destination: '/login' };
    }
    throw new MfaSetupFailure(
      'We could not load your authenticator settings. Check your connection and try again.'
    );
  }
  if (!factorsResult.data) {
    throw new MfaSetupFailure(
      'We could not load your authenticator settings. Try again.'
    );
  }

  const decision = decideMfaSetup(
    assuranceResult.data.currentLevel,
    factorsResult.data.all
  );
  if (decision.kind === 'challenge') {
    return { kind: 'challenge', factorId: decision.factorId };
  }
  if (decision.kind === 'already-aal2') {
    return { kind: 'redirect', destination: '/dashboard' };
  }

  // Leave other setups intact and omit the optional friendly name: Supabase
  // requires nonempty names to be unique across the user's factors.
  const enrollResult = await supabase.auth.mfa.enroll({
    factorType: 'totp',
  });
  if (enrollResult.error) {
    if (isAuthSessionMissingError(enrollResult.error)) {
      return { kind: 'redirect', destination: '/login' };
    }
    throw new MfaSetupFailure(
      'We could not start authenticator setup. Check your connection and try again.'
    );
  }
  if (!enrollResult.data) {
    throw new MfaSetupFailure(
      'We could not start authenticator setup. Try again.'
    );
  }

  return {
    kind: 'enroll',
    factorId: enrollResult.data.id,
    qrCode: enrollResult.data.totp.qr_code,
    secret: enrollResult.data.totp.secret,
  };
}

function LoadingCard({ error, onRetry }: { error: string | null; onRetry: () => void }) {
  return (
    <div className="w-full max-w-sm rounded-card border border-line bg-surface shadow-lift p-6 text-center">
      <div className="mx-auto mb-4 flex h-14 w-14 items-center justify-center rounded-2xl bg-ok/10">
        <ShieldCheck className="h-7 w-7 text-ok-ink" aria-hidden="true" />
      </div>
      <h1 className="font-display text-3xl leading-tight text-ink">
        {error ? 'Verification setup paused' : 'Checking verification status'}
      </h1>
      {error ? (
        <>
          <p
            role="alert"
            className="mt-3 rounded-lg border border-crit/30 bg-crit/10 p-3 text-left text-sm text-crit-ink"
          >
            {error}
          </p>
          <button
            type="button"
            onClick={onRetry}
            className="mt-5 min-h-11 w-full rounded-lg bg-[#0b6b2a] px-4 py-2.5 font-medium text-white transition-colors hover:bg-[#095a23] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ok focus-visible:ring-offset-2 focus-visible:ring-offset-paper"
          >
            Try again
          </button>
        </>
      ) : (
        <p role="status" className="mt-2 text-sm text-ink-2">
          Confirming your session and authenticator settings…
        </p>
      )}
    </div>
  );
}

export default function MfaPage() {
  const router = useRouter();
  const initializationRef = useRef<Promise<MfaInitializationResult> | null>(null);
  const verificationInFlightRef = useRef(false);
  const codeInputRef = useRef<HTMLInputElement>(null);
  const [initializationAttempt, setInitializationAttempt] = useState(0);
  const [screen, setScreen] = useState<MfaScreen>({ kind: 'loading' });
  const [code, setCode] = useState('');
  const [error, setError] = useState<string | null>(null);
  const [verifying, setVerifying] = useState(false);
  const [copyStatus, setCopyStatus] = useState<'idle' | 'copied' | 'failed'>('idle');

  useEffect(() => {
    let active = true;
    initializationRef.current ??= initializeMfa();

    void initializationRef.current
      .then((result) => {
        if (!active) return;
        if (result.kind === 'redirect') {
          router.replace(result.destination);
          router.refresh();
          return;
        }
        setError(null);
        setScreen(result);
      })
      .catch((setupError: unknown) => {
        if (!active) return;
        setScreen({ kind: 'failed' });
        setError(
          setupError instanceof MfaSetupFailure
            ? setupError.message
            : 'We could not prepare two-step verification. Check your connection and try again.'
        );
      });

    return () => {
      active = false;
    };
  }, [initializationAttempt, router]);

  function retryInitialization() {
    initializationRef.current = null;
    setError(null);
    setScreen({ kind: 'loading' });
    setInitializationAttempt((attempt) => attempt + 1);
  }

  async function copySecret() {
    if (screen.kind !== 'enroll') return;

    try {
      await navigator.clipboard.writeText(screen.secret);
      setCopyStatus('copied');
    } catch {
      setCopyStatus('failed');
    }
  }

  async function verifyCode(event: React.FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (
      verificationInFlightRef.current ||
      (screen.kind !== 'challenge' && screen.kind !== 'enroll')
    ) {
      return;
    }

    setError(null);
    if (!isSixDigitMfaCode(code)) {
      setError('Enter the six-digit code shown in your authenticator app.');
      codeInputRef.current?.focus();
      return;
    }

    verificationInFlightRef.current = true;
    setVerifying(true);

    try {
      const supabase = createBrowserSupabase();
      const verifyResult = await supabase.auth.mfa.challengeAndVerify({
        factorId: screen.factorId,
        code,
      });

      if (
        verifyResult.error &&
        (isAuthSessionMissingError(verifyResult.error) ||
          (isAuthApiError(verifyResult.error) &&
            verifyResult.error.status === 401))
      ) {
        router.replace('/login');
        router.refresh();
        return;
      }

      if (verifyResult.error) {
        setError(
          'We could not verify that code. Check the six digits and your connection, then try again.'
        );
        verificationInFlightRef.current = false;
        setVerifying(false);
        return;
      }

      router.replace('/dashboard');
      router.refresh();
    } catch {
      setError(
        'We could not verify that code. Check your connection and try again.'
      );
      verificationInFlightRef.current = false;
      setVerifying(false);
    }
  }

  if (screen.kind === 'loading' || screen.kind === 'failed') {
    return (
      <main className="flex min-h-screen items-center justify-center px-4 py-8">
        <LoadingCard error={error} onRetry={retryInitialization} />
      </main>
    );
  }

  const enrolling = screen.kind === 'enroll';

  return (
    <main className="flex min-h-screen items-center justify-center px-4 py-8">
      <div className="w-full max-w-md rounded-card border border-line bg-surface shadow-lift p-6 sm:p-8">
        <header className="mb-6 text-center">
          <div className="mx-auto mb-4 flex h-14 w-14 items-center justify-center rounded-2xl bg-ok/10">
            <ShieldCheck className="h-7 w-7 text-ok-ink" aria-hidden="true" />
          </div>
          <h1 className="font-display text-4xl leading-tight text-ink">
            {enrolling ? 'Set up two-step verification' : 'Verify it is you'}
          </h1>
          <p className="mt-2 text-sm text-ink-2">
            {enrolling
              ? 'Use an authenticator app to protect access to the admin dashboard.'
              : 'Enter the current code from your authenticator app to continue.'}
          </p>
        </header>

        {enrolling && (
          <section aria-labelledby="authenticator-setup-heading" className="mb-6">
            <h2
              id="authenticator-setup-heading"
              className="mb-3 text-sm font-medium text-ink-2"
            >
              Scan with your authenticator app
            </h2>
            <Image
              src={screen.qrCode}
              width={192}
              height={192}
              alt="QR code for adding UnboundChat Admin to an authenticator app"
              unoptimized
              className="mx-auto h-48 w-48 rounded-lg bg-gray-100 p-3"
            />

            <div className="mt-5 border-t border-line pt-5">
              <label
                htmlFor="mfa-secret"
                className="mb-1 block text-sm font-medium text-ink-2"
              >
                Manual setup key
              </label>
              <p id="mfa-secret-help" className="mb-2 text-xs text-ink-2">
                If you cannot scan the code, enter this key in your authenticator app.
              </p>
              <div className="flex flex-col gap-2 sm:flex-row">
                <input
                  id="mfa-secret"
                  type="text"
                  value={screen.secret}
                  readOnly
                  spellCheck={false}
                  autoComplete="off"
                  aria-describedby="mfa-secret-help"
                  className="min-h-11 w-full rounded-lg border border-line-strong bg-raised px-3 py-2 font-mono text-sm tracking-widest text-ink focus:outline-none focus:border-signal focus:ring-1 focus:ring-signal"
                />
                <button
                  type="button"
                  onClick={copySecret}
                  className="inline-flex min-h-11 shrink-0 items-center justify-center gap-2 rounded-lg bg-sunk px-4 py-2 text-sm font-medium text-ink-2 transition-colors hover:bg-line focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-signal focus-visible:ring-offset-2 focus-visible:ring-offset-surface"
                >
                  <Copy className="h-4 w-4" aria-hidden="true" />
                  Copy
                </button>
              </div>
              {copyStatus === 'copied' && (
                <p role="status" className="mt-2 text-sm text-ok-ink">
                  Setup key copied.
                </p>
              )}
              {copyStatus === 'failed' && (
                <p role="alert" className="mt-2 text-sm text-crit-ink">
                  Copy failed. Select the setup key and copy it manually.
                </p>
              )}
            </div>
          </section>
        )}

        <form onSubmit={verifyCode} noValidate>
          <div>
            <label
              htmlFor="mfa-code"
              className="mb-1 block text-sm font-medium text-ink-2"
            >
              Authenticator code
            </label>
            <p id="mfa-code-help" className="mb-2 text-xs text-ink-2">
              Enter the six-digit code shown in your authenticator app.
            </p>
            <div className="relative">
              <KeyRound
                className="pointer-events-none absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-ink-3"
                aria-hidden="true"
              />
              <input
                ref={codeInputRef}
                id="mfa-code"
                type="text"
                inputMode="numeric"
                autoComplete="one-time-code"
                pattern="[0-9]{6}"
                maxLength={6}
                value={code}
                onChange={(event) => {
                  setCode(event.target.value.replace(/[^0-9]/g, '').slice(0, 6));
                  setError(null);
                }}
                required
                disabled={verifying}
                aria-invalid={error ? true : undefined}
                aria-describedby={error ? 'mfa-code-help mfa-error' : 'mfa-code-help'}
                className="min-h-11 w-full rounded-lg border border-line-strong bg-raised py-2 pl-10 pr-3 font-mono text-lg tracking-widest text-ink placeholder:text-ink-3 focus:outline-none focus:border-signal focus:ring-1 focus:ring-signal disabled:cursor-not-allowed disabled:opacity-60"
                placeholder="000000"
              />
            </div>
          </div>

          {error && (
            <p
              id="mfa-error"
              role="alert"
              className="mt-3 rounded-lg border border-crit/30 bg-crit/10 p-3 text-sm text-crit-ink"
            >
              {error}
            </p>
          )}

          <button
            type="submit"
            disabled={verifying}
            className="mt-5 flex min-h-11 w-full items-center justify-center rounded-lg bg-[#0b6b2a] px-4 py-2.5 font-medium text-white transition-colors hover:bg-[#095a23] focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ok focus-visible:ring-offset-2 focus-visible:ring-offset-paper disabled:cursor-not-allowed disabled:opacity-50"
          >
            {verifying
              ? 'Verifying…'
              : enrolling
                ? 'Enable two-step verification'
                : 'Verify and continue'}
          </button>
        </form>
      </div>
    </main>
  );
}
