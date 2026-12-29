// SPDX-License-Identifier: MIT
import { CloudBindingPlan } from "../../src/grants/cloud-plan";
import { paidCloudGrant } from "../cloud-grant-fixture";
import { expect, it } from "vitest";
import { env, runInDurableObject } from "cloudflare:test";
import { Mailbox } from "../../src/mailbox/mailbox";
import { SqlMailboxStorage } from "../../src/mailbox/storage";
import { DeviceKeyAuthProvider } from "../../src/mailbox/auth";
import { fixture, signature } from "../mailbox-fixture";
import { C, canonical, randomHex } from "../../src/mailbox/wire";

it("F_APP_OFFLINE: Paid seven-day clock gap retains exact ciphertext in reopened DO SQL", async () => {
  const f = await fixture();
  await runInDurableObject(env.GATEWAY_RELAY.getByName(f.binding), async (_instance, state) => {
    let now = Date.now();
    const open = () => new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
    let store = open(), box = new Mailbox(store, () => now, new CloudBindingPlan(store, () => now, "on"));
    box.provision({ binding: f.binding, connector: f.connector.device, expires: now + 600000 });
    async function auth(who: typeof f.connector) {
      const provider = new DeviceKeyAuthProvider(store, () => now);
      const challenge = await provider.challenge("https://relay.test", f.binding, who.device.id);
      return box.authenticate({ type: "auth", provider: "device-key", challenge, token: null, signature: await signature(who.signing, "transport-auth", challenge) }, randomHex(16), "https://relay.test", provider);
    }
    const bootstrap = await auth(f.connector);
    await box.register(bootstrap.id, f.list);
    const sender = await auth(f.connector), envelope = await f.envelope();
    box.plan.record(paidCloudGrant(Math.floor(now / 1000)));
    const stored = await box.publish(sender.id, envelope);
    expect(stored.type).toBe("stored");
    now += 7 * 86400000;
    store = open(); box = new Mailbox(store, () => now, new CloudBindingPlan(store, () => now, "on"));
    box.sweep();
    const receiver = await auth(f.a);
    const batch = box.fetch(receiver.id, 1, f.connector.device.id, 0, 100);
    expect(batch.envelopes.map(e => e.header.id)).toEqual([envelope.header.id]);
    expect(canonical(batch.envelopes[0])).toBe(canonical(envelope));
    expect(C(batch).length).toBeGreaterThan(0);
    // Clock rollback cannot make a stored identity new again.
    now -= 86400000;
    const senderAgain = await auth(f.connector);
    expect(await box.publish(senderAgain.id, envelope)).toEqual(stored);
    expect(box.fetch(receiver.id, 1, f.connector.device.id, 0, 100).envelopes).toHaveLength(1);
  });
});

for (const elapsed of [-86400000, -300000, -1, 0, 59999, 60000, 300000, 86400000]) {
  it(`F_AUTH_CLOCK_${elapsed}: independent mailbox clock enforces expiry across reopened SQL`, async () => {
    const f = await fixture();
    await runInDurableObject(env.GATEWAY_RELAY.getByName(f.binding), async (_instance, state) => {
      const issued = 1700000000000;
      let now = issued;
      const open = () => new SqlMailboxStorage(state.storage.sql, work => state.storage.transactionSync(work));
      const store = open(), box = new Mailbox(store, () => now);
      box.provision({ binding: f.binding, connector: f.connector.device, expires: now + 600000 });
      let provider = new DeviceKeyAuthProvider(store, () => now);
      const challenge = await provider.challenge("https://relay.test", f.binding, f.connector.device.id);
      const proof = { type: "auth" as const, provider: "device-key" as const, challenge, token: null, signature: await signature(f.connector.signing, "transport-auth", challenge) };
      now = issued + elapsed;
      provider = new DeviceKeyAuthProvider(open(), () => now);
      if (elapsed < 0 || elapsed >= 60000) {
        await expect(provider.verify(proof, now)).rejects.toThrow("unauthenticated");
        expect(store.get(`challenge:${challenge.nonce}`)).toEqual(challenge);
      } else {
        expect((await provider.verify(proof, now)).endpoint).toBe(f.connector.device.id);
        // Moving the wall clock back cannot resurrect the consumed nonce.
        now = issued; provider = new DeviceKeyAuthProvider(open(), () => now);
        await expect(provider.verify(proof, now)).rejects.toThrow("unauthenticated");
        expect(store.get(`challenge:${challenge.nonce}`)).toBeUndefined();
      }
    });
  });
}
