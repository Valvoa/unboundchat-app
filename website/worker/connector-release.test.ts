// SPDX-License-Identifier: MIT
import { describe, expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';

import { connectorReleaseResponse, type ConnectorReleaseBucket } from './connector-releases';

const SIGNATURE_PATH = '/connector/latest.json.sig';
const SIGNATURE = new Uint8Array([0, 128, 255, 10]);
const ETAG = '"signature-etag"';

function fixture(missing = false) {
  const gets: string[] = [];
  const heads: string[] = [];
  const metadata = { size: SIGNATURE.byteLength, httpEtag: ETAG };
  const bucket: ConnectorReleaseBucket = {
    async get(key) {
      gets.push(key);
      return missing ? null : {
        ...metadata,
        body: new ReadableStream<Uint8Array>({
          start(controller) {
            controller.enqueue(SIGNATURE);
            controller.close();
          },
        }),
      };
    },
    async head(key) {
      heads.push(key);
      return missing ? null : metadata;
    },
  };
  return { bucket, gets, heads };
}

async function request(path: string, method: string, bucket: ConnectorReleaseBucket) {
  const events: Record<string, unknown>[] = [];
  const originalLog = console.log;
  console.log = (message: string) => events.push(JSON.parse(message));
  try {
    const response = await connectorReleaseResponse(
      new Request(`https://unboundchat.net${path}`, { method }), bucket,
    );
    return { response, events };
  } finally {
    console.log = originalLog;
  }
}

describe('connector latest pointer signature', () => {
  for (const method of ['GET', 'HEAD']) {
    test(`${method} serves the mutable signature with binary metadata`, async () => {
      const context = fixture();
      const { response, events } = await request(SIGNATURE_PATH, method, context.bucket);
      expect(response.status).toBe(200);
      expect(response.headers.get('Content-Type')).toBe('application/octet-stream');
      expect(response.headers.get('Cache-Control')).toBe('no-cache');
      expect(response.headers.get('Content-Length')).toBe(String(SIGNATURE.byteLength));
      expect(response.headers.get('ETag')).toBe(ETAG);
      expect(context.gets).toEqual(method === 'GET' ? ['latest.json.sig'] : []);
      expect(context.heads).toEqual(method === 'HEAD' ? ['latest.json.sig'] : []);
      if (method === 'HEAD') {
        expect(response.body).toBeNull();
      } else {
        expect(new Uint8Array(await response.arrayBuffer())).toEqual(SIGNATURE);
      }
      expect(events).toHaveLength(2);
      expect(events[0]).toEqual({ event: 'connector.release.started', head: method === 'HEAD' });
      expect(events[1].event).toBe('connector.release.ok');
      expect(events[1].errorCode).toBe('release_served');
      expect(events[1].status).toBe(200);
    });

    test(`${method} reports an absent signature without caching`, async () => {
      const context = fixture(true);
      const { response, events } = await request(SIGNATURE_PATH, method, context.bucket);
      expect(response.status).toBe(404);
      expect(response.headers.get('Cache-Control')).toBe('no-cache');
      expect(response.body).toBeNull();
      expect(context.gets).toEqual(method === 'GET' ? ['latest.json.sig'] : []);
      expect(context.heads).toEqual(method === 'HEAD' ? ['latest.json.sig'] : []);
      expect(events[1].event).toBe('connector.release.blocked');
      expect(events[1].errorCode).toBe('release_not_found');
      expect(events[1].errorType).toBe('NotFound');
      expect(events[1].status).toBe(404);
    });
  }

  test('POST is refused before bucket access', async () => {
    const context = fixture();
    const { response, events } = await request(SIGNATURE_PATH, 'POST', context.bucket);
    expect(response.status).toBe(405);
    expect(response.headers.get('Allow')).toBe('GET, HEAD');
    expect(response.headers.get('Cache-Control')).toBe('no-cache');
    expect(context.gets).toEqual([]);
    expect(context.heads).toEqual([]);
    expect(events[1].event).toBe('connector.release.blocked');
    expect(events[1].errorCode).toBe('method_not_allowed');
    expect(events[1].errorType).toBe('MethodNotAllowed');
    expect(events[1].status).toBe(405);
  });

  test('keeps escaped paths and other unlisted objects unreachable', async () => {
    const context = fixture();
    for (const path of [
      '/connector/latest%2ejson.sig',
      '/connector/%6catest.json.sig',
      '/connector/latest.json%2esig',
      '/connector/latest.json.sig/',
      '/connector/latest.json.sig/extra',
      '/connector/latest.json.sig.bak',
      '/connector/manifest.json.sig',
      '/connector/v1.2.3/latest.json.sig',
      '/connector/v1.2.3%2flatest.json.sig',
    ]) {
      const { response } = await request(path, 'GET', context.bucket);
      expect(response.status).toBe(404);
    }
    expect(context.gets).toEqual([]);
    expect(context.heads).toEqual([]);
  });

  test('preserves pointer JSON and immutable manifest signature behavior', async () => {
    const context = fixture();
    const { response: pointer } = await request('/connector/latest.json', 'GET', context.bucket);
    expect(pointer.headers.get('Content-Type')).toBe('application/json');
    expect(pointer.headers.get('Cache-Control')).toBe('no-cache');
    const { response: manifest } = await request('/connector/v1.2.3/manifest.json.sig', 'GET', context.bucket);
    expect(manifest.status).toBe(200);
    expect(manifest.headers.get('Content-Type')).toBe('application/octet-stream');
    expect(manifest.headers.get('Cache-Control')).toBe('public, max-age=31536000, immutable');
    expect(context.gets).toEqual(['latest.json', 'v1.2.3/manifest.json.sig']);
  });
});

describe('connector signing documentation', () => {
  test('serves the canonical release guide including its residual risk', async () => {
    const canonical = readFileSync(new URL('../../connector/packaging/SIGNING.md', import.meta.url), 'utf8');
    const context = fixture();
    const { response } = await request('/connector/docs/SIGNING.md', 'GET', context.bucket);
    expect(response.status).toBe(200);
    expect(response.headers.get('Content-Type')).toBe('text/markdown; charset=utf-8');
    expect(response.headers.get('Cache-Control')).toBe('no-cache');
    expect(response.headers.get('Content-Length')).toBe(String(new TextEncoder().encode(canonical).length));
    const body = await response.text();
    expect(body).toBe(canonical);
    expect(body).toContain('## First release');
    expect(body).toContain('## Release authentication and freshness');
    expect(body).toContain('Residual risk: without expiry or an independent trusted freshness source');
    const { response: head } = await request('/connector/docs/SIGNING.md', 'HEAD', context.bucket);
    expect(head.status).toBe(200);
    expect(head.body).toBeNull();
    expect(head.headers.get('Content-Length')).toBe(response.headers.get('Content-Length'));
    expect(context.gets).toEqual([]);
    expect(context.heads).toEqual([]);
  });
});
