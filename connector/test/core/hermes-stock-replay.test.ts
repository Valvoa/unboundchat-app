// SPDX-License-Identifier: MIT
import { test, expect } from 'bun:test';
import type { DeliveryStore } from '../../src/core/store';
import { LoopbackDevTransport } from '../../src/core/dev-transport';
import { devToken } from '../../src/shared/security';
import { harness } from './helpers';

test('a raw stock approval answer queued before upgrade is retired without a relay send', async () => {
  let store!: DeliveryStore;
  const h = await harness('approval-replay', { transport(core) {
    store = core;
    return new LoopbackDevTransport(devToken(core.dataDir));
  } });
  try {
    await h.register(); const root = await h.root(), binding = h.credentials.gatewayId;
    const messageId = crypto.randomUUID(), bufferId = crypto.randomUUID();
    store.addEvent({ gatewayId: binding, channelId: root.channelId, conversationId: root.conversationId, conversation: root,
      eventId: crypto.randomUUID(), messageId, sequence: store.next(binding, 'feed'), createdAt: Date.now(), type: 'message_created', direction: 'hermes_to_app', content: 'Old approval',
      metadata: { version: 2, contentKind: 'prompt', textFormat: 'plain', prompt: { version: 1, body: 'Old approval', promptId: 'abcdef.12345678', kind: 'approval',
        options: [{ id: 'once', label: 'Allow Once', style: 'primary' }, { id: 'deny', label: 'Deny', style: 'danger' }], state: 'submitted', ownerEvidence: 'matching', selectedOptionId: 'once' } } });
    store.next(binding, 'inbound');
    store.enqueue(binding, root.conversationId, bufferId, { type: 'inbound', bufferId, event: { text: '/once',
      prompt_response: { prompt_id: 'abcdef.12345678', prompt_message_id: messageId, option_id: 'once' } } });
    const hermes = await h.connect();
    const end = performance.now() + 2000;
    while (store.firstQueued(binding)) { if (performance.now() > end) throw Error('stock_queue_not_retired'); await Bun.sleep(10); }
    expect(store.logs(100).join()).toContain('hermes_approval_stock_answer_blocked');
    expect((await h.request('/actions', 'POST', { type: 'send_text', channelId: root.channelId, conversationId: root.conversationId, clientMessageId: crypto.randomUUID(), text: 'New message' })).status).toBe(201);
    const frame = await hermes.next();
    expect(frame.event.text).toBe('New message');
    expect(frame.event.prompt_response).toBeUndefined();
  } finally { await h.cleanup(); }
});

test('native queue recovery is attempted while the stock relay is disconnected', async () => {
  let store!: DeliveryStore;
  const h = await harness('approval-native-recovery', { transport(core) {
    store = core;
    return new LoopbackDevTransport(devToken(core.dataDir));
  } });
  try {
    await h.register(); const root = await h.root(), binding = h.credentials.gatewayId;
    // A deliberately unreviewed saved entry must reach the native dispatcher
    // and fail its review fence, even without a relay WebSocket to wake it.
    store.enqueue(binding, root.conversationId, crypto.randomUUID(), {
      type: 'hermes_native_approval', action: { promptId: 'abcdef.12345678' },
    });
    const end = performance.now() + 7000;
    while (!store.logs(100).join().includes('hermes_approval_answer_blocked')) {
      if (performance.now() > end) throw Error('native_recovery_not_attempted');
      await Bun.sleep(25);
    }
    expect(store.logs(100).join()).toContain('dispatch_blocked');
    expect(store.firstQueued(binding)).not.toBeNull();
  } finally { await h.cleanup(); }
}, 10000);
