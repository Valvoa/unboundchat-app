// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { mkdtempSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { isV3Contract } from '../../../relay/src/conversation-protocol';
import { openclawSnapshot } from './openclaw-snapshot-bridge';

test.each([false, true])('hosted reserved binding root=%s retains frozen routes through send and stream', async root => {
  const directory = mkdtempSync(join(tmpdir(), 'oc-snapshot-'));
  const binding = 'gw-0123456789abcdef0123456789abcdef';
  const fixture = await openclawSnapshot(directory, binding);
  try {
    expect(fixture.snapshot).toHaveLength(1);
    const page = fixture.snapshot[0];
    expect(isV3Contract('ConversationListPage', page)).toBe(true);
    expect(page.conversations).toHaveLength(2);
    for (const descriptor of page.conversations) {
      expect(descriptor.gatewayId).toBe(binding);
      expect(descriptor.revision).toBeGreaterThan(0);
      expect(descriptor.threadId ?? descriptor.legacyChannelId).toBe(descriptor.conversationId);
    }
    const agent = page.conversations.find((c: any) => c.origin === (root ? 'legacy' : 'agent_thread'));
    expect(agent.threadId).toBe(root ? null : agent.conversationId);
    expect(agent.legacyChannelId).toBe(root ? agent.conversationId : null);
    const result = await fixture.send({ type: 'send_text', channelId: agent.channelId, conversationId: agent.conversationId, clientMessageId: crypto.randomUUID(), text: 'phone canary' });
    expect(result.sends).toBe(1);
    const updated = result.snapshot.conversations.find((c: any) => c.conversationId === agent.conversationId);
    expect(updated.threadId).toBe(agent.threadId);
    expect(updated.legacyChannelId).toBe(agent.legacyChannelId);
    expect(updated.revision).toBeGreaterThan(agent.revision);
    expect(result.page.kind).toBe('events');
    if (result.page.kind !== 'events') throw Error('fixture_events_missing');
    expect(result.page.events.map(e => [e.type, e.content])).toEqual([
      ['message_created', 'phone canary'],
      ['message_created', 'OpenClaw '],
      ['message_edited', 'OpenClaw reply'],
    ]);
  } finally { await fixture.close(); rmSync(directory, { recursive: true, force: true }); }
});
