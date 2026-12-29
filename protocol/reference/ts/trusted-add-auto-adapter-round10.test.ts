// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { C, unhex, cat, hex, sign } from './crypto';
import * as r7 from './trusted-add-auto';
import * as adapter from './trusted-add-auto-adapter';
import * as terminal from './trusted-add-auto-terminal';
import * as loser from './trusted-add-auto-loser';
import type { PacketDisposition } from './trusted-add-auto-terminal';
import { buildLoserVectors } from './trusted-add-auto-loser-vectors';

const vectors = await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7-adapter.json', import.meta.url)).json();
const frozen = await Bun.file(new URL('../../vectors/trusted-add-auto-v1-r7.json', import.meta.url)).json();
const f = vectors.group_terminal;
// Both real requests use the terminal-key-committed Ticket. The losing B has
// received neither Context nor its sealed refusal when group termination runs.
const race = await buildLoserVectors(f.route, { ...frozen, ticket: f.ticket,
  ticket_request: f.request, hpke: [{ id: 'ticket_request', packet: f.anchor.packet }] });

for (const state of ['cancelled', 'expired'] as const) {
  test(`round 10 regression: withheld loser result cannot be replaced by ${state} group notice`, async () => {
    const now = state === 'cancelled' ? frozen.now : f.ticket.expires;
    const notice = await terminal.prepareTerminalNotice(f.ticket, unhex(f.seed), state, now);
    // Model the atomic reservation/all-seals journal, then a process restart.
    const saved = JSON.parse(new TextDecoder().decode(C({ generation: 9, state: 'live', notice: null,
      group_id: f.ticket.group_id, ticket_hash: f.anchor.ticket_hash,
      disposition: 'packet_outcomes', admission_count: 2, reservation: race.frozen_winner_packet_hash,
      context: { packet_hash: race.frozen_winner_packet_hash }, packet_work: 0,
      packet_outcomes: [race.store.value] })));
    const anchor = await terminal.saveTerminalAnchor(f.ticket, race.entries[1].packet);
    const replacement = await terminal.terminalTransaction(saved, notice, 9).then(async journal => {
      const response = await terminal.terminalResponse(journal.notice, anchor.packet, now);
      const verified = await terminal.verifyGroupTerminal(response, anchor);
      // B cannot know its withheld disposition. Safety must come from C's
      // issuance branch, not a relay check or an already verified refusal at B.
      return terminal.projectGroupTerminal(verified, 9, 9, 'unresolved');
    }, error => {
      expect(error.message).toBe('packet_outcome_exists');
      return null;
    });
    expect(replacement).toBeNull();
    expect(saved.notice).toBeNull();
    const refusal = await loser.openTicketRefusal(race.store.value.packet, f.ticket, anchor.packet,
      race.request, unhex(race.device_seed));
    expect(loser.projectTicketRefusal(refusal, anchor.packet_hash, 9, 9)).toEqual(race.projection);
  });
}

test('round 10 regression: projection rejects known packet dispositions before erasure', async () => {
  const verified = await terminal.verifyGroupTerminal(f.scenarios[0].response.value, f.anchor);
  for (const disposition of ['admitted', 'reserved', 'refused', 'committed'] as PacketDisposition[]) {
    expect(() => terminal.projectGroupTerminal(verified, 9, 9, disposition)).toThrow('packet_outcome_exists');
  }
});

const live = () => ({ generation: 9, state: 'live', notice: null, group_id: f.ticket.group_id,
  ticket_hash: f.anchor.ticket_hash, disposition: 'undecided', admission_count: 0, reservation: null, context: null, packet_work: 0, packet_outcomes: [] });

test('round 10: terminal branch is irreversible even when R lies about an empty inbox', async () => {
  const notice = f.scenarios[0].notice.value;
  const admitted = terminal.packetDispositionTransaction(live(), 1, 9);
  expect(admitted.erase_terminal_key).toBe(true);
  await expect(terminal.terminalTransaction(admitted, notice, 9)).rejects.toThrow('packet_outcome_exists');
  // Zero C admissions alone is not permission to change the disposition back.
  await expect(terminal.terminalTransaction({ ...admitted, admission_count: 0 }, notice, 9)).rejects.toThrow('packet_outcome_exists');
  const journal = await terminal.terminalTransaction(live(), notice, 9);
  expect(() => terminal.packetDispositionTransaction(journal, 1, 9)).toThrow('packet_outcome_exists');
  const restored = JSON.parse(new TextDecoder().decode(C(journal)));
  expect(() => terminal.packetDispositionTransaction(restored, 2, 9)).toThrow('packet_outcome_exists');
  // A lying empty R ACK cannot revive the losing-result branch at C.
  expect(await terminal.releaseTerminalNotice(restored, f.route, f.fence.value, 9)).toEqual(notice);
  await expect(terminal.releaseTerminalNotice(admitted, f.route, f.fence.value, 9)).rejects.toThrow('packet_outcome_exists');
});

test('round 10: missing legacy journals, isolated Context, work and results all deny candidate issuance', async () => {
  const notice = f.scenarios[0].notice.value;
  for (const change of [{ context: { packet_hash: race.frozen_winner_packet_hash } }, { packet_work: 1 },
    { reservation: race.frozen_winner_packet_hash }, { packet_outcomes: [race.store.value] },
    { admission_count: 1 }, { disposition: undefined }, { context: undefined }, { packet_work: undefined }]) {
    await expect(terminal.terminalTransaction({ ...live(), ...change }, notice, 9)).rejects.toThrow('packet_outcome_exists');
  }
  const journal = await terminal.terminalTransaction(live(), notice, 9);
  await expect(terminal.releaseTerminalNotice(journal, vectors.route, f.fence.value, 9)).rejects.toThrow('scope_mismatch');
});

test('round 10: lifetime fence rejects admitted packets after queue cleanup, including the r6 sibling', async () => {
  const journal = await terminal.terminalTransaction(live(), f.scenarios[0].notice.value, 9);
  for (const revision of [6, 7]) {
    // Only the durable lifetime summary survives; current queue/ciphertext is empty.
    const summary = JSON.parse(JSON.stringify({ through: 1, inbox_hash: await r7.hash([
      { admission: 1, revision, packet_hash: race.entries[0].packet_hash }]) }));
    const fence = await terminal.terminalFence(f.route, summary);
    await expect(terminal.releaseTerminalNotice(journal, f.route, fence, 9)).rejects.toThrow('packet_outcome_exists');
    await expect(terminal.checkTerminalStore(f.route, f.scenarios[0].store.value, f.ticket.expires, fence))
      .rejects.toThrow('packet_outcome_exists');
  }
  await expect(terminal.terminalFence(f.route, { through: 0, inbox_hash: '00'.repeat(32) })).rejects.toThrow('scope_mismatch');
});

test('round 10: empty fence release is keyless, correlated and replayable after erasure/restart', async () => {
  const journal = await terminal.terminalTransaction(live(), f.scenarios[0].notice.value, 9);
  const restored = JSON.parse(new TextDecoder().decode(C(journal)));
  const request = { type: 'add_auto_rpc', request_id: 'af'.repeat(16), frame: f.fence_request.value };
  const reply = { type: 'add_auto_rpc_result', request_id: request.request_id, response: f.fence.value };
  adapter.checkRpcReply(reply, request.request_id, 'add_auto_terminal_fenced', { group_id: f.route.group_id });
  expect(() => adapter.checkRpcReply(reply, 'ae'.repeat(16), 'add_auto_terminal_fenced', {})).toThrow('receipt_mismatch');
  expect(() => adapter.checkRecoveryCommand(request.frame, { group: true })).not.toThrow();
  expect(() => adapter.checkRecoveryCommand(request.frame, { group: false })).toThrow('unavailable');
  const notice = await terminal.releaseTerminalNotice(restored, f.route, reply.response, 9);
  expect(await terminal.releaseTerminalNotice(restored, f.route, reply.response, 9)).toEqual(notice);
  for (const change of [{ route_hash: 'ab'.repeat(32) }, { group_id: 'ab'.repeat(16) }, { inbox_hash: 'ab'.repeat(32) }]) {
    await expect(terminal.releaseTerminalNotice(restored, f.route, { ...reply.response, ...change }, 9)).rejects.toThrow('scope_mismatch');
  }
  await expect(terminal.releaseTerminalNotice(restored, f.route, reply.response, 10)).rejects.toThrow('receipt_mismatch');
});

test('round 10: old broad notice and readiness cannot satisfy the signed disposition constraint', async () => {
  const original = f.scenarios[0].notice.value;
  const { disposition, ...body } = original.body;
  const broad = { ...original, body, signature: hex(await sign(unhex(f.seed), cat(r7.A7('group-terminal'), C(body)))) };
  await expect(terminal.verifyGroupTerminal({ ...f.scenarios[0].response.value, notice: broad }, f.anchor)).rejects.toThrow('invalid_shape');
  for (const value of ['packet_outcomes', 'reserved', null]) {
    const changed = { ...original, body: { ...original.body, disposition: value } };
    await expect(terminal.verifyGroupTerminal({ ...f.scenarios[0].response.value, notice: changed }, f.anchor)).rejects.toThrow('scope_mismatch');
  }
  const tampered = { ...original, signature: broad.signature };
  await expect(terminal.verifyGroupTerminal({ ...f.scenarios[0].response.value, notice: tampered }, f.anchor)).rejects.toThrow('invalid_signature');
  for (const type of ['add_auto_terminal_probe', 'add_auto_terminal_ready']) {
    expect(() => adapter.checkFrame({ type, revision: 7 })).toThrow('invalid_shape');
  }
  for (const item of [f.fence_request, f.fence]) {
    expect(hex(C(item.value))).toBe(item.canonical);
    expect(await r7.hash(item.value)).toBe(item.hash);
    expect(() => adapter.checkFrame({ ...item.value, extra: true })).toThrow('invalid_shape');
  }
  expect(hex(C(f.nonempty_fence.value))).toBe(f.nonempty_fence.canonical);
  expect(await r7.hash(f.nonempty_fence.value)).toBe(f.nonempty_fence.hash);
  const journal = await terminal.terminalTransaction(live(), original, 9);
  await expect(terminal.releaseTerminalNotice(journal, f.route, f.nonempty_fence.value, 9)).rejects.toThrow('packet_outcome_exists');
});
