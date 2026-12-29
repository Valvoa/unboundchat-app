// SPDX-License-Identifier: MIT
import { expect, spyOn, test } from 'bun:test';
import { Database } from 'bun:sqlite';
import { writeFileSync } from 'node:fs';
import * as fs from 'node:fs';
import { DesktopByteQueue } from '../../src/desktop/queue';
import { LiveMailboxClient } from '../../src/e2e/live-lane';
import { cat, hex, utf8 } from '../../src/e2e/crypto';
const tick = () => new Promise<void>(resolve => setTimeout(resolve, 10));
test('one MiB queue refuses overflow, throttles and preserves exact byte order', () => {
  const paused: boolean[] = [], queue = new DesktopByteQueue(value => paused.push(value));
  const first = new Uint8Array(65536).fill(1), overflow = new Uint8Array(65536).fill(99);
  for (let i = 0; i < 16; i++) expect(queue.offer(first)).toBe(true);
  expect(queue.bytes).toBe(1048576);
  expect(queue.offer(overflow)).toBe(false); expect(queue.bytes).toBe(1048576); expect(paused.at(-1)).toBe(true);
  const head = queue.peek()!, owned = head.slice(); queue.consume(head);
  expect(queue.offer(overflow)).toBe(true);
  const chunks = [owned];
  while (queue.peek()) { const head = queue.peek()!; chunks.push(head.slice()); queue.consume(head); }
  expect(cat(...chunks)).toEqual(cat(...Array.from({ length: 16 }, () => first), overflow));
  expect(paused.at(-1)).toBe(false); expect(queue.bytes).toBe(0);
});
test('stalled live writer cannot starve chat or approval envelopes', async () => {
  const sent: string[] = [];
  let unblock: (() => void) | undefined;
  const mailbox = { send: async (frame: Record<string, unknown>) => { sent.push(String(frame.type)); }, receive: async () => null, close: async () => {} };
  const client = new LiveMailboxClient(mailbox, { send: async (_bytes, signal) => { sent.push('live-start'); await new Promise<void>(resolve => { unblock = resolve; signal.addEventListener('abort', () => resolve(), { once: true }); }); sent.push('live-end'); }, close() { unblock?.(); } }, () => {}, () => { throw Error('unexpected_live_error'); });
  try {
    expect(client.offerLive(utf8('frame'))).toBe(true);
    await client.send({ type: 'chat' }); await client.send({ type: 'approval' });
    expect(sent.slice(0, 2)).toEqual(['chat', 'approval']);
    await tick(); expect(sent).toContain('live-start'); expect(sent).not.toContain('live-end');
    await Promise.race([client.send({ type: 'chat-after-stall' }), new Promise((_, reject) => setTimeout(() => reject(Error('chat_starved')), 100))]);
    expect(sent.at(-1)).toBe('chat-after-stall');
  } finally { await client.close(); }
});
test('frame canary never reaches durable mailbox, file writes or logs', async () => {
  const db = new Database(':memory:'); db.run('CREATE TABLE saved(body TEXT)');
  const writes: unknown[] = [], logs: unknown[] = [], live: Uint8Array[] = [];
  const mocks = [spyOn(fs, 'writeFileSync').mockImplementation((...args: any[]) => { writes.push(args); }), spyOn(Bun, 'write').mockImplementation((...args: any[]) => { writes.push(args); return Promise.resolve(0); }), ...(['log', 'info', 'warn', 'error', 'debug'] as const).map(method => spyOn(console, method).mockImplementation((...args: unknown[]) => { logs.push(args); }))];
  const mailbox = { send: async (frame: Record<string, unknown>) => { db.query('INSERT INTO saved VALUES (?)').run(JSON.stringify(frame)); }, receive: async () => null, close: async () => {} };
  const client = new LiveMailboxClient(mailbox, { send: async bytes => { live.push(bytes.slice()); }, close() {} }, () => {}, code => logs.push(code));
  try {
    const canary = utf8('FRAME_SCREEN_KEYSTROKE_CANARY_71c39');
    client.offerLive(canary); client.offerLive(utf8(hex(canary)));
    await client.send({ type: 'chat', envelope: { opaque: true } });
    for (let i = 0; i < 30 && live.length !== 2; i++) await tick();
    expect(live).toHaveLength(2); expect(live[0]).toEqual(canary);
    const rows = db.query('SELECT body FROM saved').all();
    expect(rows).toEqual([{ body: JSON.stringify({ type: 'chat', envelope: { opaque: true } }) }]);
    const saved = JSON.stringify(rows);
    expect(saved).toContain('chat'); expect(saved).not.toContain('CANARY'); expect(saved).not.toContain(hex(canary));
    expect(writes).toHaveLength(0); expect(logs).toHaveLength(0);
    // Prove the canary's write sensor can see a real call.
    writeFileSync(new URL('./.canary-should-not-exist', import.meta.url), canary); expect(writes).toHaveLength(1);
  } finally { await client.close(); for (const mock of mocks) mock.mockRestore(); db.close(); }
});
