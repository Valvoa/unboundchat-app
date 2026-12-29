// SPDX-License-Identifier: MIT
import { signList } from '../../src/e2e/wire';
import { C, hex, sha, random, publicKey } from '../../src/e2e/crypto';
import { expect, test } from 'bun:test';
import { agentProfile, hermesCapabilities, openclawCapabilities, validateAgentProfile, validateAgentProfileRequest } from '../../src/e2e/agent-profile';
import { profileFixture, until } from './agent-profile-fixture';

test('Hermes get uses the real encrypted handler, exact profile and helper evidence', async () => {
  const f = await profileFixture();
  try {
    const reply = await f.send('agent_profile_v1', { command: 'get' });
    expect(reply.operation).toBe('agent_profile_v1_result');
    expect(reply.scope).toBeNull(); expect(reply.preview).toBeNull();
    expect(reply.body).toEqual({ v: 1, engine: 'hermes', engineVersion: null, displayName: 'Hermes profile canary', state: 'ready', approval: null, capabilities: hermesCapabilities, limits: { maxUploadBytes: null } });
    expect(f.store.outgoing(f.binding, f.self.device.id).at(-1)!.header.notify_class).toBe('silent');
    f.setHelper(false); f.setHermesConnected(false);
    f.transport.refreshAgentProfile();
    expect(f.opened().filter(p => p.operation === 'agent_profile_v1_result').at(-1)).toMatchObject({ operation: 'agent_profile_v1_result', request_id: null, body: { state: 'unreachable', capabilities: { modelAccess: false } } });
  } finally { await f.close(); }
});

test('OpenClaw PAIRING_REQUIRED retains exact requestId, approval becomes ready with one silent update', async () => {
  const f = await profileFixture(true);
  try {
    await until(() => f.engines.agentProfileState(f.binding).approvalRequestId !== null);
    expect(f.engines.localApprovalStatus(f.binding)).toEqual({ openclawApprovalRequestId: 'fixture-pair' });
    const reply = await f.send('agent_profile_v1', { command: 'get' });
    expect(reply.operation).toBe('agent_profile_v1_result');
    expect(reply.body).toEqual({ v: 1, engine: 'openclaw', engineVersion: null, displayName: null, state: 'approval_required', approval: { requestId: 'fixture-pair' }, capabilities: openclawCapabilities, limits: { maxUploadBytes: null } });
    f.gateway!.attachmentPolicy = { maxBytes: 100 * 1024 * 1024, maxImageBytes: 6 * 1024 * 1024 };
    f.gateway!.paired = true;
    await until(() => f.engines.agentProfileState(f.binding).connected);
    f.transport.refreshAgentProfile(); f.transport.refreshAgentProfile();
    const updates = f.opened().filter(p => p.operation === 'agent_profile_v1_result' && p.request_id === null);
    expect(updates).toHaveLength(1);
    expect(updates[0]).toMatchObject({ scope: null, preview: null, body: { engine: 'openclaw', state: 'ready', approval: null, engineVersion: '2026.10.5', limits: { maxUploadBytes: 20 * 1024 * 1024 } } });
    expect(f.engines.localApprovalStatus(f.binding)).toEqual({ openclawApprovalRequestId: null });
    expect(f.core.logs(100).join()).not.toContain('fixture-pair');
    expect(f.codes.join()).not.toContain('fixture-pair');
  } finally { await f.close(); }
});

test('negotiation persists, downgrade clears support; an older current peer blocks replies and updates', async () => {
  const f = await profileFixture(false, true);
  try {
    await f.send('protocol', { maxVersion: 3, accept: ['agent_profile_v1'] });
    expect(f.store.get(f.binding, 'agent_profile_capable', f.phone.device.id)).toBe(true);
    expect((await f.send('agent_profile_v1', { command: 'get' })).body.code).toBe('agent_profile_peers_upgrade_required');
    f.setHermesConnected(false); f.transport.refreshAgentProfile();
    expect(f.opened().filter(p => p.operation === 'agent_profile_v1_result')).toHaveLength(0);
    f.store.put(f.binding, 'agent_profile_capable', f.older.device.id, true);
    expect((await f.send('agent_profile_v1', { command: 'get' })).operation).toBe('agent_profile_v1_result');
    await f.send('protocol', { maxVersion: 3, accept: [] });
    expect(f.store.get(f.binding, 'agent_profile_capable', f.phone.device.id)).toBe(false);
    f.setHermesConnected(true); f.transport.refreshAgentProfile();
    expect(f.opened().filter(p => p.request_id === null)).toHaveLength(0);
    // A removed device does not participate in the support check.
    f.store.put(f.binding, 'agent_profile_capable', f.older.device.id, false);
    const current = signList({ ...f.list.body, epoch: 2, previous: hex(sha(C(f.list))), connector: { ...f.self.device, key_id: hex(random(16)), enc_key: hex(publicKey('X25519', random(32))) }, devices: [{ ...f.phone.device, key_id: hex(random(16)), enc_key: hex(publicKey('X25519', random(32))) }] }, 'owner', f.owner);
    f.store.install(current, current.body.owner_key);
    f.self.device = current.body.connector;
    f.store.put(f.binding, 'agent_profile_capable', f.phone.device.id, true);
    f.transport.refreshAgentProfile();
    const envelopes = f.store.outgoing(f.binding, f.self.device.id);
    expect(envelopes.at(-1)!.header.epoch).toBe(2);
  } finally { await f.close(); }
});

test('EXACT request rejects unknown fields and non-null scope before replying', async () => {
  const f = await profileFixture();
  try {
    expect(() => validateAgentProfileRequest({ command: 'get', extra: true })).toThrow();
    expect((await f.send('agent_profile_v1', { command: 'get', extra: true })).operation).toBe('error');
    expect((await f.send('agent_profile_v1', { command: 'get' }, f.scope)).operation).toBe('error');
  } finally { await f.close(); }
});

test('EXACT nested shape, bounds and control characters are refused without truncation', () => {
  const valid = agentProfile({ engine: 'hermes', connected: true, displayName: 'name', credentialsAvailable: true });
  for (const change of [
    { extra: true }, { v: 2 }, { displayName: 'x'.repeat(81) }, { displayName: 'secret\nname' },
    { displayName: 'name\u0085' }, { engineVersion: 'x'.repeat(41) }, { engineVersion: '1 2' },
    { approval: { requestId: 'id' } }, { state: 'approval_required', approval: null },
    { state: 'approval_required', approval: { requestId: 'x'.repeat(129) } },
    { state: 'approval_required', approval: { requestId: 'id\n' } },
    { capabilities: { ...hermesCapabilities, extra: false } },
    { capabilities: { ...hermesCapabilities, branch: 1 } },
    { limits: { maxUploadBytes: 1, extra: false } }, { limits: { maxUploadBytes: 1.5 } },
    { limits: { maxUploadBytes: -1 } },
  ]) expect(() => validateAgentProfile({ ...valid, ...change })).toThrow();
  expect(() => validateAgentProfile({ ...valid, displayName: '😀'.repeat(80) })).not.toThrow();
});

test('invalid engine metadata is refused with a stable content-free code', async () => {
  const f = await profileFixture();
  try {
    await f.send('agent_profile_v1', { command: 'get' });
    f.transport.services.agentProfile = () => ({ ...agentProfile({ engine: 'hermes', connected: true, displayName: null }), displayName: 'PRIVATE-LABEL\n' });
    const before = f.opened().length;
    f.transport.refreshAgentProfile();
    expect(f.opened()).toHaveLength(before);
    expect(f.codes).toEqual(['agent_profile_invalid']);
    expect(f.codes.join()).not.toContain('PRIVATE-LABEL');
  } finally { await f.close(); }
});

test('Gateway invalid approval identifiers settle the connection and log only a code', async () => {
  const { OpenClawClient } = await import('../../src/openclaw/client');
  const { FakeGateway } = await import('../openclaw/fake-gateway');
  const { mkdtempSync, rmSync } = await import('node:fs');
  const { join } = await import('node:path');
  for (const requestId of ['PRIVATE\n', 'x'.repeat(129), null]) {
    const dir = mkdtempSync(join(import.meta.dir, '.profile-invalid-'));
    const gateway = new FakeGateway(); gateway.paired = false; gateway.pairingRequestId = requestId;
    const codes: string[] = [];
    const client = new OpenClawClient({ url: gateway.url, dataDir: dir, log: event => codes.push(event.code) });
    try {
      await expect(client.start()).rejects.toThrow('openclaw_invalid_frame');
      expect(client.agentProfileState.approvalRequestId).toBeNull();
      expect(codes).toContain('openclaw_invalid_frame');
      expect(codes.join()).not.toContain('PRIVATE');
    } finally { await client.close(); await gateway.close(); rmSync(dir, { recursive: true, force: true }); }
  }
});

test('advertised upload limits keep smaller Gateway values and refuse invalid numbers', () => {
  expect(agentProfile({ engine: 'openclaw', displayName: null, connected: true, maxUploadBytes: 1024 }).limits.maxUploadBytes).toBe(1024);
  for (const maxUploadBytes of [-1, 1.5, Infinity, Number.MAX_SAFE_INTEGER + 1]) {
    expect(() => agentProfile({ engine: 'openclaw', displayName: null, connected: true, maxUploadBytes })).toThrow();
  }
});


test('invalid engine versions are dropped with a stable code while the profile succeeds', async () => {
  for (const engineVersion of ['', '1 2', 'x'.repeat(41), 'PRIVATE-VERSION\n', '1.2.3\u0085']) {
    const f = await profileFixture(true);
    try {
      f.engines.agentProfileState = () => ({ connected: true, engineVersion, approvalRequestId: null, maxUploadBytes: null });
      const reply = await f.send('agent_profile_v1', { command: 'get' });
      expect(reply).toMatchObject({ operation: 'agent_profile_v1_result', body: { state: 'ready', engineVersion: null } });
      const logs = f.core.logs(100).join();
      expect(logs).toContain('agent_profile_version_dropped');
      expect(logs).not.toContain('PRIVATE-VERSION');
    } finally { await f.close(); }
  }
  for (const engineVersion of ['1.2.3', '2026.10.5-beta+build', 'x'.repeat(40)]) {
    const codes: string[] = [];
    expect(agentProfile({ engine: 'hermes', connected: true, displayName: null, engineVersion }, code => codes.push(code)).engineVersion).toBe(engineVersion);
    expect(codes).toEqual([]);
  }
});


test('OpenClaw socket loss flushes unreachable immediately and reconnect flushes ready', async () => {
  const f = await profileFixture(true);
  try {
    f.gateway!.paired = true;
    await until(() => f.engines.agentProfileState(f.binding).connected);
    await f.send('agent_profile_v1', { command: 'get' });
    expect(f.engines.state(f.binding)).toBe('connected');
    await until(() => f.core.db.query('SELECT 1 FROM conversations LIMIT 1').get() != null);
    await f.gateway!.drop();
    await until(() => f.engines.state(f.binding) === 'disconnected');
    await f.transport.flush();
    expect(f.opened().filter(p => p.operation === 'agent_profile_v1_result').at(-1)).toMatchObject({ operation: 'agent_profile_v1_result', request_id: null, body: { state: 'unreachable' } });
    expect(f.core.logs(100).join()).toContain('agent_profile_state_unreachable');
    await until(() => f.engines.state(f.binding) === 'connected');
    await f.transport.flush();
    expect(f.opened().filter(p => p.operation === 'agent_profile_v1_result').at(-1)).toMatchObject({ operation: 'agent_profile_v1_result', request_id: null, body: { state: 'ready' } });
    expect(f.core.logs(100).join()).toContain('agent_profile_state_ready');
  } finally { await f.close(); }
});
