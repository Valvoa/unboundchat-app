// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { handleRequest, type Env } from '../worker/index';

function fixture(missing = false) {
  const calls: string[] = [];
  const object = { size: 7, httpEtag: '"fixture"' };
  const env: Env = {
    ASSETS: { fetch: async () => new Response('asset', { status: 404 }) },
    CONNECTOR_RELEASES: {
      get: async (key) => { calls.push(`get:${key}`); return missing ? null : { ...object, body: new Response('fixture').body! }; },
      head: async (key) => { calls.push(`head:${key}`); return missing ? null : object; },
    },
    SUPPORT_ORIGIN_LIMITER: { limit: async () => ({ success: true }) },
    SUPPORT_CHANNEL_LIMITER: { limit: async () => ({ success: true }) },
    SUPPORT_EMAIL: { send: async () => ({ messageId: 'unused' }) },
    SUPABASE_URL: '', SUPABASE_ANON_KEY: '', TURNSTILE_SECRET_KEY: '',
  };
  const request = (path: string, method = 'GET') => handleRequest(new Request(`https://unboundchat.net${path}`, { method }), env);
  return { calls, request, env };
}

for (const [file, type] of [
  ['unbound-connector-linux-x64', 'application/octet-stream'],
  ['unbound-connector-linux-arm64', 'application/octet-stream'],
  ['SHA256SUMS', 'text/plain'], ['SHA256SUMS.sig', 'application/octet-stream'],
  ['manifest.json', 'application/json'], ['manifest.json.sig', 'application/octet-stream'],
]) {
  test(`streams allowed file ${file}`, async () => {
    const f = fixture();
    const response = await f.request(`/connector/v0.1.0/${file}`);
    expect(response.status).toBe(200);
    expect(await response.text()).toBe('fixture');
    expect(response.headers.get('content-type')).toBe(type);
    expect(response.headers.get('cache-control')).toBe('public, max-age=31536000, immutable');
    expect(f.calls).toEqual([`get:v0.1.0/${file}`]);
  });
}
for (const file of ['install.sh', 'latest.json']) {
  test(`${file} is revalidated; HEAD uses metadata only`, async () => {
    const f = fixture();
    const get = await f.request(`/connector/${file}`);
    const head = await f.request(`/connector/${file}`, 'HEAD');
    expect(get.status).toBe(200); expect(head.status).toBe(200);
    expect(head.headers.get('cache-control')).toBe('no-cache');
    expect(head.headers.get('content-length')).toBe('7');
    expect(head.headers.get('content-type')).toBe(file === 'install.sh' ? 'text/x-shellscript' : 'application/json');
    expect(await head.text()).toBe('');
    expect(f.calls).toEqual([`get:${file}`, `head:${file}`]);
  });
}
for (const path of [
  '/connector/v0.1.0/install.sh', '/connector/private.pem',
  '/connector/v0.1.0/bad', '/connector/v01.1.0/SHA256SUMS',
  '/connector/v0.1.0/SHA256SUMS/extra', '/connector/v0.1.0/%2e%2e%2fprivate.pem',
  '/connector/v0.1.0/%252e%252e%252fprivate.pem', '/connector/v0.1.0/%00',
  '/connector/v0.1.0/..%5cprivate.pem', '/connector/v0.1.0/%6danifest.json',
  '/connector/v0.1.0/../private.pem',
]) {
  test(`refuses ${path} without bucket lookup`, async () => {
    const f = fixture(); expect((await f.request(path)).status).toBe(404);
    expect(f.calls).toEqual([]);
  });
}
test('missing GET and HEAD objects are 404; other methods are 405', async () => {
  const f = fixture(true);
  for (const method of ['GET', 'HEAD']) {
    const response = await f.request('/connector/v0.1.0/manifest.json', method);
    expect(response.status).toBe(404); expect(response.headers.get('cache-control')).toBe('no-cache');
    if (method === 'HEAD') expect(await response.text()).toBe('');
  }
  expect((await f.request('/connector/install.sh', 'POST')).status).toBe(405);
});

test('versioned HEAD gets only metadata', async () => {
  const f = fixture();
  const response = await f.request('/connector/v0.1.0/manifest.json', 'HEAD');
  expect(response.status).toBe(200);
  expect(response.headers.get('cache-control')).toBe('public, max-age=31536000, immutable');
  expect(await response.text()).toBe('');
  expect(f.calls).toEqual(['head:v0.1.0/manifest.json']);
});

test('not-found, method and storage errors have safe log codes', async () => {
  const logs: string[] = [], errors: string[] = [];
  const originalLog = console.log, originalError = console.error;
  console.log = (message?: unknown) => { logs.push(String(message)); };
  console.error = (message?: unknown) => { errors.push(String(message)); };
  try {
    const f = fixture(true);
    await f.request('/connector/private.pem');
    await f.request('/connector/manifest.json');
    await f.request('/connector/install.sh');
    await f.request('/connector/install.sh', 'POST');
    const events = logs.map(line => JSON.parse(line));
    expect(events.some(event => event.errorCode === 'release_not_found' && event.errorType === 'NotFound')).toBe(true);
    expect(events.some(event => event.errorCode === 'method_not_allowed' && event.errorType === 'MethodNotAllowed')).toBe(true);
    for (const method of ['GET', 'HEAD']) {
      f.env.CONNECTOR_RELEASES.get = f.env.CONNECTOR_RELEASES.head = async () => { throw new Error('private marker'); };
      const response = await f.request('/connector/install.sh', method);
      expect(response.status).toBe(503);
      expect(response.headers.get('cache-control')).toBe('no-cache');
      expect(await response.text()).toBe('');
    }
    expect(errors).toHaveLength(2);
    const failure = JSON.parse(errors[0]);
    expect(failure.event).toBe('connector.release.failed');
    expect(failure.errorType).toBe('Error');
    expect(failure.errorCode).toBe('release_storage_unavailable');
    expect(JSON.stringify([...logs, ...errors])).not.toContain('private marker');
  } finally { console.log = originalLog; console.error = originalError; }
});


test('connector landing serves the exported guide through ASSETS without R2', async () => {
  const f = fixture(true);
  const assetRequests: string[] = [];
  f.env.ASSETS.fetch = async (request: Request) => {
    const path = new URL(request.url).pathname;
    assetRequests.push(path);
    // The configured default auto-trailing-slash resolver redirects explicit
    // index.html requests. Model it so the landing route cannot loop.
    if (path === '/connector/index.html') {
      return new Response(null, { status: 307, headers: { Location: '/connector/' } });
    }
    return new Response('<h1>Chat with your own Hermes.</h1>', { headers: { 'Cache-Control': 'public, max-age=3600' } });
  };
  for (const path of ['/connector', '/connector/']) {
    for (const method of ['GET', 'HEAD']) {
      const response = await f.request(path, method);
      expect(response.status).toBe(200);
      expect(response.headers.get('content-type')).toContain('text/html');
      expect(response.headers.get('cache-control')).toBe('no-cache');
      expect(response.headers.get('refresh')).toBeNull();
      expect(await response.text()).toBe(method === 'HEAD' ? '' : '<h1>Chat with your own Hermes.</h1>');
    }
    expect((await f.request(path, 'POST')).status).toBe(405);
  }
  expect(assetRequests).toEqual(Array(4).fill('/connector/'));
  expect(f.calls).toEqual([]);
});

test('bundled connector docs match repository source and support HEAD', async () => {
  const f = fixture(true);
  for (const name of ['install', 'e2e']) {
    const response = await f.request(`/connector/docs/${name}.md`);
    expect(response.status).toBe(200);
    expect(response.headers.get('content-type')).toContain('text/markdown');
    const { readFile } = await import('node:fs/promises');
    expect(await response.text()).toBe(await readFile(
      new URL(`../../connector/docs/${name}.md`, import.meta.url), 'utf8',
    ));
    const head = await f.request(`/connector/docs/${name}.md`, 'HEAD');
    expect(head.status).toBe(200);
    expect(await head.text()).toBe('');
    expect((await f.request(`/connector/docs/${name}.md`, 'POST')).status).toBe(405);
  }
  expect((await f.request('/connector/docs/private.md')).status).toBe(404);
  expect(f.calls).toEqual([]);
});
