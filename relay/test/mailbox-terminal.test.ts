// SPDX-License-Identifier: MIT
import { env } from "cloudflare:test";
import { expect, it, vi } from "vitest";
import { DeviceKeyAuthProvider } from "../src/mailbox/auth";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import { MailboxTransport } from "../src/mailbox/transport";
import { MailboxError, randomHex } from "../src/mailbox/wire";
import { fixture, signature, transportSocket } from "./mailbox-fixture";

async function connectedTransport() {
  const f = await fixture();
  const storage = new MemoryMailboxStorage();
  const alarm = vi.fn(async (_at: number | null) => {});
  const transport = new MailboxTransport(storage, { accept() {}, sockets: () => [], alarm, sendWake: async () => true }, env);
  transport.box.provision({ binding: f.binding, connector: f.connector.device, expires: Date.now() + 600000 });
  const provider = new DeviceKeyAuthProvider(storage);
  async function connect() {
    const origin = "https://relay.test";
    const challenge = await provider.challenge(origin, f.binding, f.connector.device.id);
    return transport.box.authenticate({ type: "auth", provider: "device-key", challenge, token: null,
      signature: await signature(f.connector.signing, "transport-auth", challenge) }, randomHex(16), origin, provider);
  }
  await transport.box.register((await connect()).id, f.list);
  return { f, transport, alarm, session: await connect() };
}

it.each([false, true])("sends one publish terminal when alarm maintenance fails (P6 %s)", async p6 => {
  const { f, transport, alarm, session } = await connectedTransport();
  const peer = transportSocket({ message(socket, message) {
    if (p6) socket.serializeAttachment({ ...socket.deserializeAttachment(), publishRefusal: 1 });
    return transport.message(socket, message);
  } }, session);
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  try {
    alarm.mockRejectedValueOnce(Error("private-alarm-detail"));
    const envelope = await f.envelope();
    await peer.publish(envelope);
    expect(peer.sent).toEqual([{ type: "stored", id: envelope.header.id, hash: expect.any(String), expires: expect.any(Number) }]);
    expect(alarm).toHaveBeenCalledTimes(1);
    expect(alarm.mock.calls[0]?.[0]).toEqual(expect.any(Number));
    const logged = log.mock.calls.map(args => String(args[0]));
    expect(logged.filter(line => line.includes("mailbox_alarm_maintenance_failed"))).toEqual([
      JSON.stringify({ code: "mailbox_alarm_maintenance_failed", errorType: "Error", errorCode: "alarm_maintenance_unavailable" }),
    ]);
    expect(logged.join("\n")).not.toContain("private-alarm-detail");
    await peer.send({ type: "lists", after_epoch: 0, limit: 1 });
    expect(alarm).toHaveBeenCalledTimes(2);
    expect(alarm.mock.calls[1]?.[0]).toEqual(expect.any(Number));
    expect(peer.sent.map(frame => frame.type)).toEqual(["stored", "list_batch"]);
  } finally { log.mockRestore(); }
});

it("closes with 4401 after a fetch reply when the registry lookup is unauthenticated", async () => {
  const { f, transport, session } = await connectedTransport();
  const close = vi.fn();
  const peer = transportSocket({ message(socket, message) {
    return transport.message(Object.assign(socket, { close }), message);
  } }, session);
  const currentList = vi.spyOn(transport.box, "currentList").mockImplementationOnce(() => {
    throw new MailboxError("unauthenticated", 401);
  });
  const log = vi.spyOn(console, "log").mockImplementation(() => {});
  try {
    await peer.send({ type: "fetch", epoch: 1, sender: f.connector.device.id, after: 0, limit: 1 });
    expect(peer.sent).toEqual([{ type: "batch", envelopes: [], more: false }]);
    expect(close.mock.calls).toEqual([[4401, "unauthenticated"]]);
    expect(log).toHaveBeenCalledWith(
      JSON.stringify({ code: "cloud.mailbox.failed", errorType: "MailboxError", errorCode: "unauthenticated" }),
    );
  } finally { log.mockRestore(); currentList.mockRestore(); }
});
