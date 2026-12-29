// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { DesktopViewer, desktopHelpHint } from '../../src/desktop/viewer';
import { connectStockDisplay } from '../../src/desktop/stock';
import { cat, unhex, utf8 } from '../../src/e2e/crypto';
import { DesktopCipher, desktopAck, openDesktopSetup, type DesktopFrame, type DesktopSetup } from '../../../protocol/reference/ts/desktop-stream';
import { desktopVectors } from '../../../protocol/reference/ts/desktop-stream-vectors';
import { clientHandshake, fakeStock, serverHandshake } from './fake-stock';
const v = await desktopVectors();
const tick = () => new Promise<void>(resolve => setTimeout(resolve, 10));
async function harness() {
  const stock = fakeStock(); let context = structuredClone(v.context), approved = false, blocked = false, approval: Promise<boolean> | undefined;
  const frames: DesktopFrame[] = [], pauses: boolean[] = [], reviews: unknown[] = [];
  const viewer = new DesktopViewer({ context: () => context, signing: unhex(v.seeds.connector_sign), stock: () => connectStockDisplay(stock.origin, 'fixture', 'public-test-token'), approve: async (review, proof) => { reviews.push(review); return approval ?? (approved && proof === 'fresh-biometric-proof'); }, offer: frame => { if (blocked) return false; frames.push(structuredClone(frame)); return true; }, retire() {}, throttle: pause => pauses.push(pause) });
  const open = await viewer.open();
  async function accept(setup: DesktopSetup) {
    const key = await openDesktopSetup(setup, context, unhex(v.seeds.phone_enc));
    const phone = await DesktopCipher.create(setup.body, key, 'phone'); key.fill(0);
    await viewer.acknowledge(setup.body.stream_id, context.phone.id, await desktopAck(setup, unhex(v.seeds.phone_sign)));
    return phone;
  }
  return { stock, viewer, frames, pauses, reviews, open, accept,
    request(epoch = context.session_epoch + 1) { context = { ...context, session_epoch: epoch }; },
    set approval(value: Promise<boolean>) { approval = value; },
    set approved(value: boolean) { approved = value; }, set blocked(value: boolean) { blocked = value; },
    set context(value: typeof context) { context = value; },
    close() { viewer.close(); stock.close(); },
  };
}
test('help push has attention only; observe consumes ticket locally and Watch drops input', async () => {
  const h = await harness();
  try {
    expect(desktopHelpHint()).toEqual({ notify_class: 'attention' });
    expect(h.open.body.mode).toBe('watch');
    expect(JSON.stringify(h.open)).not.toContain('single-use');
    expect(JSON.stringify(h.open)).not.toContain('test-viewer');
    expect(h.stock.pendingTickets).toBe(0);
    const phone = await h.accept(h.open), handle = h.open.body.stream_id;
    await h.viewer.receive(handle, v.context.phone.id, await phone.seal(cat(clientHandshake, unhex('0401000000000041')), h.viewer.context()));
    await tick(); expect(cat(...h.stock.input)).toEqual(clientHandshake);
    expect(h.stock.calls.map(c => c.method)).toEqual(['display.observe']);
    h.request();
    await expect(h.viewer.takeOver(handle, v.context.phone.id, 'no-proof')).rejects.toThrow('approval_denied');
    expect(h.stock.calls).toHaveLength(1);
  } finally { h.close(); }
});
test('lost control Setup keeps confirmed handle for reconnect and Hand back only', async () => {
  const h = await harness();
  try {
    const oldPhone = await h.accept(h.open), handle = h.open.body.stream_id;
    const oldFrame = await oldPhone.seal(clientHandshake, h.viewer.context());
    h.approved = true; h.request();
    const lost = await h.viewer.takeOver(handle, v.context.phone.id, 'fresh-biometric-proof');
    h.viewer.linkLost();
    expect(h.stock.lease.holder).toBe('human');
    h.request();
    const recovered = await h.viewer.reconnect(handle, v.context.phone.id);
    expect(recovered.body.mode).toBe('watch');
    expect(recovered.body.stream_id).not.toBe(lost.body.stream_id);
    expect(recovered.wrap.ct).not.toBe(lost.wrap.ct);
    const lostKey = await openDesktopSetup(lost, { ...v.context, session_epoch: lost.body.session_epoch }, unhex(v.seeds.phone_enc));
    const recoveredKey = await openDesktopSetup(recovered, { ...v.context, session_epoch: recovered.body.session_epoch }, unhex(v.seeds.phone_enc));
    try { expect(lostKey.every((byte, index) => byte === recoveredKey[index])).toBe(false); }
    finally { lostKey.fill(0); recoveredKey.fill(0); }
    await expect(h.viewer.handBack(handle, '00'.repeat(16))).rejects.toThrow('wrong_phone');
    await expect(h.viewer.receive(handle, v.context.phone.id, oldFrame)).rejects.toThrow('wrong_phone');
    await expect(h.viewer.acknowledge(handle, v.context.phone.id, await desktopAck(h.open, unhex(v.seeds.phone_sign)))).rejects.toThrow('wrong_phone');
    await expect(h.viewer.takeOver(handle, v.context.phone.id, 'fresh-biometric-proof')).rejects.toThrow('wrong_phone');
    expect(h.stock.input).toHaveLength(0);
    await h.viewer.handBack(handle, v.context.phone.id);
    expect(h.stock.lease.holder).toBe('agent');
    expect(h.stock.connections).toBe(1);
    await expect(h.viewer.acknowledge(recovered.body.stream_id, v.context.phone.id, await desktopAck(recovered, unhex(v.seeds.phone_sign)))).rejects.toThrow('desktop_link_lost');
  } finally { h.close(); }
});
test('lost control Setup permits immediate Hand back with confirmed handle', async () => {
  const h = await harness();
  try {
    await h.accept(h.open); h.approved = true; h.request();
    const lost = await h.viewer.takeOver(h.open.body.stream_id, v.context.phone.id, 'fresh-biometric-proof');
    h.viewer.linkLost();
    h.context = { ...v.context, session_epoch: lost.body.session_epoch, now: lost.body.expires };
    await h.viewer.handBack(h.open.body.stream_id, v.context.phone.id);
    expect(h.stock.lease.holder).toBe('agent');
  } finally { h.close(); }
});
test('failed request 10 then reconnect 11 binds Setup to the phone generation', async () => {
  const h = await harness();
  try {
    await h.accept(h.open); h.request(10);
    await expect(h.viewer.takeOver(h.open.body.stream_id, v.context.phone.id, 'no-proof')).rejects.toThrow('approval_denied');
    h.request(11);
    const recovered = await h.viewer.reconnect(h.open.body.stream_id, v.context.phone.id);
    const key = await openDesktopSetup(recovered, { ...v.context, session_epoch: 11 }, unhex(v.seeds.phone_enc));
    key.fill(0);
    expect(recovered.body.session_epoch).toBe(11);
    expect(recovered.body.mode).toBe('watch');
  } finally { h.close(); }
});
test('confirmed recovery handle is replaced only by a valid current Ack', async () => {
  const h = await harness();
  try {
    const oldPhone = await h.accept(h.open);
    const oldFrame = await oldPhone.seal(clientHandshake, h.viewer.context());
    h.approved = true; h.request();
    const pending = await h.viewer.takeOver(h.open.body.stream_id, v.context.phone.id, 'fresh-biometric-proof');
    await expect(h.viewer.acknowledge(pending.body.stream_id, v.context.phone.id, await desktopAck(h.open, unhex(v.seeds.phone_sign)))).rejects.toThrow('invalid_ack');
    h.request();
    const recovered = await h.viewer.reconnect(h.open.body.stream_id, v.context.phone.id);
    const phone = await h.accept(recovered);
    await expect(h.viewer.handBack(h.open.body.stream_id, v.context.phone.id)).rejects.toThrow('wrong_phone');
    h.request();
    await expect(h.viewer.reconnect(h.open.body.stream_id, v.context.phone.id)).rejects.toThrow('wrong_phone');
    await h.viewer.receive(recovered.body.stream_id, v.context.phone.id, await phone.seal(cat(clientHandshake, unhex('0401000000000041')), h.viewer.context()));
    await tick(); expect(cat(...h.stock.input)).toEqual(clientHandshake);
    await expect(h.viewer.receive(recovered.body.stream_id, v.context.phone.id, oldFrame)).rejects.toThrow('wrong_stream');
    await h.viewer.handBack(recovered.body.stream_id, v.context.phone.id);
    expect(h.stock.lease.holder).toBe('agent');
  } finally { h.close(); }
});
test('delayed approval binds its captured request generation and fresh reconnect skips ahead', async () => {
  const h = await harness();
  let decide!: (approved: boolean) => void;
  try {
    await h.accept(h.open); h.request(10);
    h.approval = new Promise<boolean>(resolve => { decide = resolve; });
    const pending = h.viewer.takeOver(h.open.body.stream_id, v.context.phone.id, 'fresh-biometric-proof');
    expect(h.reviews.at(-1)).toMatchObject({ session_epoch: 10 });
    h.request(11); decide(true);
    const control = await pending;
    expect(control.body.session_epoch).toBe(10);
    h.viewer.linkLost();
    const recovered = await h.viewer.reconnect(h.open.body.stream_id, v.context.phone.id);
    expect(recovered.body.session_epoch).toBe(11);
  } finally { decide?.(false); h.close(); }
});
test('invalid request generations cannot rotate keys or call stock', async () => {
  const h = await harness();
  try {
    await h.accept(h.open);
    for (const epoch of [0, -0, -1, NaN, Infinity, 1.5, Number.MAX_SAFE_INTEGER + 1]) {
      h.request(epoch);
      await expect(h.viewer.reconnect(h.open.body.stream_id, v.context.phone.id)).rejects.toThrow('invalid_shape');
    }
    expect(h.stock.calls).toHaveLength(1);
    h.request(11);
    expect((await h.viewer.reconnect(h.open.body.stream_id, v.context.phone.id)).body.session_epoch).toBe(11);
  } finally { h.close(); }
});
test('a fresh request refused while approval is busy also spends its generation', async () => {
  const h = await harness();
  let decide!: (approved: boolean) => void;
  try {
    await h.accept(h.open); h.request(10);
    h.approval = new Promise<boolean>(resolve => { decide = resolve; });
    const pending = h.viewer.takeOver(h.open.body.stream_id, v.context.phone.id, 'fresh-biometric-proof');
    h.request(11);
    await expect(h.viewer.reconnect(h.open.body.stream_id, v.context.phone.id)).rejects.toThrow('desktop_busy');
    decide(false);
    await expect(pending).rejects.toThrow('approval_denied');
    await expect(h.viewer.reconnect(h.open.body.stream_id, v.context.phone.id)).rejects.toThrow('stale_epoch');
    h.request(12);
    expect((await h.viewer.reconnect(h.open.body.stream_id, v.context.phone.id)).body.session_epoch).toBe(12);
  } finally { decide?.(false); h.close(); }
});
test('confirmed recovery handle cannot bypass changed membership', async () => {
  const h = await harness();
  try {
    await h.accept(h.open); h.approved = true; h.request();
    await h.viewer.takeOver(h.open.body.stream_id, v.context.phone.id, 'fresh-biometric-proof');
    h.context = { ...v.context, membership_epoch: v.context.membership_epoch + 1 };
    await expect(h.viewer.handBack(h.open.body.stream_id, v.context.phone.id)).rejects.toThrow('desktop_membership_changed');
    h.request();
    await expect(h.viewer.reconnect(h.open.body.stream_id, v.context.phone.id)).rejects.toThrow('desktop_membership_changed');
    expect(h.stock.lease.holder).toBe('human');
    expect(h.stock.calls.some(call => call.method === 'display.lease.release')).toBe(false);
  } finally { h.close(); }
});
test('recovery cannot move a held viewer onto a new stock control connection', async () => {
  const h = await harness();
  try {
    await h.accept(h.open); h.approved = true; h.request();
    await h.viewer.takeOver(h.open.body.stream_id, v.context.phone.id, 'fresh-biometric-proof');
    h.viewer.close(); h.request();
    await expect(h.viewer.reconnect(h.open.body.stream_id, v.context.phone.id)).rejects.toThrow('stock_link_lost');
    await expect(h.viewer.handBack(h.open.body.stream_id, v.context.phone.id)).rejects.toThrow('stock_link_lost');
    expect(h.stock.connections).toBe(1);
    expect(h.stock.lease.holder).toBe('human');
    expect(h.stock.calls.some(call => call.method === 'display.lease.release')).toBe(false);
  } finally { h.close(); }
});
test('failed authenticated generations stay spent and cannot repeat approval', async () => {
  const h = await harness();
  try {
    const phone = await h.accept(h.open), handle = h.open.body.stream_id;
    h.request(10);
    await expect(h.viewer.takeOver(handle, v.context.phone.id, 'no-proof')).rejects.toThrow('approval_denied');
    h.approved = true;
    await expect(h.viewer.takeOver(handle, v.context.phone.id, 'fresh-biometric-proof')).rejects.toThrow('stale_epoch');
    await expect(h.viewer.reconnect(handle, v.context.phone.id)).rejects.toThrow('stale_epoch');
    expect(h.reviews).toHaveLength(1);
    expect(h.stock.calls).toHaveLength(1);
    // Spending a failed request number does not change the active cipher's epoch.
    await h.viewer.receive(handle, v.context.phone.id, await phone.seal(clientHandshake, { ...v.context, session_epoch: h.open.body.session_epoch }));
    h.request(12);
    const control = await h.viewer.takeOver(handle, v.context.phone.id, 'fresh-biometric-proof');
    expect(control.body.session_epoch).toBe(12);
    expect(h.reviews.at(-1)).toMatchObject({ session_epoch: 12 });
    h.request(11);
    await expect(h.viewer.reconnect(handle, v.context.phone.id)).rejects.toThrow('stale_epoch');
    await h.viewer.handBack(handle, v.context.phone.id);
  } finally { h.close(); }
});
test('Take over needs approval AND confirmed lease; drop keeps lease; Hand back releases', async () => {
  const h = await harness();
  try {
    let phone = await h.accept(h.open), handle = h.open.body.stream_id;
    await h.viewer.receive(handle, v.context.phone.id, await phone.seal(clientHandshake, h.viewer.context()));
    h.approved = true; h.stock.denyAcquire = true;
    h.request();
    await expect(h.viewer.takeOver(handle, v.context.phone.id, 'fresh-biometric-proof')).rejects.toThrow('stock_lease_unconfirmed');
    expect(h.stock.lease.holder).toBe('agent');
    h.stock.denyAcquire = false;
    h.request();
    const control = await h.viewer.takeOver(handle, v.context.phone.id, 'fresh-biometric-proof');
    expect(control.body.mode).toBe('control'); expect(control.wrap.ct).not.toBe(h.open.wrap.ct);
    expect(h.reviews[0]).toMatchObject({ tier: 3, biometric: true, phone: v.context.phone.id, stream_id: handle });
    phone = await h.accept(control); handle = control.body.stream_id;
    await h.viewer.receive(handle, v.context.phone.id, await phone.seal(cat(clientHandshake, unhex('0401000000000041')), h.viewer.context()));
    await tick(); expect(cat(...h.stock.input)).toEqual(cat(clientHandshake, clientHandshake, unhex('0401000000000041')));
    h.viewer.linkLost(); await tick();
    expect(h.stock.lease.holder).toBe('human'); expect(h.stock.closes).toContain(1011);
    h.request();
    const reconnected = await h.viewer.reconnect(handle, v.context.phone.id);
    expect(reconnected.body.mode).toBe('watch'); expect(reconnected.body.session_epoch).toBeGreaterThan(control.body.session_epoch);
    expect(h.stock.connections).toBe(1);
    expect(h.stock.calls.every(c => c.connection === 1)).toBe(true);
    expect(h.stock.calls.filter(c => c.method === 'display.observe').at(-1)!.params.viewer_id).toBe(h.stock.calls.find(c => c.method === 'display.lease.acquire')!.params.viewer_id);
    await h.viewer.handBack(reconnected.body.stream_id, v.context.phone.id);
    expect(h.stock.lease.holder).toBe('agent');
    expect(h.stock.calls.at(-1)!.method).toBe('display.lease.release');
  } finally { h.close(); }
});
test('wrong phone and membership change fence input and reconnect', async () => {
  const h = await harness();
  try {
    const phone = await h.accept(h.open), frame = await phone.seal(clientHandshake, h.viewer.context());
    await expect(h.viewer.receive(h.open.body.stream_id, '00'.repeat(16), frame)).rejects.toThrow('wrong_phone');
    h.context = { ...v.context, membership_epoch: 8 };
    await expect(h.viewer.receive(h.open.body.stream_id, v.context.phone.id, frame)).rejects.toThrow('desktop_membership_changed');
    await expect(h.viewer.reconnect(h.open.body.stream_id, v.context.phone.id)).rejects.toThrow('desktop_membership_changed');
    expect(h.stock.input).toHaveLength(0);
  } finally { h.close(); }
});
test('blocked live lane pauses reads and retries exact bytes without gaps', async () => {
  const h = await harness();
  try {
    const phone = await h.accept(h.open);
    h.blocked = true; await h.viewer.read();
    expect(h.frames).toHaveLength(0); expect(h.pauses).toContain(true);
    await expect(h.viewer.read()).rejects.toThrow('desktop_backpressure');
    h.blocked = false; await h.viewer.flushOutput();
    expect(await phone.open(h.frames[0]!, h.viewer.context())).toEqual(serverHandshake);
    const bell = Uint8Array.of(2); h.stock.emit(bell); await tick(); await h.viewer.read();
    expect(await phone.open(h.frames[1]!, h.viewer.context())).toEqual(bell);
    expect(h.frames.map(f => f.header.sequence)).toEqual([1, 2]);
  } finally { h.close(); }
});
test('clipboard bytes never leave the output gate', async () => {
  const h = await harness();
  try {
    const phone = await h.accept(h.open); await h.viewer.read();
    const secret = utf8('PRIVATE_CLIPBOARD_CANARY'), header = new Uint8Array(8); header[0] = 3; new DataView(header.buffer).setInt32(4, secret.length);
    h.stock.emit(cat(header, secret, Uint8Array.of(2))); await tick(); await h.viewer.read();
    expect(await phone.open(h.frames[0]!, h.viewer.context())).toEqual(serverHandshake);
    expect(await phone.open(h.frames[1]!, h.viewer.context())).toEqual(Uint8Array.of(2));
  } finally { h.close(); }
});
test('takeover can interrupt an idle output read; late work cannot revive the old stream', async () => {
  const h = await harness();
  try {
    await h.accept(h.open); await h.viewer.read();
    const idle = h.viewer.read().then(() => 'unexpected', (error: Error) => error.message);
    h.approved = true;
    h.request();
    const control = await h.viewer.takeOver(h.open.body.stream_id, v.context.phone.id, 'fresh-biometric-proof');
    expect(await idle).toBe('desktop_reconnect_required');
    expect(control.body.mode).toBe('control');
    expect(h.stock.lease.holder).toBe('human');
    await h.accept(control);
    await h.viewer.read();
  } finally { h.close(); }
});
test('expired stream blocks frames but still permits explicit Hand back', async () => {
  const h = await harness();
  try {
    await h.accept(h.open); h.approved = true;
    h.request();
    const control = await h.viewer.takeOver(h.open.body.stream_id, v.context.phone.id, 'fresh-biometric-proof');
    const phone = await h.accept(control);
    h.context = { ...v.context, now: control.body.expires };
    await expect(h.viewer.receive(control.body.stream_id, v.context.phone.id, await phone.seal(clientHandshake, { ...v.context, session_epoch: control.body.session_epoch }))).rejects.toThrow('stream_expired');
    expect(h.stock.lease.holder).toBe('human');
    await h.viewer.handBack(control.body.stream_id, v.context.phone.id);
    expect(h.stock.lease.holder).toBe('agent');
  } finally { h.close(); }
});
test('old Ack cannot reopen a dropped or replaced stream', async () => {
  const h = await harness();
  try {
    const ack = await desktopAck(h.open, unhex(v.seeds.phone_sign));
    await h.viewer.acknowledge(h.open.body.stream_id, v.context.phone.id, ack);
    await expect(h.viewer.acknowledge(h.open.body.stream_id, v.context.phone.id, ack)).rejects.toThrow('replay_rejected');
    h.viewer.linkLost();
    await expect(h.viewer.acknowledge(h.open.body.stream_id, v.context.phone.id, ack)).rejects.toThrow('desktop_link_lost');
    h.request();
    const next = await h.viewer.reconnect(h.open.body.stream_id, v.context.phone.id);
    await expect(h.viewer.acknowledge(next.body.stream_id, v.context.phone.id, ack)).rejects.toThrow('invalid_ack');
    await expect(h.viewer.acknowledge(h.open.body.stream_id, v.context.phone.id, ack)).rejects.toThrow('wrong_phone');
  } finally { h.close(); }
});
test('a sequence gap retires the live lane instead of buffering or repairing through chat', async () => {
  const h = await harness();
  try {
    const phone = await h.accept(h.open);
    await phone.seal(clientHandshake, h.viewer.context());
    const gap = await phone.seal(unhex('03010000000003200258'), h.viewer.context());
    await expect(h.viewer.receive(h.open.body.stream_id, v.context.phone.id, gap)).rejects.toThrow('sequence_gap');
    await expect(h.viewer.receive(h.open.body.stream_id, v.context.phone.id, gap)).rejects.toThrow('desktop_not_ready');
    expect(h.stock.input).toHaveLength(0);
  } finally { h.close(); }
});
