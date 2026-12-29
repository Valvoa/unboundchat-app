// SPDX-License-Identifier: MIT
import { test, expect } from 'bun:test';
import { Database } from 'bun:sqlite';
import { mkdirSync, mkdtempSync, rmSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { readApprovalSession } from '../../src/core/hermes-approval-mapping';

test('approval mapping requires one routing entry and its matching persisted relay session', () => {
  const scratch = resolve(import.meta.dir, '../../build/approval');
  mkdirSync(scratch, { recursive: true });
  const home = mkdtempSync(join(scratch, 'map-'));
  const db = new Database(join(home, 'state.db'));
  const logs: string[] = [];
  const lookup = () => readApprovalSession(home, { channelId: 'chat', threadId: 'thread', ownerId: 'owner', rootMode: 'group' }, code => logs.push(code));
  try {
    db.exec('CREATE TABLE sessions(id TEXT,source TEXT,chat_id TEXT,thread_id TEXT,parent_session_id TEXT,end_reason TEXT,model_config TEXT); CREATE TABLE gateway_routing(scope TEXT,session_key TEXT,entry_json TEXT)');
    expect(lookup()).toBeNull();
    expect(logs).toContain('hermes_approval_mapping_missing');
    db.query('INSERT INTO sessions(id,source,chat_id,thread_id) VALUES(?,?,?,?)').run('s1', 'relay', 'chat', 'thread');
    const entry = { session_id: 's1', platform: 'relay', origin: { platform: 'relay', chat_id: 'chat', thread_id: 'thread', user_id: 'owner' } };
    db.query('INSERT INTO gateway_routing VALUES(?,?,?)').run('', 'agent:main:relay:thread:chat:thread', JSON.stringify(entry));
    expect(lookup()).toBe('s1');
    expect(logs).toContain('hermes_approval_mapping_ok');
    db.query('INSERT INTO gateway_routing VALUES(?,?,?)').run('other', 'agent:main:relay:thread:chat:thread', JSON.stringify(entry));
    expect(lookup()).toBeNull();
    expect(logs).toContain('hermes_approval_mapping_ambiguous');
    db.exec("DELETE FROM gateway_routing WHERE scope='other'; UPDATE sessions SET thread_id='wrong'");
    expect(lookup()).toBeNull();
    expect(logs.at(-1)).toBe('hermes_approval_mapping_missing');
    db.exec("UPDATE sessions SET thread_id='thread',parent_session_id='root'; INSERT INTO sessions(id,source,chat_id,thread_id,end_reason) VALUES('root','relay','chat','thread','compression')");
    expect(lookup()).toBe('root');
    db.exec(`UPDATE sessions SET model_config='{"_reset_from":"root"}' WHERE id='s1'`);
    expect(lookup()).toBe('s1');
    db.exec(`UPDATE sessions SET model_config=NULL,end_reason='compression'; UPDATE sessions SET parent_session_id='s1' WHERE id='root'`);
    expect(lookup()).toBeNull();
    expect(logs.at(-1)).toBe('hermes_approval_mapping_ambiguous');
  } finally { db.close(); rmSync(home, { recursive: true, force: true }); }
});

test('approval mapping rejects foreign owners and unsupported local state with stable diagnostics', () => {
  const scratch = resolve(import.meta.dir, '../../build/approval'); mkdirSync(scratch, { recursive: true });
  const home = mkdtempSync(join(scratch, 'map-invalid-')), logs: string[] = [];
  const db = new Database(join(home, 'state.db'));
  const lookup = () => readApprovalSession(home, { channelId: 'chat', threadId: null, ownerId: 'owner', rootMode: 'group' }, code => logs.push(code));
  try {
    expect(lookup).toThrow('hermes_approval_mapping_read_failed'); expect(logs.at(-1)).toBe('hermes_approval_mapping_read_failed');
    db.exec('CREATE TABLE sessions(id TEXT,source TEXT,chat_id TEXT,thread_id TEXT,parent_session_id TEXT,end_reason TEXT,model_config TEXT); CREATE TABLE gateway_routing(session_key TEXT,entry_json TEXT)');
    db.exec("INSERT INTO sessions VALUES('s','relay','chat',NULL,NULL,NULL,NULL)");
    const entry = { session_id: 's', platform: 'relay', origin: { platform: 'relay', chat_id: 'chat', user_id: 'foreign' } };
    db.query('INSERT INTO gateway_routing VALUES(?,?)').run('agent:main:relay:group:chat', JSON.stringify(entry));
    expect(lookup()).toBeNull(); expect(logs.at(-1)).toBe('hermes_approval_mapping_missing');
    entry.origin.user_id = 'owner';
    db.query('UPDATE gateway_routing SET entry_json=?').run(JSON.stringify(entry));
    expect(lookup()).toBe('s');
    db.exec("UPDATE gateway_routing SET entry_json='not-json'");
    expect(lookup).toThrow('hermes_approval_mapping_read_failed'); expect(logs.at(-1)).toBe('hermes_approval_mapping_read_failed');
  } finally { db.close(); rmSync(home, { recursive: true, force: true }); }
});
