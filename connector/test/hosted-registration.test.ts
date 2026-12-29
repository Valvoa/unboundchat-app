// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { hostedGenesis } from "../src/e2e/hosted-registration";
import type { MailboxClient } from "../src/e2e/mailbox";
const v = await Bun.file(new URL("../../protocol/vectors/boot-pairing-v1.json", import.meta.url)).json();

test("hosted registration waits for server commit before closing its socket", async () => {
  let installed = false, registrations = 0, closes = 0;
  const log: string[] = [];
  const connect = async (): Promise<MailboxClient> => {
    let operation: string | undefined;
    return {
      async send(frame) { operation = frame.type as string; if (operation === "register") registrations++; },
      async receive() {
        if (operation === "register") { await Bun.sleep(5); installed = true; throw Error("mailbox_closed"); }
        if (!installed) throw Error("forbidden");
        return { type: "list_batch", lists: [v.commit.list], more: false };
      },
      async close() { if (operation === "register") expect(installed).toBe(true); closes++; },
    };
  };
  const client = await hostedGenesis(connect, v.commit.list, code => log.push(code));
  expect(registrations).toBe(1); expect(closes).toBe(1);
  expect(log).toContain("boot_registration_unknown"); expect(log).toContain("boot_registration_ok");
  await client.close();
});
test("registration timeout stays unknown until the exact signed list is recovered", async () => {
  let connections = 0;
  const logs: string[] = [];
  const client = await hostedGenesis(async () => {
    const first = ++connections === 1;
    return { async send() {}, receive: () => first ? new Promise(() => {}) : Promise.resolve({ type: "list_batch", lists: [v.commit.list], more: false }), async close() {} };
  }, v.commit.list, code => logs.push(code), false, 5);
  expect(logs).toContain("boot_registration_unknown"); expect(logs).toContain("boot_registration_ok");
  await client.close();
});
test("an acknowledged registration is not repeated on renewal", async () => {
  const sent: unknown[] = [];
  await (await hostedGenesis(async () => ({ async send(frame) { sent.push(frame); }, async receive() { return { type: "list_batch", lists: [v.commit.list], more: false }; }, async close() {} }), v.commit.list, () => {}, true)).close();
  expect(sent).toEqual([{ type: "lists", after_epoch: 0, limit: 1 }]);
});
test("wrong or incomplete genesis closes the connection and logs rejection", async () => {
  const logs: string[] = []; let closed = false;
  await expect(hostedGenesis(async () => ({ async send() {}, async receive() { return { type: "list_batch", lists: [], more: false }; }, async close() { closed = true; } }), v.commit.list, code => logs.push(code), true)).rejects.toThrow("boot_registration_mismatch");
  expect(closed).toBe(true); expect(logs).toContain("boot_registration_failed");
});
