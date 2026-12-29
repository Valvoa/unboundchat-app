// SPDX-License-Identifier: MIT
'use client';

import { createBrowserSupabase } from '@/lib/supabase/client';
import { useSearchParams } from 'next/navigation';
import { useState, Suspense } from 'react';
import { Mail, CheckCircle } from 'lucide-react';

function LoginForm() {
  const [email, setEmail] = useState('');
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [sent, setSent] = useState(false);
  const searchParams = useSearchParams();

  const callbackError = (() => {
    switch (searchParams.get('error')) {
      case 'unauthorized':
        return 'Access denied. Only the admin account can sign in.';
      case 'invalid_link':
        return 'This sign-in link is invalid. Request a new link.';
      case 'callback_failed':
        return 'This sign-in link is invalid or expired. Request a new link.';
      default:
        return null;
    }
  })();

  async function handleMagicLink(e: React.FormEvent) {
    e.preventDefault();
    setLoading(true);
    setError(null);

    try {
      const supabase = createBrowserSupabase();
      const { error: authError } = await supabase.auth.signInWithOtp({
        email,
        options: {
          emailRedirectTo: `${window.location.origin}/api/auth/callback`,
          shouldCreateUser: false,
        },
      });

      if (authError) {
        setError('Could not send a sign-in link. Try again.');
        return;
      }

      setSent(true);
    } catch {
      setError('Could not send a sign-in link. Try again.');
    } finally {
      setLoading(false);
    }
  }

  if (sent) {
    return (
      <div className="min-h-screen flex items-center justify-center px-4">
        <div className="w-full max-w-sm text-center">
          <div className="inline-flex items-center justify-center w-16 h-16 rounded-2xl bg-ok/10 mb-4">
            <CheckCircle className="w-8 h-8 text-ok-ink" />
          </div>
          <h1 className="font-display text-4xl leading-tight text-ink">Check your email</h1>
          <p className="text-ink-2 mt-2">
            We sent a login link to <span className="text-ink font-medium">{email}</span>
          </p>
          <p className="text-ink-3 text-sm mt-4">
            Click the link in the email to sign in. You can close this tab.
          </p>
          <button
            onClick={() => setSent(false)}
            className="mt-6 text-sm text-ink-2 hover:text-ink transition-colors"
          >
            Use a different email
          </button>
        </div>
      </div>
    );
  }

  return (
    <div className="min-h-screen flex items-center justify-center px-4">
      <div className="w-full max-w-sm">
        <div className="text-center mb-8">
          {/* eslint-disable-next-line @next/next/no-img-element */}
          <img src="/brand/logo.svg" alt="" width={72} height={72} className="mx-auto mb-4 h-[72px] w-[72px]" />
          <h1 className="font-display text-4xl leading-tight text-ink">UnboundChat Console</h1>
          <p className="text-ink-2 mt-2">Sign in with a magic link</p>
        </div>

        {callbackError && (
          <div
            role="alert"
            className="mb-4 p-3 rounded-lg bg-crit/10 border border-crit/30 text-crit-ink text-sm"
          >
            {callbackError}
          </div>
        )}

        {error && (
          <div className="mb-4 p-3 rounded-lg bg-crit/10 border border-crit/30 text-crit-ink text-sm">
            {error}
          </div>
        )}

        <form onSubmit={handleMagicLink} className="space-y-4">
          <div>
            <label htmlFor="email" className="block text-sm font-medium text-ink-2 mb-1">
              Email
            </label>
            <input
              id="email"
              type="email"
              value={email}
              onChange={(e) => setEmail(e.target.value)}
              required
              className="w-full px-3 py-2 rounded-lg bg-surface border border-line-strong text-ink placeholder:text-ink-3 focus:outline-none focus:border-signal focus:ring-1 focus:ring-signal"
              placeholder="admin@example.com"
            />
          </div>

          <button
            type="submit"
            disabled={loading}
            className="w-full py-2.5 rounded-lg bg-action text-white font-medium hover:bg-action/90 focus:outline-none focus:ring-2 focus:ring-signal focus:ring-offset-2 focus:ring-offset-paper disabled:opacity-50 disabled:cursor-not-allowed transition-colors flex items-center justify-center gap-2"
          >
            <Mail className="w-4 h-4" />
            {loading ? 'Sending...' : 'Send Magic Link'}
          </button>
        </form>

        <p className="text-xs text-ink-3 text-center mt-6">
          A login link will be sent to your email. No password needed.
        </p>
      </div>
    </div>
  );
}

export default function LoginPage() {
  return (
    <Suspense>
      <LoginForm />
    </Suspense>
  );
}
