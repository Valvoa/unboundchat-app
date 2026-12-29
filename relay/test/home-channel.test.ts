// SPDX-License-Identifier: MIT
import { expect, it } from 'vitest';
import { createDescriptorFrame } from '../src/protocol';
import { connectStockFixtureHermes } from './stock-fixture';
import { enrollGateway } from './helpers';

it('relay home is local topology; stock info has no home configuration and origin sends keep their channel', async () => {
  const gateway = await enrollGateway();
  const home = await gateway.stub.createChannel({ ...gateway.access, displayName: 'Home' });
  const origin = await gateway.stub.createChannel({ ...gateway.access, displayName: 'Job origin' });
  expect(home.home).toBe(true);
  expect(origin.home).toBe(false);
  const hermes = await connectStockFixtureHermes(gateway);
  try {
    hermes.send({ type: 'hello', platform: 'relay', botId: '' });
    expect(await hermes.next()).toEqual(createDescriptorFrame('linked'));
    hermes.send({ type: 'outbound', requestId: 'home-info', action: { op: 'get_chat_info', chat_id: home.channelId } });
    const info = await hermes.next() as any;
    expect(info.result.success).toBe(true);
    expect(info.result.chat_info).not.toHaveProperty('home_channel');
    // A scheduled origin send must never move to the relay's separate home.
    hermes.send({ type: 'outbound', requestId: 'scheduled-result', action: {
      op: 'send', chat_id: origin.channelId, content: 'Scheduled result', metadata: {},
    } });
    expect(await hermes.next()).toMatchObject({ result: { success: true } });
    const events = await gateway.stub.readEvents({ ...gateway.access, afterCursor: 0 });
    expect(events.events.filter(e => e.content === 'Scheduled result')).toMatchObject([{ channelId: origin.channelId }]);
    expect((await gateway.stub.listChannels(gateway.access)).find(c => c.home)?.channelId).toBe(home.channelId);
  } finally { hermes.close(); }
});
