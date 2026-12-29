// SPDX-License-Identifier: MIT
import { C, canonical, hex, randomHex, signingBytes, type Device, type Envelope, type SignedList } from "../src/mailbox/wire";
export interface Identity { device: Device; signing: CryptoKey }
export async function identity(): Promise<Identity> {
  const keys = await crypto.subtle.generateKey("Ed25519", true, ["sign", "verify"]) as CryptoKeyPair;
  return { signing: keys.privateKey, device: { id: randomHex(16), key_id: randomHex(16), sign_key: hex(new Uint8Array(await crypto.subtle.exportKey("raw", keys.publicKey) as ArrayBuffer)), enc_key: randomHex(32), admin: false } };
}
export const signature = async (key: CryptoKey, label: string, body: unknown) => hex(new Uint8Array(await crypto.subtle.sign("Ed25519", key, signingBytes(label, body))));
/** `admin` marks devices admin in the owner-signed list; the default is none. */
export async function fixture(options: { admin?: ("a" | "b")[] } = {}) {
  const owner = await identity(), connector = await identity(), a = await identity(), b = await identity();
  a.device.admin = options.admin?.includes("a") ?? false; b.device.admin = options.admin?.includes("b") ?? false;
  const devices = [a.device, b.device].sort((x, y) => x.id < y.id ? -1 : 1);
  const binding = `gw-${randomHex(10)}`;
  const body: SignedList["body"] = { v: 1, binding, epoch: 1, previous: "00".repeat(32), owner_key: owner.device.sign_key, connector: connector.device, devices };
  const list: SignedList = { body, signer: "owner", signature: await signature(owner.signing, "device-list", { body, signer: "owner" }) };
  async function envelope(sender = connector, seq = 1, notify: "silent" | "answer" | "attention" = "answer", current = list): Promise<Envelope> {
    const targets = sender === connector ? current.body.devices : [current.body.connector];
    const unsigned = { header: { v: 1 as const, mode: "e2e_v1" as const, binding, epoch: current.body.epoch, sender: sender.device.id, seq, id: randomHex(16), time: Date.now(), notify_class: notify, bucket: 1024, nonce: randomHex(12), recipients: targets.map(d => ({ id: d.id, key_id: d.key_id })) }, wraps: targets.map(d => ({ id: d.id, enc: randomHex(32), ct: randomHex(48) })), ciphertext: randomHex(1040) };
    return { ...unsigned, signature: await signature(sender.signing, "envelope", unsigned) };
  }
  return { owner, connector, a, b, binding, list, envelope, C };
}
/** One authenticated session's socket, driving `MailboxTransport.message`
 * with every frame and recording what the relay sends back. */
export function transportSocket(transport: { message(ws: WebSocket, wire: string): Promise<void> }, session: { id: string; connection: string; origin: string }) {
  const sent: Record<string, unknown>[] = [];
  let attachment: Record<string, unknown> = { role: "mailbox", session: session.id, connection: session.connection, origin: session.origin };
  const ws = { deserializeAttachment: () => attachment, serializeAttachment: (next: typeof attachment) => { attachment = next; },
    send: (wire: string) => sent.push(JSON.parse(wire)) } as unknown as WebSocket;
  const send = (frame: Record<string, unknown>) => transport.message(ws, canonical(frame));
  return { sent, send, publish: (envelope: unknown) => send({ type: "publish", envelope }) };
}
