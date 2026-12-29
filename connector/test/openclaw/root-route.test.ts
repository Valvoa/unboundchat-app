// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { OpenClawAdapter, OpenClawClient } from '../../src/openclaw';
import { FakeGateway } from './fake-gateway';

test('persisted pre-fix root attachment restores its advertised address once, with diagnostics', async () => {
  const directory = mkdtempSync(join(tmpdir(), 'oc-root-')), gateway = new FakeGateway();
  const root = crypto.randomUUID(), binding = 'gw-reserved-root';
  const codes: string[] = [];
  const adapter = () => {
    const client = new OpenClawClient({ url: gateway.url, dataDir: directory, bootstrapToken: gateway.bootstrap, log: e => codes.push(e.code) });
    return new OpenClawAdapter({ client, dataDir: directory, gatewayId: binding, channelId: root, publish() {} });
  };
  let current: OpenClawAdapter | undefined;
  try {
    current = adapter(); await current.start();
    const created = await current.create({ idempotencyKey: root }, root);
    expect([created.threadId, created.legacyChannelId, created.origin]).toEqual([null, root, 'legacy']);
    expect(codes).toContain('openclaw_root_route_preserved');
    await current.close(); current = undefined;
    const path = join(directory, 'openclaw-state.json'), state = JSON.parse(readFileSync(path, 'utf8'));
    const route = Object.values(state.routes).find((r: any) => r.conversation.conversationId === root) as any;
    // Exact shape emitted by the old create(conversationId=root) branch.
    route.conversation = { ...route.conversation, threadId: root, legacyChannelId: null, origin: 'user', revision: 2 };
    const before = structuredClone(state);
    writeFileSync(path, JSON.stringify(state));
    current = adapter();
    const restored = current.conversations().find(c => c.conversationId === root)!;
    expect([restored.threadId, restored.legacyChannelId, restored.origin, restored.revision]).toEqual([null, root, 'legacy', 3]);
    expect(restored.createdAt).toBe(created.createdAt);
    expect(restored.updatedAt).toBeGreaterThanOrEqual(created.updatedAt);
    expect(current.conversations().filter(c => c.conversationId !== root)).toEqual(Object.values(before.routes).map((r: any) => r.conversation).filter((c: any) => c.conversationId !== root));
    const saved = JSON.parse(readFileSync(path, 'utf8'));
    expect(saved.receipts).toEqual(before.receipts);
    expect(saved.runs).toEqual(before.runs);
    expect(saved.deliveries).toEqual(before.deliveries);
    await current.close(); current = adapter();
    expect(current.conversations().find(c => c.conversationId === root)).toEqual(restored);
    expect(codes.filter(c => c === 'openclaw_root_route_restored')).toHaveLength(1);
  } finally { await current?.close(); await gateway.close(); rmSync(directory, { recursive: true, force: true }); }
});
