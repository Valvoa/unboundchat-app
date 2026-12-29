// SPDX-License-Identifier: MIT
import { expect, spyOn, test } from 'bun:test';
import { setup, packet } from './add-auto-fixture';
import { hostedMailbox } from './hosted-mailbox';
import { MailboxTrustedAddAutoChannel } from '../../src/e2e/trusted-add-auto-channel';
import { WssMailboxClient } from '../../src/e2e/mailbox';
import { HostedE2ERuntime } from '../../src/e2e/hosted-runtime';
import { codeHash, signCodeMessage } from '../../src/e2e/trusted-add-code-wire';
import * as r7 from '../../src/e2e/trusted-add-auto-wire';

export async function autoRelayFixture(database = ':memory:') {
  const f = setup(false, database), host = hostedMailbox(false, true, undefined, true), clients: WssMailboxClient[] = [];
  f.time.wall = Date.now();
  host.box.provision({ binding: f.binding, connector: f.self.device, expires: Date.now() + 600000 });
  const connect = async (identity = f.self) => {
    const client = await WssMailboxClient.connect(host.url, f.binding, identity, undefined, host.cert);
    clients.push(client); return client;
  };
  const registration = await connect();
  await registration.send({ type: 'register', list: f.list }); await registration.receive(); await registration.close();
  const client = await connect(), owner = await connect(f.a);
  let wakes = 0;
  await client.negotiateTrustedAddAuto(true, () => wakes++, code => f.logs.push(code));
  const channel = client.trustedAddAuto!;
  f.auto.configure(true, true); f.accept();
  const origin = new URL(host.url).origin.replace('wss:', 'https:'), creation = await f.creation();
  creation.request = await r7.signMessage('offer-request', { ...creation.request.body, origin, r6_record: { ...creation.request.body.r6_record, origin } }, f.owner);
  creation.r6_request = signCodeMessage('offer-request', { ...creation.r6_request.body, origin }, f.owner);
  const bundle = f.auto.offer(f.a.device.id, creation, host.url), group = creation.group_id;
  await channel.metadata(f.auto);
  const state = f.auto.load(group);
  const publish = { type: 'add_auto_group_put', group_id: group, route_hash: state.route_hash,
    r6_record: { header: state.route.r6.header, nonce: '01'.repeat(12), ciphertext: '02'.repeat(16400) },
    r7_record: { header: state.route.r7.header, nonce: '03'.repeat(12), ciphertext: '04'.repeat(16400) } };
  await owner.send(publish); expect((await owner.receive()).type).toBe('add_auto_group_stored');
  const inspect = async () => {
    await owner.send({ type: 'add_auto_group_inspect', group_id: group, route_hash: state.route_hash });
    let reply; do { reply = await owner.receive(); } while (reply.type === 'add_auto_notice');
    expect(reply.type).toBe('add_auto_group_state');
    await Bun.sleep(2);
  };
  const close = async () => { for (const c of clients) await c.close(); await host.close(); f.db.close(); };
  return { originalSeed: f.auto.load(group).ticket_seed!, f, host, client, owner, channel, group, bundle, inspect, connect, close, wakes: () => wakes };
}

