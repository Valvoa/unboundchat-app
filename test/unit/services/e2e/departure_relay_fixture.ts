// SPDX-License-Identifier: MIT
// Socket-free fake transport backed by the production relay's admission rule.
import { Mailbox } from '../../../../relay/src/mailbox/mailbox';
import { MemoryMailboxStorage } from '../../../../relay/src/mailbox/storage';
import { C, digest } from '../../../../relay/src/mailbox/wire';
console.log = (...args) => console.error(...args);
const input = JSON.parse(Bun.argv[2]!);
const store = new MemoryMailboxStorage(), now = Date.now();
const box = new Mailbox(store, () => now), list = input.list;
const hash = await digest(C(list)), session = 'aa'.repeat(32);
store.put('registry', { provisional: { binding: list.body.binding, connector: list.body.connector, expires: now + 600000 }, list, hash });
store.put(`session:${session}`, { id: session, binding: list.body.binding, endpoint: input.endpoint, expires: now + 600000, epoch: list.body.epoch, listHash: hash });
store.put(`stream:${String(list.body.epoch).padStart(16, '0')}:${input.endpoint}`, input.through);
for (const wire of input.accepted) await box.publish(session, wire);
try {
  const result = await box.publish(session, input.wire);
  process.stdout.write(JSON.stringify(result));
} catch (error) {
  process.stdout.write(JSON.stringify({ type: 'error', code: (error as Error).message }));
}
