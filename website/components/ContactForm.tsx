// SPDX-License-Identifier: MIT
'use client';

import { CheckCircle2, AlertCircle, Send, Mail } from 'lucide-react';
import { FormEvent, useEffect, useRef, useState } from 'react';

import {
  buildWebsiteSupportRequest,
  SUPPORT_ENDPOINT,
} from '@/lib/supportRequest';
import TurnstileChallenge from '@/components/TurnstileChallenge';

type Status = 'idle' | 'submitting' | 'success' | 'error' | 'unknown';

type SubmissionResult = { status: 'success' | 'error' | 'unknown'; code?: string };

// Shared with the deletion form: one deadline covers both headers and body.
export async function submitSupportForm(
  endpoint: typeof SUPPORT_ENDPOINT | '/api/account-deletion',
  body: string,
  timeoutMilliseconds = 30_000,
): Promise<SubmissionResult> {
  const controller = new AbortController();
  const operationId = crypto.randomUUID();
  const started = performance.now();
  const observe = (outcome: string, code?: string) => {
    const event = JSON.stringify({
      event: `support.form_submission.${outcome}`,
      operationId,
      channel: endpoint === SUPPORT_ENDPOINT ? 'support' : 'deletion',
      elapsedMs: Math.round(performance.now() - started),
      ...(code ? { errorCode: code, errorType: outcome === 'timedOut' ? 'TimeoutError' : 'SubmissionError' } : {}),
    });
    if (outcome === 'timedOut' || outcome === 'degraded') console.warn(event);
    else if (outcome === 'failed') console.error(event);
    else console.info(event);
  };
  observe('started');
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    const result = await Promise.race<SubmissionResult>([
      (async (): Promise<SubmissionResult> => {
        const response = await fetch(endpoint, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body,
          signal: controller.signal,
        });
        if (controller.signal.aborted) return { status: 'unknown' };
        const data: unknown = await response.json();
        if (data === null || typeof data !== 'object') return { status: 'unknown' };
        if (response.ok && 'ok' in data && data.ok === true) return { status: 'success' };
        const code = 'code' in data && typeof data.code === 'string' ? data.code : undefined;
        if (code === 'delivery_unknown') return { status: 'unknown', code };
        if (!response.ok && 'ok' in data && data.ok === false && code) {
          return { status: 'error', code };
        }
        return { status: 'unknown' };
      })(),
      new Promise<SubmissionResult>((resolve) => {
        timer = setTimeout(() => {
          // Resolve independently of abort: a stalled body or mock transport
          // need not honor its signal. Late completion cannot change the UI.
          resolve({ status: 'unknown', code: 'submission_timed_out' });
          controller.abort();
        }, timeoutMilliseconds);
      }),
    ]);
    observe(result.status === 'success' ? 'ok' : result.status === 'error' ? 'failed'
      : result.code === 'submission_timed_out' || result.code === 'delivery_unknown' ? 'timedOut' : 'degraded',
    result.status === 'success' ? undefined : result.status === 'error' ? 'submission_rejected' : 'delivery_unknown');
    return result;
  } catch {
    // Losing the acknowledgement cannot prove that email was not delivered.
    observe('degraded', 'delivery_unknown');
    return { status: 'unknown' };
  } finally {
    clearTimeout(timer);
  }
}

const FALLBACK_EMAIL = 'support@example.org';

export default function ContactForm() {
  const [status, setStatus] = useState<Status>('idle');
  const [errorMessage, setErrorMessage] = useState<string>('');
  const [turnstileToken, setTurnstileToken] = useState('');
  const [challengeReset, setChallengeReset] = useState(0);
  const statusRef = useRef<HTMLDivElement>(null);

  useEffect(() => {
    if (status === 'success' || status === 'error' || status === 'unknown') {
      statusRef.current?.focus();
    }
  }, [status]);

  async function handleSubmit(e: FormEvent<HTMLFormElement>) {
    e.preventDefault();
    if (status === 'submitting') return;
    const form = e.currentTarget;
    setStatus('submitting');
    setErrorMessage('');

    try {
      const formData = new FormData(form);
      const result = await submitSupportForm(
        SUPPORT_ENDPOINT,
        JSON.stringify(
          buildWebsiteSupportRequest(formData, turnstileToken)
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
            ? 'Too many messages were sent recently. Please wait and try again.'
            : 'Something went wrong. Please try again.'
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
          <h3 className="text-lg font-semibold text-green-200">
            Message sent
          </h3>
          <p className="text-gray-300 mt-1">
            Thanks for reaching out. We&apos;ll get back to you at the email you
            provided as soon as we can.
          </p>
          <button
            type="button"
            onClick={() => setStatus('idle')}
            className="mt-4 text-sm text-green-300 hover:text-green-200 underline underline-offset-4"
          >
            Send another message
          </button>
        </div>
      </div>
    );
  }

  return (
    <form
      onSubmit={handleSubmit}
      className="space-y-4"
      aria-busy={status === 'submitting'}
    >
      <div className="grid md:grid-cols-2 gap-4">
        <div>
          <label
            htmlFor="contact-name"
            className="block text-sm font-medium text-gray-300 mb-2"
          >
            Your name
          </label>
          <input
            id="contact-name"
            name="name"
            type="text"
            required
            maxLength={120}
            autoComplete="name"
            placeholder="Jane Doe"
            className="w-full px-4 py-3 rounded-xl bg-white/5 border border-white/10 text-white placeholder-gray-500 focus:outline-none focus:border-primary transition-colors"
          />
        </div>
        <div>
          <label
            htmlFor="contact-email"
            className="block text-sm font-medium text-gray-300 mb-2"
          >
            Your email
          </label>
          <input
            id="contact-email"
            name="email"
            type="email"
            required
            maxLength={254}
            autoComplete="email"
            placeholder="you@example.com"
            className="w-full px-4 py-3 rounded-xl bg-white/5 border border-white/10 text-white placeholder-gray-500 focus:outline-none focus:border-primary transition-colors"
          />
        </div>
      </div>

      <div>
        <label
          htmlFor="contact-subject"
          className="block text-sm font-medium text-gray-300 mb-2"
        >
          Subject
        </label>
        <input
          id="contact-subject"
          name="subject"
          type="text"
          required
          maxLength={200}
          placeholder="What's this about?"
          className="w-full px-4 py-3 rounded-xl bg-white/5 border border-white/10 text-white placeholder-gray-500 focus:outline-none focus:border-primary transition-colors"
        />
      </div>

      <div>
        <label
          htmlFor="contact-message"
          className="block text-sm font-medium text-gray-300 mb-2"
        >
          Message
        </label>
        <textarea
          id="contact-message"
          name="message"
          required
          maxLength={8000}
          rows={6}
          placeholder="Tell us what's going on. Include any details that might help us help you faster."
          className="w-full px-4 py-3 rounded-xl bg-white/5 border border-white/10 text-white placeholder-gray-500 focus:outline-none focus:border-primary transition-colors resize-y"
        />
      </div>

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
              {status === 'unknown' ? "We couldn't confirm that your message was sent" : "We couldn't send your message."}
            </p>
            <p className="text-gray-300 mt-1">{status === 'unknown' ? 'Your message may still arrive. Please wait a few minutes and check your email for our confirmation before sending it again.' : errorMessage}</p>
            {status === 'error' && <p className="text-gray-400 mt-2">
              You can also email us directly at{' '}
              <a
                href={`mailto:${FALLBACK_EMAIL}`}
                className="text-primary hover:underline"
              >
                {FALLBACK_EMAIL}
              </a>
              .
            </p>}
          </div>
        </div>
      )}

      <TurnstileChallenge
        action="support"
        resetSignal={challengeReset}
        onTokenChange={setTurnstileToken}
      />

      <div className="flex flex-col sm:flex-row sm:items-center sm:justify-between gap-4 pt-2">
        <p className="text-xs text-gray-500">
          Cloudflare verifies and forwards this message to our Gmail inbox. We
          use your email to reply. See the{' '}
          <a href="/privacy/" className="text-gray-400 hover:text-white">
            privacy policy
          </a>
          .
        </p>
        <button
          type="submit"
          disabled={status === 'submitting' || !turnstileToken}
          className="btn-primary inline-flex items-center justify-center gap-2 disabled:opacity-60 disabled:cursor-not-allowed"
        >
          {status === 'submitting' ? (
            <>
              <span className="w-4 h-4 border-2 border-white/30 border-t-white rounded-full animate-spin" />
              Sending…
            </>
          ) : (
            <>
              <Send className="w-4 h-4" />
              Send message
            </>
          )}
        </button>
      </div>

      <p className="text-xs text-gray-500 flex items-center gap-2 pt-2">
        <Mail className="w-3.5 h-3.5" />
        Prefer email? Write to{' '}
        <a
          href={`mailto:${FALLBACK_EMAIL}`}
          className="text-gray-400 hover:text-white"
        >
          {FALLBACK_EMAIL}
        </a>
        .
      </p>
    </form>
  );
}
