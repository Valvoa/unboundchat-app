// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { isV3Contract } from '../../../relay/src/conversation-protocol';
import { CoreError } from '../../src/shared/errors';
import { conversationPages, prepareConversationPagesSchema } from './conversation-pages-bridge';

// Schema DDL is fixture preparation, outside the paging property. Reuse only
// an empty schema; every case retains its own durable database and real seals.
const schemaDirectory = mkdtempSync(join(tmpdir(), 'conversation-schema-'));
try { prepareConversationPagesSchema(schemaDirectory); }
finally { rmSync(schemaDirectory, { recursive: true, force: true }); }

// This covers durable setup, paging and encryption, not a five-second latency
// contract. Keep a hang bound without timing the loaded runner's disk/CPU.
test.each([['hermes', 250], ['openclaw', 150]] as const)('%s snapshots page all %d conversations', async (engine, count) => {
  const directory = mkdtempSync(join(tmpdir(), 'conversation-pages-'));
  const fixture = await conversationPages(directory, engine, count);
  try {
    const before = fixture.store.outgoing(fixture.binding, fixture.self.device.id);
    const requests: number[] = [];
    const conversations = fixture.app.conversations.bind(fixture.app);
    fixture.app.conversations = (...args) => { requests.push(args[2]); return conversations(...args); };
    fixture.store.transaction(() => fixture.snapshot());
    expect(requests).toEqual(count === 250 ? [0, 100, 200] : [0, 100]);
    const first = fixture.store.outgoing(fixture.binding, fixture.self.device.id);
    // The initial snapshot includes scope and an empty event page alongside
    // conversation pages. Its commit diagnostic must not add an envelope.
    expect(first.length - before.length).toBe(count === 250 ? 5 : 4);
    const pages = fixture.pages();
    expect(pages.map(p => p.conversations.length)).toEqual(count === 250 ? [100, 100, 50] : [100, 50]);
    expect(pages.map(p => p.nextAfter)).toEqual(count === 250 ? [100, 200, null] : [100, null]);
    expect(new Set(pages.map(p => p.topologyRevision)).size).toBe(1);
    expect(new Set(pages.flatMap(p => p.conversations.map((c: any) => c.conversationId))).size).toBe(count);
    for (const page of pages) expect(isV3Contract('ConversationListPage', page)).toBe(true);
    expect(fixture.diagnostics).toEqual(['conversation_snapshot_started', 'conversation_snapshot_ok', 'app_snapshot_queued']);
    if (fixture.gateway) expect(fixture.gateway.requests.filter(r => r.method === 'sessions.list').map(r => r.params.offset)).toEqual([0, 100]);
    // Paging unchanged real engine state must reuse the exact durable seals.
    fixture.store.transaction(() => fixture.snapshot());
    expect(fixture.store.outgoing(fixture.binding, fixture.self.device.id)).toEqual(first);
    expect(fixture.diagnostics).toEqual([
      'conversation_snapshot_started', 'conversation_snapshot_ok', 'app_snapshot_queued',
      'conversation_snapshot_started', 'conversation_snapshot_ok', 'app_snapshot_unchanged',
    ]);
  } finally { await fixture.close(); rmSync(directory, { recursive: true, force: true }); }
}, 15000);

test.each([false, true])('a topology race discards partial pages; persistent=%s', async persistent => {
  const directory = mkdtempSync(join(tmpdir(), 'conversation-race-'));
  const fixture = await conversationPages(directory, 'hermes', 250);
  try {
    const original = fixture.app.conversations.bind(fixture.app);
    const requests: { after: number; topology: number | undefined }[] = [];
    let races = 0;
    fixture.app.conversations = (binding, scope, after, limit, topology) => {
      requests.push({ after, topology });
      if (after === 100 && (persistent || races === 0)) {
        races++;
        const first = fixture.core.conversations(binding)[0]!;
        fixture.core.putConversation({ ...first, title: 'Revised', revision: first.revision + 1 });
      }
      return original(binding, scope, after, limit, topology);
    };
    if (persistent) {
      // Production calls this inside startup's transaction. Incompleteness and
      // its diagnostics must commit without publishing a partial final list.
      fixture.store.transaction(() => fixture.snapshot());
      expect(fixture.pages()).toHaveLength(0);
      expect(requests.map(r => r.after)).toEqual([0, 100, 0, 100, 0, 100]);
      expect(fixture.diagnostics.filter(c => c === 'conversation_snapshot_topology_changed')).toHaveLength(3);
      expect(fixture.diagnostics).toContain('conversation_snapshot_incomplete');
      expect(fixture.diagnostics).not.toContain('conversation_snapshot_ok');
    } else {
      fixture.snapshot();
      expect(requests.map(r => r.after)).toEqual([0, 100, 0, 100, 200]);
      const pages = fixture.pages();
      expect(pages).toHaveLength(3);
      expect(pages[0].conversations[0].title).toBe('Revised');
      expect(new Set(pages.map(p => p.topologyRevision))).toEqual(new Set([fixture.core.number(fixture.binding, 'topology')]));
      expect(new Set(pages.flatMap(p => p.conversations.map((c: any) => c.conversationId))).size).toBe(250);
      expect(fixture.diagnostics.filter(c => c === 'conversation_snapshot_topology_changed')).toHaveLength(1);
      expect(fixture.diagnostics).not.toContain('conversation_snapshot_incomplete');
      expect(fixture.diagnostics).toContain('conversation_snapshot_ok');
    }
    expect(fixture.diagnostics).toContain('conversation_snapshot_error_type_core');
    const logs = fixture.core.logs(1000).map(line => JSON.parse(line).code);
    expect(logs).toContain('conversation_snapshot_topology_changed');
    expect(logs).toContain('conversation_snapshot_error_type_core');
    if (persistent) expect(logs).toContain('conversation_snapshot_incomplete');
    for (let i = 0; i < requests.length; i++) {
      if (requests[i]!.after > 0) expect(requests[i]!.topology).toBeDefined();
      else expect(requests[i]!.topology).toBeUndefined();
    }
  } finally { await fixture.close(); rmSync(directory, { recursive: true, force: true }); }
});

test('non-topology errors propagate without retrying or publishing partial rows', async () => {
  const directory = mkdtempSync(join(tmpdir(), 'conversation-error-'));
  const fixture = await conversationPages(directory, 'hermes', 150);
  try {
    const original = fixture.app.conversations.bind(fixture.app);
    const error = new CoreError('stale_device', 403);
    let calls = 0;
    fixture.app.conversations = (...args) => {
      calls++;
      if (args[2] > 0) throw error;
      return original(...args);
    };
    expect(() => fixture.snapshot()).toThrow(error);
    expect(calls).toBe(2);
    expect(fixture.pages()).toHaveLength(0);
    expect(fixture.diagnostics).not.toContain('conversation_snapshot_topology_changed');
    expect(fixture.diagnostics).toContain('conversation_snapshot_failed');
    expect(fixture.diagnostics).toContain('conversation_snapshot_error_type_core');
    const logs = fixture.core.logs(1000).map(line => JSON.parse(line).code);
    expect(logs).toContain('conversation_snapshot_failed');
    expect(logs).toContain('conversation_snapshot_error_type_core');
  } finally { await fixture.close(); rmSync(directory, { recursive: true, force: true }); }
});

test('a changed revision in a successful response also restarts the snapshot', async () => {
  const directory = mkdtempSync(join(tmpdir(), 'conversation-revision-'));
  const fixture = await conversationPages(directory, 'hermes', 150);
  try {
    const original = fixture.app.conversations.bind(fixture.app);
    let changed = false;
    fixture.app.conversations = (...args) => {
      const page = original(...args);
      if (args[2] > 0 && !changed) {
        changed = true;
        return { ...page, topologyRevision: page.topologyRevision + 1 };
      }
      return page;
    };
    fixture.snapshot();
    expect(fixture.pages()).toHaveLength(2);
    expect(new Set(fixture.pages().map(p => p.topologyRevision)).size).toBe(1);
    expect(fixture.diagnostics).toContain('conversation_snapshot_topology_changed');
    expect(fixture.diagnostics).toContain('conversation_snapshot_error_type_core');
    expect(fixture.diagnostics).toContain('conversation_snapshot_ok');
  } finally { await fixture.close(); rmSync(directory, { recursive: true, force: true }); }
});
