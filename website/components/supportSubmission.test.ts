// SPDX-License-Identifier: MIT
import { describe, expect, test } from 'bun:test';
import { submitSupportForm } from './ContactForm';

const sensitive = 'private-form-fields-and-token';

describe('bounded browser form submission', () => {
  for (const endpoint of ['/api/support', '/api/account-deletion'] as const) {
    for (const stage of ['headers', 'body'] as const) {
      test(`${endpoint} bounds stalled ${stage} and ignores late completion without resending`, async () => {
        const originalFetch = globalThis.fetch;
        const originalWarn = console.warn;
        const events: string[] = [];
        let calls = 0;
        let signal: AbortSignal | undefined;
        let completeHeaders!: (response: Response) => void;
        let completeBody!: () => void;
        const body = new ReadableStream<Uint8Array>({
          start(controller) {
            completeBody = () => {
              controller.enqueue(new TextEncoder().encode('{"ok":true}'));
              controller.close();
            };
          },
        });
        globalThis.fetch = (async (_input, init) => {
          calls++;
          signal = init?.signal ?? undefined;
          // Ignore abort to exercise a transport/body that never settles.
          return stage === 'headers'
            ? new Promise<Response>((resolve) => { completeHeaders = resolve; })
            : new Response(body);
        }) as typeof fetch;
        console.warn = (event) => { events.push(String(event)); };
        try {
          const result = await submitSupportForm(endpoint, sensitive, 10);
          expect(result.status).toBe('unknown');
          expect(signal?.aborted).toBe(true);
          expect(events).toHaveLength(1);
          const event = JSON.parse(events[0]);
          expect(event.event).toBe('support.form_submission.timedOut');
          expect(event.errorCode).toBe('delivery_unknown');
          expect(event.errorType).toBe('TimeoutError');
          expect(event.channel).toBe(endpoint === '/api/support' ? 'support' : 'deletion');
          expect(events.join('')).not.toContain(sensitive);
          if (stage === 'headers') completeHeaders(Response.json({ ok: true }));
          else completeBody();
          await new Promise((resolve) => setTimeout(resolve, 20));
          expect(calls).toBe(1);
          expect(result.status).toBe('unknown');
          expect(events).toHaveLength(1);
        } finally {
          globalThis.fetch = originalFetch;
          console.warn = originalWarn;
        }
      });
    }
  }

  test('distinguishes acknowledgement, known rejection, provider timeout and lost acknowledgement', async () => {
    const originalFetch = globalThis.fetch;
    const originalWarn = console.warn;
    const originalError = console.error;
    const events: string[] = [];
    console.warn = console.error = (event) => { events.push(String(event)); };
    try {
      for (const [response, status] of [
        [Response.json({ ok: true }), 'success'],
        [Response.json({ ok: false, code: 'rate_limited' }, { status: 429 }), 'error'],
        [Response.json({ ok: false, code: 'delivery_unknown' }, { status: 504 }), 'unknown'],
        [new Response('unreadable acknowledgement'), 'unknown'],
        [Response.json({}), 'unknown'],
      ] as const) {
        globalThis.fetch = (async () => response) as typeof fetch;
        expect((await submitSupportForm('/api/support', sensitive)).status).toBe(status);
      }
      globalThis.fetch = (async () => { throw new Error(sensitive); }) as typeof fetch;
      expect((await submitSupportForm('/api/support', sensitive)).status).toBe('unknown');
      expect(events).toHaveLength(5);
      expect(events.map((entry) => JSON.parse(entry).event)).toEqual([
        'support.form_submission.failed',
        'support.form_submission.timedOut',
        'support.form_submission.degraded',
        'support.form_submission.degraded',
        'support.form_submission.degraded',
      ]);
      expect(events.join('')).not.toContain(sensitive);
    } finally {
      globalThis.fetch = originalFetch;
      console.warn = originalWarn;
      console.error = originalError;
    }
  });
});
