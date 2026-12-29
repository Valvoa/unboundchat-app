// SPDX-License-Identifier: MIT
import { test, expect } from 'bun:test';
import { createServer } from 'node:net';
import { chmodSync, mkdirSync, mkdtempSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { connectNative } from '../../src/core/hermes-native-client';

test('native bootstrap uses a fresh private socket ticket, verifies runtime identity, and confines origin to loopback', async () => {
  const dir = mkdtempSync(join(resolve(import.meta.dir, '..'), '.n-')); chmodSync(dir, 0o700);
  const ticket = 'synthetic-private-ticket', requests: any[] = [];
  let origin = '', profile = dir, ticketProfile = dir, closed = 0;
  let servedProfiles: unknown[] = [];
  const ws = Bun.serve({ hostname: '127.0.0.1', port: 0,
    fetch(request, server) {
      expect(request.headers.get('sec-websocket-protocol')).toContain('hermes-gateway-ticket.' + ticket);
      if (server.upgrade(request)) return;
      return new Response('', { status: 400 });
    }, websocket: { message(socket, data) {
      const frame = JSON.parse(String(data));
      socket.send(JSON.stringify({ jsonrpc: '2.0', id: frame.id, result: frame.method === 'runtime.describe' ? { instance_id: 'instance', profile_id: profile } : { status: 'ok' } }) + '\n');
    } },
  });
  origin = `http://127.0.0.1:${ws.port}`;
  const control = createServer(socket => socket.on('data', data => {
    const request = JSON.parse(String(data)); requests.push(request);
    socket.end(JSON.stringify({ protocol: 1, id: request.id, ok: true,
      result: request.verb === 'identify' ? { state: 'ready', instance_id: 'instance', api_origin: origin, served_profiles: servedProfiles }
        : { ticket, expires_in_seconds: 30, instance_id: 'instance', profile_id: ticketProfile } }) + '\n');
  }));
  await new Promise<void>(resolve => control.listen(join(dir, 'gateway.sock'), resolve)); chmodSync(join(dir, 'gateway.sock'), 0o600);
  try {
    const native = await connectNative(dir, () => {}, () => { closed++; });
    expect(requests.map(r => r.verb)).toEqual(['identify', 'session-ticket']);
    expect(requests[1].params).toEqual({ profile_id: dir, instance_id: 'instance', purpose: 'interactive' });
    expect(await native.rpc('session.resume', { session_id: 'exact' })).toEqual({ status: 'ok' });
    native.close();
    profile = 'different-profile';
    await expect(connectNative(dir, () => {}, () => {})).rejects.toThrow('native_runtime_mismatch');
    const named = join(dir, 'profiles', 'named'); mkdirSync(named, { recursive: true, mode: 0o700 });
    profile = ticketProfile = named;
    servedProfiles = [{ profile_id: named, home: named }];
    const multiplexed = await connectNative(named, () => {}, () => {});
    expect(multiplexed.profile).toBe(named); multiplexed.close();
    servedProfiles = [];
    await expect(connectNative(named, () => {}, () => {})).rejects.toThrow('native_profile_not_served');
    profile = ticketProfile = dir;
    renameSync(join(dir, 'gateway.sock'), join(dir, 'listener.sock'));
    writeFileSync(join(dir, 'gateway.sock.path'), join(dir, 'listener.sock'), { mode: 0o600 });
    const pointed = await connectNative(dir, () => {}, () => {});
    expect(pointed.profile).toBe(dir); pointed.close();
    origin = 'http://192.0.2.1:1234';
    await expect(connectNative(dir, () => {}, () => {})).rejects.toThrow('native_control_origin_invalid');
    chmodSync(join(dir, 'listener.sock'), 0o666);
    await expect(connectNative(dir, () => {}, () => {})).rejects.toThrow('native_control_permissions');
    expect(closed).toBeGreaterThan(0);
  } finally {
    await ws.stop(true); await new Promise<void>(resolve => control.close(() => resolve())); rmSync(dir, { recursive: true, force: true });
  }
});
