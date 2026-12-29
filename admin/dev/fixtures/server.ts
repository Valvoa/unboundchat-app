// SPDX-License-Identifier: MIT
import { createServer, type IncomingMessage, type ServerResponse } from 'node:http';
import { assertFixtureMode } from './gate';
import { resolveFixture, type FixtureRequest, type Scenario } from './payloads';

// A fake Supabase (auth + PostgREST) and Sentry API for local design work.
// The console's proxy, guards, routes and readers all run unmodified against
// it, so every fixture is validated by the real contracts.

export const FIXTURE_ADMIN_EMAIL = 'owner@unboundchat.app';
const ADMIN_ID = '0f0f0f0f-0000-4000-8000-00000000a0a0';

function base64url(value: string): string {
  return Buffer.from(value).toString('base64url');
}

const fixtureUser = {
  id: ADMIN_ID,
  aud: 'authenticated',
  role: 'authenticated',
  email: FIXTURE_ADMIN_EMAIL,
  app_metadata: { provider: 'email' },
  user_metadata: {},
  factors: [{ id: 'fixture-totp', factor_type: 'totp', status: 'verified' }],
  created_at: '2025-01-01T00:00:00Z',
};

// An aal2 session cookie for the fake project. The signature is not a real
// one: only the fake backend ever sees this token.
export function fixtureSessionCookie(supabaseUrl: string): { name: string; value: string } {
  const exp = Math.floor(Date.now() / 1000) + 30 * 86_400;
  const header = base64url(JSON.stringify({ alg: 'HS256', typ: 'JWT' }));
  const payload = base64url(JSON.stringify({
    sub: ADMIN_ID, email: FIXTURE_ADMIN_EMAIL, aud: 'authenticated', role: 'authenticated',
    aal: 'aal2', amr: [{ method: 'totp', timestamp: exp - 60 }], exp, session_id: 'fixture',
  }));
  const session = {
    access_token: `${header}.${payload}.${base64url('fixture-signature')}`,
    token_type: 'bearer',
    expires_in: 30 * 86_400,
    expires_at: exp,
    refresh_token: 'fixture-refresh',
    user: fixtureUser,
  };
  const ref = new URL(supabaseUrl).hostname.split('.')[0];
  return { name: `sb-${ref}-auth-token`, value: `base64-${base64url(JSON.stringify(session))}` };
}

async function readBody(request: IncomingMessage): Promise<Record<string, unknown>> {
  const chunks: Buffer[] = [];
  for await (const chunk of request) chunks.push(chunk as Buffer);
  if (chunks.length === 0) return {};
  try {
    const parsed = JSON.parse(Buffer.concat(chunks).toString('utf8')) as unknown;
    return parsed && typeof parsed === 'object' ? (parsed as Record<string, unknown>) : {};
  } catch {
    return {};
  }
}

function send(response: ServerResponse, status: number, body: unknown, headers: Record<string, string> = {}) {
  response.writeHead(status, { 'content-type': 'application/json', ...headers });
  response.end(body === undefined ? '' : JSON.stringify(body));
}

export interface FixtureServerOptions {
  port: number;
  appOrigin: string;
  supabaseUrl: string;
}

export function startFixtureServer(options: FixtureServerOptions) {
  assertFixtureMode(process.env);
  let scenario: Scenario = 'default';
  let delayMs = 0;

  const server = createServer(async (request, response) => {
    const url = new URL(request.url ?? '/', `http://127.0.0.1:${options.port}`);
    const path = url.pathname;

    if (path === '/__fixtures/signin') {
      const cookie = fixtureSessionCookie(options.supabaseUrl);
      response.writeHead(302, {
        'set-cookie': `${cookie.name}=${cookie.value}; Path=/; SameSite=Lax`,
        location: `${options.appOrigin}${url.searchParams.get('next') ?? '/dashboard'}`,
      });
      response.end();
      return;
    }
    if (path === '/__fixtures/scenario') {
      const name = url.searchParams.get('name');
      if (name === 'default' || name === 'empty' || name === 'error' || name === 'slow') scenario = name;
      delayMs = Number(url.searchParams.get('delay') ?? (scenario === 'slow' ? 60_000 : 0)) || 0;
      send(response, 200, { scenario, delayMs });
      return;
    }

    if (path === '/auth/v1/user') {
      send(response, 200, fixtureUser);
      return;
    }
    if (path.startsWith('/auth/v1/')) {
      send(response, 204, undefined);
      return;
    }

    let fixture: FixtureRequest | null = null;
    const sentry = path.match(/^\/sentry\/api\/0\/projects\/[^/]+\/[^/]+\/(issues|stats)\/$/);
    if (sentry) {
      fixture = { kind: sentry[1] === 'issues' ? 'sentry-issues' : 'sentry-stats', name: sentry[1], args: {}, query: url.searchParams };
    } else if (path.startsWith('/rest/v1/rpc/')) {
      fixture = { kind: 'rpc', name: path.slice('/rest/v1/rpc/'.length), args: await readBody(request), query: url.searchParams };
    } else if (path.startsWith('/rest/v1/')) {
      fixture = { kind: 'table', name: path.slice('/rest/v1/'.length), args: {}, query: url.searchParams };
    }
    if (!fixture) {
      send(response, 404, { message: 'not a fixture route' });
      return;
    }

    if (delayMs > 0) await new Promise((resolve) => setTimeout(resolve, delayMs));
    // Auth and Sentry-less scenarios stay realistic: only data calls fail/empty.
    const result = resolveFixture(fixture, scenario);
    const headers: Record<string, string> = {};
    if (result.total !== undefined && /count=exact/.test(String(request.headers.prefer ?? ''))) {
      const offset = Number(url.searchParams.get('offset') ?? 0);
      const shown = Array.isArray(result.body) ? result.body.length : 0;
      headers['content-range'] = shown > 0 ? `${offset}-${offset + shown - 1}/${result.total}` : `*/${result.total}`;
    }
    if (result.hits !== undefined) headers['x-hits'] = String(result.hits);
    send(response, result.status, result.body, headers);
  });

  server.listen(options.port, '127.0.0.1');
  return server;
}
