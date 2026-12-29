// SPDX-License-Identifier: MIT
import { describe, expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';

import {
  type Env,
  handleRequest,
  type SupportEmailMessage,
  WEBSITE_SECURITY_HEADERS,
  AUTH_CALLBACK_SECURITY_HEADERS,
  type WorkerDependencies,
  defaultDependencies,
} from './index';

const SUPPORT_URL = 'https://unboundchat.net/api/support';
const ACCOUNT_DELETION_URL =
  'https://unboundchat.net/api/account-deletion';
const SENSITIVE_MARKER = 'private-message-and-token';

describe('private auth callback assets', () => {
  for (const path of ['/auth-callback', '/auth-callback/', '/auth-callback/index.html', '/%61uth-callback/', '/auth-callback/%0A']) {
    test(`scrubs ${path} before real asset binding and overrides permissive headers`, async () => {
      const context = fixture();
      const assets: Request[] = [];
      context.env.ASSETS.fetch = async (request) => {
        assets.push(request);
        return new Response('fixed callback HTML', {
          headers: { 'Cache-Control': 'public, max-age=86400', 'Referrer-Policy': 'unsafe-url' },
        });
      };
      const response = await handleRequest(new Request(
        `https://unboundchat.net${path}?code=${SENSITIVE_MARKER}&error_description=${SENSITIVE_MARKER}`,
        { headers: { Referer: `https://provider.invalid/verify?token=${SENSITIVE_MARKER}` } },
      ), context.env, context.dependencies);
      expect(response.status).toBe(200);
      expect(await response.text()).toBe('fixed callback HTML');
      expect(assets).toHaveLength(1);
      expect(assets[0].url).toBe('https://unboundchat.net/auth-callback/');
      expect(assets[0].headers.get('Referer')).toBeNull();
      // Bun 1.3.14 ignores the RequestInit referrerPolicy hint. Assert the
      // actual service-binding headers here; Chromium separately qualifies
      // the callback document's no-referrer policy on real asset requests.
      for (const [key, value] of Object.entries(AUTH_CALLBACK_SECURITY_HEADERS)) {
        expect(response.headers.get(key)).toBe(value);
      }
      const csp = response.headers.get('Content-Security-Policy')!;
      expect(csp).toContain("connect-src 'none'");
      expect(csp).toContain("frame-src 'none'");
      expect(csp).not.toContain('reddit');
      expect(csp).not.toContain('turnstile');
      expect(csp).not.toContain('challenges.cloudflare.com');
      expect(context.supabaseRequests).toHaveLength(0);
      expect(context.turnstileRequests).toHaveLength(0);
      expect(context.sentEmails).toHaveLength(0);
      expect(context.originLimitKeys).toHaveLength(0);
    });
  }

  test('legacy host and HTTP callback redirects never echo secret query fields', async () => {
    for (const origin of ['http://unboundchat.net', 'https://www.unboundchat.net']) {
      const context = fixture();
      let assets = 0;
      context.env.ASSETS.fetch = async () => { assets++; return new Response('unexpected'); };
      const response = await handleRequest(new Request(`${origin}/auth-callback/?code=${SENSITIVE_MARKER}`), context.env, context.dependencies);
      expect(response.status).toBe(308);
      expect(response.headers.get('Location')).toBe('https://unboundchat.net/auth-callback/');
      expect(response.headers.get('Cache-Control')).toBe('no-store');
      expect(response.headers.get('Referrer-Policy')).toBe('no-referrer');
      expect(assets).toBe(0);
    }
  });

  test('HEAD retains privacy and POST refuses before asset or provider I/O', async () => {
    const context = fixture();
    const methods: string[] = [];
    context.env.ASSETS.fetch = async (request) => { methods.push(request.method); return new Response(null); };
    const head = await handleRequest(new Request('https://unboundchat.net/auth-callback/?code=opaque', { method: 'HEAD' }), context.env, context.dependencies);
    expect(head.status).toBe(200);
    expect(head.headers.get('Cache-Control')).toBe('no-store');
    const post = await handleRequest(new Request('https://unboundchat.net/auth-callback/?code=opaque', { method: 'POST', body: 'private body' }), context.env, context.dependencies);
    expect(post.status).toBe(405);
    expect(post.headers.get('Allow')).toBe('GET, HEAD');
    expect(methods).toEqual(['HEAD']);
  });

  test('marketing assets keep their original query and tracking policy', async () => {
    const context = fixture();
    const assets: string[] = [];
    context.env.ASSETS.fetch = async (request) => { assets.push(request.url); return new Response('marketing'); };
    const url = 'https://unboundchat.net/support/?campaign=reviewed';
    const response = await handleRequest(new Request(url), context.env, context.dependencies);
    expect(assets).toEqual([url]);
    for (const [key, value] of Object.entries(WEBSITE_SECURITY_HEADERS)) {
      expect(response.headers.get(key)).toBe(value);
    }
    expect(response.headers.get('Content-Security-Policy')).toContain('redditstatic.com');
  });
});

type Fixture = {
  env: Env;
  dependencies: WorkerDependencies;
  originLimitKeys: string[];
  channelLimitKeys: string[];
  sentEmails: SupportEmailMessage[];
  supabaseRequests: Request[];
  turnstileRequests: Request[];
};

function fixture(options?: {
  originAllowed?: boolean;
  channelAllowed?: boolean;
  turnstileResponse?: Response;
  emailError?: Error;
  emailMessageId?: string;
  fetchOverride?: typeof fetch;
}): Fixture {
  const sentEmails: SupportEmailMessage[] = [];
  const supabaseRequests: Request[] = [];
  const turnstileRequests: Request[] = [];
  const originLimitKeys: string[] = [];
  const channelLimitKeys: string[] = [];
  const fetchImpl: typeof fetch =
    options?.fetchOverride ??
    (async (input, init) => {
      const request = new Request(input, init);
      if (request.url.includes('siteverify')) {
        turnstileRequests.push(request);
        return (
          options?.turnstileResponse ??
          Response.json({
            success: true,
            hostname: 'unboundchat.net',
            action: 'support',
          })
        );
      }
      if (request.url.includes('/rest/v1/rpc/record_developer_contact')) {
        supabaseRequests.push(request);
        return new Response(null, { status: 201 });
      }
      throw new Error(`Unexpected fetch: ${request.url}`);
    }) as typeof fetch;

  return {
    env: {
      CONNECTOR_RELEASES: { get: async () => null, head: async () => null },
      ASSETS: {
        fetch: async (request) =>
          new Response(`asset:${new URL(request.url).pathname}`),
      },
      SUPPORT_ORIGIN_LIMITER: {
        limit: async ({ key }) => {
          originLimitKeys.push(key);
          return { success: options?.originAllowed ?? true };
        },
      },
      SUPPORT_CHANNEL_LIMITER: {
        limit: async ({ key }) => {
          channelLimitKeys.push(key);
          return { success: options?.channelAllowed ?? true };
        },
      },
      SUPPORT_EMAIL: {
        send: async (message) => {
          // The live binding requires a string name on structured addresses,
          // even though its published builder interface marks name optional.
          if (message.replyTo && typeof message.replyTo.name !== 'string') {
            throw new TypeError(
              "Incorrect type for the 'name' field on 'EmailAddress': the provided value is not of type 'string'.",
            );
          }
          if (options?.emailError) throw options.emailError;
          sentEmails.push(message);
          return { messageId: options?.emailMessageId ?? 'support-message-id' };
        },
      },
      SUPABASE_URL: new URL('https://supabase.invalid').origin,
      SUPABASE_ANON_KEY: 'worker-only-anon-key',
      TURNSTILE_SECRET_KEY: 'worker-only-turnstile-secret',
    },
    dependencies: { fetch: fetchImpl },
    originLimitKeys,
    channelLimitKeys,
    sentEmails,
    supabaseRequests,
    turnstileRequests,
  };
}

function websiteRequest(
  body: Record<string, unknown> = validWebsitePayload(),
  headers?: HeadersInit,
): Request {
  return new Request(SUPPORT_URL, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      Origin: 'https://unboundchat.net',
      'cf-connecting-ip': 'opaque-provider-value',
      ...headers,
    },
    body: JSON.stringify(body),
  });
}

function nativeRequest(
  body: Record<string, unknown> = validNativePayload(),
  headers?: HeadersInit,
): Request {
  return new Request(SUPPORT_URL, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'X-Unbound-Support-Channel': 'native',
      'cf-connecting-ip': 'opaque-provider-value',
      ...headers,
    },
    body: JSON.stringify(body),
  });
}

function accountDeletionRequest(
  body: Record<string, unknown> = validAccountDeletionPayload(),
  headers?: HeadersInit,
): Request {
  return new Request(ACCOUNT_DELETION_URL, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      Origin: 'https://unboundchat.net',
      'cf-connecting-ip': 'opaque-provider-value',
      ...headers,
    },
    body: JSON.stringify(body),
  });
}

function validWebsitePayload(): Record<string, unknown> {
  return {
    name: 'Jane Doe',
    email: 'jane@example.com',
    subject: 'Support request',
    message: 'A useful description',
    turnstileToken: 'verified-token',
  };
}

function validNativePayload(): Record<string, unknown> {
  return {
    subject: '[UnboundChat] bug · 1.2.3 · Android',
    message: 'Reason: bug\nSource: settings\n\nUseful bounded details',
  };
}

function validAccountDeletionPayload(): Record<string, unknown> {
  return {
    accountIdentifier: 'jane@example.com',
    replyEmail: 'reply@example.com',
    accountType: 'google',
    confirmed: true,
    turnstileToken: 'verified-deletion-token',
  };
}

async function responseBody(
  response: Response,
): Promise<Record<string, unknown>> {
  return (await response.json()) as Record<string, unknown>;
}

function expectSecurityHeaders(response: Response): void {
  for (const [name, value] of Object.entries(WEBSITE_SECURITY_HEADERS)) {
    expect(response.headers.get(name)).toBe(value);
  }
}

describe('support Worker routing and request admission', () => {
  test('keeps the static and Worker security policies synchronized', () => {
    const staticPolicy = readFileSync(
      new URL('../public/_headers', import.meta.url),
      'utf8',
    );
    for (const [name, value] of Object.entries(WEBSITE_SECURITY_HEADERS)) {
      expect(staticPolicy).toContain(`  ${name}: ${value}`);
    }
    expect(staticPolicy).not.toContain('api.web3forms.com');
  });

  test('redirects HTTP and www requests to the HTTPS apex before assets', async () => {
    for (const source of [
      'http://unboundchat.net/support/?from=http',
      'https://www.unboundchat.net/support/?from=www',
    ]) {
      const context = fixture();
      const response = await handleRequest(
        new Request(source),
        context.env,
        context.dependencies,
      );

      expect(response.status).toBe(308);
      expectSecurityHeaders(response);
      expect(response.headers.get('location')).toBe(
        `https://unboundchat.net/support/${new URL(source).search}`
      );
      expect(context.originLimitKeys).toHaveLength(0);
      expect(context.sentEmails).toHaveLength(0);
    }
  });

  test('passes non-support requests through to static assets unchanged', async () => {
    const context = fixture();
    const response = await handleRequest(
      new Request('https://unboundchat.net/support/'),
      context.env,
      context.dependencies,
    );

    expect(await response.text()).toBe('asset:/support/');
    expectSecurityHeaders(response);
    expect(context.sentEmails).toHaveLength(0);
  });

  test('rejects methods and non-JSON content types with stable responses', async () => {
    const context = fixture();
    const methodResponse = await handleRequest(
      new Request(SUPPORT_URL, { method: 'GET' }),
      context.env,
      context.dependencies,
    );
    const typeResponse = await handleRequest(
      new Request(SUPPORT_URL, {
        method: 'POST',
        headers: {
          Origin: 'https://unboundchat.net',
          'Content-Type': 'text/plain',
        },
        body: '{}',
      }),
      context.env,
      context.dependencies,
    );

    expect(methodResponse.status).toBe(405);
    expect(methodResponse.headers.get('allow')).toBe('POST');
    expect(await responseBody(methodResponse)).toEqual({
      ok: false,
      code: 'method_not_allowed',
    });
    expect(typeResponse.status).toBe(415);
    expectSecurityHeaders(methodResponse);
    expectSecurityHeaders(typeResponse);
    expect(await responseBody(typeResponse)).toEqual({
      ok: false,
      code: 'unsupported_media_type',
    });
  });

  test('rejects declared and streamed body overflow before parsing', async () => {
    const context = fixture();
    const declared = websiteRequest(validWebsitePayload(), {
      'Content-Length': String(128 * 1024 + 1),
    });
    const declaredResponse = await handleRequest(
      declared,
      context.env,
      context.dependencies,
    );

    const chunk = new Uint8Array(70 * 1024).fill(97);
    const stream = new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(chunk);
        controller.enqueue(chunk);
        controller.close();
      },
    });
    const streamed = new Request(SUPPORT_URL, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        Origin: 'https://unboundchat.net',
      },
      body: stream,
    });
    const streamedResponse = await handleRequest(
      streamed,
      context.env,
      context.dependencies,
    );

    expect(declaredResponse.status).toBe(413);
    expect(streamedResponse.status).toBe(413);
    expect(context.turnstileRequests).toHaveLength(0);
    expect(context.sentEmails).toHaveLength(0);
  });

  test('rejects extra fields, prototype-pollution keys, and origin confusion', async () => {
    const context = fixture();
    const extraResponse = await handleRequest(
      websiteRequest({ ...validWebsitePayload(), access_key: 'client-key' }),
      context.env,
      context.dependencies,
    );
    const pollutedResponse = await handleRequest(
      new Request(SUPPORT_URL, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          'X-Unbound-Support-Channel': 'native',
        },
        body: '{"subject":"s","message":"m","__proto__":{}}',
      }),
      context.env,
      context.dependencies,
    );
    const confusedResponse = await handleRequest(
      websiteRequest(validWebsitePayload(), {
        Origin: 'https://attacker.example',
      }),
      context.env,
      context.dependencies,
    );
    const browserNativeResponse = await handleRequest(
      websiteRequest(validWebsitePayload(), {
        'X-Unbound-Support-Channel': 'native',
      }),
      context.env,
      context.dependencies,
    );
    const hostConfusionResponse = await handleRequest(
      new Request('https://support-worker.example/api/support', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Origin: 'https://unboundchat.net',
        },
        body: JSON.stringify(validWebsitePayload()),
      }),
      context.env,
      context.dependencies,
    );

    expect(extraResponse.status).toBe(400);
    expect(pollutedResponse.status).toBe(400);
    expect(confusedResponse.status).toBe(403);
    expect(browserNativeResponse.status).toBe(403);
    expect(hostConfusionResponse.status).toBe(403);
    expect(context.sentEmails).toHaveLength(0);
  });

  test('rejects a denied source without consuming shared channel capacity', async () => {
    const context = fixture({ originAllowed: false });
    const response = await handleRequest(
      nativeRequest(),
      context.env,
      context.dependencies,
    );

    expect(response.status).toBe(429);
    expect(response.headers.get('retry-after')).toBe('60');
    expect(context.originLimitKeys).toEqual(['opaque-provider-value']);
    expect(context.channelLimitKeys).toHaveLength(0);
    expect(context.sentEmails).toHaveLength(0);
  });

  test('denies traffic when the admitted channel budget is exhausted', async () => {
    const context = fixture({ channelAllowed: false });
    const response = await handleRequest(
      nativeRequest(),
      context.env,
      context.dependencies,
    );

    expect(response.status).toBe(429);
    expect(response.headers.get('retry-after')).toBe('60');
    expect(context.channelLimitKeys).toEqual(['support-native']);
    expect(context.sentEmails).toHaveLength(0);
  });
});

describe('website support channel', () => {
  test('requires a present and server-verified Turnstile token', async () => {
    const missingContext = fixture();
    const missingResponse = await handleRequest(
      websiteRequest({ ...validWebsitePayload(), turnstileToken: '' }),
      missingContext.env,
      missingContext.dependencies,
    );
    const invalidContext = fixture({
      turnstileResponse: Response.json({
        success: true,
        hostname: 'attacker.example',
        action: 'support',
      }),
    });
    const invalidResponse = await handleRequest(
      websiteRequest(),
      invalidContext.env,
      invalidContext.dependencies,
    );

    expect(missingResponse.status).toBe(400);
    expect(invalidResponse.status).toBe(403);
    expect(invalidContext.sentEmails).toHaveLength(0);
  });

  test('verifies exact hostname/action and sends only mapped fields', async () => {
    const context = fixture();
    const response = await handleRequest(
      websiteRequest(),
      context.env,
      context.dependencies,
    );

    expect(response.status).toBe(200);
    expect(await responseBody(response)).toEqual({ ok: true });
    expect(context.turnstileRequests).toHaveLength(1);
    expect(context.channelLimitKeys).toEqual(['support-website']);
    const verificationBody = await context.turnstileRequests[0].text();
    expect(verificationBody).toContain('response=verified-token');
    expect(verificationBody).not.toContain('opaque-provider-value');

    expect(context.sentEmails).toEqual([
      {
        to: 'support@example.org',
        from: 'support@unboundchat.net',
        subject: '[UnboundChat website] Support request',
        text:
          'Channel: website\nName: Jane Doe\nReply email: jane@example.com' +
          '\n\nA useful description',
        replyTo: { email: 'jane@example.com', name: 'Jane Doe' },
      },
    ]);
    const delivered = context.sentEmails[0] as unknown as Record<
      string,
      unknown
    >;
    expect(delivered).not.toHaveProperty('turnstileToken');
    expect(delivered).not.toHaveProperty('origin');
    expect(delivered).not.toHaveProperty('referer');
    expect(delivered).not.toHaveProperty('access_key');
  });

  test('rejects reply-address and subject header injection', async () => {
    const context = fixture();
    const emailResponse = await handleRequest(
      websiteRequest({
        ...validWebsitePayload(),
        email: 'jane@example.com\nBcc:x@y.z',
      }),
      context.env,
      context.dependencies,
    );
    const subjectResponse = await handleRequest(
      websiteRequest({ ...validWebsitePayload(), subject: 'hello\r\nBcc:x@y.z' }),
      context.env,
      context.dependencies,
    );

    expect(emailResponse.status).toBe(400);
    expect(subjectResponse.status).toBe(400);
    expect(context.sentEmails).toHaveLength(0);
  });
});

describe('website account deletion channel', () => {
  test('requires a website origin and exact deletion Turnstile action', async () => {
    const nativeContext = fixture();
    const nativeResponse = await handleRequest(
      new Request(ACCOUNT_DELETION_URL, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          'X-Unbound-Support-Channel': 'native',
        },
        body: JSON.stringify(validAccountDeletionPayload()),
      }),
      nativeContext.env,
      nativeContext.dependencies,
    );
    const wrongActionContext = fixture();
    const wrongActionResponse = await handleRequest(
      accountDeletionRequest(),
      wrongActionContext.env,
      wrongActionContext.dependencies,
    );

    expect(nativeResponse.status).toBe(403);
    expect(wrongActionResponse.status).toBe(403);
    expect(nativeContext.sentEmails).toHaveLength(0);
    expect(wrongActionContext.sentEmails).toHaveLength(0);
  });

  test('sends only the minimized verified deletion request', async () => {
    const context = fixture({
      turnstileResponse: Response.json({
        success: true,
        hostname: 'unboundchat.net',
        action: 'account_deletion',
      }),
    });
    const response = await handleRequest(
      accountDeletionRequest(),
      context.env,
      context.dependencies,
    );

    expect(response.status).toBe(200);
    expect(await responseBody(response)).toEqual({ ok: true });
    expect(context.channelLimitKeys).toEqual([
      'account-deletion-website',
    ]);
    expect(context.sentEmails).toEqual([
      {
        to: 'support@example.org',
        from: 'support@unboundchat.net',
        subject: '[UnboundChat account deletion request]',
        text: [
          'Request: account deletion',
          'Account type: google',
          'Account identifier: jane@example.com',
          'Reply email: reply@example.com',
          'Permanent deletion confirmed: yes',
          '',
          'Verify account ownership before starting the durable deletion process.',
        ].join('\n'),
        replyTo: {
          email: 'reply@example.com',
          name: 'Account deletion requester',
        },
      },
    ]);
    const verificationBody = await context.turnstileRequests[0].text();
    expect(verificationBody).toContain(
      'response=verified-deletion-token',
    );
  });

  test('rejects unknown account types, missing confirmation, and header injection', async () => {
    const context = fixture({
      turnstileResponse: Response.json({
        success: true,
        hostname: 'unboundchat.net',
        action: 'account_deletion',
      }),
    });
    for (const payload of [
      { ...validAccountDeletionPayload(), accountType: 'unknown' },
      { ...validAccountDeletionPayload(), confirmed: false },
      {
        ...validAccountDeletionPayload(),
        replyEmail: 'reply@example.com\r\nBcc:x@y.z',
      },
      {
        ...validAccountDeletionPayload(),
        accountIdentifier: 'identifier\nBcc:x@y.z',
      },
      { ...validAccountDeletionPayload(), message: 'extra field' },
    ]) {
      const response = await handleRequest(
        accountDeletionRequest(payload),
        context.env,
        context.dependencies,
      );
      expect(response.status).toBe(400);
    }
    expect(context.turnstileRequests).toHaveLength(0);
    expect(context.sentEmails).toHaveLength(0);
  });

  test('uses the shared per-origin limiter before parsing deletion data', async () => {
    const context = fixture({ originAllowed: false });
    const response = await handleRequest(
      accountDeletionRequest(),
      context.env,
      context.dependencies,
    );

    expect(response.status).toBe(429);
    expect(context.originLimitKeys).toEqual(['opaque-provider-value']);
    expect(context.channelLimitKeys).toHaveLength(0);
    expect(context.turnstileRequests).toHaveLength(0);
    expect(context.sentEmails).toHaveLength(0);
  });
});

describe('native support channel and email delivery failures', () => {
  for (const channel of ['support', 'deletion']) {
    test(`${channel} pending email returns unknown once, including late completion`, async () => {
      const context = fixture({ turnstileResponse: Response.json({
        success: true, hostname: 'unboundchat.net',
        action: channel === 'support' ? 'support' : 'account_deletion',
      }) });
      Object.assign(context.dependencies, { emailTimeoutMilliseconds: 10 });
      let complete!: (value: { messageId: string }) => void;
      let sends = 0;
      context.env.SUPPORT_EMAIL.send = () => {
        sends++;
        return new Promise((resolve) => { complete = resolve; });
      };
      const events: string[] = [];
      const originalWarn = console.warn;
      console.warn = (event) => { events.push(String(event)); };
      try {
        // Bound the test too: the original implementation never settles.
        const result = await Promise.race([
          handleRequest(channel === 'support' ? websiteRequest() : accountDeletionRequest(), context.env, context.dependencies),
          new Promise<null>((resolve) => setTimeout(() => resolve(null), 100)),
        ]);
        expect(result?.status).toBe(504);
        expect(await result!.json()).toEqual({ ok: false, code: 'delivery_unknown' });
        expect(events).toHaveLength(1);
        const event = JSON.parse(events[0]);
        expect(event.event).toBe('support.email_delivery.timedOut');
        expect(event.errorCode).toBe('delivery_unknown');
        expect(event.errorType).toBe('TimeoutError');
        expect(event.operationId).toMatch(/^[a-f0-9-]+$/);
        expect(events.join('')).not.toContain(SENSITIVE_MARKER);
        complete({ messageId: 'late-success' });
        await new Promise((resolve) => setTimeout(resolve, 20));
        expect(sends).toBe(1);
        expect(events).toHaveLength(1);
      } finally {
        console.warn = originalWarn;
      }
    });
  }
  test('native reply email satisfies the live binding name requirement', async () => {
    const context = fixture();
    const response = await handleRequest(
      nativeRequest({
        ...validNativePayload(),
        replyEmail: '  sender+support@example.com  ',
        message: 'Reply email: sender+support@example.com\nPlease help',
      }),
      context.env,
      context.dependencies,
    );

    expect(response.status).toBe(200);
    expect(context.sentEmails[0].replyTo).toEqual({
      email: 'sender+support@example.com',
      name: 'App support requester',
    });
    expect(context.sentEmails[0].text).toContain('Reply email: sender+support@example.com');
    expect(await context.supabaseRequests[0].json()).toEqual({
      p_user_note: 'Reply email: sender+support@example.com\nPlease help',
      p_reason: 'unknown',
    });
  });

  test('rejects invalid native reply addresses before delivery', async () => {
    for (const replyEmail of [
      '', '   ', null, 123, 'sender', 'sender@example',
      'sender @example.com', 'sender@example.com\r\nBcc: other@example.com',
      'sender@example.com\n', 'sender@example.com\u0000',
      'Name <sender@example.com>', 'a@example.com,b@example.com',
      `${'a'.repeat(243)}@example.com`,
    ]) {
      const context = fixture();
      const response = await handleRequest(
        nativeRequest({ ...validNativePayload(), replyEmail }),
        context.env,
        context.dependencies,
      );
      expect(response.status).toBe(400);
      expect(await response.json()).toEqual({ ok: false, code: 'invalid_request' });
      expect(context.sentEmails).toHaveLength(0);
      expect(context.supabaseRequests).toHaveLength(0);
    }
  });

  test('accepts a native payload without context for fielded clients', async () => {
    const context = fixture();
    const response = await handleRequest(
      nativeRequest(),
      context.env,
      context.dependencies,
    );

    expect(response.status).toBe(200);
    expect(context.turnstileRequests).toHaveLength(0);
    expect(context.sentEmails).toEqual([
      {
        to: 'support@example.org',
        from: 'support@unboundchat.net',
        subject: '[UnboundChat] bug · 1.2.3 · Android',
        text:
          'Channel: native app\n\n' +
          'Reason: bug\nSource: settings\n\nUseful bounded details',
      },
    ]);
    expect(context.sentEmails[0]).not.toHaveProperty('replyTo');
    expect(context.supabaseRequests).toHaveLength(1);
    expect(await context.supabaseRequests[0].json()).toEqual({
      p_user_note: validNativePayload().message,
      // developer_contacts.reason is NOT NULL; a contextless client names
      // the state instead of the column becoming nullable.
      p_reason: 'unknown',
    });
  });

  test('accepts structured context and inserts exactly its mapped columns', async () => {
    const context = fixture();
    const structuredContext = {
      device_id: 'device-123',
      session_id: 'session-456',
      app_version: '1.5.92+477',
      platform: 'android',
      os_version: 'Android 15',
      locale: 'hr-HR',
      reason: 'bug',
      provider: 'openrouter',
      model_id: 'openai/gpt-5',
      message_role: 'assistant',
      message_status: null,
    };
    const response = await handleRequest(
      nativeRequest({
        ...validNativePayload(),
        context: structuredContext,
      }),
      context.env,
      context.dependencies,
    );

    expect(response.status).toBe(200);
    expect(await responseBody(response)).toEqual({ ok: true });
    expect(context.sentEmails).toHaveLength(1);
    expect(context.supabaseRequests).toHaveLength(1);
    const insert = context.supabaseRequests[0];
    expect(insert.url).toBe(
      'https://supabase.invalid/rest/v1/rpc/record_developer_contact',
    );
    expect(insert.method).toBe('POST');
    expect(insert.headers.get('apikey')).toBe('worker-only-anon-key');
    expect(insert.headers.get('authorization')).toBe('Bearer worker-only-anon-key');
    expect(insert.headers.get('prefer')).toBe('return=minimal');
    expect(await insert.json()).toEqual({
      p_user_note: validNativePayload().message,
      p_device_id: 'device-123',
      p_session_id: 'session-456',
      p_app_version: '1.5.92+477',
      p_platform: 'android',
      p_os_version: 'Android 15',
      p_locale: 'hr-HR',
      p_reason: 'bug',
      p_provider: 'openrouter',
      p_model_id: 'openai/gpt-5',
      p_message_role: 'assistant',
      p_message_status: null,
    });
  });

  test('rejects invalid context shapes and values', async () => {
    const context = fixture();
    const invalidContexts: unknown[] = [
      { unknown: 'value' },
      { device_id: { nested: true } },
      { app_version: 15 },
      Object.fromEntries(
        Array.from({ length: 17 }, (_, index) => [`field_${index}`, 'value']),
      ),
    ];

    for (const invalidContext of invalidContexts) {
      const response = await handleRequest(
        nativeRequest({
          ...validNativePayload(),
          context: invalidContext,
        }),
        context.env,
        context.dependencies,
      );
      expect(response.status).toBe(400);
      expect(await responseBody(response)).toEqual({
        ok: false,
        code: 'invalid_request',
      });
    }
    expect(context.sentEmails).toHaveLength(0);
    expect(context.supabaseRequests).toHaveLength(0);
  });

  test('keeps email success authoritative when the insert rejects or times out', async () => {
    const observedFailures: string[] = [];
    const originalConsoleError = console.error;
    console.error = (message?: unknown) => {
      observedFailures.push(String(message));
    };

    try {
      const rejected = fixture({
        fetchOverride: (async () => {
          throw new Error(SENSITIVE_MARKER);
        }) as typeof fetch,
      });
      const rejectedResponse = await handleRequest(
        nativeRequest(),
        rejected.env,
        rejected.dependencies,
      );

      const timedOut = fixture({
        fetchOverride: ((_: RequestInfo | URL, init?: RequestInit) =>
          new Promise<Response>((_, reject) => {
            init?.signal?.addEventListener('abort', () => {
              reject(new DOMException('aborted', 'AbortError'));
            });
          })) as typeof fetch,
      });
      timedOut.dependencies.supabaseTimeoutMilliseconds = 1;
      const timedOutResponse = await handleRequest(
        nativeRequest(),
        timedOut.env,
        timedOut.dependencies,
      );

      for (const [response, fixtureContext] of [
        [rejectedResponse, rejected],
        [timedOutResponse, timedOut],
      ] as const) {
        expect(response.status).toBe(200);
        expect(await responseBody(response)).toEqual({ ok: true });
        expect(fixtureContext.sentEmails).toHaveLength(1);
      }
      expect(observedFailures).toHaveLength(2);
      expect(observedFailures.join('\n')).toContain('request_failed');
      expect(observedFailures.join('\n')).toContain('timed_out');
      expect(observedFailures.join('\n')).not.toContain(SENSITIVE_MARKER);
    } finally {
      console.error = originalConsoleError;
    }
  });

  test('skips the insert when Supabase bindings are missing', async () => {
    let fetchCalls = 0;
    const context = fixture({
      fetchOverride: (async () => {
        fetchCalls += 1;
        return new Response(null, { status: 201 });
      }) as typeof fetch,
    });
    delete (context.env as Partial<Env>).SUPABASE_ANON_KEY;
    const observedFailures: string[] = [];
    const originalConsoleError = console.error;
    console.error = (message?: unknown) => {
      observedFailures.push(String(message));
    };

    try {
      const response = await handleRequest(
        nativeRequest(),
        context.env,
        context.dependencies,
      );

      expect(response.status).toBe(200);
      expect(await responseBody(response)).toEqual({ ok: true });
      expect(context.sentEmails).toHaveLength(1);
      expect(fetchCalls).toBe(0);
      expect(observedFailures).toHaveLength(1);
      expect(observedFailures[0]).toContain('bindings_missing');
    } finally {
      console.error = originalConsoleError;
    }
  });

  test('rejects oversized and invalid native fields', async () => {
    const context = fixture();
    const oversized = await handleRequest(
      nativeRequest({ subject: 's', message: 'x'.repeat(30001) }),
      context.env,
      context.dependencies,
    );
    const invalid = await handleRequest(
      nativeRequest({ subject: 'line\nbreak', message: 'details' }),
      context.env,
      context.dependencies,
    );

    expect(oversized.status).toBe(400);
    expect(invalid.status).toBe(400);
    expect(context.sentEmails).toHaveLength(0);
  });

  test('fails closed on email binding errors without echoing request data', async () => {
    const context = fixture({
      emailError: new Error(SENSITIVE_MARKER),
    });

    const response = await handleRequest(
      nativeRequest({ subject: 's', message: SENSITIVE_MARKER }),
      context.env,
      context.dependencies,
    );

    expect(response.status).toBe(502);
    const text = await response.text();
    expect(text).toContain('delivery_unavailable');
    expect(text).not.toContain(SENSITIVE_MARKER);
    expect(context.sentEmails).toHaveLength(0);
  });

  test('fails closed when the email binding returns no message id', async () => {
    const context = fixture({ emailMessageId: '' });
    const response = await handleRequest(
      nativeRequest(),
      context.env,
      context.dependencies,
    );

    expect(response.status).toBe(502);
    expect(await responseBody(response)).toEqual({
      ok: false,
      code: 'delivery_unavailable',
    });
  });
});

test('the default fetch dependency is wrapped, not the bare global', () => {
  // A bare `{ fetch }` loses its `this`. Invoked as `dependencies.fetch(...)`
  // the Workers runtime throws "Illegal invocation", which the insert's guard
  // turns into a silent reason=request_failed while the caller still sees 200
  // — a failure mode no unit test reproduces, because bun's fetch tolerates
  // the detached call this pins against.
  expect(defaultDependencies.fetch).not.toBe(globalThis.fetch);
  expect(typeof defaultDependencies.fetch).toBe('function');
});

test('the Worker source has no privileged Supabase binding', () => {
  expect(readFileSync('./worker/index.ts', 'utf8')).not.toContain(
    ['SUPABASE', 'SERVICE_ROLE_KEY'].join('_'),
  );
});

test('quota and unreadable RPC bodies keep email success authoritative', async () => {
  const observedFailures: string[] = [];
  const originalConsoleError = console.error;
  console.error = (message?: unknown) => observedFailures.push(String(message));
  try {
    for (const body of [
      '"quota_exceeded"',
      'not json',
      '"' + 'x'.repeat(16 * 1024) + '"',
      '"recorded"',
    ]) {
      const before = observedFailures.length;
      const context = fixture({
        fetchOverride: (async () => new Response(body)) as typeof fetch,
      });
      const response = await handleRequest(
        nativeRequest(), context.env, context.dependencies,
      );
      expect(response.status).toBe(200);
      expect(await responseBody(response)).toEqual({ ok: true });
      expect(context.sentEmails).toHaveLength(1);
      expect(observedFailures.length - before).toBe(
        body === '"quota_exceeded"' ? 1 : 0,
      );
    }
    expect(observedFailures).toHaveLength(1);
    expect(observedFailures[0]).toContain('quota_exceeded');
  } finally {
    console.error = originalConsoleError;
  }
});


describe('support infrastructure diagnostics', () => {
  for (const channel of ['support', 'deletion'] as const) {
    for (const fault of ['http', 'throw', 'headers_timeout', 'body_timeout', 'malformed', 'configuration'] as const) {
      test(`${channel} distinguishes verification infrastructure ${fault} and redacts diagnostics`, async () => {
        const context = fixture();
        context.dependencies.turnstileTimeoutMilliseconds = 10;
        context.dependencies.fetch = (async () => {
          if (fault === 'throw') throw new TypeError(SENSITIVE_MARKER);
          if (fault === 'headers_timeout') return new Promise<Response>(() => {});
          if (fault === 'body_timeout') return new Response(new ReadableStream());
          if (fault === 'malformed') return Response.json({ unexpected: SENSITIVE_MARKER });
          return new Response(SENSITIVE_MARKER, { status: 503 });
        }) as typeof fetch;
        if (fault === 'configuration') context.env.TURNSTILE_SECRET_KEY = '';
        const events: string[] = [];
        const originalError = console.error, originalWarn = console.warn;
        console.error = console.warn = (event) => { events.push(String(event)); };
        try {
          const response = await handleRequest(channel === 'support' ? websiteRequest() : accountDeletionRequest(), context.env, context.dependencies);
          const timedOut = fault.endsWith('timeout');
          expect(response.status).toBe(timedOut ? 504 : 503);
          expect(await response.json()).toEqual({ ok: false, code: timedOut ? 'verification_timeout' : 'verification_unavailable' });
          expect(context.sentEmails).toHaveLength(0);
          expect(context.channelLimitKeys).toHaveLength(0);
          expect(events).toHaveLength(1);
          const event = JSON.parse(events[0]);
          expect(event.event).toBe(`support.verification.${timedOut ? 'timedOut' : 'failed'}`);
          expect(event.errorCode).toBe(timedOut ? 'verification_timeout' : 'verification_unavailable');
          expect(event.errorType).toBe(timedOut ? 'TimeoutError' : 'VerificationInfrastructureError');
          expect(event.reason).toBe(timedOut ? 'timed_out' : fault === 'configuration' ? 'configuration_missing' : fault === 'http' ? 'http_error' : fault === 'malformed' ? 'invalid_response' : 'request_failed');
          expect(typeof event.operationId).toBe('string');
          expect(typeof event.elapsedMs).toBe('number');
          expect(events.join('')).not.toContain(SENSITIVE_MARKER);
          expect(events.join('')).not.toContain('verified-token');
          expect(events.join('')).not.toContain(context.env.SUPABASE_ANON_KEY);
        } finally { console.error = originalError; console.warn = originalWarn; }
      });
    }
  }
  test('unexpected limiter failures emit a content-free diagnostic', async () => {
    for (const binding of ['SUPPORT_ORIGIN_LIMITER', 'SUPPORT_CHANNEL_LIMITER'] as const) {
      const context = fixture();
      context.env[binding].limit = async () => { throw new Error(SENSITIVE_MARKER); };
      const events: string[] = [], originalError = console.error;
      console.error = (event) => { events.push(String(event)); };
      try {
        const response = await handleRequest(nativeRequest(), context.env, context.dependencies);
        expect(response.status).toBe(500);
        expect(await response.json()).toEqual({ ok: false, code: 'internal_error' });
        expect(context.sentEmails).toHaveLength(0);
        expect(events).toHaveLength(1);
        const event = JSON.parse(events[0]);
        expect(event.event).toBe('support.request.failed');
        expect(event.errorCode).toBe('internal_error');
        expect(event.errorType).toBe('InfrastructureError');
        expect(event.reason).toBe(binding === 'SUPPORT_ORIGIN_LIMITER' ? 'origin_limiter' : 'channel_limiter');
        expect(typeof event.operationId).toBe('string');
        expect(typeof event.elapsedMs).toBe('number');
        expect(events.join('')).not.toContain(SENSITIVE_MARKER);
      } finally { console.error = originalError; }
    }
  });
});
