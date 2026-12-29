// SPDX-License-Identifier: MIT
import type { ServerWebSocket } from 'bun';
import { createHash } from 'node:crypto';
import { cat, utf8 } from '../../src/e2e/crypto';
export const clientHandshake = cat(utf8('RFB 003.008\n'), Uint8Array.of(1, 1));
const init = new Uint8Array(24); const initView = new DataView(init.buffer);
initView.setUint16(0, 800); initView.setUint16(2, 600); init[4] = 32; init[5] = 24; init[7] = 1;
export const serverHandshake = cat(utf8('RFB 003.008\n'), Uint8Array.of(1, 1), new Uint8Array(4), init);
type State = { kind: 'rpc' | 'rfb'; connection: number; viewer: string };
export function fakeStock() {
  let next = 0, sequence = 0;
  const minted = new Map<number, Set<string>>(), tickets = new Map<string, string>();
  const calls: { connection: number; method: string; params: any }[] = [];
  const input: Uint8Array[] = [], closes: number[] = [], sockets = new Set<ServerWebSocket<State>>();
  let lease = { holder: 'agent', viewer_hash: null as string | null, epoch: 0 };
  let denyAcquire = false;
  const hash = (viewer: string) => createHash('sha256').update(viewer).digest('hex').slice(0, 12);
  const server = Bun.serve<State>({ hostname: '127.0.0.1', port: 0,
    fetch(request, server) {
      const url = new URL(request.url);
      if (url.pathname === '/api/ws' && url.searchParams.get('token') === 'public-test-token') {
        const connection = ++next; minted.set(connection, new Set());
        if (server.upgrade(request, { data: { kind: 'rpc', connection, viewer: '' } })) return;
      }
      if (url.pathname === '/api/display/ws') {
        const ticket = url.searchParams.get('display_ticket') ?? '', viewer = tickets.get(ticket);
        tickets.delete(ticket);
        if (viewer && server.upgrade(request, { data: { kind: 'rfb', connection: 0, viewer } })) return;
      }
      return new Response(null, { status: 403 });
    },
    websocket: {
      open(ws) { sockets.add(ws); if (ws.data.kind === 'rfb') ws.send(serverHandshake); },
      message(ws, raw) {
        if (ws.data.kind === 'rfb') { input.push(new Uint8Array(raw as Buffer)); return; }
        const request = JSON.parse(String(raw)), params = request.params;
        calls.push({ connection: ws.data.connection, method: request.method, params });
        let result: any;
        if (params.profile !== 'fixture') { ws.send(JSON.stringify({ id: request.id, error: { code: 1 } })); return; }
        const mine = minted.get(ws.data.connection)!;
        if (request.method === 'display.observe') {
          const viewer = mine.has(params.viewer_id) ? params.viewer_id : `test-viewer-${++sequence}`;
          mine.add(viewer); const ticket = `single-use-${sequence}-${calls.length}`; tickets.set(ticket, viewer);
          result = { ticket, path: '/api/display/ws', viewer_id: viewer, lease };
        } else if (!mine.has(params.viewer_id)) { ws.send(JSON.stringify({ id: request.id, error: { code: 5300 } })); return; }
        else if (request.method === 'display.lease.acquire') {
          if (!denyAcquire) lease = { holder: 'human', viewer_hash: hash(params.viewer_id), epoch: lease.epoch + 1 };
          result = { lease };
        } else if (request.method === 'display.lease.release') {
          if (lease.viewer_hash === hash(params.viewer_id)) lease = { holder: 'agent', viewer_hash: null, epoch: lease.epoch + 1 };
          result = { lease };
        }
        ws.send(JSON.stringify({ jsonrpc: '2.0', id: request.id, result }));
      },
      close(ws, code) {
        sockets.delete(ws);
        if (ws.data.kind !== 'rfb') return;
        closes.push(code);
        if ([1000, 1001].includes(code) && lease.viewer_hash === hash(ws.data.viewer)) lease = { holder: 'agent', viewer_hash: null, epoch: lease.epoch + 1 };
      },
    },
  });
  return { origin: `http://127.0.0.1:${server.port}`, calls, input, closes,
    get lease() { return lease; }, set denyAcquire(v: boolean) { denyAcquire = v; },
    get connections() { return next; }, get pendingTickets() { return tickets.size; },
    emit(bytes: Uint8Array) { for (const ws of sockets) if (ws.data.kind === 'rfb') ws.send(bytes); },
    close() { server.stop(true); },
  };
}
