// SPDX-License-Identifier: MIT
import { expect, spyOn, test } from "bun:test";
import { createIdentity } from "../../src/e2e/pairing";
import { WssMailboxClient } from "../../src/e2e/mailbox";
import { hostedMailbox } from "../support/hosted-mailbox";
import { MailboxTrustedAddCodeChannel } from "../../src/e2e/trusted-add-code-channel";
import { hex, publicKey, random } from "../../src/e2e/crypto";
import { signList } from "../../src/e2e/wire";
const id = () => hex(random(16));

test.each(["unsupported", "disabled", "supported", "wrong revision", "missing channel"])("r6 WSS channel negotiation: %s", async mode => {
  const host = hostedMailbox(), self = createIdentity(), a = createIdentity(true), owner = random(32), binding = "gw-code-negotiation", logs: string[] = [];
  let client: WssMailboxClient | undefined;
  try {
    const list = signList({ v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: hex(publicKey("Ed25519", owner)), connector: self.device, devices: [a.device] }, "owner", owner);
    host.box.provision({ binding, connector: self.device, expires: Date.now() + 600000 });
    client = await WssMailboxClient.connect(host.url, binding, self, undefined, host.cert, "hosted");
    await client.send({ type: "register", list }); await client.receive();
    if (mode !== "unsupported") host.fault((_endpoint, input) => {
      if (input.type === "add_code_subscribe" && mode === "disabled") return { type: "error", code: "not_found" };
      if (input.type === "add_code_subscribe") return { type: "add_code_ready", revision: mode === "wrong revision" ? 5 : 6, channels: mode === "missing channel" ? ["ticket", "status"] : ["ticket", "status", "survivor_evidence"] };
      if (input.type === "add_code_ticket_register") return { type: "add_code_ticket_registered", ticket_id: input.ticket_id };
    });
    if (mode === "wrong revision" || mode === "missing channel") {
      await expect(client.negotiateTrustedAddCode(c => logs.push(c))).rejects.toThrow();
      expect(client.trustedAddCode).toBeUndefined(); expect(logs).toContain("trusted_add_code_negotiation_failed");
    } else {
      expect(await client.negotiateTrustedAddCode(c => logs.push(c))).toBe(mode === "supported");
      if (mode === "supported") {
        expect(client.trustedAddCode?.revision).toBe(6);
        await client.trustedAddCode!.register({ pair_id: id(), ticket_id: id(), expires: Date.now() + 600000, header: { synthetic: true } });
        expect(logs).toContain("trusted_add_code_route_ok");
      } else {
        expect(client.trustedAddCode).toBeUndefined(); expect(logs).toContain("trusted_add_code_relay_disabled");
      }
    }
  } finally { await client?.close(); await host.close(); }
});

test("r6 adapter reports relay refusal codes without claiming a completed route", async () => {
  const logs: string[] = [];
  const channel = new MailboxTrustedAddCodeChannel(async () => {
    queueMicrotask(() => channel.receive({ type: "error", code: "quota_exceeded" }));
  }, code => logs.push(code));
  try {
    await expect(channel.register({ pair_id: id(), ticket_id: id(), expires: Date.now() + 600000, header: {} })).rejects.toThrow("quota_exceeded");
    expect(logs).toContain("trusted_add_code_relay_quota_exceeded");
    expect(logs).toContain("trusted_add_code_channel_delivery_unknown");
  } finally { channel.close(); }
});


test("r6 lost route acknowledgement fences late receipts and leaves the mutation unknown", async () => {
  const logs: string[] = [], aborted: Error[] = [], timeout = globalThis.setTimeout;
  const timers = spyOn(globalThis, "setTimeout").mockImplementation(((callback: (...args: any[]) => void, delay?: number, ...args: any[]) => timeout(callback, delay === 15000 ? 1 : delay, ...args)) as typeof setTimeout);
  const channel = new MailboxTrustedAddCodeChannel(async () => {}, code => logs.push(code), error => aborted.push(error));
  try {
    const route = { pair_id: id(), ticket_id: id(), expires: Date.now() + 600000, header: {} };
    await expect(channel.register(route)).rejects.toThrow("mailbox_timeout_unknown");
    expect(aborted.map(error => error.message)).toEqual(["mailbox_timeout_unknown"]);
    expect(logs).toContain("trusted_add_code_channel_delivery_unknown"); expect(logs).toContain("trusted_add_code_channel_fenced");
    expect(channel.receive({ type: "add_code_ticket_registered", ticket_id: route.ticket_id })).toBe(false);
    await expect(channel.register(route)).rejects.toThrow("mailbox_closed");
  } finally { timers.mockRestore(); channel.close(); }
});
