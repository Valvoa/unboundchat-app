// SPDX-License-Identifier: MIT
import { DesktopByteQueue } from './queue';

export interface StockLease { holder: 'agent' | 'human'; viewer_hash: string | null; epoch: number }
export interface StockObservation { ticket: string; path: '/api/display/ws'; viewer_id: string }
export interface StockRfb {
  send(bytes: Uint8Array): Promise<void>;
  read(): Promise<Uint8Array | null>;
  /** 1011 keeps stock's lease. 1000/1001 would release it. */
  drop(): void;
}
export interface StockControl {
  call(method: 'display.observe' | 'display.lease.acquire' | 'display.lease.release', params: Record<string, unknown>): Promise<any>;
  consume(observation: StockObservation): Promise<StockRfb>;
  close(): void;
}
export type StockFactory = () => Promise<StockControl>;

function loopbackOrigin(origin: string): URL {
  let url: URL;
  try { url = new URL(origin); } catch (error) { throw Error('stock_loopback_required'); }
  if (!['http:', 'https:'].includes(url.protocol) || !['127.0.0.1', '[::1]'].includes(url.hostname) || url.username || url.password || url.search || url.hash || url.pathname !== '/') throw Error('stock_loopback_required');
  return url;
}
function wsUrl(origin: URL, path: string): URL {
  const url = new URL(path, origin); url.protocol = origin.protocol === 'https:' ? 'wss:' : 'ws:'; return url;
}
async function openSocket(url: URL): Promise<WebSocket> {
  let socket: WebSocket;
  try { socket = new WebSocket(url); } catch (error) { throw Error('stock_unavailable'); }
  socket.binaryType = 'arraybuffer';
  return new Promise((resolve, reject) => {
    const timeout = setTimeout(() => { socket.close(1011); reject(Error('stock_timeout_unknown')); }, 5000);
    socket.onopen = () => { clearTimeout(timeout); resolve(socket); };
    socket.onerror = socket.onclose = () => { clearTimeout(timeout); reject(Error('stock_unavailable')); };
  });
}
/** The token is runtime-injected by the owner. It never leaves the loopback URL. */
export async function connectStockDisplay(origin: string, profile: string, token: string): Promise<StockControl> {
  const base = loopbackOrigin(origin), url = wsUrl(base, '/api/ws');
  if (!token || !profile || profile.length > 200) throw Error('stock_auth_required');
  url.searchParams.set('token', token);
  const socket = await openSocket(url);
  let id = 0, activeRfb: StockRfb | undefined;
  const pending = new Map<number, { resolve(v: any): void; reject(e: Error): void; timer: ReturnType<typeof setTimeout> }>();
  const fail = () => {
    activeRfb?.drop();
    for (const item of pending.values()) { clearTimeout(item.timer); item.reject(Error('stock_link_lost')); }
    pending.clear();
  };
  socket.onclose = socket.onerror = fail;
  socket.onmessage = event => {
    try {
      if (typeof event.data !== 'string' || event.data.length > 65536) throw Error('stock_invalid_frame');
      const frame = JSON.parse(event.data), item = pending.get(frame.id);
      if (!item) return; // Stock broadcasts are not RPC replies.
      pending.delete(frame.id); clearTimeout(item.timer);
      if (frame.error) item.reject(Error('stock_rpc_refused')); else item.resolve(frame.result);
    } catch (error) { fail(); socket.close(1011); }
  };
  return {
    call: (method, params) => new Promise((resolve, reject) => {
      if (socket.readyState !== WebSocket.OPEN || pending.size) { reject(Error('stock_busy')); return; }
      const requestId = ++id;
      const timer = setTimeout(() => { pending.delete(requestId); reject(Error('stock_timeout_unknown')); }, 5000);
      pending.set(requestId, { resolve, reject, timer });
      socket.send(JSON.stringify({ jsonrpc: '2.0', id: requestId, method, params: { ...params, profile } }));
    }),
    consume: async observation => {
      if (socket.readyState !== WebSocket.OPEN) throw Error('stock_link_lost');
      if (!observation || observation.path !== '/api/display/ws' || typeof observation.ticket !== 'string' || !observation.ticket || observation.ticket.length > 4096 || typeof observation.viewer_id !== 'string' || !observation.viewer_id || observation.viewer_id.length > 200) throw Error('stock_invalid_observation');
      activeRfb?.drop();
      const endpoint = wsUrl(base, observation.path); endpoint.searchParams.set('display_ticket', observation.ticket);
      // Erase the ticket from the retained observation after local redemption.
      let rfb: WebSocket;
      try { rfb = await openSocket(endpoint); } finally { observation.ticket = ''; endpoint.search = ''; }
      if (socket.readyState !== WebSocket.OPEN) { rfb.close(1011); throw Error('stock_link_lost'); }
      const queue = new DesktopByteQueue(() => {}, 262144);
      let closed = false, reader: { resolve(b: Uint8Array | null): void; reject(e: Error): void } | undefined;
      const drop = () => { closed = true; queue.destroy(); reader?.resolve(null); reader = undefined; rfb.close(1011, 'desktop_link_lost'); };
      rfb.onclose = rfb.onerror = drop;
      rfb.onmessage = event => {
        if (closed) return;
        if (!(event.data instanceof ArrayBuffer) || event.data.byteLength > 65536) { drop(); return; }
        const bytes = new Uint8Array(event.data);
        if (reader) { const next = reader; reader = undefined; next.resolve(bytes); }
        else if (!queue.offer(bytes)) drop(); // Terminate the whole stream; never splice away bytes.
      };
      activeRfb = {
        send: async bytes => {
          if (closed || bytes.length > 65536 || rfb.readyState !== WebSocket.OPEN) throw Error('stock_link_lost');
          if (rfb.bufferedAmount + bytes.length > 262144) throw Error('stock_backpressure');
          rfb.send(bytes);
          const until = Date.now() + 5000;
          while (rfb.bufferedAmount && !closed) {
            if (Date.now() >= until) { drop(); throw Error('stock_timeout_unknown'); }
            await new Promise<void>(resolve => setTimeout(resolve, 5));
          }
          if (closed) throw Error('stock_link_lost');
        },
        read: () => {
          const head = queue.peek();
          if (head) { const out = head.slice(); queue.consume(head); return Promise.resolve(out); }
          if (closed) return Promise.resolve(null);
          if (reader) return Promise.reject(Error('stock_busy'));
          return new Promise((resolve, reject) => { reader = { resolve, reject }; });
        }, drop,
      };
      return activeRfb;
    },
    close: () => { activeRfb?.drop(); fail(); socket.close(1011); },
  };
}
