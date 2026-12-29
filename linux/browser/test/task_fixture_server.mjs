import { createHash } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { createServer } from 'node:http';

const root = new URL('../../../test/fixtures/browser/tasks/', import.meta.url);
export const taskNames = Object.freeze([
  'wiki-search', 'autocomplete', 'cookie-overlay', 'date-picker',
  'form-controls', 'controlled-inputs', 'shadow-slots', 'same-origin-frame',
  'cross-origin-frame', 'inner-scroll', 'infinite-scroll', 'pagination',
  'large-content', 'dialogs', 'upload', 'new-tab', 'redirect-chain',
  'uncertain-submit', 'tamper',
]);

// Loopback admission is injected only by tests. No production DNS policy changes.
export async function startTaskFixtureServer() {
  const sources = new Map(await Promise.all(taskNames.map(async name =>
    [name, await readFile(new URL(`${name}.html`, root), 'utf8')])));
  const requests = [];
  const servers = [];
  let foreignOrigin;
  const handler = async (request, response) => {
    try {
      const url = new URL(request.url, 'http://fixture.invalid');
      const chunks = [];
      let bytes = 0;
      for await (const chunk of request) {
        bytes += chunk.length;
        if (bytes > 64 * 1024) {
          response.writeHead(413).end();
          return;
        }
        chunks.push(chunk);
      }
      const body = Buffer.concat(chunks);
      requests.push({ path: url.pathname, query: url.search, method: request.method,
        bytes, digest: createHash('sha256').update(body).digest('hex'),
        body: body.toString('utf8') });
      response.setHeader('Cache-Control', 'no-store');
      if (url.pathname === '/redirect/one' || url.pathname === '/redirect/two') {
        response.writeHead(302, { Location: url.pathname.endsWith('one') ?
          '/redirect/two' : '/redirect-chain.html' }).end();
      } else if (url.pathname === '/api/uncertain') {
        // The server got the effect. Withholding the receipt makes it unknown
        // to the caller. close() retires this exact socket after the assertion.
      } else if (url.pathname === '/api/upload') {
        response.writeHead(200, { 'Content-Type': 'text/plain' }).end('saved');
      } else {
        const name = /^\/([a-z-]+)\.html$/.exec(url.pathname)?.[1];
        if (!sources.has(name)) {
          response.writeHead(404).end('missing fixture');
          return;
        }
        response.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
        response.end(sources.get(name).replaceAll('__FOREIGN_ORIGIN__', foreignOrigin));
      }
    } catch (error) {
      response.destroy(error);
    }
  };
  async function listen() {
    const server = createServer(handler);
    servers.push(server);
    await new Promise((resolve, reject) => {
      server.once('error', reject);
      server.listen(0, '127.0.0.1', resolve);
    });
    return `http://127.0.0.1:${server.address().port}`;
  }
  try {
    foreignOrigin = await listen();
    const origin = await listen();
    return { origin, foreignOrigin, requests,
      url: name => `${origin}/${name}.html`,
      count: (path, method) => requests.filter(item => item.path === path &&
        (!method || item.method === method)).length,
      close: () => Promise.all(servers.map(server => new Promise(resolve => {
        server.close(resolve);
        server.closeAllConnections();
      }))),
    };
  } catch (error) {
    for (const server of servers) server.close();
    throw error;
  }
}
