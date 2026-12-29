// SPDX-License-Identifier: MIT
'use client';

import { AlertCircle, CheckCircle2, Mail, Trash2 } from 'lucide-react';
import { FormEvent, useEffect, useRef, useState } from 'react';

import TurnstileChallenge from '@/components/TurnstileChallenge';
import { submitSupportForm } from '@/components/ContactForm';
import {
  ACCOUNT_DELETION_ENDPOINT,
  buildAccountDeletionRequest,
} from '@/lib/accountDeletionRequest';

type Status = 'idle' | 'submitting' | 'success' | 'error' | 'unknown';

const FALLBACK_EMAIL = 'support@example.org';
const FALLBACK_SUBJECT = 'UnboundChat account deletion request';
const FALLBACK_BODY = [
  'Account identifier:',
  'Reply email:',
  'Account type (email, Google, Apple, or recovery phrase):',
  'I confirm that I am requesting permanent account deletion: Yes',
  '',
  'Do not include a password, recovery phrase, sync passphrase, or API key.',
].join('\n');
const FALLBACK_MAILTO = `mailto:${FALLBACK_EMAIL}?subject=${encodeURIComponent(
  FALLBACK_SUBJECT
)}&body=${encodeURIComponent(FALLBACK_BODY)}`;

export default function AccountDeletionForm() {
  const [status, setStatus] = useState<Status>('idle');
  const [errorMessage, setErrorMessage] = useState('');
  const [turnstileToken, setTurnstileToken] = useState('');
  const [challengeReset, setChallengeReset] = useState(0);
  const statusRef = useRef<HTMLDivElement>(null);

  useEffect(() => {
    if (status === 'success' || status === 'error' || status === 'unknown') {
      statusRef.current?.focus();
    }
  }, [status]);

  async function handleSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (status === 'submitting') return;
    const form = event.currentTarget;
    setStatus('submitting');
    setErrorMessage('');

    try {
      const result = await submitSupportForm(
        ACCOUNT_DELETION_ENDPOINT,
        JSON.stringify(
          buildAccountDeletionRequest(new FormData(form), turnstileToken)
        ),
      );

      if (result.status === 'success') {
        setStatus('success');
        form.reset();
      } else if (result.status === 'unknown') {
        setStatus('unknown');
      } else {
        setStatus('error');
        setErrorMessage(
          result.code === 'rate_limited'
            ? 'Too many requests were sent recently. Please wait and try again.'
            : result.code === 'verification_failed'
              ? 'The anti-abuse verification was not accepted. Please try again.'
              : 'Your request could not be submitted. Please try again.'
        );
      }
    } catch {
      console.error(JSON.stringify({ event: 'support.form_submission.failed', errorCode: 'form_unavailable', errorType: 'FormError' }));
      setStatus('error');
      setErrorMessage(
        'Could not reach the server. Check your connection and try again.'
      );
    } finally {
      setTurnstileToken('');
      setChallengeReset((value) => value + 1);
    }
  }

  if (status === 'success') {
    return (
      <div
        ref={statusRef}
        role="status"
        tabIndex={-1}
        className="rounded-xl border border-green-500/30 bg-green-500/10 p-6 flex items-start gap-4 focus:outline-none focus-visible:ring-2 focus-visible:ring-primary"
      >
        <CheckCircle2 className="w-6 h-6 text-green-400 shrink-0 mt-0.5" />
        <div>
          <h2 className="text-lg font-semibold text-green-200">
            Deletion request received
          </h2>
          <p className="text-gray-300 mt-1">
            We&apos;ll contact the reply email you provided to verify account
            ownership. After verification, we&apos;ll confirm when the account
            deletion process is complete.
          </p>
          <button
            type="button"
            onClick={() => setStatus('idle')}
            className="mt-4 text-sm text-green-300 hover:text-green-200 underline underline-offset-4"
          >
            Submit another request
          </button>
        </div>
      </div>
    );
  }

  return (
    <form
      onSubmit={handleSubmit}
      className="space-y-5"
      aria-busy={status === 'submitting'}
    >
      <div>
        <label
          htmlFor="deletion-account-identifier"
          className="block text-sm font-medium text-gray-300 mb-2"
        >
          UnboundChat account identifier
        </label>
        <input
          id="deletion-account-identifier"
          name="accountIdentifier"
          type="text"
          required
          minLength={3}
          maxLength={254}
          autoComplete="username"
          placeholder="Email address or account identifier"
          aria-describedby="deletion-account-identifier-help"
          className="w-full px-4 py-3 rounded-xl bg-white/5 border border-white/10 text-white placeholder-gray-500 focus:outline-none focus:border-primary transition-colors"
        />
        <p
          id="deletion-account-identifier-help"
          className="mt-2 text-xs leading-5 text-gray-400"
        >
          Enter the email used for email, Google, or Apple sign-in. For a
          recovery-phrase account, enter the synthetic account identifier shown
          in UnboundChat settings.
        </p>
      </div>

      <div className="grid md:grid-cols-2 gap-4">
        <div>
          <label
            htmlFor="deletion-account-type"
            className="block text-sm font-medium text-gray-300 mb-2"
          >
            Account type
          </label>
          <select
            id="deletion-account-type"
            name="accountType"
            required
            defaultValue=""
            className="w-full px-4 py-3 rounded-xl bg-slate-950 border border-white/10 text-white focus:outline-none focus:border-primary transition-colors"
          >
            <option value="" disabled>
              Choose an account type
            </option>
            <option value="email">Email and password</option>
            <option value="google">Google</option>
            <option value="apple">Apple</option>
            <option value="recovery_phrase">Recovery phrase</option>
          </select>
        </div>
        <div>
          <label
            htmlFor="deletion-reply-email"
            className="block text-sm font-medium text-gray-300 mb-2"
          >
            Reply email
          </label>
          <input
            id="deletion-reply-email"
            name="replyEmail"
            type="email"
            required
            maxLength={254}
            autoComplete="email"
            placeholder="you@example.com"
            className="w-full px-4 py-3 rounded-xl bg-white/5 border border-white/10 text-white placeholder-gray-500 focus:outline-none focus:border-primary transition-colors"
          />
        </div>
      </div>

      <div className="rounded-xl border border-amber-400/20 bg-amber-400/10 p-4">
        <p className="text-sm font-semibold text-amber-200">
          Keep account secrets private
        </p>
        <p className="mt-1 text-sm leading-6 text-gray-300">
          Never submit your password, recovery phrase, sync passphrase, backup
          password, or AI provider API keys. We will not ask you to send them.
        </p>
      </div>

      <label className="flex items-start gap-3 rounded-xl border border-white/10 bg-white/5 p-4 cursor-pointer">
        <input
          name="confirmed"
          type="checkbox"
          required
          className="mt-1 h-4 w-4 rounded border-white/20 bg-slate-950 accent-primary"
        />
        <span className="text-sm leading-6 text-gray-300">
          I understand that this request is for permanent deletion of my
          UnboundChat account and associated active cloud data, and that it
          cannot be undone after completion.
        </span>
      </label>

      {(status === 'error' || status === 'unknown') && (
        <div
          ref={statusRef}
          role="alert"
          tabIndex={-1}
          className="rounded-xl border border-red-500/30 bg-red-500/10 p-4 flex items-start gap-3 focus:outline-none focus-visible:ring-2 focus-visible:ring-primary"
        >
          <AlertCircle className="w-5 h-5 text-red-400 shrink-0 mt-0.5" />
          <div className="text-sm">
            <p className="text-red-200 font-medium">
              {status === 'unknown' ? "We couldn't confirm that your request was sent" : "We couldn't submit your request."}
            </p>
            <p className="text-gray-300 mt-1">{status === 'unknown' ? 'Your request may still arrive. Please wait a few minutes and check your email for our confirmation before sending it again.' : errorMessage}</p>
            {status === 'error' && <p className="text-gray-400 mt-2">
              You can use the prepared email request instead:{' '}
              <a href={FALLBACK_MAILTO} className="text-primary hover:underline">
                email account deletion support
              </a>
              .
            </p>}
          </div>
        </div>
      )}

      <TurnstileChallenge
        action="account_deletion"
        resetSignal={challengeReset}
        onTokenChange={setTurnstileToken}
      />

      <div className="flex flex-col gap-4 border-t border-white/10 pt-5 sm:flex-row sm:items-center sm:justify-between">
        <p className="max-w-xl text-xs leading-5 text-gray-400">
          Cloudflare verifies and forwards this request to our Gmail inbox. We
          use the submitted identifiers only to locate the account, verify
          ownership, fulfill the request, and document completion. See the{' '}
          <a href="/privacy/" className="text-gray-300 hover:text-white">
            privacy policy
          </a>
          .
        </p>
        <button
          type="submit"
          disabled={status === 'submitting' || !turnstileToken}
          className="btn-primary inline-flex shrink-0 items-center justify-center gap-2 disabled:opacity-60 disabled:cursor-not-allowed"
        >
          {status === 'submitting' ? (
            <>
              <span className="w-4 h-4 border-2 border-white/30 border-t-white rounded-full animate-spin" />
              Submitting…
            </>
          ) : (
            <>
              <Trash2 className="w-4 h-4" />
              Request deletion
            </>
          )}
        </button>
      </div>

      <p className="text-xs text-gray-500 flex items-center gap-2 pt-1">
        <Mail className="w-3.5 h-3.5" />
        Form unavailable?{' '}
        <a href={FALLBACK_MAILTO} className="text-gray-400 hover:text-white">
          Send the prepared email request
        </a>
        .
      </p>
    </form>
  );
}
