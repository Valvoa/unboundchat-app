// SPDX-License-Identifier: MIT
// Text imports are bundled by Wrangler; deployed docs never depend on R2 uploads.
import installDoc from '../../connector/docs/install.md' with { type: 'text' };
import e2eDoc from '../../connector/docs/e2e.md' with { type: 'text' };
import signingDoc from '../../connector/packaging/SIGNING.md' with { type: 'text' };

const DOCS = new Map([
  ['/connector/docs/install.md', installDoc],
  ['/connector/docs/e2e.md', e2eDoc],
  ['/connector/docs/SIGNING.md', signingDoc],
]);

// Keep this structural boundary small so route tests can supply streamed objects.
export interface ConnectorReleaseBucket {
  get(key: string): Promise<{ body: ReadableStream<Uint8Array>; size: number; httpEtag: string } | null>;
  head(key: string): Promise<{ size: number; httpEtag: string } | null>;
}

const TYPES = new Map([
  ['unbound-connector-linux-x64', 'application/octet-stream'],
  ['unbound-connector-linux-arm64', 'application/octet-stream'],
  ['SHA256SUMS', 'text/plain'],
  ['SHA256SUMS.sig', 'application/octet-stream'],
  ['manifest.json', 'application/json'],
  ['manifest.json.sig', 'application/octet-stream'],
]);
const VERSIONED = /^\/connector\/(v(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*))\/([^/]+)$/;

export async function connectorReleaseResponse(
  request: Request,
  bucket: ConnectorReleaseBucket,
): Promise<Response> {
  const started = Date.now();
  const head = request.method === 'HEAD';
  const outcome = (status: number, code: string, response: Response): Response => {
    // Codes/counts only: no query, URL, IP, object key or request body.
    console.log(JSON.stringify({
      event: `connector.release.${status < 400 ? 'ok' : status === 404 || status === 405 ? 'blocked' : 'failed'}`,
      errorCode: code, ...(status >= 400 ? { errorType: status === 404 ? 'NotFound' : 'MethodNotAllowed' } : {}),
      status, head, durationMs: Date.now() - started,
    }));
    return response;
  };
  const absent = () => outcome(404, 'release_not_found', new Response(null, {
    status: 404, headers: { 'Cache-Control': 'no-cache' },
  }));
  console.log(JSON.stringify({ event: 'connector.release.started', head }));
  const path = new URL(request.url).pathname;
  const doc = DOCS.get(path);
  if (doc !== undefined) {
    if (request.method !== 'GET' && !head) {
      return outcome(405, 'method_not_allowed', new Response(null, {
        status: 405, headers: { Allow: 'GET, HEAD', 'Cache-Control': 'no-cache' },
      }));
    }
    const body = doc;
    return outcome(200, 'docs_served', new Response(head ? null : body, {
      headers: {
        'Content-Type': 'text/markdown; charset=utf-8',
        'Content-Length': String(new TextEncoder().encode(body).length),
        'Cache-Control': 'no-cache',
      },
    }));
  }
  let key: string;
  let type: string | undefined;
  let mutable = false;
  if (path === '/connector/install.sh' || path === '/connector/latest.json' || path === '/connector/latest.json.sig') {
    key = path.slice('/connector/'.length);
    type = key === 'install.sh' ? 'text/x-shellscript'
      : key === 'latest.json' ? 'application/json' : 'application/octet-stream';
    mutable = true;
  } else {
    // Do not decode percent escapes or normalize object paths into allowed names.
    const match = VERSIONED.exec(path);
    if (!match) return absent();
    type = TYPES.get(match[2]);
    if (!type) return absent();
    key = `${match[1]}/${match[2]}`;
  }
  if (request.method !== 'GET' && !head) {
    return outcome(405, 'method_not_allowed', new Response(null, {
      status: 405, headers: { Allow: 'GET, HEAD', 'Cache-Control': 'no-cache' },
    }));
  }
  try {
    const metadata = head ? await bucket.head(key) : null;
    const download = head ? null : await bucket.get(key);
    const object = metadata ?? download;
    if (object === null) return absent();
    const headers = {
      'Content-Type': type,
      'Content-Length': String(object.size),
      ETag: object.httpEtag,
      'Cache-Control': mutable ? 'no-cache' : 'public, max-age=31536000, immutable',
    };
    return outcome(200, 'release_served', new Response(
      download?.body ?? null,
      { headers },
    ));
  } catch (error) {
    console.error(JSON.stringify({
      event: 'connector.release.failed', errorCode: 'release_storage_unavailable',
      errorType: error instanceof Error ? error.name : 'UnknownError',
      durationMs: Date.now() - started,
    }));
    return new Response(null, { status: 503, headers: { 'Cache-Control': 'no-cache' } });
  }
}
