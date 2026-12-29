// SPDX-License-Identifier: MIT
// Replays stock adapter.py's turn acknowledgement and streaming send/edit ops.
import { Application } from '../../src/core/application';
import { HermesActions } from '../../src/core/hermes-actions';
import { DeliveryStore } from '../../src/core/store';
import type { AppTransport } from '../../src/core/app-transport';
import type { MediaService } from '../../src/core/media';
import { capabilities } from '../core/helpers';

export async function replySequence(directory: string) {
  const store = new DeliveryStore(directory);
  try {
    const { binding } = store.createBinding('fixture');
    const id = binding.id, root = store.conversations(id)[0]!;
    const transport: AppTransport = { attach() {}, publish() {}, transient() {}, close: async () => {} };
    const media = {} as MediaService; // No media operation in this fixture.
    const app = new Application(store, transport, media, () => {});
    const deviceId = crypto.randomUUID(), device = app.register(id, deviceId);
    const profile = app.profile(id, deviceId, device.deviceGeneration, { deviceGeneration: device.deviceGeneration, expectedRevision: 0, capabilities });
    const scope = { protocolVersion: 3 as const, accept: capabilities.join(','), deviceId, deviceGeneration: device.deviceGeneration, capabilityRevision: profile.capabilityRevision };
    const clientMessageId = crypto.randomUUID();
    const action = { type: 'send_text' as const, channelId: root.channelId, conversationId: root.conversationId, clientMessageId, text: 'private-canary' };
    const first = await app.submit(id, scope, action);
    const retry = await app.submit(id, scope, action);
    const stock = new HermesActions(store, media, transport);
    const react = (emoji: string, remove = false) => stock.handle(id, crypto.randomUUID(), { op: 'react', chat_id: root.channelId, message_id: clientMessageId, emoji, remove, metadata: {} });
    react('👀');
    const reply = stock.handle(id, crypto.randomUUID(), { op: 'send', chat_id: root.channelId, content: 'P', metadata: { streaming: true } });
    const replyId = reply.result.message_id as string;
    for (const content of ['PO', 'PON', 'PONG']) {
      stock.handle(id, crypto.randomUUID(), { op: 'edit', chat_id: root.channelId, message_id: replyId, content, metadata: { streaming: content !== 'PONG' } });
    }
    react('👀', true);
    react('✅');
    return { first, retry, clientMessageId, replyId, page: app.events(id, scope, 0, 100) };
  } finally { store.close(); }
}
if (import.meta.main) process.stdout.write(JSON.stringify(await replySequence(process.argv[2]!)) + '\n');
