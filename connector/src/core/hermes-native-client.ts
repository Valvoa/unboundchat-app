// SPDX-License-Identifier: MIT
import { createConnection } from 'node:net';
import { lstatSync, readFileSync, realpathSync } from 'node:fs';
import { basename, dirname, isAbsolute, join, resolve } from 'node:path';
import { requireValue, record } from '../shared/errors';

export interface NativeIdentity { instance: string; profile: string; }
export interface NativeConnection extends NativeIdentity {
  rpc(method: string, params?: Record<string, unknown>): Promise<any>;
  close(): void;
}
export type NativeEvent = { type: string; session_id: string; payload: any };

/** The private same-user socket is the bootstrap authority, never relay enrollment. */
function controlPath(home: string): string {
  requireValue(process.platform !== 'win32', 'native_control_platform_unavailable');
  requireValue(isAbsolute(home) && realpathSync(home) === resolve(home), 'native_control_home_invalid');
  const uid = process.getuid!();
  const privateFile = (path: string, socket: boolean) => {
    const info = lstatSync(path);
    requireValue(info.uid === uid && (info.mode & 0o077) === 0 && (socket ? info.isSocket() : info.isFile()), 'native_control_permissions');
  };
  const info = lstatSync(home);
  requireValue(info.isDirectory() && info.uid === uid && (info.mode & 0o022) === 0, 'native_control_permissions');
  let path = join(home, 'gateway.sock');
  try { lstatSync(path); }
  catch (error) {
    requireValue((error as NodeJS.ErrnoException).code === 'ENOENT', 'native_control_permissions');
    const pointer = join(home, 'gateway.sock.path');
    privateFile(pointer, false);
    requireValue(lstatSync(pointer).size <= 4096, 'native_control_pointer_invalid');
    path = readFileSync(pointer, 'utf8').trim();
    requireValue(isAbsolute(path) && realpathSync(dirname(path)) === dirname(path), 'native_control_pointer_invalid');
    const parent = lstatSync(dirname(path));
    requireValue(parent.isDirectory() && parent.uid === uid && (parent.mode & 0o077) === 0, 'native_control_permissions');
  }
  privateFile(path, true);
  return path;
}

async function control(home: string, verb: string, params = {}): Promise<any> {
  const path = controlPath(home);
  return new Promise((resolve, reject) => {
    const socket = createConnection(path);
    let buffer = '';
    const timer = setTimeout(() => finish(Error('native_control_timeout')), 2000);
    const finish = (error?: Error, result?: unknown) => {
      clearTimeout(timer); socket.destroy();
      if (error) reject(error); else resolve(result);
    };
    socket.on('error', () => finish(Error('native_control_unavailable')));
    socket.on('connect', () => socket.write(JSON.stringify({ protocol: 1, id: 1, verb, params }) + '\n'));
    socket.on('data', data => {
      buffer += data.toString();
      if (Buffer.byteLength(buffer) > 524288) { finish(Error('native_control_oversized')); return; }
      if (!buffer.includes('\n')) return;
      try {
        const frame = JSON.parse(buffer.split('\n')[0]!);
        requireValue(frame.protocol === 1 && frame.id === 1 && frame.ok === true && record(frame.result), 'native_control_refused');
        finish(undefined, frame.result);
      } catch (error) { finish(Error('native_control_invalid')); }
    });
    socket.on('end', () => { if (!buffer.includes('\n')) finish(Error('native_control_closed')); });
  });
}

/** One connection owns both resume subscriptions and every exact-ID mutation. */
export async function connectNative(home: string, onEvent: (event: NativeEvent) => void, onClose: () => void): Promise<NativeConnection> {
  let controlHome = home;
  let identity: any;
  try { identity = await control(controlHome, 'identify'); }
  catch (error) {
    // A multiplexed gateway owns one root socket. Only try that stock parent
    // relationship; its fresh ticket and runtime.describe must still bind the
    // requested profile, never the launch/default profile.
    if (basename(dirname(home)) !== 'profiles') throw error;
    controlHome = dirname(dirname(home));
    identity = await control(controlHome, 'identify');
    requireValue(Array.isArray(identity.served_profiles) && identity.served_profiles.filter((p: any) => p.profile_id === home && p.home === home).length === 1, 'native_profile_not_served');
  }
  requireValue(identity.state === 'ready' && typeof identity.instance_id === 'string', 'native_control_not_ready');
  const origin = new URL(identity.api_origin);
  requireValue(origin.protocol === 'http:' && ['127.0.0.1', '[::1]'].includes(origin.hostname) && !origin.username && !origin.password && origin.pathname === '/' && !origin.search && !origin.hash, 'native_control_origin_invalid');
  const grant = await control(controlHome, 'session-ticket', { profile_id: home, instance_id: identity.instance_id, purpose: 'interactive' });
  requireValue(grant.instance_id === identity.instance_id && grant.profile_id === home && grant.expires_in_seconds === 30 && typeof grant.ticket === 'string', 'native_control_ticket_invalid');
  origin.protocol = 'ws:'; origin.pathname = '/api/ws';
  const ws = new WebSocket(origin, ['hermes-gateway-v1', 'hermes-gateway-ticket.' + grant.ticket]);
  const pending = new Map<number, { resolve: (value: any) => void; reject: (error: Error) => void; timer: ReturnType<typeof setTimeout> }>();
  let next = 0;
  let ended = false;
  const fail = () => {
    if (ended) return;
    ended = true;
    for (const call of pending.values()) { clearTimeout(call.timer); call.reject(Error('native_rpc_unknown')); }
    pending.clear(); onClose();
  };
  ws.onclose = fail;
  ws.onmessage = event => {
    try {
      requireValue(typeof event.data === 'string' && Buffer.byteLength(event.data) <= 4 * 1024 * 1024, 'native_frame_invalid');
      for (const line of event.data.split('\n').filter(Boolean)) {
        const frame = JSON.parse(line);
        const call = pending.get(frame.id);
        if (call) {
          clearTimeout(call.timer); pending.delete(frame.id);
          if (frame.error) call.reject(Error(frame.error.message === 'stale_generation' ? 'stale_generation' : 'native_rpc_refused'));
          else call.resolve(frame.result);
        } else if (frame.method === 'event' && record(frame.params)) onEvent(frame.params as NativeEvent);
      }
    } catch (error) { ws.close(); fail(); }
  };
  try {
    await new Promise<void>((resolve, reject) => {
      const timer = setTimeout(() => { ws.close(); reject(Error('native_connect_timeout')); }, 2000);
      ws.onopen = () => { clearTimeout(timer); resolve(); };
      ws.onerror = () => { clearTimeout(timer); reject(Error('native_connect_failed')); };
    });
    const connection: NativeConnection = {
      instance: identity.instance_id, profile: home,
      rpc(method, params = {}) {
        return new Promise((resolve, reject) => {
          if (ws.readyState !== WebSocket.OPEN) { reject(Error('native_rpc_unknown')); return; }
          const id = ++next;
          const timer = setTimeout(() => { pending.delete(id); reject(Error('native_rpc_unknown')); ws.close(); }, 5000);
          pending.set(id, { resolve, reject, timer });
          ws.send(JSON.stringify({ jsonrpc: '2.0', id, method, params }) + '\n');
        });
      },
      close() { ws.close(); fail(); },
    };
    const description = await connection.rpc('runtime.describe');
    requireValue(description.instance_id === connection.instance && description.profile_id === home, 'native_runtime_mismatch');
    return connection;
  } catch (error) { ws.close(); throw error; }
}
