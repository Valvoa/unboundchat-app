// SPDX-License-Identifier: MIT
// Local qualification adapter. All mailbox decisions remain in production code.
import { Database } from 'bun:sqlite';
import { LocalMailbox } from '../../../../connector/src/e2e/mailbox.ts';
import { startLocalMailbox } from '../../../../connector/src/e2e/local-server.ts';
import { canonical, parseCanonical } from '../../../../connector/src/e2e/crypto.ts';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { join } from 'node:path';

const root = mkdtempSync(join(import.meta.dir, '.scratch-'));
const key = join(root, 'tls.key'), cert = join(root, 'tls.crt');
const tlsResult = Bun.spawnSync(['openssl', 'req', '-new', '-x509', '-newkey', 'rsa:2048', '-nodes', '-config', '/dev/null', '-keyout', key, '-out', cert, '-days', '1', '-subj', '/CN=127.0.0.1', '-addext', 'subjectAltName=IP:127.0.0.1'], { stdout: 'ignore', stderr: 'ignore' });
if (tlsResult.exitCode !== 0) throw Error('fixture_tls_failed');
const tls = { key: readFileSync(key, 'utf8'), cert: readFileSync(cert, 'utf8') };
const worlds = new Map();
function channel(socket) {
  const frames = [], waiters = [];
  let resolveClosed;
  const closed = new Promise(resolve => { resolveClosed = resolve; });
  socket.onclose = () => resolveClosed();
  socket.onmessage = event => {
    const frame = JSON.parse(String(event.data)), waiter = waiters.shift();
    if (waiter) waiter(frame); else frames.push(frame);
  };
  return { socket, async close() {
    if (socket.readyState === WebSocket.CLOSED) return;
    socket.close(1000, 'fixture_done');
    await closed;
  }, next() {
    if (frames.length) return Promise.resolve(frames.shift());
    return new Promise((resolve, reject) => {
      const done = frame => { clearTimeout(timer); resolve(frame); };
      const timer = setTimeout(() => { waiters.splice(waiters.indexOf(done), 1); reject(Error('transport_timeout_unknown')); }, 3000);
      waiters.push(done);
    });
  } };
}
const bridge = Bun.serve({ hostname: '127.0.0.1', port: 0, maxRequestBodySize: 2 * 1024 * 1024,
  async fetch(request) {
    try {
      const url = new URL(request.url);
      if (url.pathname === '/health') return Response.json({ fixture: 'mailbox-hardening-v1' });
      const input = await request.json();
      if (url.pathname === '/create') {
        if (!/^gw-[A-Za-z0-9_-]{1,80}$/.test(input.binding) || worlds.has(input.binding)) throw Error('fixture_binding_invalid');
        const db = new Database(join(root, `${input.binding}.sqlite`));
        let clock = input.now;
        const options = { mailbox: new LocalMailbox(db, 'https://127.0.0.1', () => clock, input.quota), port: 0, tls,
          route: request => JSON.parse(Buffer.from(request.headers.get('unbound-route'), 'base64url').toString()) };
        const server = startLocalMailbox(options), origin = `https://127.0.0.1:${server.port}`;
        options.mailbox = new LocalMailbox(db, origin, () => clock, input.quota);
        options.mailbox.provision(input.provision);
        worlds.set(input.binding, { db, options, server, origin, sockets: new Map(), advance: ms => { clock += ms; }, now: () => clock });
        return Response.json({ origin });
      }
      const world = worlds.get(input.binding);
      if (!world) throw Error('fixture_world_missing');
      if (world.retired) throw Error('fixture_world_retired');
      const { db, options, origin, sockets } = world;
      if (url.pathname === '/probe') {
        const response = await fetch(origin + '/e2e/v1', { tls: { ca: tls.cert }, headers: { 'unbound-route': Buffer.from(canonical({ binding: input.binding, endpoint: input.endpoint })).toString('base64url') } });
        return Response.json({ status: response.status });
      }
      if (url.pathname === '/open') {
        const socket = new WebSocket(origin.replace('https:', 'wss:') + '/e2e/v1', { tls: { ca: tls.cert }, headers: { 'unbound-route': Buffer.from(canonical({ binding: input.binding, endpoint: input.endpoint })).toString('base64url') } });
        const peer = channel(socket), id = crypto.randomUUID(); sockets.set(id, peer);
        return Response.json({ id, challenge: await peer.next() });
      }
      if (url.pathname === '/exchange') {
        const peer = sockets.get(input.id);
        peer.socket.send(input.wire);
        if (input.fence) peer.socket.send(canonical({ type: 'lists', after_epoch: 0, limit: 1 }));
        const frame = await peer.next();
        if (input.fence && frame.type !== 'list_batch' && frame.type !== 'error') throw Error('fixture_fence_failed');
        return Response.json(input.fence && frame.type === 'list_batch' ? null : frame);
      }
      if (url.pathname === '/advance') { world.advance(input.ms); options.mailbox.sweep(); return Response.json({ now: world.now() }); }
      if (url.pathname === '/snapshot') {
        const rows = [];
        for (const table of ['mb_lists', 'mb_provisional', 'mb_envelopes', 'mb_erased', 'mb_blobs', 'mb_chunks', 'mb_recovery']) {
          rows.push({ table, rows: db.query(`SELECT * FROM ${table}`).all().map(row => Object.fromEntries(Object.entries(row).map(([k, v]) => [k, v instanceof Uint8Array ? Buffer.from(v).toString('utf8') : v]))) });
        }
        const usage = db.query('SELECT COALESCE(SUM(length(wire)),0) AS bytes,COUNT(*) AS envelopes FROM mb_envelopes').get();
        usage.reserved = db.query('SELECT reservation FROM mb_blobs').all().reduce((total, row) => total + parseCanonical(row.reservation).chunks * 65552, 0);
        usage.files = db.query('SELECT COUNT(*) AS n FROM mb_blobs').get().n;
        return Response.json({ rows, usage, raw: readFileSync(db.filename).toString('latin1'), logs: [], wakes: [] });
      }
      if (url.pathname === '/blob') {
        const response = await fetch(origin + input.path, { method: input.method, headers: input.headers, ...(input.bytes ? { body: Uint8Array.from(input.bytes) } : {}), tls: { ca: tls.cert } });
        return Response.json({ status: response.status, bytes: Array.from(new Uint8Array(await response.arrayBuffer())) });
      }
      if (url.pathname === '/restart') {
        await Promise.all([...sockets.values()].map(peer => peer.close()));
        sockets.clear(); await world.server.stop(true);
        db.close();
        const reopened = new Database(join(root, `${input.binding}.sqlite`));
        world.db = reopened;
        options.mailbox = new LocalMailbox(reopened, origin, world.now, input.quota);
        options.port = Number(new URL(origin).port);
        world.server = startLocalMailbox(options);
        return Response.json({ restarted: true });
      }
      if (url.pathname === '/close') {
        await Promise.all([...sockets.values()].map(peer => peer.close()));
        // Keep retired listeners owned by this sidecar until its process exits.
        // Bun 1.3.14 can leave stop(true)'s promise pending after a server-close
        // error frame; process teardown below also closes those native handles.
        world.retired = true;
        return Response.json({ closed: true });
      }
      throw Error('fixture_route_missing');
    } catch (error) {
      // Never echo a request or a library exception's message.
      return Response.json({ code: error instanceof Error && error.message === 'transport_timeout_unknown' ? 'transport_timeout_unknown' : 'fixture_operation_failed' }, { status: 500 });
    }
  }
});
function close() {
  bridge.stop(true);
  for (const world of worlds.values()) {
    for (const peer of world.sockets.values()) peer.socket.terminate();
    world.server.stop(true);
    world.db.close();
  }
  rmSync(root, { recursive: true, force: true });
  // The fixture process owns every native listener and socket in this file.
  process.exit(0);
}
process.on('SIGTERM', close); process.on('SIGINT', close);
console.log(`MAILBOX_SQLITE_FIXTURE READY http://127.0.0.1:${bridge.port}`);
