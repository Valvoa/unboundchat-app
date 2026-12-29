// SPDX-License-Identifier: MIT
import { expect } from 'bun:test';
import { openRpc, rpcDomain, sealRpc } from '../../src/desktop/rpc';
import type { LocalMailbox } from '../../src/e2e/mailbox';
import { C, cat, hex, random, sha, sign } from '../../src/e2e/crypto';
import type { Identity } from '../../src/e2e/wire';
import { desktopAck, type DesktopSetup } from '../../../protocol/reference/ts/desktop-stream';

export async function livePhone(box: LocalMailbox, binding: string, self: Identity, connector: Identity, list: any) {
  const client = await box.connect(binding, self);
  await client.send({ type: 'live_open', extension: 'desktop_stream_v1' }); await client.receive();
  const pins = { binding, epoch: list.body.epoch, list_hash: hex(sha(C(list))), self: self.device, peer: connector.device };
  const channel = hex(random(16)); let sequence = 0;
  return { client, pins,
    packet(operation: string, body: unknown) { return sealRpc(pins, self, { channel, sequence: ++sequence, id: hex(random(16)), operation, body }); },
    async call(operation: string, body: unknown) {
      const packet = this.packet(operation, body), id = openRpc({ ...pins, self: connector.device, peer: self.device }, connector, packet).id;
      await client.send({ type: 'live_send', recipient: connector.device.id, packet }); expect((await client.receive()).type).toBe('live_sent');
      const until = Date.now() + 2500;
      while (Date.now() < until) {
        await client.send({ type: 'live_pull' }); const reply = await client.receive();
        if (reply.packet) { const rpc = openRpc({ ...pins, self: self.device, peer: connector.device }, self, reply.packet); expect(rpc.id).toBe(id); return rpc.body; }
        await Bun.sleep(10);
      }
      throw Error('test_desktop_reply_timeout');
    },
  };
}

export function help(phone: string, binding: string): any {
  return { request_id: 'fixture-help', tool: 'desktop_request_help', phone_id: phone, binding_id: binding, expires_at_ms: Date.now() + 60000, arguments: { expires_at_ms: Date.now() + 60000 } };
}

export async function takeOver(phone: Awaited<ReturnType<typeof livePhone>>, self: Identity, watch: DesktopSetup) {
  await phone.call('ack', { stream: watch.body.stream_id, ack: await desktopAck(watch, self.signing) });
  const review = { binding: watch.body.binding, phone: self.device.id, stream_id: watch.body.stream_id, session_epoch: 2, membership_epoch: watch.body.membership_epoch, list_hash: watch.body.list_hash, expires: watch.body.expires, operation: 'take_over', tier: 3, biometric: true };
  const body = { review, approved_at: Date.now(), expires_at: Date.now() + 20000 };
  const result = await phone.call('request', { help: 'fixture-help', generation: 2, control: true, previous: watch.body.stream_id, proof: { body, signature: hex(sign(self.signing, cat(rpcDomain('takeover'), C(body)))) } });
  expect(result.ok).toBe(true);
  const setup = result.result as DesktopSetup;
  await phone.call('ack', { stream: setup.body.stream_id, ack: await desktopAck(setup, self.signing) });
  return setup;
}

