// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { replySequence } from './reply-sequence-bridge';

test('stock turn reactions preserve the user origin through a streaming reply', async () => {
  const directory = mkdtempSync(join(tmpdir(), 'hermes-replies-'));
  try {
    const result = await replySequence(directory);
    expect(result.retry).toEqual(result.first);
    expect(result.page.kind).toBe('events');
    const events = 'events' in result.page ? result.page.events : [];
    expect(events.map(e => e.type)).toEqual(['message_created', 'message_edited', 'message_created', 'message_edited', 'message_edited', 'message_edited', 'message_edited', 'message_edited']);
    expect(events.map(e => e.direction)).toEqual(['app_to_hermes', 'app_to_hermes', 'hermes_to_app', 'hermes_to_app', 'hermes_to_app', 'hermes_to_app', 'app_to_hermes', 'app_to_hermes']);
    expect(events.map(e => e.messageId)).toEqual([result.clientMessageId, result.clientMessageId, result.replyId, result.replyId, result.replyId, result.replyId, result.clientMessageId, result.clientMessageId]);
  } finally { rmSync(directory, { recursive: true, force: true }); }
});
