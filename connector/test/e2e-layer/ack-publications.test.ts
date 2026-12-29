// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { AckPublications } from '../../src/e2e/ack-publications';
import { C, hex, random, sha } from '../../src/e2e/crypto';
import { setup } from '../support/add-auto-fixture';

function fixture() {
  const f = setup(), frames: any[] = [], errors: Error[] = [], logs: string[] = [];
  const lane = new AckPublications(async frame => { frames.push(frame); }, error => errors.push(error));
  const envelope = () => f.store.enqueue(f.binding, f.self, { kind: 'delivery_ack', sender: f.a.device.id, epoch: 1, through: 1, envelope_id: hex(random(16)), envelope_hash: hex(random(32)) });
  const receipt = (e: ReturnType<typeof envelope>) => ({ type: 'stored', id: e.header.id, hash: hex(sha(C(e))), expires: 1 });
  return { ...f, frames, errors, logs, lane, envelope, receipt, log: (code: string) => { logs.push(code); }, close() { lane.close(Error('fixture_closed')); f.db.close(); } };
}

test('eight ACKs share one flight window; ninth waits for exact receipt', async () => {
  const f = fixture();
  try {
    const envelopes = Array.from({ length: 9 }, f.envelope);
    for (const e of envelopes.slice(0, 8)) await f.lane.publish(e, f.log);
    let completed = false;
    const ninth = f.lane.publish(envelopes[8]!, f.log).then(() => { completed = true; });
    await Bun.sleep(10); expect(f.frames).toHaveLength(8); expect(completed).toBe(false);
    f.lane.receive(f.receipt(envelopes[0]!)); await ninth; expect(f.frames).toHaveLength(9);
    let joined = false; const join = f.lane.join().then(() => { joined = true; });
    await Bun.sleep(10); expect(joined).toBe(false);
    for (const e of envelopes.slice(1)) f.lane.receive(f.receipt(e));
    await join; expect(f.errors).toHaveLength(0); expect(f.logs.filter(x => x === 'mailbox_ack_publish_ok')).toHaveLength(9);
  } finally { f.close(); }
});

for (const corrupt of ['id', 'hash', 'expires', 'extra', 'error', 'refused']) test(`bad ACK ${corrupt} fences and logs unknown`, async () => {
  const f = fixture();
  try {
    const e = f.envelope(); await f.lane.publish(e, f.log);
    const frame: any = f.receipt(e);
    if (corrupt === 'id') frame.id = hex(random(16));
    if (corrupt === 'hash') frame.hash = hex(random(32));
    if (corrupt === 'expires') frame.expires = 0;
    if (corrupt === 'extra') frame.extra = true;
    if (corrupt === 'error') { frame.type = 'error'; frame.code = 'quota'; }
    if (corrupt === 'refused') { frame.type = 'publish_refused'; frame.code = 'idempotency_conflict'; delete frame.expires; }
    try { f.lane.receive(frame); } catch (error) { expect(error).toBeInstanceOf(Error); }
    await expect(f.lane.join()).rejects.toThrow();
    expect(f.errors).toHaveLength(1);
    expect(f.logs).toContain('mailbox_ack_error_type_native'); expect(f.logs).toContain('mailbox_ack_publish_unknown');
    expect(f.logs).not.toContain('mailbox_ack_publish_timed_out');
    expect(f.store.pendingOutgoing(f.binding, f.self.device.id, 0)).toHaveLength(1);
  } finally { f.close(); }
});

test('duplicate and unrelated traffic do not restart absolute ACK deadline', async () => {
  const f = fixture();
  try {
    const e = f.envelope(); await f.lane.publish(e, f.log, 60);
    await Bun.sleep(25); await f.lane.publish(e, f.log, 15000);
    expect(f.lane.receive({ type: 'wake' })).toBe(false);
    await Bun.sleep(55);
    await expect(f.lane.join()).rejects.toThrow('mailbox_receipt_timeout');
    expect(f.frames).toHaveLength(1); expect(f.errors).toHaveLength(1);
    expect(f.logs).toContain('mailbox_ack_publish_timed_out'); expect(f.logs).not.toContain('mailbox_ack_publish_unknown');
    expect(f.store.pendingOutgoing(f.binding, f.self.device.id, 0)).toHaveLength(1);
  } finally { f.close(); }
});

test('same ACK id with different immutable wire fences', async () => {
  const f = fixture();
  try {
    const e = f.envelope(); await f.lane.publish(e, f.log);
    await expect(f.lane.publish({ ...e, signature: '00'.repeat(64) }, f.log)).rejects.toThrow('mailbox_receipt_mismatch');
    expect(f.errors).toHaveLength(1); expect(f.logs).toContain('mailbox_ack_publish_unknown');
  } finally { f.close(); }
});

test('send failure owns pending join and closes with original error', async () => {
  const f = fixture(), error = Error('synthetic_send_failure');
  const lane = new AckPublications(async () => { throw error; }, e => f.errors.push(e));
  try {
    await expect(lane.publish(f.envelope(), f.log)).rejects.toBe(error);
    await expect(lane.join()).rejects.toBe(error);
    expect(f.errors).toEqual([error]); expect(f.logs).toContain('mailbox_ack_publish_unknown');
  } finally { lane.close(error); f.close(); }
});

test('close releases capacity waiters and rejects future sends', async () => {
  const f = fixture();
  try {
    for (let i = 0; i < 8; i++) await f.lane.publish(f.envelope(), f.log);
    const waiting = f.lane.publish(f.envelope(), f.log), error = Error('mailbox_closed');
    f.lane.close(error);
    await expect(waiting).rejects.toBe(error); await expect(f.lane.publish(f.envelope(), f.log)).rejects.toBe(error);
    expect(f.frames).toHaveLength(8); expect(f.logs.filter(x => x === 'mailbox_ack_publish_unknown')).toHaveLength(8);
  } finally { f.close(); }
});

test('concurrent duplicate capacity waiters send once', async () => {
  const f = fixture();
  try {
    const first = f.envelope(); await f.lane.publish(first, f.log);
    for (let i = 1; i < 8; i++) await f.lane.publish(f.envelope(), f.log);
    const e = f.envelope(), a = f.lane.publish(e, f.log), b = f.lane.publish(e, f.log);
    f.lane.receive(f.receipt(first)); await Promise.all([a, b]);
    expect(f.frames).toHaveLength(9);
  } finally { f.close(); }
});
