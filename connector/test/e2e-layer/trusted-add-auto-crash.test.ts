// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { Database } from 'bun:sqlite';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { redeem, setup, packet, published, accepted, commitFixture, serveChain } from '../support/add-auto-fixture';
import { E2EStore } from '../../src/e2e/store';
import { MembershipManager } from '../../src/e2e/membership';
import { loadIdentity } from '../../src/e2e/pairing';
import { C, cat, hex, publicKey, random, sign } from '../../src/e2e/crypto';
import { bootstrapEnvelope, domain, signList } from '../../src/e2e/wire';
import * as r7 from '../../src/e2e/trusted-add-auto-wire';
import { codeHash } from '../../src/e2e/trusted-add-code-wire';
import { withdrawal } from '../../src/e2e/trusted-add-auto-packet-terminal';
const id = () => hex(random(16));
const scratch = resolve(import.meta.dir, '../../build/auto-crash');

test('SIGKILL atomically preserves exact withdrawal, terminal winner and erasure across replay',async()=>{
  const f=setup();
  try{
    f.auto.configure(true,true);f.accept();const creation=await f.creation(),group=creation.group_id;
    const bundle=f.auto.offer(f.a.device.id,creation,'wss://mail.test/e2e/v1');published(f,group);
    const p=await packet(f,bundle),fingerprint=codeHash(p);
    const entries=[{admission:1,revision:7,packet_hash:fingerprint,packet:p}];
    await crash(f,'withdraw',{group,request:withdrawal(p,f.b.signing),entries},['code_budget','auto_ticket_validation','auto_group','auto_ticket_candidate','auto_cleanup'],(store,recovered)=>{
      const s=store.get<any>(f.binding,'auto_group',group)!;
      if(!recovered && s.state==='offered'){
        expect(s.withdrawn).toEqual([]);
        expect(store.get(f.binding,'auto_ticket_candidate',group)).toBeNull();
        expect(s.terminal_candidate).toBeNull();
        // Admission/verification now commits before the negative-intent latch.
        // Its irreversible skG erasure must survive a later withdrawal crash.
        if(s.admissions.includes(fingerprint)){
          expect(s.disposition).toBe('packet_outcomes');expect(s.terminal_seed).toBeNull();
        }else{
          expect(s.disposition).toBe('undecided');expect(s.terminal_seed).not.toBeNull();
        }
        if(store.get(f.binding,'auto_ticket_validation',`${group}_${fingerprint}`)){
          expect(store.get<any>(f.binding,'code_budget',`ticket_group_${group}`)?.total).toBe(1);
          expect(store.get<any>(f.binding,'code_budget','ticket_global')?.total).toBe(1);
        }
        return;
      }
      expect(s.state).toBe('cancelled');expect(s.withdrawn).toEqual([fingerprint]);
      expect(s.context).toBeNull();expect(s.terminal_seed).toBeNull();expect(s.ticket_seed).toBeNull();expect(s.bundle).toBeNull();
      expect(store.list(f.binding).body.devices).toHaveLength(1);
    });
  }finally{f.db.close();}
},30000);

async function crash(f: ReturnType<typeof setup>, operation: string, args: any, faults: string[], audit?: (store: E2EStore, recovered: boolean) => void) {
  mkdirSync(scratch, { recursive: true, mode: 0o700 });
  for (const fault of [...faults, ...faults.map(kind => `durable:${kind}`), 'durable']) {
    const root = mkdtempSync(join(scratch, 'case-')), path = join(root, 'state.sqlite'), input = join(root, 'input.json');
    try {
      f.db.exec(`VACUUM INTO '${path}'`);
      const body = { path, key: hex(f.key), binding: f.binding, clock: f.clock.id, mono: f.time.mono, now: f.time.wall, operation, args };
      const run = async (fault?: string) => {
        writeFileSync(input, JSON.stringify({ ...body, ...(fault ? { fault } : {}) }), { mode: 0o600 });
        const child = Bun.spawn([process.execPath, join(import.meta.dir, '../support/add-auto-crash-worker.ts'), input], { stdout: 'pipe', stderr: 'pipe' });
        const output = new Response(child.stdout).text(), errors = new Response(child.stderr).text();
        const code = await child.exited;
        expect(await output).toBe(''); expect(await errors).toBe('');
        if (fault) expect(child.signalCode).toBe('SIGKILL'); else expect(code).toBe(0);
      };
      await run(fault);
      if (audit) { const db = new Database(path); try { audit(new E2EStore(db,f.key),false); } finally { db.close(); } }
      if (fault.startsWith('durable:')) {
        const kind = fault.slice('durable:'.length), db = new Database(path);
        try {
          const after = new E2EStore(db, f.key);
          expect(after.entries(f.binding, kind)).not.toEqual(f.store.entries(f.binding, kind));
        } finally { db.close(); }
      }
      await run();
      const snapshot = () => {
        const db = new Database(path), store = new E2EStore(db, f.key);
        try {
          expect(db.query('PRAGMA integrity_check').get()).toEqual({ integrity_check: 'ok' });
          audit?.(store,true);
          return ['auto_group', 'auto_event', 'membership_plan', 'staged_key', 'auto_registration', 'auto_snapshot_ack', 'auto_ticket_delivered'].map(kind => store.entries(f.binding, kind));
        } finally { db.close(); }
      };
      const saved = snapshot(); await run(); expect(snapshot()).toEqual(saved);
    } finally { rmSync(root, { recursive: true, force: true }); }
  }
}

test('SIGKILL inside and after grouped creation, publication, reservation, Context ACK and proof transactions', async () => {
  const f = setup();
  try {
    f.store.put(f.binding, 'trusted_add_code_owner_pass_capable', f.a.device.id, true);
    f.auto.configure(true, true); f.accept(); const creation = await f.creation(), group = creation.group_id;
    await crash(f, 'offer', { sender: f.a.device.id, body: creation }, ['code_pair', 'auto_group', 'auto_action', 'auto_pair', 'auto_notices']);
    const bundle = f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1');
    await crash(f, 'register', {}, ['auto_registration_intent', 'auto_registration']);
    const s = f.auto.load(group), state = { type: 'add_auto_group_state', group_id: group, route_hash: s.route_hash, state: 'published', r6_record_hash: '01'.repeat(32), r7_record_hash: '02'.repeat(32) };
    await crash(f, 'published', { group, body: state }, ['auto_group', 'auto_notices']); published(f, group);
    for (const revision of [6, 7]) await crash(f, 'redeem', { group, revision, packet: await packet(f, bundle, revision) }, ['auto_group', 'code_progress_notifications']);
    const request = await packet(f, bundle); redeem(f.auto, group, 7, request);
    await crash(f, 'delivery', { packet: request }, ['auto_snapshot_ack', 'auto_ticket_delivered']);
    const context = f.auto.load(group).context!;
    await crash(f, 'snapshot', { kind: 'context', snapshot: context, hash: codeHash(context) }, ['auto_snapshot_ack']);
    const chainId = id(), chain = bootstrapEnvelope(f.binding, { kind: r7.MODE.extension, revision: 7, operation: 'chain_request', body: {
      ...r7.MODE, group_id: group, binding: f.binding, pair_id: context.pair_id, offer_hash: context.offer_hash,
      invitation_hash: codeHash(bundle.offer.body.invitation), request_id: chainId, device: f.b.device, after_epoch: 0,
    } }, f.b, f.self.device, chainId);
    await crash(f, 'pair', { pair: context.pair_id, packet: chain }, ['auto_group']);
    serveChain(f, group);
    const hello = bootstrapEnvelope(f.binding, { kind: r7.MODE.extension, revision: 7, operation: 'hello', body: {
      ...r7.MODE, group_id: group, pair_id: context.pair_id, offer_hash: context.offer_hash, device: f.b.device, device_nonce: hex(random(32)),
    } }, f.b, f.self.device);
    await crash(f, 'pair', { pair: context.pair_id, packet: hello }, ['auto_group']);
  } finally { f.db.close(); }
  const g = setup();
  try {
    const s = await accepted(g);
    await crash(g, 'pair', { pair: s.pair, packet: s.acceptWire }, ['auto_group', 'auto_notices']);
    g.pairing.receive(s.pair, s.acceptWire);
    const approval = await r7.signMessage('auto-approve', { ...s.acceptance.body, acceptance_hash: codeHash(s.acceptance) }, g.owner);
    await crash(g, 'approve', { sender: g.a.device.id, body: approval }, ['auto_group']);
  } finally { g.db.close(); }
}, 60000);

test('SIGKILL at plan, staged-key, proposal, binding and atomic membership/event/erasure boundaries', async () => {
  const f = setup();
  try {
    const s = await accepted(f); f.pairing.receive(s.pair, s.acceptWire);
    f.auto.approve(f.a.device.id, await r7.signMessage('auto-approve', { ...s.acceptance.body, acceptance_hash: codeHash(s.acceptance) }, f.owner));
    const manager = new MembershipManager(f.store, f.binding, f.self, f.pairing);
    const request = { clientActionId: id(), expectedEpoch: 1, remove: [], pair_id: s.pair };
    await crash(f, 'prepare', { sender: f.a.device.id, body: request }, ['membership_plan', 'auto_group', 'auto_notices']);
    const p = manager.prepare(f.a.device.id, request), plan = p.plan_id, snapshot = f.auto.load(s.group).planRoute!;
    await crash(f, 'snapshot', { kind: 'plan', snapshot, hash: codeHash(snapshot) }, ['auto_snapshot_ack']);
    f.auto.snapshotAck('plan', snapshot, codeHash(snapshot));
    await crash(f, 'stage', { plan }, ['staged_key', 'membership_plan']); manager.stageConnector(plan);
    const body = { plan_id: plan, binding: f.binding, next_epoch: 2, previous: codeHash(f.list), endpoint_id: f.a.device.id, key_id: id(), enc_key: hex(publicKey('X25519', random(32))) };
    const proposal = { body, signature: hex(sign(f.a.signing, cat(domain('key-proposal'), C(body)))) };
    await crash(f, 'propose', { sender: f.a.device.id, plan, proposal }, ['membership_plan', 'auto_group']); manager.propose(f.a.device.id, plan, proposal);
    const current = manager.plan(plan), rotated = [f.self.device, f.a.device].map(d => { const q = current.proposals.find(q => q.body.endpoint_id === d.id)!.body; return { ...d, key_id: q.key_id, enc_key: q.enc_key }; });
    const list = signList({ ...f.list.body, epoch: 2, previous: codeHash(f.list), connector: rotated[0]!, devices: [rotated[1]!, f.b.device].sort((a,b)=>a.id.localeCompare(b.id)) }, 'owner', f.owner);
    const route = f.auto.load(s.group).planRoute!; f.auto.snapshotAck('plan', route, codeHash(route));
    await crash(f, 'bind', { plan, list }, ['auto_group', 'auto_notices']); f.auto.bind(plan, list);
    await crash(f, 'commit', { sender: f.a.device.id, plan, list }, ['list', 'auto_event', 'device_profile', 'auto_group', 'code_pair', 'auto_cleanup', 'membership_plan']);
    const cancel = await r7.signMessage('cancel', { ...r7.MODE, group_id: s.group, binding: f.binding, pair_id: s.pair, transcript_hash: s.acceptance.body.transcript_hash, requester: f.a.device.id, request_id: id(), reason: 'user_cancelled' }, f.a.signing);
    await crash(f, 'cancel', { sender: f.a.device.id, body: cancel }, ['membership_plan', 'auto_group', 'code_pair', 'auto_cleanup']);
  } finally { f.db.close(); }
}, 60000);

test('SIGKILL preserves terminal read seals, event seals, publication and per-recipient ACK accounting', async () => {
  const f = setup();
  try {
    const s = await commitFixture(f), active = loadIdentity(f.store, f.binding);
    const body = { ...r7.MODE, group_id: s.group, binding: f.binding, pair_id: s.pair, transcript_hash: s.acceptance.body.transcript_hash, device_id: f.a.device.id, request_id: id(), recipient: 'predecessor', plan_id: null, plan_start_hash: null, predecessor_epoch: 1, predecessor_hash: codeHash(f.list) };
    const job = { endpoint: f.a.device.id, admission: 'historical', request: await r7.signMessage('evidence-request', body, f.a.signing) };
    await crash(f, 'read', { job }, ['auto_reads']);
    f.auto.accept(f.a.device.id, [r7.MODE.capability]); f.auto.accept(f.b.device.id, [r7.MODE.capability]);
    await crash(f, 'events', {}, ['auto_event', 'auto_event_cursor']); f.auto.queueEvents(active);
    const envelope = f.store.entries<any>(f.binding, 'auto_event')[0]!.value.envelope;
    await crash(f, 'stored', { envelope }, ['auto_event']);
    const ack = { kind: 'delivery_ack', epoch: envelope.header.epoch, sender: active.device.id, through: envelope.header.seq, envelope_id: envelope.header.id, envelope_hash: codeHash(envelope) };
    await crash(f, 'ack', { sender: f.b.device.id, ack }, []);
  } finally { f.db.close(); }
}, 60000);

for (const revisions of [[6, 6], [6, 7], [7, 7]]) test(`two SQLite processes racing endpoints/revisions ${revisions.join('/')} select exactly one durable winner`, async () => {
  const f = setup();
  mkdirSync(scratch, { recursive: true, mode: 0o700 });
  const root = mkdtempSync(join(scratch, 'race-')), path = join(root, 'state.sqlite');
  const children: ReturnType<typeof Bun.spawn>[] = [];
  try {
    f.auto.configure(true, true); f.accept(); const creation = await f.creation(), group = creation.group_id;
    const bundle = f.auto.offer(f.a.device.id, creation, 'wss://mail.test/e2e/v1'); published(f, group);
    const packets = [await packet(f, bundle, revisions[0], f.b), await packet(f, bundle, revisions[1], f.c)];
    f.db.exec(`VACUUM INTO '${path}'`);
    const peers = await Promise.all(revisions.map(async (revision, index) => {
      const input = join(root, `input-${index}.json`);
      writeFileSync(input, JSON.stringify({ path, key: hex(f.key), binding: f.binding, clock: f.clock.id, mono: f.time.mono, now: f.time.wall,
        operation: 'race', args: { group, revision, packet: packets[index] } }), { mode: 0o600 });
      const child = Bun.spawn([process.execPath, join(import.meta.dir, '../support/add-auto-crash-worker.ts'), input], { stdin: 'pipe', stdout: 'pipe', stderr: 'pipe' });
      children.push(child);
      const source = child.stdout.getReader(), errors = new Response(child.stderr).text(), decoder = new TextDecoder();
      let line = '', rest: Uint8Array | undefined;
      while (rest === undefined) {
        const next = await source.read();
        if (next.done) throw new Error(`add-auto-crash worker ${index} closed stdout before ready (exit code ${await child.exited}); stderr: ${JSON.stringify(await errors)}; read so far: ${JSON.stringify(line)}`);
        const end = next.value.indexOf(10);
        line += decoder.decode(end < 0 ? next.value : next.value.subarray(0, end + 1), { stream: true });
        if (end >= 0) rest = next.value.subarray(end + 1);
      }
      expect(line).toBe('ready\n');
      // Bytes the child wrote after `ready\n` are handed to the result loop first.
      const pending = rest.length ? [rest] : [];
      const reader = { read: async () => pending.length ? { done: false as const, value: pending.shift()! } : source.read() };
      return { child, reader, errors };
    }));
    for (const peer of peers) { peer.child.stdin.write('go'); peer.child.stdin.end(); }
    const results = await Promise.all(peers.map(async peer => {
      let result = '';
      while (true) { const next = await peer.reader.read(); if (next.done) break; result += new TextDecoder().decode(next.value); }
      expect(await peer.child.exited).toBe(0); expect(await peer.errors).toBe(''); return result;
    }));
    expect([...results].sort()).toEqual(['lost\n', 'won\n']);
    const winner = results.indexOf('won\n'), db = new Database(path);
    try {
      const store = new E2EStore(db, f.key), groupState = store.get<any>(f.binding, 'auto_group', group);
      expect(groupState.context.selected_revision).toBe(revisions[winner]);
      expect(groupState.context.joiner).toEqual(winner === 0 ? f.b.device : f.c.device);
      expect(groupState.accepted_packet).toBe(codeHash(packets[winner]));
      expect(db.query('PRAGMA integrity_check').get()).toEqual({ integrity_check: 'ok' });
    } finally { db.close(); }
  } finally {
    for (const child of children) { child.kill(); await child.exited; }
    f.db.close(); rmSync(root, { recursive: true, force: true });
  }
}, 15000);


test('SIGKILL atomically records recovery generation, sibling retirement and erasure; committed winner survives', async () => {
  const f = setup();
  try {
    const s = await accepted(f); f.pairing.receive(s.pair, s.acceptWire);
    f.auto.approve(f.a.device.id, await r7.signMessage('auto-approve', { ...s.acceptance.body, acceptance_hash: codeHash(s.acceptance) }, f.owner));
    const m = new MembershipManager(f.store, f.binding, f.self, f.pairing), p = m.prepare(f.a.device.id, { clientActionId: id(), expectedEpoch: 1, remove: [], pair_id: s.pair });
    const route = f.auto.load(s.group).planRoute!; f.auto.snapshotAck('plan', route, codeHash(route)); m.stageConnector(p.plan_id);
    await crash(f, 'fence', {}, ['auto_generation', 'auto_control', 'membership_plan', 'auto_group', 'code_pair', 'auto_cleanup']);
    // Source authority and public snapshots are written with acceptance, rather
    // than being inferred from a mirror ACK after a restart.
    const body = { plan_id: p.plan_id, binding: f.binding, next_epoch: 2, previous: codeHash(f.list), endpoint_id: f.a.device.id,
      key_id: id(), enc_key: hex(publicKey('X25519', random(32))) };
    const proposal = { body, signature: hex(sign(f.a.signing, cat(domain('key-proposal'), C(body)))) };
    await crash(f, 'propose', { sender: f.a.device.id, plan: p.plan_id, proposal }, ['auto_authority', 'auto_group', 'membership_plan']);
  } finally { f.db.close(); }
  const g = setup();
  try { await commitFixture(g); await crash(g, 'fence', {}, ['auto_generation', 'auto_control']); }
  finally { g.db.close(); }
}, 60000);


test('SIGKILL cannot expose no_admissions disposition with unerased sibling secrets or lose its exact keyless candidate',async()=>{
  const f=setup();
  try{
    f.auto.configure(true,true);f.accept();const creation=await f.creation(),group=creation.group_id;
    f.auto.offer(f.a.device.id,creation,'wss://mail.test/e2e/v1');published(f,group);
    const request=await r7.signMessage('cancel',{...r7.MODE,group_id:group,binding:f.binding,pair_id:null,transcript_hash:null,requester:f.a.device.id,request_id:id(),reason:'user_cancelled'},f.a.signing);
    await crash(f,'cancel',{sender:f.a.device.id,body:request},['auto_group','code_pair','auto_cleanup'],(store,recovered)=>{
      const saved=store.get<any>(f.binding,'auto_group',group)!;
      if(!recovered && saved.disposition==='undecided'){
        expect(saved.terminal_seed).not.toBeNull();expect(saved.ticket_seed).not.toBeNull();expect(saved.terminal_candidate).toBeNull();return;
      }
      expect(saved.disposition).toBe('no_admissions');expect(saved.state).toBe('cancelled');expect(saved.terminal_candidate.body.disposition).toBe('no_admissions');
      expect(saved.terminal_released).toBe(false);expect(saved.terminal_seed).toBeNull();expect(saved.ticket_seed).toBeNull();expect(saved.bundle).toBeNull();
      const sibling=store.get<any>(f.binding,'code_pair',saved.route.r6.pair_id)!;
      expect(sibling.ticket_seed).toBeNull();expect(sibling.ticket).toBeNull();expect(sibling.offer).toBeNull();
    });
  }finally{f.db.close();}
},30000);
